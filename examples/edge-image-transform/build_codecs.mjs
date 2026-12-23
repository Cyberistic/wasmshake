#!/usr/bin/env node
// Reproducible build script for `examples/edge-image-transform/` (WasmShake v0.10.0):
//   1. Builds & shakes 6 production codecs:
//        - `fast_codecs.wasm`  (Rust + libwebp SIMD128: PNG decode/encode, JPEG encode, WebP decode — 0 imports!)
//        - `jpeg_fast.wasm`    (Odin SIMD128 baseline JPEG 1/1..1/8 + Lanczos3/Box resizer + EXIF 1..8)
//        - `mozjpeg_dec.wasm`  (MozJPEG fallback decoder for progressive/CMYK/exotic JPEGs)
//        - `webp_enc.wasm`     (LibWebP SIMD128 encoder with quality control)
//        - `libheif.wasm`      (Apple `.heic` / H.265 HEVC decoder incl. tiled 2048x1536 HEIC!)
//        - `avif_enc.wasm`     (libaom AV1 / AVIF encoder)
//   2. Shakes the codecs fail-stop only and refuses to ship any build that `wasmshake verify-shake`
//      does not prove fail-stop. Profile-shaken codecs are split (`--on-cold=split`): the code the
//      training used plus a `*_cold.wasm` with the rest, loaded on first use; static codecs use
//      `--static-only`.
//   3. Emits workerd-native ESM glue in `vendor/` (ZERO Node built-ins, ZERO WebAssembly.compile, ZERO WebAssembly.Module)

import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import zlib, { brotliCompressSync, constants as zconst, gzipSync } from 'node:zlib';
import { extractTraceFromInstance } from '../../packages/wasmshake-plugin/split-runtime.mjs';
import { patchEmscriptenForWorkers } from '../../packages/wasmshake-plugin/cf-workers.mjs';

const require = createRequire(import.meta.url);
const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '../..');
const BIN = path.join(ROOT, 'wasmshake');

// Correctness over size. No --gc-data-profile: it zeroes .data the trace never touched, so an
// unseen image can silently decode wrong. No --opt/--superopt/--icf: rewrites verify-shake
// cannot prove. Every build must pass verify-shake or the build fails. --host-table-calls:
// the JS glue only ever calls entries of the exported function table.
const SAFE_SHAKE = ['--prune-indirect-by-sig', '--trim-data-zeros', '--reorder-funcs', '--strip-custom', '--quiet'];
function shakeVerified(origPath, outPath, extra = []) {
  execFileSync(BIN, ['shake', origPath, '-o', outPath, ...extra, ...SAFE_SHAKE]);
  try {
    execFileSync(BIN, ['verify-shake', origPath, outPath, '--host-table-calls'], { stdio: 'pipe' });
  } catch (e) {
    throw new Error(`refusing to ship ${path.basename(outPath)}: ${String(e.stdout || e.message).trim()}`);
  }
}
// Profile-shaken codecs are split (--on-cold=split): <codec>.wasm holds the code the training
// used, <codec>_cold.wasm the rest, loaded synchronously on first use. The pair must pass
// verify-shake --secondary (linked back together, proven fail-stop) or the build fails.
const coldPath = (p) => p.replace(/\.wasm$/, '_cold.wasm');
function splitVerified(origPath, outPath, extra = []) {
  execFileSync(BIN, ['shake', origPath, '-o', outPath, ...extra, '--on-cold=split', `--split-out=${coldPath(outPath)}`,
    '--trim-data-zeros', '--reorder-funcs', '--strip-custom', '--quiet']);
  try {
    execFileSync(BIN, ['verify-shake', origPath, outPath, `--secondary=${coldPath(outPath)}`, '--host-table-calls'], { stdio: 'pipe' });
  } catch (e) {
    throw new Error(`refusing to ship ${path.basename(outPath)} + ${path.basename(coldPath(outPath))}: ${String(e.stdout || e.message).trim()}`);
  }
}

