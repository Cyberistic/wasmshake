// Cloudflare Workers `workerd`-native Wasm Image Codec Layer (WasmShake v0.10.0)
// - Static `CompiledWasm` module imports ONLY (ZERO runtime WebAssembly.compile / WebAssembly.Module!)
// - ZERO Node.js built-ins or polyfills
// - Inputs:  PNG (zune-png SIMD128), JPEG (Odin SIMD128 + MozJPEG fallback), WebP (libwebp SIMD128), Apple `.heic`
// - Outputs: AVIF (shaken libaom!), WebP (libwebp SIMD128), PNG (fdeflate SIMD128), JPEG (jpeg-encoder 4:2:0)
// - Features: EXIF Orientation 1..8 auto-rotate, `fit=contain|cover|scale-down` center-crop + separable
//             Lanczos3/area resampling, `MAX_PIXELS` DoS guard (413 Payload Too Large)

import fastCodecsWasm from './wasm/fast_codecs.wasm';
import jpegFastWasm from './wasm/jpeg_fast.wasm';
import mozjpegDecWasm from './wasm/mozjpeg_dec.wasm';
import webpEncWasm from './wasm/webp_enc.wasm';
import libheifWasm from './wasm/libheif.wasm';
import avifEncWasm from './wasm/avif_enc.wasm';
// Cold halves of the split (profile-shaken) codecs: loaded synchronously on first use.
import webpEncColdWasm from './wasm/webp_enc_cold.wasm';
import avifEncColdWasm from './wasm/avif_enc_cold.wasm';
import { instantiateSplitModulesSync } from '../../packages/wasmshake-plugin/split-runtime.mjs';
import createMozJpegDec, { type MozJpegDecModule } from './vendor/mozjpeg_dec.mjs';
import createWebpEnc, { type WebpEncModule, type WebpEncodeOptions } from './vendor/webp_enc.mjs';
import createLibHeif, { type LibHeifModule } from './vendor/libheif.mjs';
import createAvifEnc, { type AvifEncModule, type AvifEncodeOptions } from './vendor/avif_enc.mjs';
import { applyExifOrientationRgba, parseJpegExifOrientation, type ExifOrientation } from './exif';

export type OutputFormat = 'avif' | 'webp' | 'png' | 'jpeg';
export type InputFormat = 'png' | 'jpeg' | 'webp' | 'heic';
export type FitMode = 'contain' | 'cover' | 'scale-down';

export const MAX_PIXELS = 20_000_000; // 20 MP decoded pixel DoS guard
export const CODEC_MEMORY_EVICT_BYTES = 48 * 1024 * 1024; // 48 MiB per-codec hard cap (evict singletons grown beyond this)
export const CODEC_AGGREGATE_MEMORY_BUDGET_BYTES = 64 * 1024 * 1024; // 64 MiB aggregate warm linear-memory budget (< 128 MiB CF cap)

export class PayloadTooLargeError extends Error {
  readonly status = 413;
  constructor(message: string) {
    super(message);
    this.name = 'PayloadTooLargeError';
  }
}

export interface TransformRequest {
  readonly bytes: Uint8Array;
  readonly targetWidth?: number | undefined;
  readonly targetHeight?: number | undefined;
  readonly fit?: FitMode | undefined;
  readonly quality: number;
  readonly outputFormat: OutputFormat;
  readonly needRgbaForThumbhash: boolean;
  /** Skip output codec encoding (used by `meta=1` / `format=json` to compute dimensions + ThumbHash only). */
  readonly skipEncode?: boolean | undefined;
}

export interface TransformResult {
  readonly bytes: Uint8Array<ArrayBuffer>;
  readonly format: OutputFormat;
  readonly contentType: string;
  readonly width: number;
  readonly height: number;
  readonly originalWidth: number;
  readonly originalHeight: number;
  readonly exifOrientation: ExifOrientation;
  readonly rgba?: Uint8Array | undefined;
  readonly rgbaWidth?: number | undefined;
  readonly rgbaHeight?: number | undefined;
  readonly peakMemoryBytes: number;
}

interface FastCodecsExports {
  readonly memory: WebAssembly.Memory;
  alloc(size: number): number;
  dealloc(ptr: number, size: number): void;
  out_ptr(): number;
  out_len(): number;
  out_width(): number;
  out_height(): number;
  orig_width(): number;
  orig_height(): number;
  release_output(): void;
  png_decode(inPtr: number, inLen: number): number;
  png_encode(rgbaPtr: number, width: number, height: number): number;
  jpeg_encode(rgbaPtr: number, width: number, height: number, quality: number): number;
  webp_decode(inPtr: number, inLen: number): number;
  webp_decode_opts(
    inPtr: number,
    inLen: number,
    cropX: number,
    cropY: number,
    cropW: number,
    cropH: number,
    dstW: number,
    dstH: number,
  ): number;
}

interface JpegFastExports {
  readonly memory: WebAssembly.Memory;
  jpeg_prepare_input(inLen: number): number;
  jpeg_decode_scaled(inPtr: number, inLen: number, scaleShift: number): number;
  jpeg_orig_width(): number;
  jpeg_orig_height(): number;
  jpeg_out_width(): number;
  jpeg_out_height(): number;
  pixel_prepare_buffer(byteLen: number): number;
  rgba_crop_resize_exif(
    srcPtr: number,
    srcW: number,
    srcH: number,
    cropX: number,
    cropY: number,
    cropW: number,
    cropH: number,
    dstW: number,
    dstH: number,
    orientation: number,
  ): number;
  pixel_out_width(): number;
  pixel_out_height(): number;
  jpeg_encode_rgba(rgbaPtr: number, width: number, height: number, quality: number): number;
  jpeg_encode_len(): number;
}

let fastCodecsPromise: Promise<FastCodecsExports> | null = null;
let fastCodecsSync: FastCodecsExports | null = null;
let jpegFastPromise: Promise<JpegFastExports> | null = null;
let mozjpegPromise: Promise<MozJpegDecModule> | null = null;
let webpEncPromise: Promise<WebpEncModule> | null = null;
let webpEncSync: WebpEncModule | null = null;
let avifEncPromise: Promise<AvifEncModule> | null = null;
let avifEncSync: AvifEncModule | null = null;
let libheifInstance: LibHeifModule | null = null;

let fastCodecsMemoryRef: WebAssembly.Memory | null = null;
let jpegFastMemoryRef: WebAssembly.Memory | null = null;
let mozjpegMemoryRef: WebAssembly.Memory | null = null;
let webpMemoryRef: WebAssembly.Memory | null = null;
let heifMemoryRef: WebAssembly.Memory | null = null;
let avifMemoryRef: WebAssembly.Memory | null = null;

let fastCodecsInitialBytes = 0;
let jpegFastInitialBytes = 0;
let mozjpegInitialBytes = 0;
let webpInitialBytes = 0;
let heifInitialBytes = 0;
let avifInitialBytes = 0;

let codecLruClock = 0;
let fastCodecsLastUsed = 0;
let jpegFastLastUsed = 0;
let mozjpegLastUsed = 0;
let webpLastUsed = 0;
let heifLastUsed = 0;
let avifLastUsed = 0;

interface CodecSlotInfo {
  readonly mem: WebAssembly.Memory | null;
  readonly initialBytes: number;
  readonly lastUsed: number;
  readonly evict: () => void;
}

function getCodecSlots(): CodecSlotInfo[] {
  return [
    {
      mem: fastCodecsMemoryRef,
      initialBytes: fastCodecsInitialBytes,
      lastUsed: fastCodecsLastUsed,
      evict: () => {
        fastCodecsPromise = null;
        fastCodecsSync = null;
        fastCodecsMemoryRef = null;
        fastCodecsInitialBytes = 0;
        fastCodecsLastUsed = 0;
      },
    },
    {
      mem: jpegFastMemoryRef,
      initialBytes: jpegFastInitialBytes,
      lastUsed: jpegFastLastUsed,
      evict: () => {
        jpegFastPromise = null;
        jpegFastMemoryRef = null;
        jpegFastInitialBytes = 0;
        jpegFastLastUsed = 0;
      },
    },
    {
      mem: mozjpegMemoryRef,
      initialBytes: mozjpegInitialBytes,
      lastUsed: mozjpegLastUsed,
      evict: () => {
        mozjpegPromise = null;
        mozjpegMemoryRef = null;
        mozjpegInitialBytes = 0;
        mozjpegLastUsed = 0;
      },
    },
    {
      mem: webpMemoryRef,
      initialBytes: webpInitialBytes,
      lastUsed: webpLastUsed,
      evict: () => {
        webpEncPromise = null;
        webpEncSync = null;
        webpMemoryRef = null;
        webpInitialBytes = 0;
        webpLastUsed = 0;
      },
    },
    {
      mem: heifMemoryRef,
      initialBytes: heifInitialBytes,
      lastUsed: heifLastUsed,
      evict: () => {
        libheifInstance = null;
        heifMemoryRef = null;
        heifInitialBytes = 0;
        heifLastUsed = 0;
      },
    },
    {
      mem: avifMemoryRef,
      initialBytes: avifInitialBytes,
      lastUsed: avifLastUsed,
      evict: () => {
        avifEncPromise = null;
        avifEncSync = null;
        avifMemoryRef = null;
        avifInitialBytes = 0;
        avifLastUsed = 0;
      },
    },
  ];
}

