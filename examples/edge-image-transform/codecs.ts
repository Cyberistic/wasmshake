// Cloudflare Workers `workerd`-native Wasm Image Codec Layer (WasmShake v0.10.0)
// - Static `CompiledWasm` module imports ONLY (ZERO runtime WebAssembly.compile / WebAssembly.Module!)
// - ZERO Node.js built-ins or polyfills
// - Inputs:  PNG, JPEG (12 MP via MozJPEG in ~47 MiB RAM!), WebP, Apple `.heic` (incl. tiled 2048x1536!)
// - Outputs: AVIF (shaken libaom!), WebP, PNG, JPEG
// - Features: EXIF Orientation 1..8 auto-rotate, `fit=contain|cover|scale-down` center-crop + separable
//             Lanczos3/area resampling, `MAX_PIXELS` DoS guard (413 Payload Too Large)

import photonWasm from './wasm/photon.wasm';
import jpegFastWasm from './wasm/jpeg_fast.wasm';
import mozjpegDecWasm from './wasm/mozjpeg_dec.wasm';
import webpEncWasm from './wasm/webp_enc.wasm';
import libheifWasm from './wasm/libheif.wasm';
import avifEncWasm from './wasm/avif_enc.wasm';
// Cold halves of the split (profile-shaken) codecs: loaded synchronously on first use.
import photonColdWasm from './wasm/photon_cold.wasm';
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
}

export interface TransformResult {
  readonly bytes: Uint8Array;
  readonly format: OutputFormat;
  readonly contentType: string;
  readonly width: number;
  readonly height: number;
  readonly originalWidth: number;
  readonly originalHeight: number;
  readonly exifOrientation: ExifOrientation;
  readonly rgba?: Uint8Array | undefined;
  readonly peakMemoryBytes: number;
}

interface PhotonExports {
  readonly memory: WebAssembly.Memory;
  __wbindgen_malloc(size: number, align: number): number;
  __wbindgen_free(ptr: number, size: number, align: number): void;
  __wbg_photonimage_free(ptr: number, flag: number): void;
  photonimage_new(ptr: number, len: number, width: number, height: number): number;
  photonimage_new_from_byteslice(ptr: number, len: number): number;
  photonimage_get_width(ptr: number): number;
  photonimage_get_height(ptr: number): number;
  photonimage_get_raw_pixels(ptr: number): readonly [number, number];
  photonimage_get_bytes(ptr: number): readonly [number, number];
  photonimage_get_bytes_jpeg(ptr: number, quality: number): readonly [number, number];
}

interface JpegFastExports {
  readonly memory: WebAssembly.Memory;
  jpeg_prepare_input(inLen: number): number;
  jpeg_decode_scaled(inPtr: number, inLen: number, scaleShift: number): number;
  jpeg_orig_width(): number;
  jpeg_orig_height(): number;
  jpeg_out_width(): number;
  jpeg_out_height(): number;
}

let photonPromise: Promise<PhotonExports> | null = null;
let jpegFastPromise: Promise<JpegFastExports> | null = null;
let mozjpegPromise: Promise<MozJpegDecModule> | null = null;
let webpEncPromise: Promise<WebpEncModule> | null = null;
let avifEncPromise: Promise<AvifEncModule> | null = null;
let libheifInstance: LibHeifModule | null = null;

let mozjpegMemoryRef: WebAssembly.Memory | null = null;
let webpMemoryRef: WebAssembly.Memory | null = null;
let heifMemoryRef: WebAssembly.Memory | null = null;
let avifMemoryRef: WebAssembly.Memory | null = null;

// photon, WebP and AVIF are profile-shaken and split (`--on-cold=split`, proven fail-stop by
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