// Self-healing: heal/<codec>.trace.json holds functions that production traps showed are needed
// (written by `npm run heal`). Merge them into the fresh training trace so they stay kept.
const HEAL_DIR = path.join(__dirname, 'heal');
function withHeal(name, tracePath) {
  const healed = path.join(HEAL_DIR, `${name}.trace.json`);
  if (!fs.existsSync(healed)) return tracePath;
  const t = JSON.parse(fs.readFileSync(tracePath, 'utf8'));
  const h = JSON.parse(fs.readFileSync(healed, 'utf8'));
  t.executed_funcs = [...new Set([...(t.executed_funcs || []), ...(h.executed_funcs || [])])].sort((a, b) => a - b);
  fs.writeFileSync(tracePath, JSON.stringify(t));
  return tracePath;
}
const WASM_OUT = path.join(__dirname, 'wasm');
const VENDOR_OUT = path.join(__dirname, 'vendor');
const TMP = path.join(ROOT, 'out/edge-image-build');

fs.mkdirSync(WASM_OUT, { recursive: true });
fs.mkdirSync(VENDOR_OUT, { recursive: true });
fs.mkdirSync(TMP, { recursive: true });

function makeGradientRgba(w, h) {
  const rgba = new Uint8Array(w * h * 4);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const i = (y * w + x) * 4;
      rgba[i] = (x * 4 + 17) & 255;
      rgba[i + 1] = (y * 5 + 31) & 255;
      rgba[i + 2] = ((x ^ y) * 3 + 64) & 255;
      rgba[i + 3] = 255;
    }
  }
  return rgba;
}

function makePatternRgba(w, h, mode, withAlpha = false) {
  const a = new Uint8Array(w * h * 4);
  let s = (1234567 + w * 31 + h) >>> 0;
  for (let y = 0; y < h; y++) {
    const ny = ((y * 255) / h) | 0;
    for (let x = 0; x < w; x++) {
      const i = (y * w + x) * 4;
      if (mode === 0) {
        a[i] = (x * 4 + 17) & 255;
        a[i + 1] = (y * 5 + 31) & 255;
        a[i + 2] = ((x ^ y) * 3 + 64) & 255;
      } else if (mode === 1) {
        a[i] = 180; a[i + 1] = 180; a[i + 2] = 180;
      } else if (mode === 2) {
        s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
        a[i] = (s >>> 24) & 255; a[i + 1] = (s >>> 16) & 255; a[i + 2] = (s >>> 8) & 255;
      } else {
        // Rich gradient + deterministic texture (exercises multi-block DCT / intra prediction / deflate)
        const nx = ((x * 255) / w) | 0;
        const tex = ((x * 37 ^ y * 53) + ((x >> 3) * (y >> 3))) & 63;
        a[i] = (nx + tex) & 255;
        a[i + 1] = (ny + (tex >> 1)) & 255;
        a[i + 2] = (((nx ^ ny) + tex * 2) & 255);
      }
      a[i + 3] = withAlpha ? (((x + y * 3) * 7) & 255) : 255;
    }
  }
  return a;
}

function paethPredictor(a, b, c) {
  const p = a + b - c;
  const pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
  return (pa <= pb && pa <= pc) ? a : (pb <= pc ? b : c);
}