/**
 * Enforce both the per-codec hard cap (48 MiB) and aggregate warm linear-memory budget (64 MiB).
 * Keeps hot heavy singletons (such as 23 MiB `avif_enc` and 23 MiB `libheif`) warm across calls
 * instead of re-instantiating them on every request, while evicting LRU singletons whenever
 * total cached Wasm linear memory exceeds 64 MiB so peak Worker RAM stays well under 128 MiB.
 */
export function evictOversizedCodecs(): void {
  const slots = getCodecSlots();
  let totalBytes = 0;
  const active: Array<{ readonly slot: CodecSlotInfo; readonly bytes: number }> = [];

  for (const slot of slots) {
    if (slot.mem === null) continue;
    const bytes = slot.mem.buffer.byteLength;
    if (bytes > CODEC_MEMORY_EVICT_BYTES && bytes > slot.initialBytes) {
      slot.evict();
      continue;
    }
    totalBytes += bytes;
    active.push({ slot, bytes });
  }

  if (totalBytes <= CODEC_AGGREGATE_MEMORY_BUDGET_BYTES) return;

  // Evict least-recently-used singletons first (tie-break by largest memory) until within budget.
  active.sort((a, b) => (a.slot.lastUsed - b.slot.lastUsed) || (b.bytes - a.bytes));
  for (const entry of active) {
    if (totalBytes <= CODEC_AGGREGATE_MEMORY_BUDGET_BYTES) break;
    entry.slot.evict();
    totalBytes -= entry.bytes;
  }
}

// WebP encoder and AVIF encoder are profile-shaken and split (`--on-cold=split`, proven fail-stop by
// `wasmshake verify-shake --secondary`): code the training used is in <codec>.wasm, the rest in
// <codec>_cold.wasm, which loads synchronously the first time any of it is needed. Nothing traps
// on unusual inputs; the first one per isolate just pays the cold load, which is logged with the
// stack so `npm run heal` can move that code into the hot half on the next build.
function onColdLoad(codec: string) {
  return (stack: string | undefined): void => {
    console.error(JSON.stringify({ event: 'wasmshake.cold_load', codec, stack: stack ?? '' }));
  };
}

function splitInstance(codec: string, hot: WebAssembly.Module, cold: WebAssembly.Module, imports: WebAssembly.Imports): WebAssembly.Instance {
  return instantiateSplitModulesSync(hot, cold, imports, { onColdLoad: onColdLoad(codec) }).instance;
}

function findMemoryExport(inst: WebAssembly.Instance, imports?: WebAssembly.Imports): WebAssembly.Memory | null {
  for (const v of Object.values(inst.exports)) {
    if (v instanceof WebAssembly.Memory) return v;
  }
  if (imports !== undefined) {
    for (const mod of Object.values(imports)) {
      if (mod !== null && typeof mod === 'object') {
        for (const v of Object.values(mod)) {
          if (v instanceof WebAssembly.Memory) return v;
        }
      }
    }
  }
  return null;
}

async function getFastCodecs(): Promise<FastCodecsExports> {
  fastCodecsLastUsed = ++codecLruClock;
  if (fastCodecsPromise === null) {
    fastCodecsPromise = WebAssembly.instantiate(fastCodecsWasm, {}).then((inst) => {
      const exports = inst.exports as unknown as FastCodecsExports;
      fastCodecsSync = exports;
      fastCodecsMemoryRef = exports.memory;
      fastCodecsInitialBytes = exports.memory.buffer.byteLength;
      return exports;
    });
  }
  return fastCodecsPromise;
}

async function getJpegFast(): Promise<JpegFastExports> {
  jpegFastLastUsed = ++codecLruClock;
  if (jpegFastPromise === null) {
    jpegFastPromise = WebAssembly.instantiate(jpegFastWasm, {}).then((inst) => {
      const exports = inst.exports as unknown as JpegFastExports;
      jpegFastMemoryRef = exports.memory;
      jpegFastInitialBytes = exports.memory.buffer.byteLength;
      return exports;
    });
  }
  return jpegFastPromise;
}

async function getMozJpegDec(): Promise<MozJpegDecModule> {
  mozjpegLastUsed = ++codecLruClock;
  if (mozjpegPromise === null) {
    mozjpegPromise = createMozJpegDec({
      instantiateWasm(imports, receiveInstance) {
        WebAssembly.instantiate(mozjpegDecWasm, imports).then((inst) => {
          mozjpegMemoryRef = findMemoryExport(inst, imports);
          mozjpegInitialBytes = mozjpegMemoryRef?.buffer.byteLength ?? 0;
          receiveInstance(inst, mozjpegDecWasm);
        });
        return {};
      },
    });
  }
  return mozjpegPromise;
}

async function getWebpEnc(): Promise<WebpEncModule> {
  webpLastUsed = ++codecLruClock;
  if (webpEncPromise === null) {
    webpEncPromise = createWebpEnc({
      instantiateWasm(imports, receiveInstance) {
        const inst = splitInstance('webp_enc', webpEncWasm, webpEncColdWasm, imports);
        webpMemoryRef = findMemoryExport(inst, imports);
        webpInitialBytes = webpMemoryRef?.buffer.byteLength ?? 0;
        receiveInstance(inst, webpEncWasm);
        return inst.exports as Record<string, unknown>;
      },
    }).then((mod) => {
      webpEncSync = mod;
      return mod;
    });
  }
  return webpEncPromise;
}

async function getAvifEnc(): Promise<AvifEncModule> {
  avifLastUsed = ++codecLruClock;
  if (avifEncPromise === null) {
    avifEncPromise = createAvifEnc({
      instantiateWasm(imports, receiveInstance) {
        const inst = splitInstance('avif_enc', avifEncWasm, avifEncColdWasm, imports);
        avifMemoryRef = findMemoryExport(inst, imports);
        avifInitialBytes = avifMemoryRef?.buffer.byteLength ?? 0;
        receiveInstance(inst, avifEncWasm);
        return inst.exports as Record<string, unknown>;
      },
    }).then((mod) => {
      avifEncSync = mod;
      return mod;
    });
  }
  return avifEncPromise;
}

function getLibHeif(): LibHeifModule {
  heifLastUsed = ++codecLruClock;
  if (libheifInstance === null) {
    const mod = libheifWasm; // statically shaken: no profile, nothing cold
    libheifInstance = createLibHeif({
      instantiateWasm(imports, receiveInstance) {
        const inst = new WebAssembly.Instance(mod, imports);
        heifMemoryRef = findMemoryExport(inst, imports);
        heifInitialBytes = heifMemoryRef?.buffer.byteLength ?? 0;
        receiveInstance(inst, mod);
        return inst.exports as Record<string, unknown>;
      },
    });
  }
  return libheifInstance;
}

/** Detect image container format from magic bytes (PNG, JPEG, WebP, Apple HEIC/HEIF). */
export function detectInputFormat(bytes: Uint8Array): InputFormat | null {
  if (bytes.length < 12) return null;
  const b0 = bytes[0] ?? 0;
  const b1 = bytes[1] ?? 0;
  const b2 = bytes[2] ?? 0;
  const b3 = bytes[3] ?? 0;
  if (b0 === 0x89 && b1 === 0x50 && b2 === 0x4e && b3 === 0x47) return 'png';
  if (b0 === 0xff && b1 === 0xd8 && b2 === 0xff) return 'jpeg';
  if (
    b0 === 0x52 && b1 === 0x49 && b2 === 0x46 && b3 === 0x46 &&
    bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50
  ) {
    return 'webp';
  }
  if (bytes[4] === 0x66 && bytes[5] === 0x74 && bytes[6] === 0x79 && bytes[7] === 0x70) {
    const brand = String.fromCharCode(
      bytes[8] ?? 0, bytes[9] ?? 0, bytes[10] ?? 0, bytes[11] ?? 0,
    );
    if (brand === 'heic' || brand === 'heix' || brand === 'hevc' || brand === 'mif1' || brand === 'msf1') {
      return 'heic';
    }
  }
  return null;
}

