#!/usr/bin/env node
// End-to-End Verification for Drop-In Cloudflare Workers Free-Tier `next-image-transformation`
// (`examples/edge-image-transform/`):
//   1. Runs `build_codecs.mjs` (shakes photon + webp_enc + libheif with WasmShake v0.9)
//   2. Verifies strict TypeScript (`tsc --noEmit --strict --noUncheckedIndexedAccess --exactOptionalPropertyTypes`)
//   3. Bundles `worker.ts` with `esbuild` targeting Cloudflare Workers (`platform: 'neutral'`,
//      `conditions: ['workerd', 'worker']`, keeping `.wasm` as external CompiledWasm imports)
//      and asserts ZERO Node built-in imports & ZERO runtime WebAssembly.compile!
//   4. Executes the bundled Worker inside a strict `workerd`-faithful sandbox that BLOCKS
//      `WebAssembly.compile` and `WebAssembly.instantiate(ArrayBuffer)` so ONLY static
//      precompiled `WebAssembly.Module` imports succeed!
//   5. Verifies real PNG, real JPEG, real WebP, and real Apple `.heic` -> resized WebP/PNG/JPEG,
//      `X-Image-Width/Height`, `X-Original-Width/Height`, `X-ThumbHash` (decoded back to RGBA!),
//      `?meta=1` JSON, `caches.default` HIT, `403` SSRF/allowlist blocks,
//      AND asserts Cloudflare Free-Tier gzipped cap (< 1,024 KiB) + RAM cap (< 128 MiB)!

import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { brotliCompressSync, constants as zconst, gzipSync } from 'node:zlib';

import * as esbuild from '../ts-e2e/node_modules/esbuild/lib/main.js';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '../..');
const DIST = path.join(ROOT, 'out/edge-worker-dist');
fs.mkdirSync(DIST, { recursive: true });