function makePngCustom(w, h, { colorType = 2, zlibLevel = 1, allFilters = false, multiIdat = false, mode = 3 } = {}) {
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4);
  ihdr[8] = 8; ihdr[9] = colorType;
  const bpp = colorType === 6 ? 4 : colorType === 2 ? 3 : colorType === 4 ? 2 : 1;
  const rgba = makePatternRgba(w, h, mode, colorType === 6 || colorType === 4);
  const rowBytes = w * bpp;
  const raw = Buffer.alloc((1 + rowBytes) * h);
  let prev = Buffer.alloc(rowBytes);
  const cur = Buffer.alloc(rowBytes);
  for (let y = 0; y < h; y++) {
    for (let x = 0; x < w; x++) {
      const si = (y * w + x) * 4;
      const di = x * bpp;
      if (colorType === 2) {
        cur[di] = rgba[si]; cur[di + 1] = rgba[si + 1]; cur[di + 2] = rgba[si + 2];
      } else if (colorType === 6) {
        cur[di] = rgba[si]; cur[di + 1] = rgba[si + 1]; cur[di + 2] = rgba[si + 2]; cur[di + 3] = rgba[si + 3];
      } else if (colorType === 0) {
        cur[di] = rgba[si];
      } else if (colorType === 4) {
        cur[di] = rgba[si]; cur[di + 1] = rgba[si + 3];
      } else {
        cur[di] = (x + y) & 15;
      }
    }
    const ftype = allFilters ? (y % 5) : 0;
    const outOff = y * (1 + rowBytes);
    raw[outOff] = ftype;
    for (let i = 0; i < rowBytes; i++) {
      const a = i >= bpp ? cur[i - bpp] : 0;
      const b = prev[i];
      const c = i >= bpp ? prev[i - bpp] : 0;
      let v = cur[i];
      if (ftype === 1) v = (v - a) & 255;
      else if (ftype === 2) v = (v - b) & 255;
      else if (ftype === 3) v = (v - ((a + b) >> 1)) & 255;
      else if (ftype === 4) v = (v - paethPredictor(a, b, c)) & 255;
      raw[outOff + 1 + i] = v;
    }
    prev = Buffer.from(cur);
  }
  const chunks = [Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), pngChunk('IHDR', ihdr)];
  if (colorType === 3) {
    const plte = Buffer.alloc(16 * 3);
    const trns = Buffer.alloc(16);
    for (let k = 0; k < 16; k++) {
      plte[k * 3] = k * 17; plte[k * 3 + 1] = (255 - k * 15) & 255; plte[k * 3 + 2] = (k * 31) & 255;
      trns[k] = k === 0 ? 0 : 255;
    }
    chunks.push(pngChunk('PLTE', plte), pngChunk('tRNS', trns));
  }
  const comp = zlib.deflateSync(raw, { level: zlibLevel });
  if (multiIdat && comp.length > 64) {
    const mid = comp.length >> 1;
    chunks.push(pngChunk('IDAT', comp.subarray(0, mid)), pngChunk('IDAT', comp.subarray(mid)));
  } else {
    chunks.push(pngChunk('IDAT', comp));
  }
  chunks.push(pngChunk('IEND', Buffer.alloc(0)));
  return Buffer.concat(chunks);
}

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (0xedb88320 & -(c & 1));
  }
  return (c ^ 0xffffffff) >>> 0;
}
function pngChunk(type, data) {
  const b = Buffer.alloc(12 + data.length);
  b.writeUInt32BE(data.length, 0);
  b.write(type, 4, 4, 'ascii');
  data.copy(b, 8);
  b.writeUInt32BE(crc32(b.subarray(4, 8 + data.length)), 8 + data.length);
  return b;
}
function makeRgbPng(w, h) {
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4);
  ihdr[8] = 8; ihdr[9] = 2;
  const stride = 1 + w * 3;
  const raw = Buffer.alloc(stride * h);
  for (let y = 0; y < h; y++) {
    const row = y * stride;
    const g = ((y * 255) / h) | 0;
    for (let x = 0; x < w; x++) {
      const p = row + 1 + x * 3;
      raw[p] = ((x * 255) / w) | 0;
      raw[p + 1] = g;
      raw[p + 2] = (((x + y) * 127) / (w + h)) | 0;
    }
  }
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    pngChunk('IHDR', ihdr),
    pngChunk('IDAT', zlib.deflateSync(raw, { level: 1 })),
    pngChunk('IEND', Buffer.alloc(0)),
  ]);
}

function sanitizeWorkerdEsm(jsSrc) {
  return patchEmscriptenForWorkers(jsSrc)
    .replace(/typeof process==="object"&&typeof process\.versions==="object"&&typeof process\.versions\.node==="string"/g, 'false')
    .replace(/typeof process=="object"&&typeof process\.versions=="object"&&typeof process\.versions\.node=="string"/g, 'false')
    .replace(/if\("https:\/\/localhost\/"===undefined\)\{"https:\/\/localhost\/"="https:\/\/localhost"\}/g, '')
    .replace(/WebAssembly\.instantiateStreaming/g, 'undefined');
}