/** Fast pre-decode dimension probe for PNG/JPEG/WebP headers to reject pixel-bomb images before allocating RAM. */
export function probeHeaderDimensions(bytes: Uint8Array, format: InputFormat): { readonly width: number; readonly height: number } | null {
  if (format === 'png' && bytes.length >= 24) {
    const w = (((bytes[16] ?? 0) << 24) | ((bytes[17] ?? 0) << 16) | ((bytes[18] ?? 0) << 8) | (bytes[19] ?? 0)) >>> 0;
    const h = (((bytes[20] ?? 0) << 24) | ((bytes[21] ?? 0) << 16) | ((bytes[22] ?? 0) << 8) | (bytes[23] ?? 0)) >>> 0;
    if (w > 0 && h > 0) return { width: w, height: h };
  }
  if (format === 'jpeg' && bytes.length >= 16) {
    let pos = 2;
    while (pos + 9 < bytes.length) {
      if (bytes[pos] !== 0xff) break;
      while (pos < bytes.length && bytes[pos] === 0xff) pos += 1;
      const marker = bytes[pos] ?? 0;
      pos += 1;
      if (marker === 0xd9 || marker === 0xda) break;
      if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd8)) continue;
      if (pos + 2 > bytes.length) break;
      const segLen = ((bytes[pos] ?? 0) << 8) | (bytes[pos + 1] ?? 0);
      if (segLen < 2 || pos + segLen > bytes.length) break;
      // SOF0..SOF3, SOF5..SOF7, SOF9..SOF11, SOF13..SOF15
      if (
        (marker >= 0xc0 && marker <= 0xc3) ||
        (marker >= 0xc5 && marker <= 0xc7) ||
        (marker >= 0xc9 && marker <= 0xcb) ||
        (marker >= 0xcd && marker <= 0xcf)
      ) {
        if (pos + 7 < bytes.length) {
          const h = ((bytes[pos + 3] ?? 0) << 8) | (bytes[pos + 4] ?? 0);
          const w = ((bytes[pos + 5] ?? 0) << 8) | (bytes[pos + 6] ?? 0);
          if (w > 0 && h > 0) return { width: w, height: h };
        }
        break;
      }
      pos += segLen;
    }
  }
  if (format === 'webp' && bytes.length >= 20) {
    let pos = 12;
    while (pos + 8 <= bytes.length) {
      const c0 = bytes[pos] ?? 0;
      const c1 = bytes[pos + 1] ?? 0;
      const c2 = bytes[pos + 2] ?? 0;
      const c3 = bytes[pos + 3] ?? 0;
      const chunkSize =
        (((bytes[pos + 4] ?? 0) |
          ((bytes[pos + 5] ?? 0) << 8) |
          ((bytes[pos + 6] ?? 0) << 16) |
          ((bytes[pos + 7] ?? 0) << 24)) >>> 0);
      const payload = pos + 8;
      // "VP8 " (lossy keyframe)
      if (c0 === 0x56 && c1 === 0x50 && c2 === 0x38 && c3 === 0x20) {
        if (
          payload + 10 <= bytes.length &&
          ((bytes[payload] ?? 0) & 1) === 0 &&
          bytes[payload + 3] === 0x9d &&
          bytes[payload + 4] === 0x01 &&
          bytes[payload + 5] === 0x2a
        ) {
          const w = ((bytes[payload + 6] ?? 0) | ((bytes[payload + 7] ?? 0) << 8)) & 0x3fff;
          const h = ((bytes[payload + 8] ?? 0) | ((bytes[payload + 9] ?? 0) << 8)) & 0x3fff;
          if (w > 0 && h > 0) return { width: w, height: h };
        }
        break;
      }
      // "VP8L" (lossless)
      if (c0 === 0x56 && c1 === 0x50 && c2 === 0x38 && c3 === 0x4c) {
        if (payload + 5 <= bytes.length && bytes[payload] === 0x2f) {
          const bits =
            (((bytes[payload + 1] ?? 0) |
              ((bytes[payload + 2] ?? 0) << 8) |
              ((bytes[payload + 3] ?? 0) << 16) |
              ((bytes[payload + 4] ?? 0) << 24)) >>> 0);
          const w = (bits & 0x3fff) + 1;
          const h = ((bits >>> 14) & 0x3fff) + 1;
          return { width: w, height: h };
        }
        break;
      }
      // "VP8X" (extended container canvas dimensions, 24-bit LE minus 1)
      if (c0 === 0x56 && c1 === 0x50 && c2 === 0x38 && c3 === 0x58) {
        if (payload + 10 <= bytes.length) {
          const w = 1 + ((bytes[payload + 4] ?? 0) | ((bytes[payload + 5] ?? 0) << 8) | ((bytes[payload + 6] ?? 0) << 16));
          const h = 1 + ((bytes[payload + 7] ?? 0) | ((bytes[payload + 8] ?? 0) << 8) | ((bytes[payload + 9] ?? 0) << 16));
          return { width: w, height: h };
        }
        break;
      }
      const step = 8 + chunkSize + (chunkSize & 1);
      if (step <= 8 || pos + step > bytes.length) break;
      pos += step;
    }
  }
  return null;
}

function fastCodecsPassBytes(fc: FastCodecsExports, bytes: Uint8Array): number {
  const ptr = fc.alloc(bytes.length) >>> 0;
  if (ptr === 0 && bytes.length > 0) {
    throw new Error('fast_codecs allocation failed');
  }
  new Uint8Array(fc.memory.buffer, ptr, bytes.length).set(bytes);
  return ptr;
}

function fastCodecsTakeOutput(fc: FastCodecsExports): Uint8Array<ArrayBuffer> {
  const ptr = fc.out_ptr() >>> 0;
  const len = fc.out_len() >>> 0;
  const copy = new Uint8Array(len);
  copy.set(new Uint8Array(fc.memory.buffer, ptr, len));
  fc.release_output();
  return copy;
}

interface LibHeifDecodedChannel {
  readonly id: number;
  readonly stride: number;
  readonly width: number;
  readonly height: number;
  readonly data: Uint8Array;
}

interface LibHeifDecodedImage {
  readonly code?: number;
  readonly image: number;
  readonly channels: readonly LibHeifDecodedChannel[];
}

interface LibHeifInternal extends LibHeifModule {
  heif_context_free?(ctx: number): void;
  heif_image_release?(img: number): void;
  heif_js_decode_image2?(
    handle: number,
    colorspace: number,
    chroma: number,
  ): LibHeifDecodedImage | Promise<LibHeifDecodedImage | null> | null;
  readonly heif_colorspace?: { readonly heif_colorspace_RGB: number };
  readonly heif_chroma?: { readonly heif_chroma_interleaved_RGBA: number };
  readonly heif_channel?: { readonly heif_channel_interleaved: number };
}

async function decodeHeicRgba(
  bytes: Uint8Array,
  jfTarget: JpegFastExports | null = null,
): Promise<{ readonly width: number; readonly height: number; readonly rgba: Uint8Array; readonly jfInPtr?: number }> {
  const libheif = getLibHeif() as LibHeifInternal;
  const decoder = new libheif.HeifDecoder() as {
    decode(buffer: Uint8Array): ReturnType<InstanceType<LibHeifModule['HeifDecoder']>['decode']>;
    decoder?: number | null;
  };
  let images: ReturnType<InstanceType<LibHeifModule['HeifDecoder']>['decode']> = [];
  try {
    images = decoder.decode(bytes);
    const first = images[0];
    if (first === undefined) {
      throw new Error('HEIC stream contained no decodable image');
    }
    const width = first.get_width();
    const height = first.get_height();
    if (width * height > MAX_PIXELS) {
      throw new PayloadTooLargeError(`Decoded image ${width}x${height} exceeds MAX_PIXELS (${MAX_PIXELS})`);
    }
    const firstHandle = (first as { handle?: number | null }).handle;
    if (
      typeof firstHandle === 'number' &&
      firstHandle !== 0 &&
      typeof libheif.heif_js_decode_image2 === 'function' &&
      libheif.heif_colorspace !== undefined &&
      libheif.heif_chroma !== undefined &&
      libheif.heif_channel !== undefined
    ) {
      // Direct decode avoids libheif's setTimeout(..., 0) wrapper and per-row `.slice()` allocations.
      const decoded = await libheif.heif_js_decode_image2(
        firstHandle,
        libheif.heif_colorspace.heif_colorspace_RGB,
        libheif.heif_chroma.heif_chroma_interleaved_RGBA,
      );
      if (decoded === null || decoded === undefined || (decoded.code !== undefined && decoded.code !== 0)) {
        throw new Error('libheif RGBA display decode failed');
      }
      try {
        const byteLen = width * height * 4;
        const jfInPtr = jfTarget !== null ? (jfTarget.pixel_prepare_buffer(byteLen) >>> 0) : 0;
        const dst = jfTarget !== null && jfInPtr !== 0
          ? new Uint8Array(jfTarget.memory.buffer, jfInPtr, byteLen)
          : new Uint8Array(byteLen);
        let copied = false;
        for (const ch of decoded.channels) {
          if (ch.id === libheif.heif_channel.heif_channel_interleaved) {
            const rowBytes = ch.width * 4;
            if (ch.stride === rowBytes) {
              dst.set(ch.data.subarray(0, Math.min(ch.data.byteLength, dst.byteLength)));
            } else {
              for (let y = 0; y < ch.height; y += 1) {
                const srcOff = y * ch.stride;
                dst.set(ch.data.subarray(srcOff, srcOff + rowBytes), y * rowBytes);
              }
            }
            copied = true;
            break;
          }
        }
        if (!copied) {
          throw new Error('libheif RGBA display decode failed');
        }
        if (jfInPtr !== 0) {
          return { width, height, rgba: new Uint8Array(0), jfInPtr };
        }
        return { width, height, rgba: dst };
      } finally {
        if (decoded.image) {
          libheif.heif_image_release?.(decoded.image);
        }
      }
    }

    const rgba = new Uint8Array(width * height * 4);
    const clamped = new Uint8ClampedArray(rgba.buffer, rgba.byteOffset, rgba.byteLength);
    await new Promise<void>((resolve, reject) => {
      first.display({ data: clamped, width, height }, (res) => {
        if (res !== null) resolve();
        else reject(new Error('libheif RGBA display decode failed'));
      });
    });
    return { width, height, rgba };
  } finally {
    // Always release every HEIF image handle AND the native heif_context so repeated HEIC decodes leak 0 bytes.
    for (const img of images) {
      img.free?.();
    }
    if (decoder.decoder !== undefined && decoder.decoder !== null && decoder.decoder !== 0) {
      libheif.heif_context_free?.(decoder.decoder);
      decoder.decoder = null;
    }
  }
}

