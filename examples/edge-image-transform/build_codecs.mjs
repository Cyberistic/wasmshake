#!/usr/bin/env node
// Reproducible build script for `examples/edge-image-transform/`:
//   1. Instruments `@silvia-odwyer/photon-node`, `@jsquash/webp` (enc), and `libheif-js`
//   2. Profiles live PNG + JPEG + WebP + Apple HEIC -> Lanczos3 resize -> WebP/PNG/JPEG workloads
//   3. Shakes all 3 codecs with WasmShake v0.9 (`--profile --on-cold=trap --gc-data-profile
//      --prune-cold-blocks --prune-indirect-by-sig --closed-tables --trim-data-zeros
//      --icf=safe --opt --superopt --reorder-funcs --strip-custom`)
//   4. Emits workerd-native ESM glue in `vendor/` (ZERO Node built-in imports, ZERO runtime Wasm compile)

import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { brotliCompressSync, constants as zconst, gzipSync } from 'node:zlib';
import { extractTraceFromInstance } from '../../packages/wasmshake-plugin/split-runtime.mjs';

const require = createRequire(import.meta.url);
const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '../..');
const BIN = path.join(ROOT, 'wasmshake');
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

// Generate real PNG, JPEG, WebP, and Apple HEIC fixtures (via @jsquash + macOS sips).
const pngMod = await import(path.join(ROOT, 'corpus/real-world/node_modules/@jsquash/png/codec/pkg/squoosh_png.js'));
pngMod.initSync(fs.readFileSync(path.join(ROOT, 'corpus/real-world/node_modules/@jsquash/png/codec/pkg/squoosh_png_bg.wasm')));
const srcRgba = makeGradientRgba(64, 48);
const pngBytes = pngMod.encode(srcRgba, 64, 48, 8);
const pngFixture = path.join(TMP, 'sample.png');
const jpgFixture = path.join(TMP, 'sample.jpg');
const heicFixture = path.join(TMP, 'sample.heic');
const webpFixture = path.join(TMP, 'sample.webp');
fs.writeFileSync(pngFixture, pngBytes);
execFileSync('sips', ['-s', 'format', 'jpeg', pngFixture, '--out', jpgFixture], { stdio: 'pipe' });
execFileSync('sips', ['-s', 'format', 'heic', pngFixture, '--out', heicFixture], { stdio: 'pipe' });

const webpEncOrigPath = path.join(ROOT, 'corpus/real-world/node_modules/@jsquash/webp/codec/enc/webp_enc.wasm');
const webpEncJsOrig = path.join(ROOT, 'corpus/real-world/node_modules/@jsquash/webp/codec/enc/webp_enc.js');
const webpFactoryOrig = (await import(webpEncJsOrig)).default;
const webpEncOrig = await webpFactoryOrig({ wasmBinary: fs.readFileSync(webpEncOrigPath) });
const WEBP_OPTS = {
  quality: 80, target_size: 0, target_PSNR: 0, method: 4, sns_strength: 50,
  filter_strength: 60, filter_sharpness: 0, filter_type: 1, partitions: 0, segments: 4,
  pass: 1, show_compressed: 0, preprocessing: 0, autofilter: 0, partition_limit: 0,
  alpha_compression: 1, alpha_filtering: 1, alpha_quality: 100, lossless: 0, exact: 0,
  image_hint: 0, emulate_jpeg_size: 0, thread_level: 0, low_memory: 0, near_lossless: 100,
  use_delta_palette: 0, use_sharp_yuv: 0,
};
const webpBytes = webpEncOrig.encode(srcRgba, 64, 48, WEBP_OPTS);
fs.writeFileSync(webpFixture, webpBytes);
const jpgBytes = fs.readFileSync(jpgFixture);
const heicBytes = fs.readFileSync(heicFixture);

