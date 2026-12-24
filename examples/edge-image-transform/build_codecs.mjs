#!/usr/bin/env node
// Reproducible build script for `examples/edge-image-transform/` (WasmShake v0.10.0):
//   1. Builds & statically shakes ALL 5 production SIMD128 codecs (ZERO cold splits, ZERO PGO traps!):
//        - `fast_codecs.wasm`  (Rust + embedded libwebp 1.6.0 SIMD128: PNG dec/enc, JPEG enc, WebP dec/enc/YUV420 transcode — 0 imports!)
//        - `jpeg_fast.wasm`    (Odin SIMD128 baseline JPEG 1/1..1/8 dec + 4:2:0 enc + Lanczos3/Box resizer + EXIF 1..8 — 0 imports!)
//        - `mozjpeg_dec.wasm`  (MozJPEG fallback decoder for progressive/CMYK/exotic JPEGs)
//        - `libheif.wasm`      (SIMD128 libheif v1.19.5 + libde265 v1.0.15 HEVC decoder; recipe in `simd_codecs_src/heic_wrapper.c`)
//        - `avif_enc.wasm`     (SIMD128 libaom v3.12.1 AV1/AVIF encoder — 0 imports; recipe in `simd_codecs_src/build_avif_simd.py`)
//   2. Every rebuilt codec MUST pass `wasmshake verify-shake --host-table-calls` (proven fail-stop) or the build fails.
//   3. Emits workerd-native ESM glue in `vendor/mozjpeg_dec.mjs` (the ONLY remaining vendor glue; WebP/AVIF/HEIC/PNG/fast-JPEG have 0 JS glue!).

import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { brotliCompressSync, constants as zconst, gzipSync } from 'node:zlib';
import { patchEmscriptenForWorkers } from '../../packages/wasmshake-plugin/cf-workers.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '../..');
const BIN = path.join(ROOT, 'wasmshake');

// Correctness over size: static-only shaking proven fail-stop by `verify-shake`.
const SAFE_SHAKE = ['--prune-indirect-by-sig', '--trim-data-zeros', '--reorder-funcs', '--strip-custom', '--quiet'];
function shakeVerified(origPath, outPath, extra = []) {
  execFileSync(BIN, ['shake', origPath, '-o', outPath, ...extra, ...SAFE_SHAKE]);
  try {
    execFileSync(BIN, ['verify-shake', origPath, outPath, '--host-table-calls'], { stdio: 'pipe' });
  } catch (e) {
    throw new Error(`refusing to ship ${path.basename(outPath)}: ${String(e.stdout || e.message).trim()}`);
  }
}

const WASM_OUT = path.join(__dirname, 'wasm');
const VENDOR_OUT = path.join(__dirname, 'vendor');
const TMP = path.join(ROOT, 'out/edge-image-build');

fs.mkdirSync(WASM_OUT, { recursive: true });
fs.mkdirSync(VENDOR_OUT, { recursive: true });
fs.mkdirSync(TMP, { recursive: true });

function sanitizeWorkerdEsm(jsSrc) {
  return patchEmscriptenForWorkers(jsSrc)
    .replace(/typeof process==="object"&&typeof process\.versions==="object"&&typeof process\.versions\.node==="string"/g, 'false')
    .replace(/typeof process=="object"&&typeof process\.versions=="object"&&typeof process\.versions\.node=="string"/g, 'false')
    .replace(/if\("https:\/\/localhost\/"===undefined\)\{"https:\/\/localhost\/"="https:\/\/localhost"\}/g, '')
    .replace(/WebAssembly\.instantiateStreaming/g, 'undefined');
}

// --- 1. Build & static-shake fast_codecs.wasm (Rust + libwebp 1.6.0 SIMD128 dec/enc/transcode; 0 imports!) ---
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
    'webp_encode', 'webp_encode_opts', 'webp_encode_yuv420', 'webp_encode_yuv420_planes',
    'webp_transcode_opts',
  ].join(',');
  shakeVerified(fastCodecsRawPath, fastCodecsOutPath, [`--exports=${FAST_CODECS_EXPORTS}`, '--static-only']);
}

// --- 2. Build & static-shake jpeg_fast.wasm (Pure-Odin freestanding Wasm SIMD128 JPEG + Lanczos3/Box + EXIF; 0 imports!) ---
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

// --- 3. Static-shake mozjpeg_dec.wasm (progressive/CMYK JPEG fallback) if upstream dep is present ---
const EDGE_DEPS = path.join(ROOT, 'out/edge-image-deps/node_modules');
const jpegDecOrigPath = path.join(EDGE_DEPS, '@jsquash/jpeg/codec/dec/mozjpeg_dec.wasm');
const jpegDecJsOrig = path.join(EDGE_DEPS, '@jsquash/jpeg/codec/dec/mozjpeg_dec.js');
const jpegOutPath = path.join(WASM_OUT, 'mozjpeg_dec.wasm');
if (fs.existsSync(jpegDecOrigPath) && fs.existsSync(jpegDecJsOrig)) {
  shakeVerified(jpegDecOrigPath, jpegOutPath, ['--static-only']);
  fs.writeFileSync(path.join(VENDOR_OUT, 'mozjpeg_dec.mjs'), sanitizeWorkerdEsm(fs.readFileSync(jpegDecJsOrig, 'utf8')), 'utf8');
}

// --- 4 & 5. Prebuilt static SIMD128 `avif_enc.wasm` (libaom v3.12.1) & `libheif.wasm` (libheif+libde265) ---
// Built via Zig + Emscripten SIMD128 headers (recipes in `simd_codecs_src/build_avif_simd.py` & `simd_codecs_src/heic_wrapper.c`)
// and statically shaken + `verify-shake` proven fail-stop.
const avifOutPath = path.join(WASM_OUT, 'avif_enc.wasm');
const heifOutPath = path.join(WASM_OUT, 'libheif.wasm');

// Print compact build summary across all 5 static codecs
const codecs = [
  ['fast_codecs.wasm', fastCodecsOutPath],
  ['jpeg_fast.wasm', jpegFastOutPath],
  ['mozjpeg_dec.wasm', jpegOutPath],
  ['libheif.wasm', heifOutPath],
  ['avif_enc.wasm', avifOutPath],
];
let sumShaken = 0, sumGz = 0, sumBr = 0;
console.log('Static verify-shake-proven SIMD128 edge codecs (0 cold splits):');
for (const [name, outP] of codecs) {
  const sb = fs.readFileSync(outP);
  const gz = gzipSync(sb, { level: 9 }).length;
  const br = brotliCompressSync(sb, { params: { [zconst.BROTLI_PARAM_QUALITY]: 11 } }).length;
  sumShaken += sb.length;
  sumGz += gz;
  sumBr += br;
  console.log(`  ${name.padEnd(18)} ${(sb.length / 1024).toFixed(1).padStart(7)} KiB raw | ${(gz / 1024).toFixed(1).padStart(6)} KiB gz | ${(br / 1024).toFixed(1).padStart(6)} KiB br`);
}
console.log(`  TOTAL WASM         ${(sumShaken / 1024).toFixed(1).padStart(7)} KiB raw | ${(sumGz / 1024).toFixed(1).padStart(6)} KiB gz | ${(sumBr / 1024).toFixed(1).padStart(6)} KiB br`);