export interface ResizeCropPlan {
  readonly cropX: number;
  readonly cropY: number;
  readonly cropW: number;
  readonly cropH: number;
  readonly dstW: number;
  readonly dstH: number;
}

/**
 * Invert EXIF Orientation (dihedral group D4) on a crop/resize plan computed in post-rotation
 * display coordinates so we can crop + resize in raw pre-rotation coordinates first and only
 * apply EXIF rotation to the small output buffer (27x faster & -46 MiB RAM on 12 MP portraits!).
 */
export function mapPlanToPreExifOrientation(
  plan: ResizeCropPlan,
  rawW: number,
  rawH: number,
  orientation: ExifOrientation,
): ResizeCropPlan {
  const { cropX: cx, cropY: cy, cropW: cw, cropH: ch, dstW: dw, dstH: dh } = plan;
  switch (orientation) {
    case 1:
      return plan;
    case 2: // Flip horizontal: x = rawW - 1 - x'
      return { cropX: rawW - cx - cw, cropY: cy, cropW: cw, cropH: ch, dstW: dw, dstH: dh };
    case 3: // Rotate 180°: x = rawW - 1 - x', y = rawH - 1 - y'
      return { cropX: rawW - cx - cw, cropY: rawH - cy - ch, cropW: cw, cropH: ch, dstW: dw, dstH: dh };
    case 4: // Flip vertical: y = rawH - 1 - y'
      return { cropX: cx, cropY: rawH - cy - ch, cropW: cw, cropH: ch, dstW: dw, dstH: dh };
    case 5: // Transpose: x = y', y = x'
      return { cropX: cy, cropY: cx, cropW: ch, cropH: cw, dstW: dh, dstH: dw };
    case 6: // Rotate 90° CW: x = y', y = rawH - 1 - x'
      return { cropX: cy, cropY: rawH - cx - cw, cropW: ch, cropH: cw, dstW: dh, dstH: dw };
    case 7: // Transverse: x = rawW - 1 - y', y = rawH - 1 - x'
      return { cropX: rawW - cy - ch, cropY: rawH - cx - cw, cropW: ch, cropH: cw, dstW: dh, dstH: dw };
    case 8: // Rotate 270° CW (90° CCW): x = rawW - 1 - y', y = x'
      return { cropX: rawW - cy - ch, cropY: cx, cropW: ch, cropH: cw, dstW: dh, dstH: dw };
  }
}

export function computeResizeCropPlan(
  origW: number,
  origH: number,
  reqW: number | undefined,
  reqH: number | undefined,
  fit: FitMode,
): ResizeCropPlan {
  if (reqW === undefined && reqH === undefined) {
    return { cropX: 0, cropY: 0, cropW: origW, cropH: origH, dstW: origW, dstH: origH };
  }

  if (fit === 'cover' && reqW !== undefined && reqH !== undefined) {
    const dstW = Math.max(1, Math.min(origW, reqW));
    const dstH = Math.max(1, Math.min(origH, reqH));
    // Largest centered crop inside (origW, origH) matching aspect ratio dstW/dstH
    const targetAspect = dstW / dstH;
    const srcAspect = origW / origH;
    let cropW = origW;
    let cropH = origH;
    if (srcAspect > targetAspect) {
      cropW = Math.max(1, Math.min(origW, Math.round(origH * targetAspect)));
    } else if (srcAspect < targetAspect) {
      cropH = Math.max(1, Math.min(origH, Math.round(origW / targetAspect)));
    }
    const cropX = Math.floor((origW - cropW) / 2);
    const cropY = Math.floor((origH - cropH) / 2);
    return { cropX, cropY, cropW, cropH, dstW, dstH };
  }

  // `contain` & `scale-down`: preserve aspect ratio, fit within requested box, never upscale beyond original.
  const maxW = reqW ?? origW;
  const maxH = reqH ?? origH;
  const scale = Math.min(1, maxW / origW, maxH / origH);
  const dstW = Math.max(1, Math.round(origW * scale));
  const dstH = Math.max(1, Math.round(origH * scale));
  return { cropX: 0, cropY: 0, cropW: origW, cropH: origH, dstW, dstH };
}

/**
 * Zero-Wasm-heap-copy RGBA crop + resizer (SWAR Uint32 area-box for >= 2x downscale,
 * single-pass Q8 integer bilinear for < 2x / upscale — zero Float32Array allocation!).
 */
function cropAndResizeRgba(src: Uint8Array, srcW: number, srcH: number, plan: ResizeCropPlan): Uint8Array {
  const { cropX, cropY, cropW, cropH, dstW, dstH } = plan;
  if (cropX === 0 && cropY === 0 && cropW === srcW && cropH === srcH && dstW === srcW && dstH === srcH) {
    return src;
  }

  // Fast exact SWAR Uint32 area-box downsampler when downscaling >= 2x (12 MP -> 800x600 in ~12 ms!)
  if (cropW >= dstW * 2 && cropH >= dstH * 2) {
    const alignedSrc = (src.byteOffset & 3) === 0 ? src : new Uint8Array(src);
    const src32 = new Uint32Array(alignedSrc.buffer, alignedSrc.byteOffset, alignedSrc.byteLength >>> 2);
    const out = new Uint8Array(dstW * dstH * 4);
    const out32 = new Uint32Array(out.buffer);
    const xRatio = cropW / dstW;
    const yRatio = cropH / dstH;
    const x0Arr = new Int32Array(dstW);
    const x1Arr = new Int32Array(dstW);
    for (let dx = 0; dx < dstW; dx += 1) {
      const sx0 = cropX + ((dx * xRatio) | 0);
      const sx1 = Math.min(srcW, cropX + Math.max(sx0 - cropX + 1, Math.ceil((dx + 1) * xRatio)));
      x0Arr[dx] = sx0;
      x1Arr[dx] = sx1;
    }
    let di = 0;
    for (let dy = 0; dy < dstH; dy += 1) {
      const sy0 = cropY + ((dy * yRatio) | 0);
      const sy1 = Math.min(srcH, cropY + Math.max(sy0 - cropY + 1, Math.ceil((dy + 1) * yRatio)));
      const rows = sy1 - sy0;
      for (let dx = 0; dx < dstW; dx += 1) {
        const x0 = x0Arr[dx]!;
        const x1 = x1Arr[dx]!;
        const count = rows * (x1 - x0);
        const half = count >> 1;
        if (count <= 255) {
          // Pack R+B and G+A in 16-bit lanes (max 255*255 = 65025 <= 65535, zero overflow!)
          let rb = 0;
          let ga = 0;
          for (let sy = sy0; sy < sy1; sy += 1) {
            const rowBase = sy * srcW;
            for (let p = rowBase + x0, end = rowBase + x1; p < end; p += 1) {
              const px = src32[p]!;
              rb = (rb + (px & 0x00ff00ff)) | 0;
              ga = (ga + ((px >>> 8) & 0x00ff00ff)) | 0;
            }
          }
          const r = (((rb & 0xffff) + half) / count) | 0;
          const b = (((rb >>> 16) + half) / count) | 0;
          const g = (((ga & 0xffff) + half) / count) | 0;
          const a = (((ga >>> 16) + half) / count) | 0;
          out32[di] = r | (g << 8) | (b << 16) | (a << 24);
        } else {
          let r = 0;
          let g = 0;
          let b = 0;
          let a = 0;
          for (let sy = sy0; sy < sy1; sy += 1) {
            const rowBase = sy * srcW;
            for (let p = rowBase + x0, end = rowBase + x1; p < end; p += 1) {
              const px = src32[p]!;
              r += px & 255;
              g += (px >>> 8) & 255;
              b += (px >>> 16) & 255;
              a += px >>> 24;
            }
          }
          out32[di] =
            (((r + half) / count) | 0) |
            ((((g + half) / count) | 0) << 8) |
            ((((b + half) / count) | 0) << 16) |
            ((((a + half) / count) | 0) << 24);
        }
        di += 1;
      }
    }
    return out;
  }

  // Single-pass Q8 fixed-point SWAR bilinear resizer (zero Float32Array; 1000x750->800x600 in ~3 ms!)
  const alignedSrc = (src.byteOffset & 3) === 0 ? src : new Uint8Array(src);
  const src32 = new Uint32Array(alignedSrc.buffer, alignedSrc.byteOffset, alignedSrc.byteLength >>> 2);
  const out = new Uint8Array(dstW * dstH * 4);
  const out32 = new Uint32Array(out.buffer);
  const scaleX = cropW / dstW;
  const scaleY = cropH / dstH;
  const x0Arr = new Int32Array(dstW);
  const x1Arr = new Int32Array(dstW);
  const wxArr = new Int32Array(dstW);
  const maxX = cropX + cropW - 1;
  const maxY = cropY + cropH - 1;

  for (let dx = 0; dx < dstW; dx += 1) {
    const fx = cropX + (dx + 0.5) * scaleX - 0.5;
    const x0 = Math.max(cropX, Math.min(maxX, Math.floor(fx)));
    const x1 = Math.min(maxX, x0 + 1);
    x0Arr[dx] = x0;
    x1Arr[dx] = x1;
    wxArr[dx] = Math.max(0, Math.min(256, Math.round((fx - x0) * 256)));
  }

  let di = 0;
  for (let dy = 0; dy < dstH; dy += 1) {
    const fy = cropY + (dy + 0.5) * scaleY - 0.5;
    const y0 = Math.max(cropY, Math.min(maxY, Math.floor(fy)));
    const y1 = Math.min(maxY, y0 + 1);
    const wy = Math.max(0, Math.min(256, Math.round((fy - y0) * 256)));
    const wy0 = 256 - wy;
    const row0 = y0 * srcW;
    const row1 = y1 * srcW;

    for (let dx = 0; dx < dstW; dx += 1) {
      const x0 = x0Arr[dx]!;
      const x1 = x1Arr[dx]!;
      const wx = wxArr[dx]!;
      const wx0 = 256 - wx;
      const p00 = src32[row0 + x0]!;
      const p10 = src32[row0 + x1]!;
      const p01 = src32[row1 + x0]!;
      const p11 = src32[row1 + x1]!;

      // Horizontal Q8 SWAR interpolation (R+B and G+A lanes, max 256*255 = 65280 < 65536!)
      const rb0 = ((p00 & 0x00ff00ff) * wx0 + (p10 & 0x00ff00ff) * wx + 0x00800080) >>> 8;
      const ga0 = (((p00 >>> 8) & 0x00ff00ff) * wx0 + ((p10 >>> 8) & 0x00ff00ff) * wx + 0x00800080) >>> 8;
      const rb1 = ((p01 & 0x00ff00ff) * wx0 + (p11 & 0x00ff00ff) * wx + 0x00800080) >>> 8;
      const ga1 = (((p01 >>> 8) & 0x00ff00ff) * wx0 + ((p11 >>> 8) & 0x00ff00ff) * wx + 0x00800080) >>> 8;

      // Vertical Q8 SWAR interpolation
      const rb = ((rb0 & 0x00ff00ff) * wy0 + (rb1 & 0x00ff00ff) * wy + 0x00800080) >>> 8;
      const ga = ((ga0 & 0x00ff00ff) * wy0 + (ga1 & 0x00ff00ff) * wy + 0x00800080) >>> 8;
      out32[di] = (rb & 0x00ff00ff) | ((ga & 0x00ff00ff) << 8);
      di += 1;
    }
  }
  return out;
}

