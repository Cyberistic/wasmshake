// Cloudflare Workers `workerd`-native Wasm Image Codec Layer
// - Static `CompiledWasm` module imports ONLY (ZERO runtime WebAssembly.compile!)
// - ZERO Node.js built-ins or polyfills
// - Supports PNG + JPEG + WebP + Apple `.heic` input -> Lanczos3 resize -> WebP / PNG / JPEG output

import photonWasm from './wasm/photon.wasm';
import webpEncWasm from './wasm/webp_enc.wasm';
import libheifWasm from './wasm/libheif.wasm';
import createWebpEnc, { type WebpEncModule, type WebpEncodeOptions } from './vendor/webp_enc.mjs';
import createLibHeif, { type LibHeifModule } from './vendor/libheif.mjs';

export type OutputFormat = 'webp' | 'png' | 'jpeg';
export type InputFormat = 'png' | 'jpeg' | 'webp' | 'heic';

export interface TransformRequest {
  readonly bytes: Uint8Array;
  readonly targetWidth?: number | undefined;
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
  resize(ptr: number, width: number, height: number, samplingFilter: number): number;
}

const LANCZOS3_FILTER = 5;

let photonPromise: Promise<PhotonExports> | null = null;
let webpEncPromise: Promise<WebpEncModule> | null = null;
let libheifInstance: LibHeifModule | null = null;
let webpMemoryRef: WebAssembly.Memory | null = null;
let heifMemoryRef: WebAssembly.Memory | null = null;

async function getPhoton(): Promise<PhotonExports> {
  if (photonPromise === null) {
    // Shaken photon.wasm has ZERO imports — instantiate directly from precompiled WebAssembly.Module!
    photonPromise = WebAssembly.instantiate(photonWasm, {}).then(
      (inst) => inst.exports as unknown as PhotonExports,
    );
  }
  return photonPromise;
}

async function getWebpEnc(): Promise<WebpEncModule> {
  if (webpEncPromise === null) {
    webpEncPromise = createWebpEnc({
      instantiateWasm(imports, receiveInstance) {
        WebAssembly.instantiate(webpEncWasm, imports).then((inst) => {
          const mem = inst.exports['memory'];
          if (mem instanceof WebAssembly.Memory) webpMemoryRef = mem;
          receiveInstance(inst, webpEncWasm);
        });
        return {};
      },
    });
  }
  return webpEncPromise;
}

function getLibHeif(): LibHeifModule {
  if (libheifInstance === null) {
    libheifInstance = createLibHeif({
      instantiateWasm(imports, receiveInstance) {
        const inst = new WebAssembly.Instance(libheifWasm, imports);
        const mem = inst.exports['memory'];
        if (mem instanceof WebAssembly.Memory) heifMemoryRef = mem;
        receiveInstance(inst, libheifWasm);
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
  // PNG: 89 50 4E 47
  if (b0 === 0x89 && b1 === 0x50 && b2 === 0x4e && b3 === 0x47) return 'png';
  // JPEG: FF D8 FF
  if (b0 === 0xff && b1 === 0xd8 && b2 === 0xff) return 'jpeg';
  // WebP: RIFF....WEBP
  if (
    b0 === 0x52 && b1 === 0x49 && b2 === 0x46 && b3 === 0x46 &&
    bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50
  ) {
    return 'webp';
  }
  // ISO BMFF / Apple HEIC: ....ftyp(heic|heix|hevc|mif1|msf1)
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
  const clamped = new Uint8ClampedArray(width * height * 4);
  await new Promise<void>((resolve, reject) => {
    first.display({ data: clamped, width, height }, (res) => {
      if (res !== null) resolve();
      else reject(new Error('libheif RGBA display decode failed'));
    });
  });
  return { width, height, rgba: new Uint8Array(clamped.buffer, clamped.byteOffset, clamped.byteLength) };
}

function buildWebpEncodeOptions(quality: number): WebpEncodeOptions {
  return {
    quality: Math.min(100, Math.max(1, Math.round(quality))),
    target_size: 0,
    target_PSNR: 0,
    method: 4,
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

export function formatToContentType(format: OutputFormat): string {
  switch (format) {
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
  if (webpMemoryRef !== null) {
    total += webpMemoryRef.buffer.byteLength;
  }
  if (heifMemoryRef !== null) {
    total += heifMemoryRef.buffer.byteLength;
  }
  return total;
}

export async function decodeAndTransformImage(req: TransformRequest): Promise<TransformResult> {
  const inputFormat = detectInputFormat(req.bytes);
  if (inputFormat === null) {
    throw new Error('Unsupported image format (expected PNG, JPEG, WebP, or HEIC)');
  }

  const ph = await getPhoton();
  let srcHandle = 0;
  let workHandle = 0;

  try {
    if (inputFormat === 'heic') {
      const heic = await decodeHeicRgba(req.bytes);
      const ptr = photonPassBytes(ph, heic.rgba);
      srcHandle = ph.photonimage_new(ptr, heic.rgba.length, heic.width, heic.height) >>> 0;
    } else {
      const ptr = photonPassBytes(ph, req.bytes);
      srcHandle = ph.photonimage_new_from_byteslice(ptr, req.bytes.length) >>> 0;
    }

    const originalWidth = ph.photonimage_get_width(srcHandle) >>> 0;
    const originalHeight = ph.photonimage_get_height(srcHandle) >>> 0;

    let targetWidth = originalWidth;
    let targetHeight = originalHeight;
    if (req.targetWidth !== undefined && req.targetWidth > 0 && req.targetWidth < originalWidth) {
      targetWidth = req.targetWidth;
      targetHeight = Math.max(1, Math.round((originalHeight * targetWidth) / originalWidth));
    }

    if (targetWidth !== originalWidth || targetHeight !== originalHeight) {
      workHandle = ph.resize(srcHandle, targetWidth, targetHeight, LANCZOS3_FILTER) >>> 0;
    } else {
      workHandle = srcHandle;
    }

    let rgba: Uint8Array | undefined;
    if (req.outputFormat === 'webp' || req.needRgbaForThumbhash) {
      rgba = photonReadVec(ph, ph.photonimage_get_raw_pixels(workHandle));
    }

    let outBytes: Uint8Array;
    if (req.outputFormat === 'webp') {
      const enc = await getWebpEnc();
      const raw = rgba ?? photonReadVec(ph, ph.photonimage_get_raw_pixels(workHandle));
      const encoded = enc.encode(raw, targetWidth, targetHeight, buildWebpEncodeOptions(req.quality));
      outBytes = new Uint8Array(encoded);
    } else if (req.outputFormat === 'png') {
      outBytes = photonReadVec(ph, ph.photonimage_get_bytes(workHandle));
    } else {
      const q = Math.min(100, Math.max(1, Math.round(req.quality)));
      outBytes = photonReadVec(ph, ph.photonimage_get_bytes_jpeg(workHandle, q));
    }

    const peakMemoryBytes = await getLinearMemorySnapshotBytes();

    return {
      bytes: outBytes,
      format: req.outputFormat,
      contentType: formatToContentType(req.outputFormat),
      width: targetWidth,
      height: targetHeight,
      originalWidth,
      originalHeight,
      rgba,
      peakMemoryBytes,
    };
  } finally {
    if (workHandle !== 0 && workHandle !== srcHandle) {
      ph.__wbg_photonimage_free(workHandle, 0);
    }
    if (srcHandle !== 0) {
      ph.__wbg_photonimage_free(srcHandle, 0);
    }
  }
}