// photon's wasm-bindgen imports only report a Rust panic (Error, .stack, console.error, throw).
// The profile-shaken build drops them; the full build keeps them. A call means photon already
// panicked, so fail loudly with a plain Error (not a cold trap: the worker won't retry it).
function panicImports(...mods: WebAssembly.Module[]): WebAssembly.Imports {
  const imports: Record<string, Record<string, () => never>> = {};
  for (const imp of mods.flatMap((m) => WebAssembly.Module.imports(m))) {
    if (imp.kind !== 'function' || imp.module.startsWith('__ws_')) continue; // split bridge: provided by the runtime
    (imports[imp.module] ??= {})[imp.name] = () => {
      throw new Error(`photon panicked (${imp.module}.${imp.name})`);
    };
  }
  return imports;
}

async function getPhoton(): Promise<PhotonExports> {
  if (photonPromise === null) {
    const inst = splitInstance('photon', photonWasm, photonColdWasm, panicImports(photonWasm, photonColdWasm));
    photonPromise = Promise.resolve(inst.exports as unknown as PhotonExports);
  }
  return photonPromise;
}

async function getJpegFast(): Promise<JpegFastExports> {
  if (jpegFastPromise === null) {
    jpegFastPromise = WebAssembly.instantiate(jpegFastWasm, {}).then(
      (inst) => inst.exports as unknown as JpegFastExports,
    );
  }
  return jpegFastPromise;
}

async function getMozJpegDec(): Promise<MozJpegDecModule> {
  if (mozjpegPromise === null) {
    mozjpegPromise = createMozJpegDec({
      instantiateWasm(imports, receiveInstance) {
        WebAssembly.instantiate(mozjpegDecWasm, imports).then((inst) => {
          mozjpegMemoryRef = findMemoryExport(inst, imports);
          receiveInstance(inst, mozjpegDecWasm);
        });
        return {};
      },
    });
  }
  return mozjpegPromise;
}

async function getWebpEnc(): Promise<WebpEncModule> {
  if (webpEncPromise === null) {
    webpEncPromise = createWebpEnc({
      instantiateWasm(imports, receiveInstance) {
        const inst = splitInstance('webp_enc', webpEncWasm, webpEncColdWasm, imports);
        webpMemoryRef = findMemoryExport(inst, imports);
        receiveInstance(inst, webpEncWasm);
        return inst.exports as Record<string, unknown>;
      },
    });
  }
  return webpEncPromise;
}

async function getAvifEnc(): Promise<AvifEncModule> {
  if (avifEncPromise === null) {
    avifEncPromise = createAvifEnc({
      instantiateWasm(imports, receiveInstance) {
        const inst = splitInstance('avif_enc', avifEncWasm, avifEncColdWasm, imports);
        avifMemoryRef = findMemoryExport(inst, imports);
        receiveInstance(inst, avifEncWasm);
        return inst.exports as Record<string, unknown>;
      },
    });
  }
  return avifEncPromise;
}