// Generate real PNG, JPEG (64x48 + 4000x3000 12MP), WebP, and Apple HEIC (64x48 + tiled 2048x1536) fixtures.
const pngMod = await import(path.join(ROOT, 'corpus/real-world/node_modules/@jsquash/png/codec/pkg/squoosh_png.js'));
pngMod.initSync(fs.readFileSync(path.join(ROOT, 'corpus/real-world/node_modules/@jsquash/png/codec/pkg/squoosh_png_bg.wasm')));
const srcRgba = makeGradientRgba(64, 48);
const pngBytes = pngMod.encode(srcRgba, 64, 48, 8);
const pngFixture = path.join(TMP, 'sample.png');
const jpgFixture = path.join(TMP, 'sample.jpg');
const heicFixture = path.join(TMP, 'sample.heic');
const webpFixture = path.join(TMP, 'sample.webp');
const jpg12mpFixture = path.join(TMP, 'photo_12mp.jpg');
const heic2kFixture = path.join(TMP, 'photo_2k.heic');

fs.writeFileSync(pngFixture, pngBytes);
execFileSync('sips', ['-s', 'format', 'jpeg', pngFixture, '--out', jpgFixture], { stdio: 'pipe' });
execFileSync('sips', ['-s', 'format', 'heic', pngFixture, '--out', heicFixture], { stdio: 'pipe' });

const png12mpPath = path.join(TMP, 'photo_12mp.png');
fs.writeFileSync(png12mpPath, makeRgbPng(4000, 3000));
execFileSync('sips', ['-s', 'format', 'jpeg', '-s', 'formatOptions', '80', png12mpPath, '--out', jpg12mpFixture], { stdio: 'pipe' });

const png2kPath = path.join(TMP, 'photo_2k.png');
fs.writeFileSync(png2kPath, makeRgbPng(2048, 1536));
execFileSync('sips', ['-s', 'format', 'heic', '-s', 'formatOptions', '55', png2kPath, '--out', heic2kFixture], { stdio: 'pipe' });
const heic2kRichFixture = path.join(TMP, 'photo_2k_rich.heic');
const png2kRichPath = path.join(TMP, 'photo_2k_rich.png');
{
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(1024, 0); ihdr.writeUInt32BE(768, 4); ihdr[8] = 8; ihdr[9] = 2;
  const stride = 1 + 1024 * 3;
  const raw = Buffer.alloc(stride * 768);
  let s = 987654321;
  for (let y = 0; y < 768; y++) {
    const row = y * stride;
    for (let x = 0; x < 1024; x++) {
      const p = row + 1 + x * 3;
      if (((x >> 5) ^ (y >> 5)) & 1) {
        s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
        raw[p] = (s >>> 24) & 255; raw[p + 1] = (s >>> 16) & 255; raw[p + 2] = (s >>> 8) & 255;
      } else {
        raw[p] = (x * 255 / 1024) | 0; raw[p + 1] = (y * 255 / 768) | 0; raw[p + 2] = ((x ^ y) & 255);
      }
    }
  }
  fs.writeFileSync(png2kRichPath, Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    pngChunk('IHDR', ihdr),
    pngChunk('IDAT', zlib.deflateSync(raw, { level: 1 })),
    pngChunk('IEND', Buffer.alloc(0)),
  ]));
  execFileSync('sips', ['-s', 'format', 'heic', '-s', 'formatOptions', '80', png2kRichPath, '--out', heic2kRichFixture], { stdio: 'pipe' });
}