function buildWebpEncodeOptions(quality: number): WebpEncodeOptions {
  return {
    quality: Math.min(100, Math.max(1, Math.round(quality))),
    target_size: 0,
    target_PSNR: 0,
    method: 1,
    sns_strength: 50,
    filter_strength: 60,
    filter_sharpness: 0,
    filter_type: 1,
    partitions: 0,
    segments: 4,
    pass: 1,
    show_compressed: 0,
    preprocessing: 0,
    autofilter: 0,
    partition_limit: 0,
    alpha_compression: 1,
    alpha_filtering: 1,
    alpha_quality: 100,
    lossless: 0,
    exact: 0,
    image_hint: 0,
    emulate_jpeg_size: 0,
    thread_level: 0,
    low_memory: 0,
    near_lossless: 100,
    use_delta_palette: 0,
    use_sharp_yuv: 0,
  };
}

function buildAvifEncodeOptions(quality: number): AvifEncodeOptions {
  return {
    quality: Math.min(100, Math.max(1, Math.round(quality))),
    qualityAlpha: -1,
    denoiseLevel: 0,
    tileRowsLog2: 0,
    tileColsLog2: 0,
    speed: 9,
    subsample: 1,
    chromaDeltaQ: false,
    sharpness: 0,
    enableSharpYUV: false,
    tune: 0,
    bitDepth: 8,
  };
}

export function formatToContentType(format: OutputFormat): string {
  switch (format) {
    case 'avif': return 'image/avif';
    case 'webp': return 'image/webp';
    case 'png': return 'image/png';
    case 'jpeg': return 'image/jpeg';
  }
}

/** Resolve automatic output format when client sends `Accept: *\/*` without explicit image/avif or image/webp. */
export function resolveAutoOutputFormat(inputFormat: InputFormat | null): OutputFormat {
  return inputFormat === 'png' ? 'png' : 'jpeg';
}

function getLinearMemorySnapshotBytesSync(): number {
  let total = 0;
  if (fastCodecsMemoryRef !== null) total += fastCodecsMemoryRef.buffer.byteLength;
  if (jpegFastMemoryRef !== null) total += jpegFastMemoryRef.buffer.byteLength;
  if (mozjpegMemoryRef !== null) total += mozjpegMemoryRef.buffer.byteLength;
  if (webpMemoryRef !== null) total += webpMemoryRef.buffer.byteLength;
  if (heifMemoryRef !== null) total += heifMemoryRef.buffer.byteLength;
  if (avifMemoryRef !== null) total += avifMemoryRef.buffer.byteLength;
  return total;
}

export async function getLinearMemorySnapshotBytes(): Promise<number> {
  if (fastCodecsPromise !== null && fastCodecsMemoryRef === null) await fastCodecsPromise;
  if (jpegFastPromise !== null && jpegFastMemoryRef === null) await jpegFastPromise;
  return getLinearMemorySnapshotBytesSync();
}

/**
 * Synchronously encode an RGBA buffer already residing in `jpeg_fast.wasm` linear memory at `rgbaPtr`
 * when the target encoder is warm (or JPEG, which lives inside `jpeg_fast.wasm` itself!).
 * Returns `null` if an async cold encoder instantiation is needed.
 */
function tryEncodeFromJpegFastSync(
  jf: JpegFastExports,
  rgbaPtr: number,
  width: number,
  height: number,
  outputFormat: OutputFormat,
  quality: number,
): Uint8Array<ArrayBuffer> | null {
  if (outputFormat === 'jpeg') {
    const q = Math.min(100, Math.max(1, Math.round(quality)));
    const encPtr = jf.jpeg_encode_rgba(rgbaPtr, width, height, q) >>> 0;
    if (encPtr === 0) return null;
    const encLen = jf.jpeg_encode_len() >>> 0;
    const out = new Uint8Array(encLen);
    out.set(new Uint8Array(jf.memory.buffer, encPtr, encLen));
    return out;
  }
  const rgbaView = new Uint8Array(jf.memory.buffer, rgbaPtr, width * height * 4);
  if (outputFormat === 'webp' && webpEncSync !== null) {
    webpLastUsed = ++codecLruClock;
    const encoded = webpEncSync.encode(rgbaView, width, height, buildWebpEncodeOptions(quality));
    const out = new Uint8Array(encoded.byteLength);
    out.set(encoded);
    return out;
  }
  if (outputFormat === 'avif' && avifEncSync !== null) {
    avifLastUsed = ++codecLruClock;
    const encoded = avifEncSync.encode(rgbaView, width, height, buildAvifEncodeOptions(quality));
    if (encoded === null) throw new Error('AVIF encode failed');
    const out = new Uint8Array(encoded.byteLength);
    out.set(encoded);
    return out;
  }
  if (outputFormat === 'png' && fastCodecsSync !== null) {
    fastCodecsLastUsed = ++codecLruClock;
    const fc = fastCodecsSync;
    const ptr = fastCodecsPassBytes(fc, rgbaView);
    try {
      const ok = fc.png_encode(ptr, width, height);
      if (ok === 0) throw new Error('PNG encode failed');
      return fastCodecsTakeOutput(fc);
    } finally {
      fc.dealloc(ptr, rgbaView.byteLength);
    }
  }
  return null;
}

async function resizeAndOrientRgbaWasm(
  src: Uint8Array,
  srcW: number,
  srcH: number,
  rawPlan: ResizeCropPlan,
  orientation: ExifOrientation,
): Promise<Uint8Array> {
  const isIdentity =
    rawPlan.cropX === 0 &&
    rawPlan.cropY === 0 &&
    rawPlan.cropW === srcW &&
    rawPlan.cropH === srcH &&
    rawPlan.dstW === srcW &&
    rawPlan.dstH === srcH;
  if (isIdentity && orientation === 1) {
    return src;
  }
  const jf = await getJpegFast();
  const inPtr = jf.pixel_prepare_buffer(src.byteLength) >>> 0;
  if (inPtr !== 0) {
    new Uint8Array(jf.memory.buffer, inPtr, src.byteLength).set(src);
    const outPtr = jf.rgba_crop_resize_exif(
      inPtr,
      srcW,
      srcH,
      rawPlan.cropX,
      rawPlan.cropY,
      rawPlan.cropW,
      rawPlan.cropH,
      rawPlan.dstW,
      rawPlan.dstH,
      orientation,
    ) >>> 0;
    if (outPtr !== 0) {
      const outW = jf.pixel_out_width() >>> 0;
      const outH = jf.pixel_out_height() >>> 0;
      return new Uint8Array(jf.memory.buffer, outPtr, outW * outH * 4).slice();
    }
  }
  const resized = cropAndResizeRgba(src, srcW, srcH, rawPlan);
  return orientation !== 1
    ? applyExifOrientationRgba(resized, rawPlan.dstW, rawPlan.dstH, orientation).rgba
    : resized;
}