// Step 1: Ensure shaken codecs & workerd vendor glue are built fresh.
if (
  !fs.existsSync(path.join(__dirname, 'wasm/photon.wasm')) ||
  !fs.existsSync(path.join(__dirname, 'wasm/webp_enc.wasm')) ||
  !fs.existsSync(path.join(__dirname, 'wasm/libheif.wasm')) ||
  !fs.existsSync(path.join(__dirname, 'vendor/webp_enc.mjs')) ||
  !fs.existsSync(path.join(__dirname, 'vendor/libheif.mjs'))
) {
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
// Assert ZERO Node built-in imports & ZERO runtime WebAssembly.compile!
for (const forbidden of [
  /\bfrom\s*["']node:/,
  /\bfrom\s*["'](fs|path|crypto|os|url|http|https|stream|buffer|util|zlib|child_process)["']/,
  /\brequire\s*\(\s*["'](fs|path|crypto|node:)/,
  /\bWebAssembly\.compile\b/,
  /\bWebAssembly\.compileStreaming\b/,
]) {
  assert.equal(forbidden.test(bundledJs), false, `Forbidden non-workerd pattern in bundle: ${forbidden}`);
}
console.log(`[PASS] esbuild Cloudflare Workers bundle clean (0 Node built-ins, 0 WebAssembly.compile): ${bundledJs.length} B raw`);

// Copy shaken .wasm files alongside bundle and measure exact Cloudflare Workers Free-Tier gzipped budget!
const wasmDir = path.join(DIST, 'wasm');
fs.mkdirSync(wasmDir, { recursive: true });
const wasmFiles = ['photon.wasm', 'webp_enc.wasm', 'libheif.wasm'];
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

const CF_FREE_CAP_BYTES = 1024 * 1024; // 1,024 KiB = 1 MiB Cloudflare Workers Free-Tier gzipped cap
console.log('\n--- Cloudflare Workers Bundle Size Breakdown ---');
for (const row of sizeBreakdown) {
  console.log(`  ${row.file.padEnd(32)} ${(row.raw / 1024).toFixed(1).padStart(7)} KiB raw | ${(row.gz / 1024).toFixed(1).padStart(7)} KiB gz | ${(row.br / 1024).toFixed(1).padStart(7)} KiB br`);
}
console.log(`  ${'TOTAL DEPLOYABLE WORKER'.padEnd(32)} ${(totalRaw / 1024).toFixed(1).padStart(7)} KiB raw | ${(totalGz / 1024).toFixed(1).padStart(7)} KiB gz | ${(totalBr / 1024).toFixed(1).padStart(7)} KiB br`);
console.log(`  Cloudflare Free-Tier Cap:        ${(totalGz / 1024).toFixed(1)} KiB / 1024.0 KiB (${((100 * totalGz) / CF_FREE_CAP_BYTES).toFixed(1)}% used, ${(1024 - totalGz / 1024).toFixed(1)} KiB headroom!)`);
assert.ok(totalGz < CF_FREE_CAP_BYTES, `Bundle exceeds 1 MiB Cloudflare Free-Tier cap: ${totalGz} B`);
console.log('[PASS] Cloudflare Workers Free-Tier < 1,024 KiB gzipped budget verified!');

// Step 4: Load real PNG, JPEG, WebP, and Apple `.heic` fixtures!
const fixturesDir = fs.existsSync(path.join(__dirname, 'fixtures/sample.heic'))
  ? path.join(__dirname, 'fixtures')
  : path.join(ROOT, 'out/edge-image-build');
const pngFixture = fs.readFileSync(path.join(fixturesDir, 'sample.png'));
const jpgFixture = fs.readFileSync(path.join(fixturesDir, 'sample.jpg'));
const webpFixture = fs.readFileSync(path.join(fixturesDir, 'sample.webp'));
const heicFixture = fs.readFileSync(path.join(fixturesDir, 'sample.heic'));

// Pre-compile static WebAssembly.Module objects BEFORE locking down runtime WebAssembly.compile!
const precompiledModules = {
  photon: new WebAssembly.Module(fs.readFileSync(path.join(wasmDir, 'photon.wasm'))),
  webp_enc: new WebAssembly.Module(fs.readFileSync(path.join(wasmDir, 'webp_enc.wasm'))),
  libheif: new WebAssembly.Module(fs.readFileSync(path.join(wasmDir, 'libheif.wasm'))),
};

// Rewrite the static `.wasm` imports in a sandbox copy of `worker.mjs` so Node ESM can load the
// precompiled `WebAssembly.Module` objects exactly like workerd's `CompiledWasm` rule!
globalThis.__WORKERD_COMPILED_WASM__ = precompiledModules;
const sandboxJs = bundledJs
  .replace(/import\s+(\w+)\s+from\s*["']\.\/wasm\/photon\.wasm["'];?/g, 'const $1 = globalThis.__WORKERD_COMPILED_WASM__.photon;')
  .replace(/import\s+(\w+)\s+from\s*["']\.\/wasm\/webp_enc\.wasm["'];?/g, 'const $1 = globalThis.__WORKERD_COMPILED_WASM__.webp_enc;')
  .replace(/import\s+(\w+)\s+from\s*["']\.\/wasm\/libheif\.wasm["'];?/g, 'const $1 = globalThis.__WORKERD_COMPILED_WASM__.libheif;');
const sandboxEntry = path.join(DIST, 'worker.workerd-sandbox.mjs');
fs.writeFileSync(sandboxEntry, sandboxJs, 'utf8');

// Install STRICT Cloudflare Workers `workerd` sandbox:
//   - BLOCK WebAssembly.compile / compileStreaming / instantiateStreaming
//   - BLOCK WebAssembly.instantiate(ArrayBuffer | TypedArray) -> ONLY precompiled WebAssembly.Module allowed!
//   - Track every instantiated WebAssembly.Memory so we measure EXACT peak linear RAM!
const trackedMemories = new Set();
const OrigCompile = WebAssembly.compile;
const OrigInstantiate = WebAssembly.instantiate;
const OrigInstance = WebAssembly.Instance;

WebAssembly.compile = () => {
  throw new Error('workerd violation: WebAssembly.compile() is disallowed at runtime!');
};
WebAssembly.compileStreaming = () => {
  throw new Error('workerd violation: WebAssembly.compileStreaming() is disallowed at runtime!');
};
WebAssembly.instantiateStreaming = () => {
  throw new Error('workerd violation: WebAssembly.instantiateStreaming() is disallowed at runtime!');
};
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

WebAssembly.instantiate = async function (modOrBuf, imports) {
  if (!(modOrBuf instanceof WebAssembly.Module)) {
    throw new Error('workerd violation: WebAssembly.instantiate(ArrayBuffer) is disallowed; use static CompiledWasm WebAssembly.Module!');
  }
  const inst = await OrigInstantiate.call(WebAssembly, modOrBuf, imports);
  recordInstanceMemories(inst, imports);
  return inst;
};
WebAssembly.Instance = new Proxy(OrigInstance, {
  construct(target, args, newTarget) {
    if (!(args[0] instanceof WebAssembly.Module)) {
      throw new Error('workerd violation: new WebAssembly.Instance requires precompiled WebAssembly.Module!');
    }
    const inst = Reflect.construct(target, args, newTarget);
    recordInstanceMemories(inst, args[1]);
    return inst;
  },
});

// Mock Cloudflare Workers `caches.default` and upstream `fetch()`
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
]);
let upstreamFetchCount = 0;
globalThis.fetch = async (input) => {
  const url = typeof input === 'string' ? input : input.url;
  upstreamFetchCount += 1;
  const hit = upstreamFixtures.get(url);
  if (!hit) return new Response('Not Found', { status: 404 });
  return new Response(new Uint8Array(hit.bytes), { status: 200, headers: { 'content-type': hit.type } });
};

// Helpers to parse real WebP & PNG dimensions directly from binary output bytes!
function parseWebpDimensions(buf) {
  assert.equal(Buffer.from(buf.subarray(0, 4)).toString('ascii'), 'RIFF', 'Missing RIFF header');
  assert.equal(Buffer.from(buf.subarray(8, 12)).toString('ascii'), 'WEBP', 'Missing WEBP signature');
  const fourcc = Buffer.from(buf.subarray(12, 16)).toString('ascii');
  if (fourcc === 'VP8 ') {
    // Lossy VP8 bitstream frame header starts at offset 20 + 3 (frame tag) + 3 (start code 9D 01 2A)
    assert.equal(buf[23], 0x9d);
    assert.equal(buf[24], 0x01);
    assert.equal(buf[25], 0x2a);
    const w = (buf[26] | (buf[27] << 8)) & 0x3fff;
    const h = (buf[28] | (buf[29] << 8)) & 0x3fff;
    return { width: w, height: h, fourcc };
  }
  if (fourcc === 'VP8X') {
    const w = 1 + (buf[24] | (buf[25] << 8) | (buf[26] << 16));
    const h = 1 + (buf[27] | (buf[28] << 8) | (buf[29] << 16));
    return { width: w, height: h, fourcc };
  }
  if (fourcc === 'VP8L') {
    const bits = buf[21] | (buf[22] << 8) | (buf[23] << 16) | (buf[24] << 24);
    const w = (bits & 0x3fff) + 1;
    const h = ((bits >> 14) & 0x3fff) + 1;
    return { width: w, height: h, fourcc };
  }
  throw new Error(`Unexpected WebP chunk: ${fourcc}`);
}

function parsePngDimensions(buf) {
  assert.deepEqual([...buf.subarray(0, 8)], [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a], 'Invalid PNG magic');
  const dv = new DataView(buf.buffer, buf.byteOffset, buf.byteLength);
  return { width: dv.getUint32(16, false), height: dv.getUint32(20, false) };
}

// Import thumbhash decoder via esbuild-transpiled helper to verify X-ThumbHash roundtrip!
const thumbhashOut = path.join(DIST, 'thumbhash.mjs');
await esbuild.build({
  entryPoints: [path.join(__dirname, 'thumbhash.ts')],
  outfile: thumbhashOut,
  bundle: false,
  format: 'esm',
  target: 'es2022',
});
const { base64ToBytes, thumbHashToRGBA, thumbHashToApproximateAspectRatio } = await import(pathToFileURL(thumbhashOut).href);

// Import & execute the bundled Worker inside the strict workerd sandbox!
const workerMod = await import(pathToFileURL(sandboxEntry).href);
const worker = workerMod.default;
const env = { ALLOWED_REMOTE_DOMAINS: 'cdn.example.com' };
const pendingWaitUntil = [];
const ctx = { waitUntil(p) { pendingWaitUntil.push(p); } };

// Test 0: /healthz
{
  const res = await worker.fetch(new Request('https://img.edge.test/healthz'), env, ctx);
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.equal(body.ok, true);
  assert.deepEqual(body.inputs, ['png', 'jpeg', 'webp', 'heic']);
  console.log('[PASS] GET /healthz -> 200 OK');
}

// Test 1: PNG -> resized 32x24 WebP (via Accept: image/webp) + X-ThumbHash + Headers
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
  assert.equal(res.headers.get('x-original-width'), '64');
  assert.equal(res.headers.get('x-original-height'), '48');
  assert.match(res.headers.get('cache-control') || '', /immutable/);
  const thB64 = res.headers.get('x-thumbhash');
  assert.ok(thB64 && thB64.length >= 20, `Missing/short X-ThumbHash: ${thB64}`);
  const thBytes = base64ToBytes(thB64);
  const decodedTh = thumbHashToRGBA(thBytes);
  const approxRatio = thumbHashToApproximateAspectRatio(thBytes);
  assert.ok(decodedTh.w > 0 && decodedTh.h > 0 && decodedTh.rgba.length === decodedTh.w * decodedTh.h * 4);
  assert.ok(Math.abs(approxRatio - 32 / 24) < 0.25, `Unexpected ThumbHash aspect ratio: ${approxRatio}`);
  const out = new Uint8Array(await res.arrayBuffer());
  const dims = parseWebpDimensions(out);
  assert.equal(dims.width, 32);
  assert.equal(dims.height, 24);
  console.log(`[PASS] PNG -> WebP (32x24, ${out.length} B, ${dims.fourcc}) + X-ThumbHash="${thB64}" (decoded ${decodedTh.w}x${decodedTh.h}, ratio=${approxRatio.toFixed(2)})`);
}

// Test 1b: Cache HIT via caches.default (no second upstream fetch!)
{
  const before = upstreamFetchCount;
  const res = await worker.fetch(
    new Request('https://img.edge.test/image/https://cdn.example.com/photo.png?width=32&quality=80&thumbhash=1', {
      headers: { accept: 'image/webp,*/*' },
    }),
    env,
    ctx,
  );
  assert.equal(res.status, 200);
  assert.equal(res.headers.get('x-cache'), 'HIT');
  assert.equal(upstreamFetchCount, before, 'Expected zero upstream fetch on cache HIT');
  console.log('[PASS] caches.default HIT verified (0 upstream fetch on repeat request)');
}

// Test 2: JPEG -> resized 32x24 WebP
{
  const res = await worker.fetch(
    new Request('https://img.edge.test/image/https://cdn.example.com/photo.jpg?width=32&quality=80', {
      headers: { accept: 'image/webp' },
    }),
    env,
    ctx,
  );
  assert.equal(res.status, 200);
  assert.equal(res.headers.get('content-type'), 'image/webp');
  const out = new Uint8Array(await res.arrayBuffer());
  const dims = parseWebpDimensions(out);
  assert.equal(dims.width, 32);
  assert.equal(dims.height, 24);
  console.log(`[PASS] JPEG -> WebP (32x24, ${out.length} B, ${dims.fourcc})`);
}

// Test 3: WebP INPUT -> resized 32x24 PNG AND resized 32x24 WebP!
{
  const resPng = await worker.fetch(
    new Request('https://img.edge.test/image/https://cdn.example.com/photo.webp?width=32&format=png'),
    env,
    ctx,
  );
  assert.equal(resPng.status, 200);
  assert.equal(resPng.headers.get('content-type'), 'image/png');
  const pngOut = new Uint8Array(await resPng.arrayBuffer());
  const pDims = parsePngDimensions(pngOut);
  assert.equal(pDims.width, 32);
  assert.equal(pDims.height, 24);

  const resWebp = await worker.fetch(
    new Request('https://img.edge.test/image/https://cdn.example.com/photo.webp?width=32&quality=75&format=webp'),
    env,
    ctx,
  );
  assert.equal(resWebp.status, 200);
  assert.equal(resWebp.headers.get('content-type'), 'image/webp');
  const webpOut = new Uint8Array(await resWebp.arrayBuffer());
  const wDims = parseWebpDimensions(webpOut);
  assert.equal(wDims.width, 32);
  assert.equal(wDims.height, 24);
  console.log(`[PASS] WebP INPUT -> PNG (32x24, ${pngOut.length} B) & WebP (32x24, ${webpOut.length} B)`);
}

// Test 4: Real Apple `.heic` -> resized 32x24 WebP + PNG + X-ThumbHash!
{
  const resWebp = await worker.fetch(
    new Request('https://img.edge.test/image/https://cdn.example.com/apple.heic?width=32&quality=80&thumbhash=1', {
      headers: { accept: 'image/webp' },
    }),
    env,
    ctx,
  );
  assert.equal(resWebp.status, 200);
  assert.equal(resWebp.headers.get('content-type'), 'image/webp');
  assert.equal(resWebp.headers.get('x-image-width'), '32');
  assert.equal(resWebp.headers.get('x-image-height'), '24');
  assert.equal(resWebp.headers.get('x-original-width'), '64');
  assert.equal(resWebp.headers.get('x-original-height'), '48');
  assert.ok((resWebp.headers.get('x-thumbhash') || '').length >= 20);
  const wOut = new Uint8Array(await resWebp.arrayBuffer());
  const wDims = parseWebpDimensions(wOut);
  assert.equal(wDims.width, 32);
  assert.equal(wDims.height, 24);

  const resPng = await worker.fetch(
    new Request('https://img.edge.test/image/https://cdn.example.com/apple.heic?width=32&format=png'),
    env,
    ctx,
  );
  assert.equal(resPng.status, 200);
  const pOut = new Uint8Array(await resPng.arrayBuffer());
  const pDims = parsePngDimensions(pOut);
  assert.equal(pDims.width, 32);
  assert.equal(pDims.height, 24);
  console.log(`[PASS] Apple .heic -> WebP (32x24, ${wOut.length} B) & PNG (32x24, ${pOut.length} B)`);
}

// Test 5: `?meta=1` typed JSON metadata + ThumbHash roundtrip
{
  const res = await worker.fetch(
    new Request('https://img.edge.test/image/https://cdn.example.com/photo.png?width=32&quality=80&meta=1', {
      headers: { accept: 'image/webp' },
    }),
    env,
    ctx,
  );
  assert.equal(res.status, 200);
  assert.match(res.headers.get('content-type') || '', /application\/json/);
  const meta = await res.json();
  assert.equal(meta.width, 32);
  assert.equal(meta.height, 24);
  assert.equal(meta.originalWidth, 64);
  assert.equal(meta.originalHeight, 48);
  assert.equal(meta.format, 'webp');
  assert.ok(meta.bytes > 50);
  const thDec = thumbHashToRGBA(base64ToBytes(meta.thumbhash));
  assert.ok(thDec.w > 0 && thDec.h > 0);
  console.log(`[PASS] ?meta=1 JSON verified: ${JSON.stringify(meta)}`);
}

// Test 6: SSRF + Domain Allowlist Guards (403 Forbidden!)
for (const blockedUrl of [
  'https://img.edge.test/image/https://evil.internal/secret.png?width=32',
  'https://img.edge.test/image/http://169.254.169.254/latest/meta-data',
  'https://img.edge.test/image/https://127.0.0.1/admin.png?width=32',
  'https://img.edge.test/image/https://untrusted.attacker.com/x.png?width=32',
]) {
  const res = await worker.fetch(new Request(blockedUrl), env, ctx);
  assert.equal(res.status, 403, `Expected 403 for ${blockedUrl}, got ${res.status}`);
}
console.log('[PASS] SSRF & ALLOWED_REMOTE_DOMAINS allowlist guards enforced (403 Forbidden on all 4 vectors)');

// Test 7: Peak Wasm Linear Memory Budget (< 128 MiB Cloudflare Workers cap!)
let peakLinearMemBytes = 0;
for (const mem of trackedMemories) {
  peakLinearMemBytes += mem.buffer.byteLength;
}
const peakMiB = peakLinearMemBytes / (1024 * 1024);
const CF_RAM_CAP_BYTES = 128 * 1024 * 1024;
assert.ok(peakLinearMemBytes < CF_RAM_CAP_BYTES, `Peak Wasm linear memory ${peakMiB.toFixed(2)} MiB exceeds 128 MiB cap!`);
console.log(`[PASS] Peak Wasm linear memory across all 3 codecs: ${peakMiB.toFixed(2)} MiB / 128.00 MiB (${trackedMemories.size} memories)`);

// Restore globals cleanly
WebAssembly.compile = OrigCompile;
WebAssembly.instantiate = OrigInstantiate;
WebAssembly.Instance = OrigInstance;

console.log('\n=== EDGE IMAGE TRANSFORM WORKER VERIFICATION: 100% PASS ===');