// --- 1. Shake photon.wasm (PNG + JPEG + WebP decode + Lanczos3 resize + PNG/JPEG encode) ---
const photonOrigPath = path.join(ROOT, 'corpus/real-world/node_modules/@silvia-odwyer/photon-node/photon_rs_bg.wasm');
const photonInstPath = path.join(TMP, 'photon.inst.wasm');
const photonTracePath = path.join(TMP, 'photon.trace.json');
const photonOutPath = path.join(WASM_OUT, 'photon.wasm');
execFileSync(BIN, ['instrument', photonOrigPath, '-o', photonInstPath, '--trace-data', '--data-block=64', '--trace-blocks', '--trace-mem-hwm', '--quiet']);
{
  const photonDir = path.join(ROOT, 'corpus/real-world/node_modules/@silvia-odwyer/photon-node');
  const jsCode = fs.readFileSync(path.join(photonDir, 'photon_rs.js'), 'utf8');
  let capturedInst = null;
  const OrigInstance = WebAssembly.Instance;
  WebAssembly.Instance = new Proxy(OrigInstance, {
    construct(t, a, nt) {
      const inst = Reflect.construct(t, a, nt);
      if (inst.exports.__wasmshake_num_funcs) capturedInst = inst;
      return inst;
    },
  });
  const mod = { exports: {} };
  const customReq = (id) => {
    if (id === 'fs') {
      return {
        ...require('node:fs'),
        readFileSync: (p, ...r) => (String(p).endsWith('photon_rs_bg.wasm') ? fs.readFileSync(photonInstPath) : require('node:fs').readFileSync(p, ...r)),
      };
    }
    return require(id);
  };
  new Function('require', 'module', 'exports', '__filename', '__dirname', jsCode)(customReq, mod, mod.exports, path.join(photonDir, 'photon_rs.js'), photonDir);
  WebAssembly.Instance = OrigInstance;
  const ph = mod.exports;
  // Exercise PNG, JPEG, WebP decode + Lanczos3 resize + raw RGBA -> PNG/JPEG encode across multiple dimensions!
  for (const buf of [pngBytes, jpgBytes, webpBytes]) {
    for (const [tw, th] of [[32, 24], [48, 36], [64, 48]]) {
      const img = ph.PhotonImage.new_from_byteslice(new Uint8Array(buf));
      img.get_width();
      img.get_height();
      const r = ph.resize(img, tw, th, ph.SamplingFilter.Lanczos3);
      r.get_width();
      r.get_height();
      r.get_raw_pixels();
      r.get_bytes();
      r.get_bytes_jpeg(80);
      r.free();
      img.free();
    }
  }
  const rawImg = new ph.PhotonImage(new Uint8Array(srcRgba), 64, 48);
  const r2 = ph.resize(rawImg, 32, 24, ph.SamplingFilter.Lanczos3);
  r2.get_raw_pixels();
  r2.get_bytes();
  r2.get_bytes_jpeg(75);
  r2.free();
  rawImg.free();
  fs.writeFileSync(photonTracePath, JSON.stringify(extractTraceFromInstance(capturedInst)));
}
const PHOTON_EXPORTS = [
  'memory', '__wbindgen_malloc', '__wbindgen_realloc', '__wbindgen_free',
  '__wbindgen_add_to_stack_pointer', '__wbg_photonimage_free',
  'photonimage_new', 'photonimage_new_from_byteslice',
  'photonimage_get_width', 'photonimage_get_height',
  'photonimage_get_raw_pixels', 'photonimage_get_bytes', 'photonimage_get_bytes_jpeg',
  'resize',
].join(',');
execFileSync(BIN, [
  'shake', photonOrigPath, '-o', photonOutPath,
  `--exports=${PHOTON_EXPORTS}`, `--profile=${photonTracePath}`,
  '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks',
  '--prune-indirect-by-sig', '--closed-tables', '--trim-data-zeros',
  '--icf=safe', '--opt', '--superopt', '--reorder-funcs', '--strip-custom', '--quiet',
]);

// --- 2. Shake webp_enc.wasm (Real LibWebP encoder with quality control) ---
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
  const patterns = [
    makeGradientRgba(32, 24),
    new Uint8Array(32 * 24 * 4).fill(180), // flat/solid
    (() => {
      const a = new Uint8Array(32 * 24 * 4);
      let s = 1234567;
      for (let i = 0; i < a.length; i += 4) {
        s = (Math.imul(s, 1664525) + 1013904223) >>> 0;
        a[i] = (s >>> 24) & 255; a[i + 1] = (s >>> 16) & 255; a[i + 2] = (s >>> 8) & 255; a[i + 3] = 255;
      }
      return a;
    })(), // pseudo-random high-entropy photo
    (() => {
      const a = new Uint8Array(48 * 36 * 4);
      for (let y = 0; y < 36; y++) for (let x = 0; x < 48; x++) {
        const i = (y * 48 + x) * 4;
        const v = ((x >> 2) ^ (y >> 2)) & 1 ? 240 : 20;
        a[i] = v; a[i + 1] = 255 - v; a[i + 2] = (x * 5) & 255; a[i + 3] = 255;
      }
      return a;
    })(),
  ];
  for (const rgba of patterns) {
    const w = rgba.length === 48 * 36 * 4 ? 48 : 32;
    const h = rgba.length === 48 * 36 * 4 ? 36 : 24;
    for (const q of [40, 75, 80, 95]) {
      enc.encode(rgba, w, h, { ...WEBP_OPTS, quality: q });
    }
  }
  fs.writeFileSync(webpTracePath, JSON.stringify(extractTraceFromInstance(capturedInst)));
}
execFileSync(BIN, [
  'shake', webpEncOrigPath, '-o', webpOutPath,
  `--profile=${webpTracePath}`,
  '--on-cold=trap', '--gc-data-profile',
  '--prune-indirect-by-sig', '--trim-data-zeros',
  '--icf=safe', '--opt', '--superopt', '--reorder-funcs', '--strip-custom', '--quiet',
]);