const webpEncOrigPath = path.join(ROOT, 'corpus/real-world/node_modules/@jsquash/webp/codec/enc/webp_enc_simd.wasm');
const webpEncJsOrig = path.join(ROOT, 'corpus/real-world/node_modules/@jsquash/webp/codec/enc/webp_enc_simd.js');
const webpFactoryOrig = (await import(webpEncJsOrig)).default;
const webpEncOrig = await webpFactoryOrig({ wasmBinary: fs.readFileSync(webpEncOrigPath) });
const WEBP_OPTS = {
  quality: 80, target_size: 0, target_PSNR: 0, method: 1, sns_strength: 50,
  filter_strength: 60, filter_sharpness: 0, filter_type: 1, partitions: 0, segments: 4,
  pass: 1, show_compressed: 0, preprocessing: 0, autofilter: 0, partition_limit: 0,
  alpha_compression: 1, alpha_filtering: 1, alpha_quality: 100, lossless: 0, exact: 0,
  image_hint: 0, emulate_jpeg_size: 0, thread_level: 0, low_memory: 0, near_lossless: 100,
  use_delta_palette: 0, use_sharp_yuv: 0,
};
const webpBytes = webpEncOrig.encode(srcRgba, 64, 48, WEBP_OPTS);
fs.writeFileSync(webpFixture, webpBytes);
// Additional multi-size & diverse WebP fixtures (VP8 multi-partition HD + noise + alpha + VP8L lossless)
const webpCorpus = [
  webpBytes,
  webpEncOrig.encode(makePatternRgba(64, 48, 1), 64, 48, WEBP_OPTS),
  webpEncOrig.encode(makePatternRgba(64, 48, 2), 64, 48, { ...WEBP_OPTS, quality: 95 }),
  webpEncOrig.encode(makePatternRgba(256, 192, 3), 256, 192, { ...WEBP_OPTS, quality: 40 }),
  webpEncOrig.encode(makePatternRgba(256, 192, 3, true), 256, 192, WEBP_OPTS),
  webpEncOrig.encode(makePatternRgba(640, 480, 2), 640, 480, WEBP_OPTS),
  webpEncOrig.encode(makePatternRgba(1280, 720, 3), 1280, 720, WEBP_OPTS),
  webpEncOrig.encode(makePatternRgba(64, 48, 3, true), 64, 48, { ...WEBP_OPTS, lossless: 1 }),
  webpEncOrig.encode(makePatternRgba(256, 192, 3), 256, 192, { ...WEBP_OPTS, lossless: 1 }),
];
// Multi-size textured HD JPEG + PNG fixtures
const pngHdTextured = makePngCustom(1280, 720, { colorType: 2, zlibLevel: 1, mode: 3 });
const pngHdPath = path.join(TMP, 'photo_hd.png');
const jpgHdPath = path.join(TMP, 'photo_hd.jpg');
const pngSipsPath = path.join(TMP, 'photo_sips.png');
fs.writeFileSync(pngHdPath, pngHdTextured);
execFileSync('sips', ['-s', 'format', 'jpeg', '-s', 'formatOptions', '80', pngHdPath, '--out', jpgHdPath], { stdio: 'pipe' });
execFileSync('sips', ['-s', 'format', 'png', jpgHdPath, '--out', pngSipsPath], { stdio: 'pipe' });
const jpgHdBytes = fs.readFileSync(jpgHdPath);
const pngSipsBytes = fs.readFileSync(pngSipsPath);
const jpgBytes = fs.readFileSync(jpgFixture);
const jpg12mpBytes = fs.readFileSync(jpg12mpFixture);
const heicBytes = fs.readFileSync(heicFixture);
const heic2kBytes = fs.readFileSync(heic2kFixture);
const heic2kRichBytes = fs.readFileSync(heic2kRichFixture);

// --- 1. Build & static-shake fast_codecs.wasm (Rust + libwebp SIMD128: PNG dec/enc, JPEG enc, WebP dec; 0 imports!) ---
const fastCodecsDir = path.join(__dirname, 'rust_fast_codecs');
const fastCodecsRawPath = path.join(fastCodecsDir, 'target/wasm32-unknown-unknown/release/rust_fast_codecs.wasm');
const fastCodecsOutPath = path.join(WASM_OUT, 'fast_codecs.wasm');
{
  execFileSync('cargo', ['build', '--release', '--target', 'wasm32-unknown-unknown'], {
    cwd: fastCodecsDir,
    env: {
      ...process.env,
      RUSTFLAGS: '-C target-feature=+simd128,+bulk-memory,+sign-ext,+nontrapping-fptoint -C opt-level=3 -C lto=fat -C codegen-units=1 -C panic=abort',
    },
    stdio: 'pipe',
  });
  const FAST_CODECS_EXPORTS = [
    'memory', 'alloc', 'dealloc', 'out_ptr', 'out_len',
    'out_width', 'out_height', 'orig_width', 'orig_height', 'release_output',
    'png_decode', 'png_encode', 'jpeg_encode', 'webp_decode_opts', 'webp_decode',
  ].join(',');
  shakeVerified(fastCodecsRawPath, fastCodecsOutPath, [`--exports=${FAST_CODECS_EXPORTS}`, '--static-only']);
}

