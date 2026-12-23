#!/usr/bin/env node
// End-to-End Verification for Production-Hardened Cloudflare Workers Free-Tier `next-image-transformation`
// (`examples/edge-image-transform/`, WasmShake v0.10.0):
//   1. Strict TypeScript (`tsc --noEmit --strict --noUncheckedIndexedAccess --exactOptionalPropertyTypes`)
//   2. Bundles `worker.ts` with `esbuild` targeting Cloudflare Workers (`platform: 'neutral'`,
//      `conditions: ['workerd', 'worker']`, `.wasm` kept as external CompiledWasm imports)
//      and asserts ZERO Node built-ins, ZERO `WebAssembly.compile`, ZERO `WebAssembly.Module()`!
//   3. Verifies the Cloudflare Workers size limit (64 MiB uncompressed) across all shaken codecs + *_cold split halves:
//      `photon.wasm` + `mozjpeg_dec.wasm` + `webp_enc.wasm` + `libheif.wasm` + `avif_enc.wasm` + `worker.mjs`!
//   4. Executes the bundled Worker inside a STRICT `workerd`-faithful lockdown sandbox (BLOCKS
//      `WebAssembly.Module`, `WebAssembly.compile`, `WebAssembly.compileStreaming`,
//      `WebAssembly.instantiateStreaming`, `WebAssembly.instantiate(ArrayBuffer)`!).
//   5. Live verification of:
//      - PNG / JPEG / WebP / Apple `.heic` -> AVIF / WebP / PNG / JPEG + `Accept: image/avif, image/webp`
//      - Real 4000x3000 (12 MP) JPEG + 2048x1536 tiled Apple `.heic` -> 800x600 WebP + ThumbHash (RAM & ms!)
//      - `413 Payload Too Large` DoS guards (`MAX_INPUT_BYTES` + `MAX_PIXELS` pixel-bomb)
//      - Redirect-hop SSRF re-validation (`302 -> 169.254.169.254` = `403`, `302 -> images.unsplash.com` = `200`, loop = `502`)
//      - EXIF Orientation auto-rotate (Orientation=6 LE 'II' 90° CW portrait swap + Orientation=3 BE 'MM' 180° pixel verify!)
//      - `height` + `fit=cover` (`32x32`), `fit=contain` (`32x24`), `fit=scale-down` (no upscale `64x48`)
//      - Optional HMAC-SHA256 Signed URL verification (`env.SIGNING_SECRET`: valid `200`, tampered/missing `401`)
//      - `caches.default` HIT + Peak Wasm Linear Memory strictly `< 128 MiB`!

import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import zlib, { brotliCompressSync, constants as zconst, gzipSync } from 'node:zlib';

import * as esbuild from '../ts-e2e/node_modules/esbuild/lib/main.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '../..');
const DIST = path.join(ROOT, 'out/edge-worker-dist');
const HIRES_TMP = path.join(ROOT, 'out/edge-worker-hires');
fs.mkdirSync(DIST, { recursive: true });
fs.mkdirSync(HIRES_TMP, { recursive: true });

// Step 1: Ensure all 5 shaken codecs & workerd vendor glue exist.
const requiredFiles = [
  'wasm/photon.wasm',
  'wasm/jpeg_fast.wasm',
  'wasm/mozjpeg_dec.wasm',
  'wasm/webp_enc.wasm',
  'wasm/libheif.wasm',
  'wasm/avif_enc.wasm',
  'wasm/photon_cold.wasm',
  'wasm/webp_enc_cold.wasm',
  'wasm/avif_enc_cold.wasm',
  'vendor/mozjpeg_dec.mjs',
  'vendor/webp_enc.mjs',
  'vendor/libheif.mjs',
  'vendor/avif_enc.mjs',
];
if (requiredFiles.some((f) => !fs.existsSync(path.join(__dirname, f)))) {
  execFileSync(process.execPath, [path.join(__dirname, 'build_codecs.mjs')], { stdio: 'inherit' });
}

// Step 2: Strict TypeScript check (`0` errors!)
const tscBin = path.join(ROOT, 'examples/ts-e2e/node_modules/.bin/tsc');
execFileSync(
  fs.existsSync(tscBin) ? tscBin : 'tsc',
  ['--noEmit', '--strict', '--noUncheckedIndexedAccess', '--exactOptionalPropertyTypes', '-p', path.join(__dirname, 'tsconfig.json')],
  { stdio: 'inherit' },
);
console.log('[PASS] strict tsc --noEmit (strict + noUncheckedIndexedAccess + exactOptionalPropertyTypes): 0 errors');

// Step 3: Bundle `worker.ts` for Cloudflare Workers (`platform: 'neutral'`, `conditions: ['workerd', 'worker']`)
const bundleOut = path.join(DIST, 'worker.mjs');
await esbuild.build({
  entryPoints: [path.join(__dirname, 'worker.ts')],
  outfile: bundleOut,
  bundle: true,
  minify: true,
  format: 'esm',
  target: 'es2022',
  platform: 'neutral',
  conditions: ['workerd', 'worker'],
  external: ['./wasm/*.wasm'],
  mainFields: ['module', 'main'],
});