// --- 3. Shake libheif.wasm (Real Apple .heic / H.265 HEVC decoder) ---
const heifOrigPath = path.join(ROOT, 'corpus/heic/node_modules/libheif-js/libheif-wasm/libheif.wasm');
const heifJsOrig = path.join(ROOT, 'corpus/heic/node_modules/libheif-js/libheif-wasm/libheif.js');
const heifInstPath = path.join(TMP, 'libheif.inst.wasm');
const heifTracePath = path.join(TMP, 'libheif.trace.json');
const heifOutPath = path.join(WASM_OUT, 'libheif.wasm');
execFileSync(BIN, ['instrument', heifOrigPath, '-o', heifInstPath, '--trace-data', '--data-block=64', '--trace-blocks', '--trace-mem-hwm', '--quiet']);
{
  let capturedInst = null;
  const heifFactory = require(heifJsOrig);
  const instMod = new WebAssembly.Module(fs.readFileSync(heifInstPath));
  const libheif = heifFactory({
    instantiateWasm(imports, cb) {
      const inst = new WebAssembly.Instance(instMod, imports);
      capturedInst = inst;
      cb(inst, instMod);
      return inst.exports;
    },
  });
  const dec = new libheif.HeifDecoder();
  const imgs = dec.decode(heicBytes);
  const img = imgs[0];
  const w = img.get_width();
  const h = img.get_height();
  const rgba = new Uint8ClampedArray(w * h * 4);
  await new Promise((res, rej) => img.display({ data: rgba, width: w, height: h }, (d) => (d ? res() : rej(new Error('heic display failed')))));
  fs.writeFileSync(heifTracePath, JSON.stringify(extractTraceFromInstance(capturedInst)));
}
execFileSync(BIN, [
  'shake', heifOrigPath, '-o', heifOutPath,
  `--profile=${heifTracePath}`,
  '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks',
  '--prune-indirect-by-sig', '--trim-data-zeros',
  '--icf=safe', '--opt', '--superopt', '--reorder-funcs', '--strip-custom', '--quiet',
]);

// --- 4. Emit workerd-native ESM vendor glue (ZERO Node built-ins, ZERO runtime Wasm compile) ---
const webpJsClean = fs.readFileSync(webpEncJsOrig, 'utf8')
  .replace(/typeof process==="object"&&typeof process\.versions==="object"&&typeof process\.versions\.node==="string"/g, 'false')
  .replace(/WebAssembly\.instantiateStreaming/g, 'undefined');
fs.writeFileSync(path.join(VENDOR_OUT, 'webp_enc.mjs'), webpJsClean, 'utf8');

const heifJsRaw = fs.readFileSync(heifJsOrig, 'utf8')
  .replace(/require\("fs"\)/g, 'null')
  .replace(/require\("path"\)/g, 'null')
  .replace(/require\("crypto"\)/g, 'null')
  .replace(/typeof process=="object"&&typeof process\.versions=="object"&&typeof process\.versions\.node=="string"/g, 'false')
  .replace(/typeof process==="object"&&typeof process\.versions==="object"&&typeof process\.versions\.node==="string"/g, 'false');
const heifEsm = `// Workerd-native ESM wrapper around libheif.js (zero Node built-ins; uses static CompiledWasm)\nconst __mod = { exports: {} };\n(function (module, exports) {\n${heifJsRaw}\n})(__mod, __mod.exports);\nexport default __mod.exports;\n`;
fs.writeFileSync(path.join(VENDOR_OUT, 'libheif.mjs'), heifEsm, 'utf8');

// Print compact build summary
const report = [];
let sumOrig = 0, sumShaken = 0, sumGz = 0, sumBr = 0;
for (const [name, origP, outP] of [
  ['photon.wasm', photonOrigPath, photonOutPath],
  ['webp_enc.wasm', webpEncOrigPath, webpOutPath],
  ['libheif.wasm', heifOrigPath, heifOutPath],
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
console.log('Built & shaken Cloudflare Workers edge codecs:');
for (const r of report) {
  console.log(`  ${r.name.padEnd(15)} ${(r.origBytes / 1024).toFixed(1).padStart(7)} -> ${(r.shakenBytes / 1024).toFixed(1).padStart(6)} KiB raw | ${(r.gzBytes / 1024).toFixed(1).padStart(6)} KiB gz | ${(r.brBytes / 1024).toFixed(1).padStart(6)} KiB br`);
}
console.log(`  TOTAL WASM      ${(sumOrig / 1024).toFixed(1).padStart(7)} -> ${(sumShaken / 1024).toFixed(1).padStart(6)} KiB raw | ${(sumGz / 1024).toFixed(1).padStart(6)} KiB gz | ${(sumBr / 1024).toFixed(1).padStart(6)} KiB br`);