// --- 2. Static-shake mozjpeg_dec.wasm (162.6 KiB -> 62.5 KiB gz, ZERO PGO traps on any internet JPEG!) ---
// Untrusted internet JPEGs span 50+ modes (progressive SOF2, restart markers, 4:2:2/4:4:0/4:1:1,
// grayscale, CMYK, Adobe APP14, error recovery). Static shaking keeps 100% of libjpeg-turbo/MozJPEG
// decoder modes intact with zero unreachable traps while costing only 62.5 KiB gzipped.
const EDGE_DEPS = path.join(ROOT, 'out/edge-image-deps/node_modules');
const jpegDecOrigPath = path.join(EDGE_DEPS, '@jsquash/jpeg/codec/dec/mozjpeg_dec.wasm');
const jpegDecJsOrig = path.join(EDGE_DEPS, '@jsquash/jpeg/codec/dec/mozjpeg_dec.js');
const jpegOutPath = path.join(WASM_OUT, 'mozjpeg_dec.wasm');
shakeVerified(jpegDecOrigPath, jpegOutPath, ['--static-only']);

// --- 2b. Build & shake pure-Odin freestanding Wasm SIMD128 JPEG (1/1..1/8) + Lanczos3/Box Resizer + EXIF 1..8 (~10 KiB gz!) ---
const jpegFastRawPath = path.join(TMP, 'jpeg_fast.raw.wasm');
const jpegFastOutPath = path.join(WASM_OUT, 'jpeg_fast.wasm');
{
  let lldBin = '';
  for (const glob of ['/opt/homebrew/Cellar/lld@22', '/opt/homebrew/Cellar/lld@20', '/opt/homebrew/opt/lld']) {
    if (fs.existsSync(glob)) {
      const sub = glob.includes('Cellar')
        ? fs.readdirSync(glob).map((v) => path.join(glob, v, 'bin')).find((d) => fs.existsSync(path.join(d, 'wasm-ld')))
        : path.join(glob, 'bin');
      if (sub && fs.existsSync(path.join(sub, 'wasm-ld'))) { lldBin = `${sub}:`; break; }
    }
  }
  execFileSync('odin', [
    'build', path.join(__dirname, 'odin_jpeg_fast'),
    '-target:freestanding_wasm32', '-no-entry-point', '-target-features:simd128',
    '-o:size', '-disable-assert', '-no-bounds-check', '-no-type-assert', '-vet',
    `-out:${jpegFastRawPath}`,
  ], { env: { ...process.env, PATH: lldBin + (process.env.PATH || '') }, stdio: 'pipe' });
  shakeVerified(jpegFastRawPath, jpegFastOutPath, ['--static-only']);
}