const bundledJs = fs.readFileSync(bundleOut, 'utf8');
for (const forbidden of [
  /\bfrom\s*["']node:/,
  /\bfrom\s*["'](fs|path|crypto|os|url|http|https|stream|buffer|util|zlib|child_process)["']/,
  /\brequire\s*\(\s*["'](fs|path|crypto|node:)/,
  /\bWebAssembly\.compile\b/,
  /\bWebAssembly\.compileStreaming\b/,
  /\bnew\s+WebAssembly\.Module\b/,
  /\bimport\.meta\.url\b/,
]) {
  assert.equal(forbidden.test(bundledJs), false, `Forbidden non-workerd pattern in bundle: ${forbidden}`);
}
console.log(`[PASS] esbuild Cloudflare Workers bundle clean (0 Node built-ins, 0 WebAssembly.compile/Module): ${bundledJs.length} B raw`);

// Copy shaken .wasm files (plus the *_cold halves of the split codecs) alongside the bundle.
const wasmDir = path.join(DIST, 'wasm');
fs.mkdirSync(wasmDir, { recursive: true });
const wasmFiles = ['photon.wasm', 'jpeg_fast.wasm', 'mozjpeg_dec.wasm', 'webp_enc.wasm', 'libheif.wasm', 'avif_enc.wasm',
  'photon_cold.wasm', 'webp_enc_cold.wasm', 'avif_enc_cold.wasm'];
const sizeBreakdown = [];
let totalRaw = Buffer.byteLength(bundledJs);
let totalGz = gzipSync(bundledJs, { level: 9 }).length;
let totalBr = brotliCompressSync(bundledJs, { params: { [zconst.BROTLI_PARAM_QUALITY]: 11 } }).length;
sizeBreakdown.push({
  file: 'worker.mjs (bundled+minified)',
  raw: Buffer.byteLength(bundledJs),
  gz: totalGz,
  br: totalBr,
});

for (const wf of wasmFiles) {
  const src = path.join(__dirname, 'wasm', wf);
  const dst = path.join(wasmDir, wf);
  fs.copyFileSync(src, dst);
  const buf = fs.readFileSync(dst);
  const gz = gzipSync(buf, { level: 9 }).length;
  const br = brotliCompressSync(buf, { params: { [zconst.BROTLI_PARAM_QUALITY]: 11 } }).length;
  totalRaw += buf.length;
  totalGz += gz;
  totalBr += br;
  sizeBreakdown.push({ file: `wasm/${wf}`, raw: buf.length, gz, br });
}

const CF_SIZE_CAP_BYTES = 64 * 1024 * 1024; // Cloudflare Workers limit: 64 MiB per Worker, uncompressed
console.log('\n--- Cloudflare Workers Bundle Size Breakdown ---');
for (const row of sizeBreakdown) {
  console.log(`  ${row.file.padEnd(32)} ${(row.raw / 1024).toFixed(1).padStart(7)} KiB raw | ${(row.gz / 1024).toFixed(1).padStart(7)} KiB gz | ${(row.br / 1024).toFixed(1).padStart(7)} KiB br`);
}
console.log(`  ${'TOTAL DEPLOYABLE WORKER'.padEnd(32)} ${(totalRaw / 1024).toFixed(1).padStart(7)} KiB raw | ${(totalGz / 1024).toFixed(1).padStart(7)} KiB gz | ${(totalBr / 1024).toFixed(1).padStart(7)} KiB br`);
assert.ok(totalRaw < CF_SIZE_CAP_BYTES, `Bundle exceeds the 64 MiB Cloudflare Workers size limit: ${totalRaw} B`);
console.log(`[PASS] ${(totalRaw / 1048576).toFixed(2)} MiB of 64 MiB Cloudflare Workers size limit`);

// Step 4: Load base fixtures + generate high-res 12 MP (4000x3000) JPEG, 2048x1536 HEIC, and EXIF-tagged JPEGs on-the-fly!
const fixturesDir = fs.existsSync(path.join(__dirname, 'fixtures/sample.heic'))
  ? path.join(__dirname, 'fixtures')
  : path.join(ROOT, 'out/edge-image-build');
const pngFixture = fs.readFileSync(path.join(fixturesDir, 'sample.png'));
const jpgFixture = fs.readFileSync(path.join(fixturesDir, 'sample.jpg'));
const webpFixture = fs.readFileSync(path.join(fixturesDir, 'sample.webp'));
const heicFixture = fs.readFileSync(path.join(fixturesDir, 'sample.heic'));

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
function makeRgbPng(w, h, colorFn) {
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4);
  ihdr[8] = 8; ihdr[9] = 2;
  const stride = 1 + w * 3;
  const raw = Buffer.alloc(stride * h);
  for (let y = 0; y < h; y++) {
    const row = y * stride;
    for (let x = 0; x < w; x++) {
      const p = row + 1 + x * 3;
      const [r, g, b] = colorFn(x, y, w, h);
      raw[p] = r; raw[p + 1] = g; raw[p + 2] = b;
    }
  }
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    pngChunk('IHDR', ihdr),
    pngChunk('IDAT', zlib.deflateSync(raw, { level: 1 })),
    pngChunk('IEND', Buffer.alloc(0)),
  ]);
}

function injectExifOrientation(jpegBuf, orientation, bigEndian = false) {
  assert.equal(jpegBuf[0], 0xff);
  assert.equal(jpegBuf[1], 0xd8);
  const exif = Buffer.alloc(32);
  exif.write('Exif\0\0', 0, 'ascii');
  if (bigEndian) {
    exif.write('MM', 6, 'ascii');
    exif.writeUInt16BE(0x002a, 8);
    exif.writeUInt32BE(8, 10);
    exif.writeUInt16BE(1, 14);
    exif.writeUInt16BE(0x0112, 16);
    exif.writeUInt16BE(3, 18);
    exif.writeUInt32BE(1, 20);
    exif.writeUInt16BE(orientation, 24);
    exif.writeUInt32BE(0, 28);
  } else {
    exif.write('II', 6, 'ascii');
    exif.writeUInt16LE(0x002a, 8);
    exif.writeUInt32LE(8, 10);
    exif.writeUInt16LE(1, 14);
    exif.writeUInt16LE(0x0112, 16);
    exif.writeUInt16LE(3, 18);
    exif.writeUInt32LE(1, 20);
    exif.writeUInt16LE(orientation, 24);
    exif.writeUInt32LE(0, 28);
  }
  const app1 = Buffer.alloc(4 + exif.length);
  app1[0] = 0xff; app1[1] = 0xe1;
  app1.writeUInt16BE(exif.length + 2, 2);
  exif.copy(app1, 4);
  return Buffer.concat([jpegBuf.subarray(0, 2), app1, jpegBuf.subarray(2)]);
}

// Generate 4-quadrant JPEG (Red=TL, Green=TR, Blue=BL, Yellow=BR) for EXIF pixel-orientation verification!
const phHelperMod = new WebAssembly.Module(fs.readFileSync(path.join(wasmDir, 'photon.wasm')));
// photon is a split pair (hot + cold half): instantiate it the way codecs.ts does.
const phHelperCold = new WebAssembly.Module(fs.readFileSync(path.join(wasmDir, 'photon_cold.wasm')));
const { instantiateSplitModulesSync } = await import(pathToFileURL(path.join(ROOT, 'packages/wasmshake-plugin/split-runtime.mjs')).href);
function photonHelperExports() {
  const imports = {};
  for (const m of [phHelperMod, phHelperCold]) {
    for (const i of WebAssembly.Module.imports(m)) {
      if (i.kind === 'function' && !i.module.startsWith('__ws_')) (imports[i.module] ??= {})[i.name] = () => { throw new Error('photon panicked'); };
    }
  }
  return instantiateSplitModulesSync(phHelperMod, phHelperCold, imports).instance.exports;
}
function encodeJpegWithPhoton(rgba, w, h, q = 95) {
  const ph = photonHelperExports();
  const ptr = ph.__wbindgen_malloc(rgba.length, 1) >>> 0;
  new Uint8Array(ph.memory.buffer, ptr, rgba.length).set(rgba);
  const handle = ph.photonimage_new(ptr, rgba.length, w, h) >>> 0;
  const [optr, olen] = ph.photonimage_get_bytes_jpeg(handle, q);
  const out = Buffer.from(new Uint8Array(ph.memory.buffer, optr >>> 0, olen >>> 0));
  ph.__wbindgen_free(optr >>> 0, olen >>> 0, 1);
  ph.__wbg_photonimage_free(handle, 0);
  return out;
}
function decodePngRgbaWithPhoton(pngBuf) {
  const ph = photonHelperExports();
  const ptr = ph.__wbindgen_malloc(pngBuf.length, 1) >>> 0;
  new Uint8Array(ph.memory.buffer, ptr, pngBuf.length).set(pngBuf);
  const handle = ph.photonimage_new_from_byteslice(ptr, pngBuf.length) >>> 0;
  const w = ph.photonimage_get_width(handle) >>> 0;
  const h = ph.photonimage_get_height(handle) >>> 0;
  const [rptr, rlen] = ph.photonimage_get_raw_pixels(handle);
  const rgba = new Uint8Array(ph.memory.buffer, rptr >>> 0, rlen >>> 0).slice();
  ph.__wbindgen_free(rptr >>> 0, rlen >>> 0, 1);
  ph.__wbg_photonimage_free(handle, 0);
  return { w, h, rgba };
}

const quadRgba = new Uint8Array(64 * 48 * 4);
for (let y = 0; y < 48; y++) {
  for (let x = 0; x < 64; x++) {
    const i = (y * 64 + x) * 4;
    if (x < 32 && y < 24) { quadRgba[i] = 240; quadRgba[i + 1] = 20; quadRgba[i + 2] = 20; }       // TL = Red
    else if (x >= 32 && y < 24) { quadRgba[i] = 20; quadRgba[i + 1] = 230; quadRgba[i + 2] = 20; } // TR = Green
    else if (x < 32 && y >= 24) { quadRgba[i] = 20; quadRgba[i + 1] = 20; quadRgba[i + 2] = 240; } // BL = Blue
    else { quadRgba[i] = 240; quadRgba[i + 1] = 230; quadRgba[i + 2] = 20; }                       // BR = Yellow
    quadRgba[i + 3] = 255;
  }
}
const quadJpgBase = encodeJpegWithPhoton(quadRgba, 64, 48, 95);
const jpgExifRot6 = injectExifOrientation(quadJpgBase, 6, false); // 90° CW (II little-endian)
const jpgExifRot3 = injectExifOrientation(quadJpgBase, 3, true);  // 180° (MM big-endian)

// Generate real 4000x3000 (12 MP) JPEG + real 2048x1536 Apple `.heic` on-the-fly in `out/edge-worker-hires/`!
const hasSips = process.platform === 'darwin' && spawnSync('sips', ['--version'], { stdio: 'ignore' }).status === 0;
let jpg12mpFixture;
let heic2kFixture = null;
const jpg12mpPath = path.join(HIRES_TMP, 'photo_12mp.jpg');
const heic2kPath = path.join(HIRES_TMP, 'photo_2k.heic');

if (hasSips) {
  if (!fs.existsSync(jpg12mpPath)) {
    const p12 = path.join(HIRES_TMP, 'photo_12mp.png');
    fs.writeFileSync(p12, makeRgbPng(4000, 3000, (x, y, w, h) => [(x * 255 / w) | 0, (y * 255 / h) | 0, ((x ^ y) & 255)]));
    execFileSync('sips', ['-s', 'format', 'jpeg', '-s', 'formatOptions', '75', p12, '--out', jpg12mpPath], { stdio: 'pipe' });
  }
  jpg12mpFixture = fs.readFileSync(jpg12mpPath);
  if (!fs.existsSync(heic2kPath)) {
    const p2k = path.join(HIRES_TMP, 'photo_2k.png');
    fs.writeFileSync(p2k, makeRgbPng(2048, 1536, (x, y, w, h) => [(x * 255 / w) | 0, (y * 255 / h) | 0, (((x + y) * 127) / (w + h)) | 0]));
    execFileSync('sips', ['-s', 'format', 'heic', '-s', 'formatOptions', '55', p2k, '--out', heic2kPath], { stdio: 'pipe' });
  }
  heic2kFixture = fs.readFileSync(heic2kPath);
} else {
  // Cross-platform fallback (Linux CI): encode a real 4000x3000 (12 MP) JPEG via photon helper!
  if (!fs.existsSync(jpg12mpPath)) {
    const rgba12 = new Uint8Array(4000 * 3000 * 4);
    for (let y = 0; y < 3000; y++) {
      const g = ((y * 255) / 3000) | 0;
      for (let x = 0; x < 4000; x++) {
        const i = (y * 4000 + x) * 4;
        rgba12[i] = ((x * 255) / 4000) | 0; rgba12[i + 1] = g; rgba12[i + 2] = 96; rgba12[i + 3] = 255;
      }
    }
    fs.writeFileSync(jpg12mpPath, encodeJpegWithPhoton(rgba12, 4000, 3000, 65));
  }
  jpg12mpFixture = fs.readFileSync(jpg12mpPath);
}

// Fake pixel-bomb PNG header (10000x10000 = 100 MP > 20 MP MAX_PIXELS!)
const pixelBombPng = Buffer.from([
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
  0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x27, 0x10, // width = 10000
  0x00, 0x00, 0x27, 0x10, // height = 10000
  0x08, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
]);

// Pre-compile static WebAssembly.Module objects BEFORE locking down runtime WebAssembly.Module / compile!
const precompiledModules = Object.fromEntries(wasmFiles.map((wf) =>
  [wf.replace(/\.wasm$/, ''), new WebAssembly.Module(fs.readFileSync(path.join(wasmDir, wf)))]));

// A photon whose every function is a cold-trap stub (profile with nothing executed): the first
// call through it hits `unreachable`, exactly like a real input outside the training profile.
// The tracked full photon (the worker's fallback build), so this runs on a clean checkout.
const PHOTON_ORIG = path.join(__dirname, 'wasm/photon_full.wasm');
const PHOTON_EXPORTS = 'memory,__wbindgen_malloc,__wbindgen_realloc,__wbindgen_free,__wbg_photonimage_free,photonimage_new,photonimage_new_from_byteslice,photonimage_get_width,photonimage_get_height,photonimage_get_raw_pixels,photonimage_get_bytes,photonimage_get_bytes_jpeg';
const emptyProfilePath = path.join(DIST, 'empty_profile.json');
fs.writeFileSync(emptyProfilePath, JSON.stringify({ executed_funcs: [] }));
const WS = path.join(ROOT, 'wasmshake');
// All-cold split pair: every photon function lives in the cold half, so any call loads it.
const allColdPath = path.join(DIST, 'photon_allcold.wasm');
execFileSync(WS, ['shake', PHOTON_ORIG, '-o', allColdPath, `--exports=${PHOTON_EXPORTS}`, `--profile=${emptyProfilePath}`,
  '--on-cold=split', `--split-out=${allColdPath.replace(/\.wasm$/, '_cold.wasm')}`, '--quiet']);
precompiledModules.photon_allcold = new WebAssembly.Module(fs.readFileSync(allColdPath));
precompiledModules.photon_allcold_cold = new WebAssembly.Module(fs.readFileSync(allColdPath.replace(/\.wasm$/, '_cold.wasm')));
// All-stubs trap build: every photon export traps, like a real codec failure.
const coldTrapPath = path.join(DIST, 'photon_coldtrap.wasm');
execFileSync(WS, ['shake', PHOTON_ORIG, '-o', coldTrapPath, `--exports=${PHOTON_EXPORTS}`, `--profile=${emptyProfilePath}`, '--on-cold=trap', '--quiet']);
precompiledModules.photon_coldtrap = new WebAssembly.Module(fs.readFileSync(coldTrapPath));

globalThis.__WORKERD_COMPILED_WASM__ = precompiledModules;
const sandboxJs = bundledJs.replace(
  /import\s+([\w$]+)\s+from\s*["']\.\/wasm\/(\w+)\.wasm["'];?/g,
  (_, id, name) => `const ${id} = globalThis.__WORKERD_COMPILED_WASM__.${name};`,
);
const sandboxEntry = path.join(DIST, 'worker.workerd-sandbox.mjs');
fs.writeFileSync(sandboxEntry, sandboxJs, 'utf8');
// Independent worker instances: one whose photon is entirely cold (split), one whose photon traps.
const coldLoadSandboxEntry = path.join(DIST, 'worker.workerd-sandbox-coldload.mjs');
fs.writeFileSync(coldLoadSandboxEntry, sandboxJs
  .replace(/globalThis\.__WORKERD_COMPILED_WASM__\.photon;/, 'globalThis.__WORKERD_COMPILED_WASM__.photon_allcold;')
  .replace(/globalThis\.__WORKERD_COMPILED_WASM__\.photon_cold;/, 'globalThis.__WORKERD_COMPILED_WASM__.photon_allcold_cold;'), 'utf8');
const trapSandboxEntry = path.join(DIST, 'worker.workerd-sandbox-coldtrap.mjs');
fs.writeFileSync(trapSandboxEntry, sandboxJs.replace(
  /globalThis\.__WORKERD_COMPILED_WASM__\.photon;/, 'globalThis.__WORKERD_COMPILED_WASM__.photon_coldtrap;'), 'utf8');

// Install STRICT Cloudflare Workers `workerd` lockdown sandbox!
const trackedMemories = new Set();
const OrigModule = WebAssembly.Module;
const OrigCompile = WebAssembly.compile;
const OrigCompileStreaming = WebAssembly.compileStreaming;
const OrigInstantiateStreaming = WebAssembly.instantiateStreaming;
const OrigInstantiate = WebAssembly.instantiate;
const OrigInstance = WebAssembly.Instance;

WebAssembly.Module = new Proxy(OrigModule, {
  construct() { throw new Error('workerd violation: WebAssembly.Module() is disallowed at runtime!'); },
  apply() { throw new Error('workerd violation: WebAssembly.Module() is disallowed at runtime!'); },
});
WebAssembly.compile = () => { throw new Error('workerd violation: WebAssembly.compile() is disallowed at runtime!'); };
WebAssembly.compileStreaming = () => { throw new Error('workerd violation: WebAssembly.compileStreaming() is disallowed at runtime!'); };
WebAssembly.instantiateStreaming = () => { throw new Error('workerd violation: WebAssembly.instantiateStreaming() is disallowed at runtime!'); };

function recordInstanceMemories(inst, imports) {
  for (const v of Object.values(inst.exports || {})) {
    if (v instanceof WebAssembly.Memory) trackedMemories.add(v);
  }
  for (const mod of Object.values(imports || {})) {
    if (mod && typeof mod === 'object') {
      for (const v of Object.values(mod)) {
        if (v instanceof WebAssembly.Memory) trackedMemories.add(v);
      }
    }
  }
}

function currentLinearMemoryBytes() {
  let sum = 0;
  for (const mem of trackedMemories) sum += mem.buffer.byteLength;
  return sum;
}

WebAssembly.instantiate = async function (modOrBuf, imports) {
  if (!(modOrBuf instanceof OrigModule)) {
    throw new Error('workerd violation: WebAssembly.instantiate(ArrayBuffer) is disallowed; use static CompiledWasm WebAssembly.Module!');
  }
  const inst = await OrigInstantiate.call(WebAssembly, modOrBuf, imports);
  recordInstanceMemories(inst, imports);
  return inst;
};
WebAssembly.Instance = new Proxy(OrigInstance, {
  construct(target, args, newTarget) {
    if (!(args[0] instanceof OrigModule)) {
      throw new Error('workerd violation: new WebAssembly.Instance requires precompiled WebAssembly.Module!');
    }
    const inst = Reflect.construct(target, args, newTarget);
    recordInstanceMemories(inst, args[1]);
    return inst;
  },
});

// Mock Cloudflare Workers `caches.default` and upstream `fetch()` (with redirect responses!)
const edgeCacheStore = new Map();
globalThis.caches = {
  default: {
    async match(req) {
      const key = typeof req === 'string' ? req : req.url;
      const stored = edgeCacheStore.get(key);
      if (!stored) return undefined;
      return new Response(new Uint8Array(stored.body), { status: stored.status, headers: new Headers(stored.headers) });
    },
    async put(req, res) {
      const key = typeof req === 'string' ? req : req.url;
      const body = new Uint8Array(await res.arrayBuffer());
      edgeCacheStore.set(key, { status: res.status, headers: [...res.headers.entries()], body });
    },
  },
};

const upstreamFixtures = new Map([
  ['https://cdn.example.com/photo.png', { bytes: pngFixture, type: 'image/png' }],
  ['https://cdn.example.com/photo.jpg', { bytes: jpgFixture, type: 'image/jpeg' }],
  ['https://cdn.example.com/photo.webp', { bytes: webpFixture, type: 'image/webp' }],
  ['https://cdn.example.com/apple.heic', { bytes: heicFixture, type: 'image/heic' }],
  ['https://cdn.example.com/photo_12mp.jpg', { bytes: jpg12mpFixture, type: 'image/jpeg' }],
  ['https://cdn.example.com/exif_rot6.jpg', { bytes: jpgExifRot6, type: 'image/jpeg' }],
  ['https://cdn.example.com/exif_rot3.jpg', { bytes: jpgExifRot3, type: 'image/jpeg' }],
  ['https://cdn.example.com/pixel_bomb.png', { bytes: pixelBombPng, type: 'image/png' }],
  ['https://images.unsplash.com/ok.png', { bytes: pngFixture, type: 'image/png' }],
]);
if (heic2kFixture !== null) {
  upstreamFixtures.set('https://cdn.example.com/photo_2k.heic', { bytes: heic2kFixture, type: 'image/heic' });
}

let upstreamFetchCount = 0;
globalThis.fetch = async (input, init) => {
  const url = typeof input === 'string' ? input : input.url;
  upstreamFetchCount += 1;
  // Redirect SSRF test endpoints!
  if (url === 'https://cdn.example.com/redir-imds') {
    assert.equal(init?.redirect, 'manual', 'Worker MUST use redirect: manual!');
    return new Response(null, { status: 302, headers: { location: 'http://169.254.169.254/latest/meta-data' } });
  }
  if (url === 'https://cdn.example.com/redir-ok') {
    assert.equal(init?.redirect, 'manual', 'Worker MUST use redirect: manual!');
    return new Response(null, { status: 302, headers: { location: 'https://images.unsplash.com/ok.png' } });
  }
  if (url === 'https://cdn.example.com/redir-loop') {
    return new Response(null, { status: 302, headers: { location: '/redir-loop' } });
  }
  if (url === 'https://cdn.example.com/too-large.bin') {
    return new Response(new Uint8Array(16), { status: 200, headers: { 'content-length': String(20 * 1024 * 1024) } });
  }
  const hit = upstreamFixtures.get(url);
  if (!hit) return new Response('Not Found', { status: 404 });
  return new Response(new Uint8Array(hit.bytes), { status: 200, headers: { 'content-type': hit.type } });
};

function parseWebpDimensions(buf) {
  assert.equal(Buffer.from(buf.subarray(0, 4)).toString('ascii'), 'RIFF', 'Missing RIFF header');
  assert.equal(Buffer.from(buf.subarray(8, 12)).toString('ascii'), 'WEBP', 'Missing WEBP signature');
  const fourcc = Buffer.from(buf.subarray(12, 16)).toString('ascii');
  if (fourcc === 'VP8 ') {
    assert.equal(buf[23], 0x9d); assert.equal(buf[24], 0x01); assert.equal(buf[25], 0x2a);
    return { width: (buf[26] | (buf[27] << 8)) & 0x3fff, height: (buf[28] | (buf[29] << 8)) & 0x3fff, fourcc };
  }
  if (fourcc === 'VP8X') {
    return { width: 1 + (buf[24] | (buf[25] << 8) | (buf[26] << 16)), height: 1 + (buf[27] | (buf[28] << 8) | (buf[29] << 16)), fourcc };
  }
  if (fourcc === 'VP8L') {
    const bits = buf[21] | (buf[22] << 8) | (buf[23] << 16) | (buf[24] << 24);
    return { width: (bits & 0x3fff) + 1, height: ((bits >> 14) & 0x3fff) + 1, fourcc };
  }
  throw new Error(`Unexpected WebP chunk: ${fourcc}`);
}

function parsePngDimensions(buf) {
  assert.deepEqual([...buf.subarray(0, 8)], [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], 'Invalid PNG magic');
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  return { width: dv.getUint32(16, false), height: dv.getUint32(20, false) };
}

function assertValidAvif(buf) {
  assert.ok(buf.length > 64, `AVIF output too small: ${buf.length} B`);
  assert.equal(Buffer.from(buf.subarray(4, 8)).toString('ascii'), 'ftyp', 'Missing ISO BMFF ftyp box in AVIF');
  const brand = Buffer.from(buf.subarray(8, 12)).toString('ascii');
  assert.ok(brand === 'avif' || brand === 'avis' || brand === 'mif1', `Unexpected AVIF ftyp brand: ${brand}`);
}

const thumbhashOut = path.join(DIST, 'thumbhash.mjs');
await esbuild.build({
  entryPoints: [path.join(__dirname, 'thumbhash.ts')],
  outfile: thumbhashOut,
  bundle: false,
  format: 'esm',
  target: 'es2022',
});
const { base64ToBytes, thumbHashToRGBA, thumbHashToApproximateAspectRatio } = await import(pathToFileURL(thumbhashOut).href);

// Import & execute the bundled Worker inside the strict workerd lockdown sandbox!
const workerMod = await import(pathToFileURL(sandboxEntry).href);
const worker = workerMod.default;
const signImagePath = workerMod.signImagePath;
const env = { ALLOWED_REMOTE_DOMAINS: 'cdn.example.com,images.unsplash.com' };
const pendingWaitUntil = [];
const ctx = { waitUntil(p) { pendingWaitUntil.push(p); } };

try {
  // Test 0: /healthz
  {
    const res = await worker.fetch(new Request('https://img.edge.test/healthz'), env, ctx);
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.ok, true);
    assert.equal(body.version, '0.10.0');
    assert.deepEqual(body.inputs, ['png', 'jpeg', 'webp', 'heic']);
    assert.deepEqual(body.outputs, ['avif', 'webp', 'png', 'jpeg']);
    console.log('[PASS] GET /healthz -> 200 OK (v0.10.0, inputs=png/jpeg/webp/heic, outputs=avif/webp/png/jpeg)');
  }

  // Test 1: PNG -> resized 32x24 WebP + X-ThumbHash + caches.default HIT
  {
    const res = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/photo.png?width=32&quality=80&thumbhash=1', {
        headers: { accept: 'image/webp,*/*' },
      }),
      env,
      ctx,
    );
    await Promise.all(pendingWaitUntil.splice(0));
    assert.equal(res.status, 200);
    assert.equal(res.headers.get('content-type'), 'image/webp');
    assert.equal(res.headers.get('x-image-width'), '32');
    assert.equal(res.headers.get('x-image-height'), '24');
    const thB64 = res.headers.get('x-thumbhash');
    assert.ok(thB64 && thB64.length >= 20);
    const thBytes = base64ToBytes(thB64);
    const decodedTh = thumbHashToRGBA(thBytes);
    assert.ok(Math.abs(thumbHashToApproximateAspectRatio(thBytes) - 32 / 24) < 0.25);
    const out = new Uint8Array(await res.arrayBuffer());
    const dims = parseWebpDimensions(out);
    assert.equal(dims.width, 32);
    assert.equal(dims.height, 24);

    const before = upstreamFetchCount;
    const hitRes = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/photo.png?width=32&quality=80&thumbhash=1', {
        headers: { accept: 'image/webp,*/*' },
      }),
      env,
      ctx,
    );
    assert.equal(hitRes.status, 200);
    assert.equal(hitRes.headers.get('x-cache'), 'HIT');
    assert.equal(upstreamFetchCount, before);
    console.log(`[PASS] PNG -> WebP (32x24, ${out.length} B) + ThumbHash (${decodedTh.w}x${decodedTh.h}) + caches.default HIT`);
  }

  // Test 2: AVIF Output (`?format=avif` AND `Accept: image/avif,image/webp`)!
  {
    const resExplicit = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/photo.png?width=32&quality=70&format=avif'),
      env,
      ctx,
    );
    assert.equal(resExplicit.status, 200);
    assert.equal(resExplicit.headers.get('content-type'), 'image/avif');
    assert.equal(resExplicit.headers.get('x-image-width'), '32');
    assert.equal(resExplicit.headers.get('x-image-height'), '24');
    const avifBuf = new Uint8Array(await resExplicit.arrayBuffer());
    assertValidAvif(avifBuf);

    const resNeg = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/photo.jpg?width=32&quality=70', {
        headers: { accept: 'image/avif,image/webp,*/*' },
      }),
      env,
      ctx,
    );
    assert.equal(resNeg.status, 200);
    assert.equal(resNeg.headers.get('content-type'), 'image/avif');
    const avifNegBuf = new Uint8Array(await resNeg.arrayBuffer());
    assertValidAvif(avifNegBuf);
    console.log(`[PASS] AVIF output live (?format=avif: ${avifBuf.length} B | Accept: image/avif: ${avifNegBuf.length} B)`);
  }

  // Test 3: WebP INPUT & Apple `.heic` INPUT -> PNG / WebP
  {
    const resWebpToPng = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/photo.webp?width=32&format=png'),
      env,
      ctx,
    );
    assert.equal(resWebpToPng.status, 200);
    const pDims = parsePngDimensions(new Uint8Array(await resWebpToPng.arrayBuffer()));
    assert.equal(pDims.width, 32); assert.equal(pDims.height, 24);

    const resHeic = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/apple.heic?width=32&quality=80&format=webp&thumbhash=1'),
      env,
      ctx,
    );
    assert.equal(resHeic.status, 200);
    const wDims = parseWebpDimensions(new Uint8Array(await resHeic.arrayBuffer()));
    assert.equal(wDims.width, 32); assert.equal(wDims.height, 24);
    console.log('[PASS] WebP -> PNG (32x24) & Apple .heic -> WebP (32x24) verified');
  }

  // Test 4 (Item 4): EXIF Orientation Auto-Rotate (Orientation=6 LE 'II' 90° CW + Orientation=3 BE 'MM' 180°)!
  {
    // Orientation 6 (90° CW): 64x48 -> 48x64! TL red moves to TR (47, 0); TR green moves to BR (47, 63)!
    const res6 = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/exif_rot6.jpg?format=png'),
      env,
      ctx,
    );
    assert.equal(res6.status, 200);
    assert.equal(res6.headers.get('x-image-width'), '48');
    assert.equal(res6.headers.get('x-image-height'), '64');
    assert.equal(res6.headers.get('x-original-width'), '48');
    assert.equal(res6.headers.get('x-original-height'), '64');
    const png6 = new Uint8Array(await res6.arrayBuffer());
    const dec6 = decodePngRgbaWithPhoton(png6);
    assert.equal(dec6.w, 48); assert.equal(dec6.h, 64);
    // Check top-right quadrant pixel (40, 8) is RED (original TL) and top-left (8, 8) is BLUE (original BL)!
    const px = (d, x, y) => {
      const i = (y * d.w + x) * 4;
      return [d.rgba[i], d.rgba[i + 1], d.rgba[i + 2]];
    };
    const tr6 = px(dec6, 40, 8);
    const tl6 = px(dec6, 8, 8);
    const br6 = px(dec6, 40, 56);
    assert.ok(tr6[0] > 180 && tr6[1] < 80 && tr6[2] < 80, `Orientation=6 TR should be RED, got ${tr6}`);
    assert.ok(tl6[2] > 180 && tl6[0] < 80 && tl6[1] < 80, `Orientation=6 TL should be BLUE, got ${tl6}`);
    assert.ok(br6[1] > 180 && br6[0] < 80 && br6[2] < 80, `Orientation=6 BR should be GREEN, got ${br6}`);

    // Orientation 3 (180°, big-endian 'MM'): 64x48 -> 64x48! Original TL red moves to BR (56, 40); BR yellow moves to TL (8, 8)!
    const res3 = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/exif_rot3.jpg?format=png'),
      env,
      ctx,
    );
    assert.equal(res3.status, 200);
    assert.equal(res3.headers.get('x-image-width'), '64');
    assert.equal(res3.headers.get('x-image-height'), '48');
    const dec3 = decodePngRgbaWithPhoton(new Uint8Array(await res3.arrayBuffer()));
    const tl3 = px(dec3, 8, 8);
    const br3 = px(dec3, 56, 40);
    assert.ok(tl3[0] > 180 && tl3[1] > 180 && tl3[2] < 80, `Orientation=3 TL should be YELLOW, got ${tl3}`);
    assert.ok(br3[0] > 180 && br3[1] < 80 && br3[2] < 80, `Orientation=3 BR should be RED, got ${br3}`);
    console.log('[PASS] EXIF Orientation auto-rotate: Orient=6 (LE II, 64x48->48x64 90° CW) & Orient=3 (BE MM, 180°) exact pixels verified!');
  }

  // Test 5 (Item 4): `height` + `fit=cover|contain|scale-down` Center-Cropping!
  {
    const resCover = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/photo.png?width=32&height=32&fit=cover&format=png'),
      env,
      ctx,
    );
    assert.equal(resCover.status, 200);
    const dCover = parsePngDimensions(new Uint8Array(await resCover.arrayBuffer()));
    assert.equal(dCover.width, 32); assert.equal(dCover.height, 32);

    const resContain = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/photo.png?width=32&height=32&fit=contain&format=png'),
      env,
      ctx,
    );
    assert.equal(resContain.status, 200);
    const dContain = parsePngDimensions(new Uint8Array(await resContain.arrayBuffer()));
    assert.equal(dContain.width, 32); assert.equal(dContain.height, 24);

    const resScaleDown = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/photo.png?width=128&height=128&fit=scale-down&format=png'),
      env,
      ctx,
    );
    assert.equal(resScaleDown.status, 200);
    const dScaleDown = parsePngDimensions(new Uint8Array(await resScaleDown.arrayBuffer()));
    assert.equal(dScaleDown.width, 64); assert.equal(dScaleDown.height, 48);
    console.log('[PASS] fit modes verified on 64x48: fit=cover -> 32x32, fit=contain -> 32x24, fit=scale-down(128x128) -> 64x48');
  }

  // Test 6 (Item 3): Redirect-Hop SSRF Re-Validation + Direct SSRF Guards!
  {
    for (const blockedUrl of [
      'https://img.edge.test/image/https://evil.internal/secret.png?width=32',
      'https://img.edge.test/image/http://169.254.169.254/latest/meta-data',
      'https://img.edge.test/image/https://127.0.0.1/admin.png?width=32',
      'https://img.edge.test/image/https://untrusted.attacker.com/x.png?width=32',
      // Redirect SSRF: allowed host -> 302 IMDS!
      'https://img.edge.test/image/https://cdn.example.com/redir-imds?width=32',
    ]) {
      const res = await worker.fetch(new Request(blockedUrl), env, ctx);
      assert.equal(res.status, 403, `Expected 403 for ${blockedUrl}, got ${res.status}`);
    }

    // Allowed host -> 302 allowed host (images.unsplash.com) -> 200 OK!
    const resRedirOk = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/redir-ok?width=32&format=png'),
      env,
      ctx,
    );
    assert.equal(resRedirOk.status, 200, `Expected 200 for allowed redirect hop, got ${resRedirOk.status}`);

    // Redirect loop (> 5 hops) -> 502 Bad Gateway!
    const resLoop = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/redir-loop?width=32'),
      env,
      ctx,
    );
    assert.equal(resLoop.status, 502, `Expected 502 for redirect loop, got ${resLoop.status}`);
    console.log('[PASS] Redirect-hop SSRF guard: 302->169.254.169.254 = 403, 302->images.unsplash.com = 200, loop(>5 hops) = 502');
  }

  // Test 7 (Item 4): Optional HMAC-SHA256 Signed URL Verification (`env.SIGNING_SECRET`)!
  {
    const signedEnv = { ...env, SIGNING_SECRET: 'super-secret-edge-hmac-key-2026' };
    const u = new URL('https://img.edge.test/image/https://cdn.example.com/photo.png?width=32&quality=80&format=png');
    const validSig = await signImagePath(u.pathname, u.searchParams, signedEnv.SIGNING_SECRET);
    u.searchParams.set('sig', validSig);

    const resOk = await worker.fetch(new Request(u.toString()), signedEnv, ctx);
    assert.equal(resOk.status, 200, `Expected 200 with valid HMAC sig, got ${resOk.status}`);

    // Tampered width (`32` -> `64`) with original sig -> 401!
    const uTampered = new URL(u.toString());
    uTampered.searchParams.set('width', '64');
    const resTampered = await worker.fetch(new Request(uTampered.toString()), signedEnv, ctx);
    assert.equal(resTampered.status, 401, `Expected 401 on tampered width, got ${resTampered.status}`);

    // Missing sig -> 401!
    const uUnsigned = new URL('https://img.edge.test/image/https://cdn.example.com/photo.png?width=32&format=png');
    const resUnsigned = await worker.fetch(new Request(uUnsigned.toString()), signedEnv, ctx);
    assert.equal(resUnsigned.status, 401, `Expected 401 on missing sig, got ${resUnsigned.status}`);

    console.log(`[PASS] HMAC-SHA256 signed URLs (crypto.subtle): valid sig=200 (${validSig.slice(0, 12)}...), tampered/missing=401`);
  }

  // Test 8 (Item 2): `413 Payload Too Large` DoS Guards (`MAX_INPUT_BYTES` & `MAX_PIXELS`)!
  {
    const resTooBig = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/too-large.bin?width=32'),
      env,
      ctx,
    );
    assert.equal(resTooBig.status, 413, `Expected 413 for >15 MiB input, got ${resTooBig.status}`);

    const resBomb = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/pixel_bomb.png?width=32'),
      env,
      ctx,
    );
    assert.equal(resBomb.status, 413, `Expected 413 for 100 MP pixel-bomb PNG, got ${resBomb.status}`);
    console.log('[PASS] DoS/OOM safety guards: >15 MiB input -> 413, 100 MP pixel bomb -> 413');
  }

  // Test 9 (Item 2): Real 4000x3000 (12 MP) JPEG + 2048x1536 Tiled Apple `.heic` High-Res Stress Test!
  {
    const t0 = performance.now();
    const res12mp = await worker.fetch(
      new Request('https://img.edge.test/image/https://cdn.example.com/photo_12mp.jpg?width=800&quality=80&thumbhash=1', {
        headers: { accept: 'image/webp' },
      }),
      env,
      ctx,
    );
    const ms12mp = performance.now() - t0;
    assert.equal(res12mp.status, 200);
    assert.equal(res12mp.headers.get('content-type'), 'image/webp');
    assert.equal(res12mp.headers.get('x-image-width'), '800');
    assert.equal(res12mp.headers.get('x-image-height'), '600');
    assert.equal(res12mp.headers.get('x-original-width'), '4000');
    assert.equal(res12mp.headers.get('x-original-height'), '3000');
    const th12 = res12mp.headers.get('x-thumbhash');
    assert.ok(th12 && th12.length >= 20);
    const decTh12 = thumbHashToRGBA(base64ToBytes(th12));
    assert.ok(decTh12.w > 0 && decTh12.h > 0);
    const out12 = new Uint8Array(await res12mp.arrayBuffer());
    const dims12 = parseWebpDimensions(out12);
    assert.equal(dims12.width, 800); assert.equal(dims12.height, 600);
    const mem12MiB = currentLinearMemoryBytes() / (1024 * 1024);
    console.log(`[PASS] 12 MP JPEG (4000x3000, ${(jpg12mpFixture.length / 1024).toFixed(1)} KiB) -> 800x600 WebP (${(out12.length / 1024).toFixed(1)} KiB) in ${ms12mp.toFixed(1)} ms | ThumbHash="${th12}" | linear RAM: ${mem12MiB.toFixed(2)} MiB`);

    if (heic2kFixture !== null) {
      const t1 = performance.now();
      const res2kHeic = await worker.fetch(
        new Request('https://img.edge.test/image/https://cdn.example.com/photo_2k.heic?width=800&quality=80&thumbhash=1', {
          headers: { accept: 'image/webp' },
        }),
        env,
        ctx,
      );
      const ms2k = performance.now() - t1;
      assert.equal(res2kHeic.status, 200);
      assert.equal(res2kHeic.headers.get('content-type'), 'image/webp');
      assert.equal(res2kHeic.headers.get('x-image-width'), '800');
      assert.equal(res2kHeic.headers.get('x-image-height'), '600');
      assert.equal(res2kHeic.headers.get('x-original-width'), '2048');
      assert.equal(res2kHeic.headers.get('x-original-height'), '1536');
      const th2k = res2kHeic.headers.get('x-thumbhash');
      assert.ok(th2k && th2k.length >= 20);
      const decTh2k = thumbHashToRGBA(base64ToBytes(th2k));
      assert.ok(decTh2k.w > 0 && decTh2k.h > 0);
      const out2k = new Uint8Array(await res2kHeic.arrayBuffer());
      const dims2k = parseWebpDimensions(out2k);
      assert.equal(dims2k.width, 800); assert.equal(dims2k.height, 600);
      const mem2kMiB = currentLinearMemoryBytes() / (1024 * 1024);
      console.log(`[PASS] 2048x1536 Tiled Apple .heic (${(heic2kFixture.length / 1024).toFixed(1)} KiB) -> 800x600 WebP (${(out2k.length / 1024).toFixed(1)} KiB) in ${ms2k.toFixed(1)} ms | ThumbHash="${th2k}" | linear RAM: ${mem2kMiB.toFixed(2)} MiB`);
    }
  }

  // Test 10: Peak Wasm Linear Memory Budget (< 128 MiB Cloudflare Workers cap!)
  const peakLinearMemBytes = currentLinearMemoryBytes();
  const peakMiB = peakLinearMemBytes / (1024 * 1024);
  const CF_RAM_CAP_BYTES = 128 * 1024 * 1024;
  assert.ok(peakLinearMemBytes < CF_RAM_CAP_BYTES, `Peak Wasm linear memory ${peakMiB.toFixed(2)} MiB exceeds 128 MiB cap!`);
  // Test 11: split cold load. Photon is entirely in its cold half: the first call loads it,
  // the worker logs wasmshake.cold_load, and the image is still correct.
  {
    const coldWorker = (await import(pathToFileURL(coldLoadSandboxEntry).href)).default;
    const logged = [];
    const origError = console.error;
    console.error = (msg) => logged.push(String(msg));
    let r;
    try {
      r = await coldWorker.fetch(new Request('https://img.edge.test/image/https://cdn.example.com/photo.png?width=20&format=png&v=cold'), env, ctx);
      await Promise.all(pendingWaitUntil.splice(0));
    } finally {
      console.error = origError;
    }
    assert.equal(r.status, 200);
    assert.equal(r.headers.get('x-image-width'), '20');
    assert.ok(logged.some((l) => l.includes('wasmshake.cold_load') && l.includes('"codec":"photon"')), 'cold load was not logged');
    console.log(`[PASS] Split cold load: all-cold photon loaded its cold half on first use, logged wasmshake.cold_load, correct 20px PNG`);
  }

  // Test 12: a real trap. Default: serve the original image uncached; WASMSHAKE_ON_TRAP=error: 500.
  {
    const trapWorker = (await import(pathToFileURL(trapSandboxEntry).href)).default;
    const origError = console.error;
    console.error = () => {};
    let r0, r1;
    try {
      r0 = await trapWorker.fetch(new Request('https://img.edge.test/image/https://cdn.example.com/photo.png?width=24&format=png&v=t0'),
        { ...env, WASMSHAKE_ON_TRAP: 'error' }, ctx);
      r1 = await trapWorker.fetch(new Request('https://img.edge.test/image/https://cdn.example.com/photo.png?width=24&format=png&v=t1'), env, ctx);
      await Promise.all(pendingWaitUntil.splice(0));
    } finally {
      console.error = origError;
    }
    assert.equal(r0.status, 500, 'WASMSHAKE_ON_TRAP=error did not fail hard');
    assert.equal(r0.headers.get('cache-control'), 'no-store');
    assert.equal(r1.status, 200);
    assert.equal(r1.headers.get('x-wasmshake-fallback'), 'original');
    assert.equal(r1.headers.get('cache-control'), 'no-store');
    assert.equal(r1.headers.get('content-type'), 'image/png');
    console.log('[PASS] Real trap: WASMSHAKE_ON_TRAP=error -> 500 no-store; default -> original image, uncached, x-wasmshake-fallback: original');
  }

  console.log(`[PASS] Peak Wasm linear memory across ALL 5 codecs (after 12 MP JPEG + 2K HEIC + AVIF + WebP + PNG): ${peakMiB.toFixed(2)} MiB / 128.00 MiB (${trackedMemories.size} memories)`);
} finally {
  WebAssembly.Module = OrigModule;
  WebAssembly.compile = OrigCompile;
  WebAssembly.compileStreaming = OrigCompileStreaming;
  WebAssembly.instantiateStreaming = OrigInstantiateStreaming;
  WebAssembly.instantiate = OrigInstantiate;
  WebAssembly.Instance = OrigInstance;
}

console.log('\n=== EDGE IMAGE TRANSFORM WORKER (v0.10.0) VERIFICATION: 100% PASS ===');