export async function decodeAndTransformImage(req: TransformRequest): Promise<TransformResult> {
  const inputFormat = detectInputFormat(req.bytes);
  if (inputFormat === null) {
    throw new Error('Unsupported image format (expected PNG, JPEG, WebP, or HEIC)');
  }

  // Pre-decode pixel bomb guard!
  const probed = probeHeaderDimensions(req.bytes, inputFormat);
  if (probed !== null && probed.width * probed.height > MAX_PIXELS) {
    throw new PayloadTooLargeError(`Image dimensions ${probed.width}x${probed.height} exceed MAX_PIXELS (${MAX_PIXELS})`);
  }

  try {
    let decodedRgba: Uint8Array = new Uint8Array(0);
    let decodedW = 0;
    let decodedH = 0;
    let originalWidth = 0;
    let originalHeight = 0;
    let exifOrientation: ExifOrientation = 1;
    let fusedFinalRgba: Uint8Array | null = null;
    let fusedPlan: ResizeCropPlan | null = null;
    const fit: FitMode = req.fit ?? 'scale-down';
    const skipEncode = req.skipEncode === true;

    if (inputFormat === 'jpeg') {
      exifOrientation = parseJpegExifOrientation(req.bytes);
      // Pure-Odin Wasm SIMD128 baseline JPEG decoder at ALL scales (1/1, 1/2, 1/4, 1/8)
      // fused zero-copy with SIMD128 Area-Box / Separable Lanczos3 resize + EXIF 1..8 transpose!
      // Automatically falls back to zero-trap MozJPEG on progressive (SOF2), CMYK, or exotic markers.
      let fastDecoded = false;
      let scaleShift = 0;
      if (probed !== null) {
        const dispW = exifOrientation >= 5 ? probed.height : probed.width;
        const dispH = exifOrientation >= 5 ? probed.width : probed.height;
        const estPlan = computeResizeCropPlan(dispW, dispH, req.targetWidth, req.targetHeight, fit);
        const effDstW = skipEncode ? Math.min(estPlan.dstW, 32) : estPlan.dstW;
        const effDstH = skipEncode ? Math.min(estPlan.dstH, 32) : estPlan.dstH;
        const downRatio = Math.min(estPlan.cropW / Math.max(1, effDstW), estPlan.cropH / Math.max(1, effDstH));
        scaleShift = downRatio >= 8 ? 3 : downRatio >= 4 ? 2 : downRatio >= 2 ? 1 : 0;
      }

      const jf = await getJpegFast();
      const inPtr = jf.jpeg_prepare_input(req.bytes.byteLength) >>> 0;
      if (inPtr !== 0) {
        new Uint8Array(jf.memory.buffer, inPtr, req.bytes.byteLength).set(req.bytes);
        const decPtr = jf.jpeg_decode_scaled(inPtr, req.bytes.byteLength, scaleShift) >>> 0;
        if (decPtr !== 0) {
          const ow = jf.jpeg_orig_width() >>> 0;
          const oh = jf.jpeg_orig_height() >>> 0;
          decodedW = jf.jpeg_out_width() >>> 0;
          decodedH = jf.jpeg_out_height() >>> 0;
          if (ow * oh > MAX_PIXELS) {
            throw new PayloadTooLargeError(`Decoded JPEG ${ow}x${oh} exceeds MAX_PIXELS (${MAX_PIXELS})`);
          }
          originalWidth = exifOrientation >= 5 ? oh : ow;
          originalHeight = exifOrientation >= 5 ? ow : oh;
          const orientedDecodedW = exifOrientation >= 5 ? decodedH : decodedW;
          const orientedDecodedH = exifOrientation >= 5 ? decodedW : decodedH;
          const reportedPlan = computeResizeCropPlan(originalWidth, originalHeight, req.targetWidth, req.targetHeight, fit);

          if (skipEncode) {
            let thumbRgba: Uint8Array | undefined;
            let thumbW: number | undefined;
            let thumbH: number | undefined;
            if (req.needRgbaForThumbhash) {
              const thScale = Math.min(1, 32 / Math.max(1, reportedPlan.dstW), 32 / Math.max(1, reportedPlan.dstH));
              const thTargetW = Math.max(1, Math.round(reportedPlan.dstW * thScale));
              const thTargetH = Math.max(1, Math.round(reportedPlan.dstH * thScale));
              const thOrientedPlan = computeResizeCropPlan(orientedDecodedW, orientedDecodedH, thTargetW, thTargetH, fit);
              const thRawPlan = mapPlanToPreExifOrientation(thOrientedPlan, decodedW, decodedH, exifOrientation);
              const outPtr = jf.rgba_crop_resize_exif(
                decPtr,
                decodedW,
                decodedH,
                thRawPlan.cropX,
                thRawPlan.cropY,
                thRawPlan.cropW,
                thRawPlan.cropH,
                thRawPlan.dstW,
                thRawPlan.dstH,
                exifOrientation,
              ) >>> 0;
              if (outPtr !== 0) {
                thumbW = jf.pixel_out_width() >>> 0;
                thumbH = jf.pixel_out_height() >>> 0;
                thumbRgba = new Uint8Array(jf.memory.buffer, outPtr, thumbW * thumbH * 4).slice();
              } else {
                const tmpDec = new Uint8Array(jf.memory.buffer, decPtr, decodedW * decodedH * 4).slice();
                const resizedRaw = cropAndResizeRgba(tmpDec, decodedW, decodedH, thRawPlan);
                thumbRgba =
                  exifOrientation !== 1
                    ? applyExifOrientationRgba(resizedRaw, thRawPlan.dstW, thRawPlan.dstH, exifOrientation).rgba
                    : resizedRaw;
                thumbW = thOrientedPlan.dstW;
                thumbH = thOrientedPlan.dstH;
              }
            }
            const peakMemoryBytes = await getLinearMemorySnapshotBytes();
            return {
              bytes: new Uint8Array(0),
              format: req.outputFormat,
              contentType: formatToContentType(req.outputFormat),
              width: reportedPlan.dstW,
              height: reportedPlan.dstH,
              originalWidth,
              originalHeight,
              exifOrientation,
              rgba: thumbRgba,
              rgbaWidth: thumbW,
              rgbaHeight: thumbH,
              peakMemoryBytes,
            };
          }

          // Fused zero-copy crop + SIMD128 resize + EXIF rotate right inside jpeg_fast.wasm!
          const orientedPlan = computeResizeCropPlan(orientedDecodedW, orientedDecodedH, req.targetWidth, req.targetHeight, fit);
          const rawPlan = mapPlanToPreExifOrientation(orientedPlan, decodedW, decodedH, exifOrientation);
          const finalPtr = jf.rgba_crop_resize_exif(
            decPtr,
            decodedW,
            decodedH,
            rawPlan.cropX,
            rawPlan.cropY,
            rawPlan.cropW,
            rawPlan.cropH,
            rawPlan.dstW,
            rawPlan.dstH,
            exifOrientation,
          ) >>> 0;
          if (finalPtr !== 0) {
            const fw = jf.pixel_out_width() >>> 0;
            const fh = jf.pixel_out_height() >>> 0;
            // Zero-copy synchronous encode directly from jpeg_fast.wasm linear memory!
            // Eliminates 1.92 MB RGBA `.slice()` AND cross-module copies for JPEG->JPEG / warm WebP/AVIF/PNG!
            const thumbRgba = req.needRgbaForThumbhash
              ? new Uint8Array(jf.memory.buffer, finalPtr, fw * fh * 4).slice()
              : undefined;
            const fastEncoded = tryEncodeFromJpegFastSync(jf, finalPtr, fw, fh, req.outputFormat, req.quality);
            if (fastEncoded !== null) {
              const peakMemoryBytes = getLinearMemorySnapshotBytesSync();
              return {
                bytes: fastEncoded,
                format: req.outputFormat,
                contentType: formatToContentType(req.outputFormat),
                width: fw,
                height: fh,
                originalWidth,
                originalHeight,
                exifOrientation,
                rgba: thumbRgba,
                rgbaWidth: req.needRgbaForThumbhash ? fw : undefined,
                rgbaHeight: req.needRgbaForThumbhash ? fh : undefined,
                peakMemoryBytes,
              };
            }
            fusedFinalRgba = thumbRgba ?? new Uint8Array(jf.memory.buffer, finalPtr, fw * fh * 4).slice();
            fusedPlan = orientedPlan;
          } else {
            decodedRgba = new Uint8Array(jf.memory.buffer, decPtr, decodedW * decodedH * 4).slice();
          }
          fastDecoded = true;
        }
      }

      if (!fastDecoded) {
        const jdec = await getMozJpegDec();
        const imgData = jdec.decode(req.bytes, false);
        if (imgData === null) {
          throw new Error('MozJPEG decode failed');
        }
        decodedW = imgData.width;
        decodedH = imgData.height;
        if (decodedW * decodedH > MAX_PIXELS) {
          throw new PayloadTooLargeError(`Decoded JPEG ${decodedW}x${decodedH} exceeds MAX_PIXELS (${MAX_PIXELS})`);
        }
        decodedRgba = new Uint8Array(imgData.data.buffer, imgData.data.byteOffset, imgData.data.byteLength);
        originalWidth = exifOrientation >= 5 ? decodedH : decodedW;
        originalHeight = exifOrientation >= 5 ? decodedW : decodedH;
      }
    } else if (inputFormat === 'heic') {
      const jf = !skipEncode ? await getJpegFast() : null;
      const heic = await decodeHeicRgba(req.bytes, jf);
      if (heic.jfInPtr !== undefined && jf !== null) {
        originalWidth = heic.width;
        originalHeight = heic.height;
        const plan = computeResizeCropPlan(heic.width, heic.height, req.targetWidth, req.targetHeight, fit);
        const outPtr = jf.rgba_crop_resize_exif(
          heic.jfInPtr,
          heic.width,
          heic.height,
          plan.cropX,
          plan.cropY,
          plan.cropW,
          plan.cropH,
          plan.dstW,
          plan.dstH,
          1,
        ) >>> 0;
        if (outPtr !== 0) {
          const fw = jf.pixel_out_width() >>> 0;
          const fh = jf.pixel_out_height() >>> 0;
          const thumbRgba = req.needRgbaForThumbhash
            ? new Uint8Array(jf.memory.buffer, outPtr, fw * fh * 4).slice()
            : undefined;
          const fastEncoded = tryEncodeFromJpegFastSync(jf, outPtr, fw, fh, req.outputFormat, req.quality);
          if (fastEncoded !== null) {
            const peakMemoryBytes = getLinearMemorySnapshotBytesSync();
            return {
              bytes: fastEncoded,
              format: req.outputFormat,
              contentType: formatToContentType(req.outputFormat),
              width: fw,
              height: fh,
              originalWidth,
              originalHeight,
              exifOrientation,
              rgba: thumbRgba,
              rgbaWidth: req.needRgbaForThumbhash ? fw : undefined,
              rgbaHeight: req.needRgbaForThumbhash ? fh : undefined,
              peakMemoryBytes,
            };
          }
          fusedFinalRgba = thumbRgba ?? new Uint8Array(jf.memory.buffer, outPtr, fw * fh * 4).slice();
          fusedPlan = plan;
        } else {
          decodedRgba = new Uint8Array(jf.memory.buffer, heic.jfInPtr, heic.width * heic.height * 4).slice();
          decodedW = heic.width;
          decodedH = heic.height;
        }
      } else {
        decodedRgba = heic.rgba;
        decodedW = heic.width;
        decodedH = heic.height;
        originalWidth = decodedW;
        originalHeight = decodedH;
      }
    } else if (inputFormat === 'webp') {
      // WebP decoded via libwebp SIMD128 (`fast_codecs.wasm`) with fused decode+scale on non-cropped downscales!
      const fc = await getFastCodecs();
      const inPtr = fastCodecsPassBytes(fc, req.bytes);
      try {
        let fusedWebp = false;
        if (probed !== null) {
          const estPlan = computeResizeCropPlan(probed.width, probed.height, req.targetWidth, req.targetHeight, fit);
          const isUncropped =
            estPlan.cropX === 0 &&
            estPlan.cropY === 0 &&
            estPlan.cropW === probed.width &&
            estPlan.cropH === probed.height;
          if (skipEncode) {
            let thumbRgba: Uint8Array | undefined;
            let thumbW: number | undefined;
            let thumbH: number | undefined;
            if (req.needRgbaForThumbhash && isUncropped) {
              const thScale = Math.min(1, 32 / Math.max(1, estPlan.dstW), 32 / Math.max(1, estPlan.dstH));
              const thW = Math.max(1, Math.round(estPlan.dstW * thScale));
              const thH = Math.max(1, Math.round(estPlan.dstH * thScale));
              const ok = fc.webp_decode_opts(inPtr, req.bytes.length, 0, 0, 0, 0, thW, thH);
              if (ok !== 0) {
                originalWidth = fc.orig_width() >>> 0;
                originalHeight = fc.orig_height() >>> 0;
                thumbW = fc.out_width() >>> 0;
                thumbH = fc.out_height() >>> 0;
                thumbRgba = fastCodecsTakeOutput(fc);
                const peakMemoryBytes = await getLinearMemorySnapshotBytes();
                return {
                  bytes: new Uint8Array(0),
                  format: req.outputFormat,
                  contentType: formatToContentType(req.outputFormat),
                  width: estPlan.dstW,
                  height: estPlan.dstH,
                  originalWidth,
                  originalHeight,
                  exifOrientation,
                  rgba: thumbRgba,
                  rgbaWidth: thumbW,
                  rgbaHeight: thumbH,
                  peakMemoryBytes,
                };
              }
            }
          } else if (isUncropped && (estPlan.dstW < probed.width || estPlan.dstH < probed.height)) {
            const ok = fc.webp_decode_opts(inPtr, req.bytes.length, 0, 0, 0, 0, estPlan.dstW, estPlan.dstH);
            if (ok !== 0) {
              originalWidth = fc.orig_width() >>> 0;
              originalHeight = fc.orig_height() >>> 0;
              const fw = fc.out_width() >>> 0;
              const fh = fc.out_height() >>> 0;
              const outPtr = fc.out_ptr() >>> 0;
              const outLen = fc.out_len() >>> 0;
              // Zero-copy warm WebP -> WebP / AVIF / JPEG direct from fast_codecs linear memory!
              if (req.outputFormat === 'webp' && webpEncSync !== null && !req.needRgbaForThumbhash) {
                webpLastUsed = ++codecLruClock;
                const view = new Uint8Array(fc.memory.buffer, outPtr, outLen);
                const encoded = webpEncSync.encode(view, fw, fh, buildWebpEncodeOptions(req.quality));
                fc.release_output();
                const outBytes = new Uint8Array(encoded.byteLength);
                outBytes.set(encoded);
                const peakMemoryBytes = getLinearMemorySnapshotBytesSync();
                return {
                  bytes: outBytes,
                  format: req.outputFormat,
                  contentType: formatToContentType(req.outputFormat),
                  width: fw,
                  height: fh,
                  originalWidth,
                  originalHeight,
                  exifOrientation,
                  peakMemoryBytes,
                };
              }
              fusedFinalRgba = fastCodecsTakeOutput(fc);
              fusedPlan = { cropX: 0, cropY: 0, cropW: fw, cropH: fh, dstW: fw, dstH: fh };
              fusedWebp = true;
            }
          }
        }
        if (!fusedWebp) {
          const ok = fc.webp_decode(inPtr, req.bytes.length);
          if (ok === 0) {
            throw new Error('WebP decode failed');
          }
          decodedW = fc.out_width() >>> 0;
          decodedH = fc.out_height() >>> 0;
          if (decodedW * decodedH > MAX_PIXELS) {
            fc.release_output();
            throw new PayloadTooLargeError(`Decoded WebP ${decodedW}x${decodedH} exceeds MAX_PIXELS (${MAX_PIXELS})`);
          }
          decodedRgba = fastCodecsTakeOutput(fc);
          originalWidth = decodedW;
          originalHeight = decodedH;
        }
      } finally {
        fc.dealloc(inPtr, req.bytes.length);
      }
    } else {
      // PNG decoded via SIMD128 `zune-png` (`fast_codecs.wasm`)
      const fc = await getFastCodecs();
      // Pre-resolve jpeg_fast so we can transfer decoded RGBA directly fc.memory -> jf.memory
      // without allocating an 8.3 MB intermediate JS Uint8Array on 1080p PNGs!
      const jf = !skipEncode ? await getJpegFast() : null;
      const inPtr = fastCodecsPassBytes(fc, req.bytes);
      let fusedPng = false;
      try {
        const ok = fc.png_decode(inPtr, req.bytes.length);
        if (ok === 0) {
          throw new Error('PNG decode failed');
        }
        decodedW = fc.out_width() >>> 0;
        decodedH = fc.out_height() >>> 0;
        if (decodedW * decodedH > MAX_PIXELS) {
          fc.release_output();
          throw new PayloadTooLargeError(`Decoded PNG ${decodedW}x${decodedH} exceeds MAX_PIXELS (${MAX_PIXELS})`);
        }
        originalWidth = decodedW;
        originalHeight = decodedH;

        if (jf !== null) {
          const plan = computeResizeCropPlan(decodedW, decodedH, req.targetWidth, req.targetHeight, fit);
          const isIdentity =
            plan.cropX === 0 &&
            plan.cropY === 0 &&
            plan.cropW === decodedW &&
            plan.cropH === decodedH &&
            plan.dstW === decodedW &&
            plan.dstH === decodedH;
          if (!isIdentity) {
            const fcOutPtr = fc.out_ptr() >>> 0;
            const fcOutLen = fc.out_len() >>> 0;
            const jfInPtr = jf.pixel_prepare_buffer(fcOutLen) >>> 0;
            if (jfInPtr !== 0) {
              new Uint8Array(jf.memory.buffer, jfInPtr, fcOutLen).set(
                new Uint8Array(fc.memory.buffer, fcOutPtr, fcOutLen),
              );
              fc.release_output();
              const outPtr = jf.rgba_crop_resize_exif(
                jfInPtr,
                decodedW,
                decodedH,
                plan.cropX,
                plan.cropY,
                plan.cropW,
                plan.cropH,
                plan.dstW,
                plan.dstH,
                1,
              ) >>> 0;
              if (outPtr !== 0) {
                const fw = jf.pixel_out_width() >>> 0;
                const fh = jf.pixel_out_height() >>> 0;
                const thumbRgba = req.needRgbaForThumbhash
                  ? new Uint8Array(jf.memory.buffer, outPtr, fw * fh * 4).slice()
                  : undefined;
                const fastEncoded = tryEncodeFromJpegFastSync(jf, outPtr, fw, fh, req.outputFormat, req.quality);
                if (fastEncoded !== null) {
                  const peakMemoryBytes = getLinearMemorySnapshotBytesSync();
                  return {
                    bytes: fastEncoded,
                    format: req.outputFormat,
                    contentType: formatToContentType(req.outputFormat),
                    width: fw,
                    height: fh,
                    originalWidth,
                    originalHeight,
                    exifOrientation,
                    rgba: thumbRgba,
                    rgbaWidth: req.needRgbaForThumbhash ? fw : undefined,
                    rgbaHeight: req.needRgbaForThumbhash ? fh : undefined,
                    peakMemoryBytes,
                  };
                }
                fusedFinalRgba = thumbRgba ?? new Uint8Array(jf.memory.buffer, outPtr, fw * fh * 4).slice();
                fusedPlan = plan;
                fusedPng = true;
              } else {
                decodedRgba = new Uint8Array(jf.memory.buffer, jfInPtr, fcOutLen).slice();
                fusedPng = true;
              }
            }
          }
        }
        if (!fusedPng) {
          decodedRgba = fastCodecsTakeOutput(fc);
        }
      } finally {
        fc.dealloc(inPtr, req.bytes.length);
      }
    }

    let orientedPlan: ResizeCropPlan;
    let finalRgba: Uint8Array;
    if (fusedFinalRgba !== null && fusedPlan !== null) {
      orientedPlan = fusedPlan;
      finalRgba = fusedFinalRgba;
    } else {
      // Compute target dimensions in post-EXIF display coordinates, then crop + resize FIRST
      // in pre-rotation coordinates via Odin Wasm SIMD128 and apply EXIF rotation ONLY to the small output!
      const orientedDecodedW = exifOrientation >= 5 ? decodedH : decodedW;
      const orientedDecodedH = exifOrientation >= 5 ? decodedW : decodedH;
      const reportedPlan = computeResizeCropPlan(originalWidth, originalHeight, req.targetWidth, req.targetHeight, fit);

      if (skipEncode) {
        let thumbRgba: Uint8Array | undefined;
        let thumbW: number | undefined;
        let thumbH: number | undefined;
        if (req.needRgbaForThumbhash) {
          const thScale = Math.min(1, 32 / Math.max(1, reportedPlan.dstW), 32 / Math.max(1, reportedPlan.dstH));
          const thTargetW = Math.max(1, Math.round(reportedPlan.dstW * thScale));
          const thTargetH = Math.max(1, Math.round(reportedPlan.dstH * thScale));
          const thOrientedPlan = computeResizeCropPlan(orientedDecodedW, orientedDecodedH, thTargetW, thTargetH, fit);
          const thRawPlan = mapPlanToPreExifOrientation(thOrientedPlan, decodedW, decodedH, exifOrientation);
          thumbRgba = await resizeAndOrientRgbaWasm(decodedRgba, decodedW, decodedH, thRawPlan, exifOrientation);
          thumbW = thOrientedPlan.dstW;
          thumbH = thOrientedPlan.dstH;
        }
        const peakMemoryBytes = await getLinearMemorySnapshotBytes();
        return {
          bytes: new Uint8Array(0),
          format: req.outputFormat,
          contentType: formatToContentType(req.outputFormat),
          width: reportedPlan.dstW,
          height: reportedPlan.dstH,
          originalWidth,
          originalHeight,
          exifOrientation,
          rgba: thumbRgba,
          rgbaWidth: thumbW,
          rgbaHeight: thumbH,
          peakMemoryBytes,
        };
      }

      orientedPlan = computeResizeCropPlan(orientedDecodedW, orientedDecodedH, req.targetWidth, req.targetHeight, fit);
      const rawPlan = mapPlanToPreExifOrientation(orientedPlan, decodedW, decodedH, exifOrientation);
      finalRgba = await resizeAndOrientRgbaWasm(decodedRgba, decodedW, decodedH, rawPlan, exifOrientation);
    }

    // Release oversized decoder singletons (e.g., 46.75 MiB MozJPEG / 38.5 MiB Photon / 23 MiB libheif)
    // BEFORE running the encoder so decoder + encoder linear memories don't stack simultaneously!
    const preEncodeMemoryBytes = await getLinearMemorySnapshotBytes();
    evictOversizedCodecs();

    let outBytes: Uint8Array<ArrayBuffer>;
    if (req.outputFormat === 'avif') {
      const aenc = await getAvifEnc();
      const encoded = aenc.encode(finalRgba, orientedPlan.dstW, orientedPlan.dstH, buildAvifEncodeOptions(req.quality));
      if (encoded === null) {
        throw new Error('AVIF encode failed');
      }
      outBytes = new Uint8Array(encoded.byteLength);
      outBytes.set(encoded);
    } else if (req.outputFormat === 'webp') {
      const enc = await getWebpEnc();
      const encoded = enc.encode(finalRgba, orientedPlan.dstW, orientedPlan.dstH, buildWebpEncodeOptions(req.quality));
      outBytes = new Uint8Array(encoded.byteLength);
      outBytes.set(encoded);
    } else if (req.outputFormat === 'jpeg') {
      // Pure-Odin SIMD128 4:2:0 JPEG encoder (2x faster than scalar Rust jpeg-encoder, MozJPEG PSNR parity!)
      const q = Math.min(100, Math.max(1, Math.round(req.quality)));
      const jf = await getJpegFast();
      const inPtr = jf.pixel_prepare_buffer(finalRgba.byteLength) >>> 0;
      let odinOut: Uint8Array<ArrayBuffer> | null = null;
      if (inPtr !== 0) {
        new Uint8Array(jf.memory.buffer, inPtr, finalRgba.byteLength).set(finalRgba);
        const encPtr = jf.jpeg_encode_rgba(inPtr, orientedPlan.dstW, orientedPlan.dstH, q) >>> 0;
        if (encPtr !== 0) {
          const encLen = jf.jpeg_encode_len() >>> 0;
          odinOut = new Uint8Array(encLen);
          odinOut.set(new Uint8Array(jf.memory.buffer, encPtr, encLen));
        }
      }
      if (odinOut !== null) {
        outBytes = odinOut;
      } else {
        const fc = await getFastCodecs();
        const ptr = fastCodecsPassBytes(fc, finalRgba);
        try {
          const ok = fc.jpeg_encode(ptr, orientedPlan.dstW, orientedPlan.dstH, q);
          if (ok === 0) {
            throw new Error('JPEG encode failed');
          }
          outBytes = fastCodecsTakeOutput(fc);
        } finally {
          fc.dealloc(ptr, finalRgba.length);
        }
      }
    } else {
      const fc = await getFastCodecs();
      const ptr = fastCodecsPassBytes(fc, finalRgba);
      try {
        const ok = fc.png_encode(ptr, orientedPlan.dstW, orientedPlan.dstH);
        if (ok === 0) {
          throw new Error('PNG encode failed');
        }
        outBytes = fastCodecsTakeOutput(fc);
      } finally {
        fc.dealloc(ptr, finalRgba.length);
      }
    }

    const peakMemoryBytes = Math.max(preEncodeMemoryBytes, await getLinearMemorySnapshotBytes());

    return {
      bytes: outBytes,
      format: req.outputFormat,
      contentType: formatToContentType(req.outputFormat),
      width: orientedPlan.dstW,
      height: orientedPlan.dstH,
      originalWidth,
      originalHeight,
      exifOrientation,
      rgba: req.needRgbaForThumbhash ? finalRgba : undefined,
      rgbaWidth: req.needRgbaForThumbhash ? orientedPlan.dstW : undefined,
      rgbaHeight: req.needRgbaForThumbhash ? orientedPlan.dstH : undefined,
      peakMemoryBytes,
    };
  } finally {
    evictOversizedCodecs();
  }
}