// --- 3. Shake webp_enc.wasm (Real LibWebP encoder with quality control) ---
const webpInstPath = path.join(TMP, 'webp_enc.inst.wasm');
const webpTracePath = path.join(TMP, 'webp_enc.trace.json');
const webpOutPath = path.join(WASM_OUT, 'webp_enc.wasm');
execFileSync(BIN, ['instrument', webpEncOrigPath, '-o', webpInstPath, '--trace-data', '--data-block=64', '--trace-blocks', '--trace-mem-hwm', '--quiet']);
{
  let capturedInst = null;
  const instMod = new WebAssembly.Module(fs.readFileSync(webpInstPath));
  const enc = await webpFactoryOrig({
    instantiateWasm(imports, cb) {
      WebAssembly.instantiate(instMod, imports).then((inst) => {
        capturedInst = inst;
        cb(inst, instMod);
      });
      return {};
    },
  });
  for (const [w, h, mode, withAlpha] of [
    [32, 24, 0, false],
    [32, 24, 1, false],
    [32, 24, 2, false],
    [48, 36, 0, false],
    [32, 32, 2, true],
    [128, 96, 0, false],
    [333, 217, 3, false],
    [640, 360, 3, true],
    [640, 360, 2, false],
    [800, 600, 3, false],
  ]) {
    const rgba = makePatternRgba(w, h, mode, withAlpha);
    for (const q of [40, 75, 80, 95]) {
      enc.encode(rgba, w, h, { ...WEBP_OPTS, quality: q });
    }
  }
  fs.writeFileSync(webpTracePath, JSON.stringify(extractTraceFromInstance(capturedInst)));
}
splitVerified(webpEncOrigPath, webpOutPath, [`--profile=${withHeal('webp_enc', webpTracePath)}`]);

// --- 4. Static-shake libheif.wasm (Apple .heic / H.265 HEVC decoder) ---
// Statically shaken, like MozJPEG: HEIC photos come from many encoders and sizes, and a profiled
// build trapped on 40 of 53 unseen HEIC files (scripts/heic_unseen.mjs), so every request fell
// back to the full codec anyway. Static keeps every reachable path and never traps.
const heifOrigPath = path.join(ROOT, 'corpus/heic/node_modules/libheif-js/libheif-wasm/libheif.wasm');
const heifJsOrig = path.join(ROOT, 'corpus/heic/node_modules/libheif-js/libheif-wasm/libheif.js');
const heifOutPath = path.join(WASM_OUT, 'libheif.wasm');
shakeVerified(heifOrigPath, heifOutPath, ['--static-only']);

// --- 5. Shake avif_enc.wasm (Real libaom AVIF encoder!) ---
const avifOrigPath = path.join(EDGE_DEPS, '@jsquash/avif/codec/enc/avif_enc.wasm');
const avifJsOrig = path.join(EDGE_DEPS, '@jsquash/avif/codec/enc/avif_enc.js');
const avifInstPath = path.join(TMP, 'avif_enc.inst.wasm');
const avifTracePath = path.join(TMP, 'avif_enc.trace.json');
const avifOutPath = path.join(WASM_OUT, 'avif_enc.wasm');
execFileSync(BIN, ['instrument', avifOrigPath, '-o', avifInstPath, '--trace-data', '--data-block=64', '--trace-blocks', '--trace-mem-hwm', '--quiet']);
{
  let capturedInst = null;
  const avifFactory = (await import(avifJsOrig)).default;
  const instMod = new WebAssembly.Module(fs.readFileSync(avifInstPath));
  const aenc = await avifFactory({
    instantiateWasm(imports, cb) {
      WebAssembly.instantiate(instMod, imports).then((inst) => {
        capturedInst = inst;
        cb(inst, instMod);
      });
      return {};
    },
  });
  const AVIF_OPTS = {
    quality: 65, qualityAlpha: -1, denoiseLevel: 0, tileColsLog2: 0, tileRowsLog2: 0,
    speed: 9, subsample: 1, chromaDeltaQ: false, sharpness: 0, tune: 0, enableSharpYUV: false, bitDepth: 8,
  };
  for (const [w, h, mode, q, withAlpha] of [
    [32, 24, 0, 50, false],
    [32, 32, 2, 65, false],
    [64, 48, 1, 80, false],
    [128, 96, 2, 65, true],
    [256, 192, 3, 75, false],
    [333, 217, 3, 70, false],
    [640, 360, 3, 60, false],
    [640, 360, 2, 80, false],
    [640, 360, 3, 80, true],
    [800, 600, 3, 80, false],
    [1280, 720, 3, 80, false],
  ]) {
    aenc.encode(makePatternRgba(w, h, mode, withAlpha), w, h, { ...AVIF_OPTS, quality: q });
  }
  fs.writeFileSync(avifTracePath, JSON.stringify(extractTraceFromInstance(capturedInst)));
}
splitVerified(avifOrigPath, avifOutPath, [`--profile=${withHeal('avif_enc', avifTracePath)}`]);