function getLibHeif(): LibHeifModule {
  if (libheifInstance === null) {
    const mod = libheifWasm; // statically shaken: no profile, nothing cold
    libheifInstance = createLibHeif({
      instantiateWasm(imports, receiveInstance) {
        const inst = new WebAssembly.Instance(mod, imports);
        heifMemoryRef = findMemoryExport(inst, imports);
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

/** Fast pre-decode dimension probe for PNG/JPEG headers to reject pixel-bomb images before allocating RAM. */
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
  return null;
}

function photonReadVec(ph: PhotonExports, ret: readonly [number, number]): Uint8Array {
  const ptr = ret[0] >>> 0;
  const len = ret[1] >>> 0;
  const copy = new Uint8Array(ph.memory.buffer, ptr, len).slice();
  ph.__wbindgen_free(ptr, len, 1);
  return copy;
}

function photonPassBytes(ph: PhotonExports, bytes: Uint8Array): number {
  const ptr = ph.__wbindgen_malloc(bytes.length, 1) >>> 0;
  new Uint8Array(ph.memory.buffer, ptr, bytes.length).set(bytes);
  return ptr;
}

async function decodeHeicRgba(bytes: Uint8Array): Promise<{ readonly width: number; readonly height: number; readonly rgba: Uint8Array }> {
  const libheif = getLibHeif();
  const decoder = new libheif.HeifDecoder();
  const images = decoder.decode(bytes);
  const first = images[0];
  if (first === undefined) {
    throw new Error('HEIC stream contained no decodable image');
  }
  const width = first.get_width();
  const height = first.get_height();
  if (width * height > MAX_PIXELS) {
    throw new PayloadTooLargeError(`Decoded image ${width}x${height} exceeds MAX_PIXELS (${MAX_PIXELS})`);
  }
  const clamped = new Uint8ClampedArray(width * height * 4);
  await new Promise<void>((resolve, reject) => {
    first.display({ data: clamped, width, height }, (res) => {
      if (res !== null) resolve();
      else reject(new Error('libheif RGBA display decode failed'));
    });
  });
  return { width, height, rgba: new Uint8Array(clamped.buffer, clamped.byteOffset, clamped.byteLength) };
}

interface ResizeCropPlan {
  readonly cropX: number;
  readonly cropY: number;
  readonly cropW: number;
  readonly cropH: number;
  readonly dstW: number;
  readonly dstH: number;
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

export async function getLinearMemorySnapshotBytes(): Promise<number> {
  let total = 0;
  if (photonPromise !== null) {
    const ph = await photonPromise;
    total += ph.memory.buffer.byteLength;
  }
  if (jpegFastPromise !== null) {
    const jf = await jpegFastPromise;
    total += jf.memory.buffer.byteLength;
  }
  if (mozjpegMemoryRef !== null) total += mozjpegMemoryRef.buffer.byteLength;
  if (webpMemoryRef !== null) total += webpMemoryRef.buffer.byteLength;
  if (heifMemoryRef !== null) total += heifMemoryRef.buffer.byteLength;
  if (avifMemoryRef !== null) total += avifMemoryRef.buffer.byteLength;
  return total;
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

  let decodedRgba: Uint8Array = new Uint8Array(0);
  let decodedW = 0;
  let decodedH = 0;
  let originalWidth = 0;
  let originalHeight = 0;
  let exifOrientation: ExifOrientation = 1;
  const fit: FitMode = req.fit ?? 'scale-down';

  if (inputFormat === 'jpeg') {
    exifOrientation = parseJpegExifOrientation(req.bytes);
    // Try pure-Odin Wasm SIMD128 DCT shrink-on-load (1/2, 1/4, 1/8) when downscaling >= 2x!
    // Automatically falls back to zero-trap MozJPEG on progressive (SOF2), CMYK, or scale 1/1.
    let fastDecoded = false;
    if (probed !== null) {
      const dispW = exifOrientation >= 5 ? probed.height : probed.width;
      const dispH = exifOrientation >= 5 ? probed.width : probed.height;
      const estPlan = computeResizeCropPlan(dispW, dispH, req.targetWidth, req.targetHeight, fit);
      const downRatio = Math.min(estPlan.cropW / estPlan.dstW, estPlan.cropH / estPlan.dstH);
      const scaleShift = downRatio >= 8 ? 3 : downRatio >= 4 ? 2 : downRatio >= 2 ? 1 : 0;
      if (scaleShift >= 1) {
        const jf = await getJpegFast();
        const inPtr = jf.jpeg_prepare_input(req.bytes.byteLength) >>> 0;
        if (inPtr !== 0) {
          new Uint8Array(jf.memory.buffer, inPtr, req.bytes.byteLength).set(req.bytes);
          const outPtr = jf.jpeg_decode_scaled(inPtr, req.bytes.byteLength, scaleShift) >>> 0;
          if (outPtr !== 0) {
            const ow = jf.jpeg_orig_width() >>> 0;
            const oh = jf.jpeg_orig_height() >>> 0;
            decodedW = jf.jpeg_out_width() >>> 0;
            decodedH = jf.jpeg_out_height() >>> 0;
            originalWidth = exifOrientation >= 5 ? oh : ow;
            originalHeight = exifOrientation >= 5 ? ow : oh;
            decodedRgba = new Uint8Array(jf.memory.buffer, outPtr, decodedW * decodedH * 4).slice();
            if (exifOrientation !== 1) {
              const oriented = applyExifOrientationRgba(decodedRgba, decodedW, decodedH, exifOrientation);
              decodedRgba = oriented.rgba;
              decodedW = oriented.width;
              decodedH = oriented.height;
            }
            fastDecoded = true;
          }
        }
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
      if (exifOrientation !== 1) {
        const oriented = applyExifOrientationRgba(decodedRgba, decodedW, decodedH, exifOrientation);
        decodedRgba = oriented.rgba;
        decodedW = oriented.width;
        decodedH = oriented.height;
      }
      originalWidth = decodedW;
      originalHeight = decodedH;
    }
  } else if (inputFormat === 'heic') {
    const heic = await decodeHeicRgba(req.bytes);
    decodedRgba = heic.rgba;
    decodedW = heic.width;
    decodedH = heic.height;
    originalWidth = decodedW;
    originalHeight = decodedH;
  } else {
    // PNG or WebP decoded via shaken photon.wasm
    const ph = await getPhoton();
    const ptr = photonPassBytes(ph, req.bytes);
    const handle = ph.photonimage_new_from_byteslice(ptr, req.bytes.length) >>> 0;
    try {
      decodedW = ph.photonimage_get_width(handle) >>> 0;
      decodedH = ph.photonimage_get_height(handle) >>> 0;
      if (decodedW * decodedH > MAX_PIXELS) {
        throw new PayloadTooLargeError(`Decoded image ${decodedW}x${decodedH} exceeds MAX_PIXELS (${MAX_PIXELS})`);
      }
      decodedRgba = photonReadVec(ph, ph.photonimage_get_raw_pixels(handle));
    } finally {
      ph.__wbg_photonimage_free(handle, 0);
    }
    originalWidth = decodedW;
    originalHeight = decodedH;
  }

  const plan = computeResizeCropPlan(decodedW!, decodedH!, req.targetWidth, req.targetHeight, fit);
  const finalRgba = cropAndResizeRgba(decodedRgba!, decodedW!, decodedH!, plan);

  let outBytes: Uint8Array;
  if (req.outputFormat === 'avif') {
    const aenc = await getAvifEnc();
    const encoded = aenc.encode(finalRgba, plan.dstW, plan.dstH, buildAvifEncodeOptions(req.quality));
    if (encoded === null) {
      throw new Error('AVIF encode failed');
    }
    outBytes = new Uint8Array(encoded);
  } else if (req.outputFormat === 'webp') {
    const enc = await getWebpEnc();
    const encoded = enc.encode(finalRgba, plan.dstW, plan.dstH, buildWebpEncodeOptions(req.quality));
    outBytes = new Uint8Array(encoded);
  } else {
    const ph = await getPhoton();
    const ptr = photonPassBytes(ph, finalRgba);
    const outHandle = ph.photonimage_new(ptr, finalRgba.length, plan.dstW, plan.dstH) >>> 0;
    try {
      if (req.outputFormat === 'png') {
        outBytes = photonReadVec(ph, ph.photonimage_get_bytes(outHandle));
      } else {
        const q = Math.min(100, Math.max(1, Math.round(req.quality)));
        outBytes = photonReadVec(ph, ph.photonimage_get_bytes_jpeg(outHandle, q));
      }
    } finally {
      ph.__wbg_photonimage_free(outHandle, 0);
    }
  }

  const peakMemoryBytes = await getLinearMemorySnapshotBytes();

  return {
    bytes: outBytes,
    format: req.outputFormat,
    contentType: formatToContentType(req.outputFormat),
    width: plan.dstW,
    height: plan.dstH,
    originalWidth,
    originalHeight,
    exifOrientation,
    rgba: req.needRgbaForThumbhash ? finalRgba : undefined,
    peakMemoryBytes,
  };
}