// --- 6. Emit workerd-native ESM vendor glue (ZERO Node built-ins, ZERO WebAssembly.compile, ZERO WebAssembly.Module) ---
fs.writeFileSync(path.join(VENDOR_OUT, 'webp_enc.mjs'), sanitizeWorkerdEsm(fs.readFileSync(webpEncJsOrig, 'utf8')), 'utf8');
fs.writeFileSync(path.join(VENDOR_OUT, 'mozjpeg_dec.mjs'), sanitizeWorkerdEsm(fs.readFileSync(jpegDecJsOrig, 'utf8')), 'utf8');
fs.writeFileSync(path.join(VENDOR_OUT, 'avif_enc.mjs'), sanitizeWorkerdEsm(fs.readFileSync(avifJsOrig, 'utf8')), 'utf8');

const heifJsRaw = sanitizeWorkerdEsm(fs.readFileSync(heifJsOrig, 'utf8'))
  .replace(/require\("fs"\)/g, 'null')
  .replace(/require\("path"\)/g, 'null')
  .replace(/require\("crypto"\)/g, 'null');
const heifEsm = `// Workerd-native ESM wrapper around libheif.js (zero Node built-ins; uses static CompiledWasm)\nconst __mod = { exports: {} };\n(function (module, exports) {\n${heifJsRaw}\n})(__mod, __mod.exports);\nexport default __mod.exports;\n`;
fs.writeFileSync(path.join(VENDOR_OUT, 'libheif.mjs'), heifEsm, 'utf8');

// Print compact build summary
const report = [];
let sumOrig = 0, sumShaken = 0, sumGz = 0, sumBr = 0;
for (const [name, origP, outP] of [
  ['fast_codecs.wasm', fastCodecsRawPath, fastCodecsOutPath],
  ['jpeg_fast.wasm', jpegFastRawPath, jpegFastOutPath],
  ['mozjpeg_dec.wasm', jpegDecOrigPath, jpegOutPath],
  ['webp_enc.wasm', webpEncOrigPath, webpOutPath],
  ['libheif.wasm', heifOrigPath, heifOutPath],
  ['avif_enc.wasm', avifOrigPath, avifOutPath],
  ['webp_enc_cold.wasm', webpEncOrigPath, coldPath(webpOutPath)],
  ['avif_enc_cold.wasm', avifOrigPath, coldPath(avifOutPath)],
]) {
  const ob = fs.readFileSync(origP);
  const sb = fs.readFileSync(outP);
  const gz = gzipSync(sb, { level: 9 }).length;
  const br = brotliCompressSync(sb, { params: { [zconst.BROTLI_PARAM_QUALITY]: 11 } }).length;
  sumOrig += ob.length;
  sumShaken += sb.length;
  sumGz += gz;
  sumBr += br;
  report.push({ name, origBytes: ob.length, shakenBytes: sb.length, gzBytes: gz, brBytes: br });
}
console.log('Built, shaken & verify-shake-proven fail-stop edge codecs (split pairs: <codec> + <codec>_cold):');
for (const r of report) {
  console.log(`  ${r.name.padEnd(18)} ${(r.origBytes / 1024).toFixed(1).padStart(7)} -> ${(r.shakenBytes / 1024).toFixed(1).padStart(6)} KiB raw | ${(r.gzBytes / 1024).toFixed(1).padStart(6)} KiB gz | ${(r.brBytes / 1024).toFixed(1).padStart(6)} KiB br`);
}
console.log(`  TOTAL WASM         ${(sumOrig / 1024).toFixed(1).padStart(7)} -> ${(sumShaken / 1024).toFixed(1).padStart(6)} KiB raw | ${(sumGz / 1024).toFixed(1).padStart(6)} KiB gz | ${(sumBr / 1024).toFixed(1).padStart(6)} KiB br`);
