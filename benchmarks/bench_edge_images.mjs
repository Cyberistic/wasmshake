#!/usr/bin/env node
// Single-process-per-measurement gated speed benchmark for WasmShake v0.10.0
// Cloudflare Workers 5-Codec Edge Image Transformer (AGENTS.md §5 compliant).

import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath, pathToFileURL } from 'node:url';
import zlib from 'node:zlib';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const DIST = path.join(ROOT, 'out/edge-worker-dist');
const WASM_DIR = path.join(DIST, 'wasm');
const SANDBOX_ENTRY = path.join(DIST, 'worker.workerd-sandbox.mjs');
const FIX_DIR = path.join(ROOT, 'out/bench-img-fixtures');
fs.mkdirSync(FIX_DIR, { recursive: true });

// ---------- Child mode: execute exactly ONE fresh measurement & exit ----------
if (process.argv[2] === '--child') {
  const { fixturePath, ext, width, fmt, thumbhash } = JSON.parse(process.argv[3]);
  const fixtureBytes = fs.readFileSync(fixturePath);

  const precompiled = {
    photon: new WebAssembly.Module(fs.readFileSync(path.join(WASM_DIR, 'photon.wasm'))),
    jpeg_fast: new WebAssembly.Module(fs.readFileSync(path.join(WASM_DIR, 'jpeg_fast.wasm'))),
    mozjpeg_dec: new WebAssembly.Module(fs.readFileSync(path.join(WASM_DIR, 'mozjpeg_dec.wasm'))),
    webp_enc: new WebAssembly.Module(fs.readFileSync(path.join(WASM_DIR, 'webp_enc.wasm'))),
    libheif: new WebAssembly.Module(fs.readFileSync(path.join(WASM_DIR, 'libheif.wasm'))),
    avif_enc: new WebAssembly.Module(fs.readFileSync(path.join(WASM_DIR, 'avif_enc.wasm'))),
  };
  globalThis.__WORKERD_COMPILED_WASM__ = precompiled;

  const trackedMems = new Set();
  const OrigModule = WebAssembly.Module;
  const OrigInstantiate = WebAssembly.instantiate;
  const OrigInstance = WebAssembly.Instance;
  function trackMem(inst, imports) {
    for (const v of Object.values(inst.exports || {})) if (v instanceof WebAssembly.Memory) trackedMems.add(v);
    for (const m of Object.values(imports || {})) {
      if (m && typeof m === 'object') for (const v of Object.values(m)) if (v instanceof WebAssembly.Memory) trackedMems.add(v);
    }
  }
  WebAssembly.instantiate = async function (mod, imports) {
    const inst = await OrigInstantiate.call(WebAssembly, mod, imports);
    trackMem(inst, imports);
    return inst;
  };
  WebAssembly.Instance = new Proxy(OrigInstance, {
    construct(target, args, newTarget) {
      const inst = Reflect.construct(target, args, newTarget);
      trackMem(inst, args[1]);
      return inst;
    },
  });

  // No edge cache so every request measures real image decode+resize+encode!
  globalThis.caches = { default: { async match() { return undefined; }, async put() {} } };
  globalThis.fetch = async () => new Response(fixtureBytes, {
    status: 200,
    headers: { 'content-type': ext === 'jpg' ? 'image/jpeg' : `image/${ext}` },
  });

  const worker = (await import(pathToFileURL(SANDBOX_ENTRY).href)).default;
  const env = { ALLOWED_REMOTE_DOMAINS: 'cdn.example.com' };
  const ctx = { waitUntil() {} };

  const makeUrl = (nonce) =>
    `https://edge.test/image/https://cdn.example.com/img_${nonce}.${ext}?width=${width}&quality=80&format=${fmt}${thumbhash ? '&thumbhash=1' : ''}`;

  // Request 1: Cold (includes first-time Wasm instantiation for used codecs)
  const t0 = performance.now();
  const res1 = await worker.fetch(new Request(makeUrl(1)), env, ctx);
  const body1 = new Uint8Array(await res1.arrayBuffer());
  const coldMs = performance.now() - t0;
  if (res1.status !== 200) {
    throw new Error(`HTTP ${res1.status}: ${new TextDecoder().decode(body1)}`);
  }

  // Request 2: Warm (steady-state isolate, codec already instantiated)
  const t1 = performance.now();
  const res2 = await worker.fetch(new Request(makeUrl(2)), env, ctx);
  const body2 = new Uint8Array(await res2.arrayBuffer());
  const warmMs = performance.now() - t1;
  if (res2.status !== 200) {
    throw new Error(`HTTP ${res2.status} (warm): ${new TextDecoder().decode(body2)}`);
  }

  let wasmMemBytes = 0;
  for (const m of trackedMems) wasmMemBytes += m.buffer.byteLength;
  const rssBytes = process.memoryUsage.rss();

  process.stdout.write(JSON.stringify({
    coldMs,
    warmMs,
    inBytes: fixtureBytes.length,
    outBytes: body2.length,
    outW: Number(res2.headers.get('x-image-width')),
    outH: Number(res2.headers.get('x-image-height')),
    origW: Number(res2.headers.get('x-original-width')),
    origH: Number(res2.headers.get('x-original-height')),
    hasThumbHash: Boolean(res2.headers.get('x-thumbhash')),
    wasmMemMiB: wasmMemBytes / (1024 * 1024),
    rssMiB: rssBytes / (1024 * 1024),
  }));
  process.exit(0);
}

// ---------- Parent mode: generate fixtures, gate, spawn fresh processes ----------
function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c ^= buf[i];
    for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (0xedb88320 & -(c & 1));
  }
  return (c ^ 0xffffffff) >>> 0;
}
function pngChunk(type, data) {
  const len = Buffer.alloc(4); len.writeUInt32BE(data.length, 0);
  const tb = Buffer.from(type, 'ascii');
  const crc = Buffer.alloc(4); crc.writeUInt32BE(crc32(Buffer.concat([tb, data])), 0);
  return Buffer.concat([len, tb, data, crc]);
}
function makeRealisticPng(w, h) {
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4);
  ihdr[8] = 8; ihdr[9] = 2; // 8-bit RGB
  const stride = 1 + w * 3;
  const raw = Buffer.alloc(stride * h);
  for (let y = 0; y < h; y++) {
    const row = y * stride;
    const ny = (y * 255 / h) | 0;
    for (let x = 0; x < w; x++) {
      const p = row + 1 + x * 3;
      const nx = (x * 255 / w) | 0;
      // Rich gradient + deterministic texture so codecs do real DCT/prediction work
      const tex = ((x * 37 ^ y * 53) + ((x >> 3) * (y >> 3))) & 63;
      raw[p] = (nx + tex) & 255;
      raw[p + 1] = (ny + (tex >> 1)) & 255;
      raw[p + 2] = (((nx ^ ny) + tex * 2) & 255);
    }
  }
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    pngChunk('IHDR', ihdr),
    pngChunk('IDAT', zlib.deflateSync(raw, { level: 1 })),
    pngChunk('IEND', Buffer.alloc(0)),
  ]);
}

function getSystemGate() {
  const load1 = os.loadavg()[0];
  let availMB = os.freemem() / (1024 * 1024);
  try {
    const vm = execFileSync('vm_stat', { encoding: 'utf8' });
    const pageMatch = /page size of (\d+) bytes/.exec(vm);
    const pageSize = pageMatch ? Number(pageMatch[1]) : 16384;
    const grab = (k) => {
      const m = new RegExp(`${k}:\\s+(\\d+)\\.`).exec(vm);
      return m ? Number(m[1]) : 0;
    };
    const freePages = grab('Pages free') + grab('Pages inactive') + grab('Pages speculative');
    availMB = (freePages * pageSize) / (1024 * 1024);
  } catch {}
  return { availMB, load1 };
}

function ensureFixtures() {
  const sizes = [
    [256, 192],
    [640, 480],
    [1280, 720],
    [1920, 1080],
    [2048, 1536],
    [4000, 3000],
  ];
  for (const [w, h] of sizes) {
    const base = path.join(FIX_DIR, `img_${w}x${h}`);
    const pngP = `${base}.png`;
    const jpgP = `${base}.jpg`;
    const heicP = `${base}.heic`;
    if (!fs.existsSync(pngP)) {
      fs.writeFileSync(pngP, makeRealisticPng(w, h));
    }
    if (!fs.existsSync(jpgP)) {
      execFileSync('sips', ['-s', 'format', 'jpeg', '-s', 'formatOptions', '80', pngP, '--out', jpgP], { stdio: 'pipe' });
    }
    if (!fs.existsSync(heicP) && w <= 4000) {
      execFileSync('sips', ['-s', 'format', 'heic', '-s', 'formatOptions', '60', pngP, '--out', heicP], { stdio: 'pipe' });
    }
  }
  // Generate a 1280x720 WebP fixture directly from RGBA via webp_enc.wasm
  const webpP = path.join(FIX_DIR, 'img_1280x720.webp');
  if (!fs.existsSync(webpP)) {
    execFileSync(process.execPath, ['-e', `
      import fs from 'node:fs';
      const mod = new WebAssembly.Module(fs.readFileSync('${path.join(WASM_DIR, 'webp_enc.wasm')}'));
      const w = 1280, h = 720, rgba = new Uint8Array(w * h * 4);
      for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
        const i = (y * w + x) * 4, tex = ((x * 37 ^ y * 53) + ((x >> 3) * (y >> 3))) & 63;
        rgba[i] = ((x * 255 / w) + tex) & 255; rgba[i+1] = ((y * 255 / h) + (tex >> 1)) & 255; rgba[i+2] = ((((x*255/w)^(y*255/h)) + tex*2) & 255); rgba[i+3] = 255;
      }
      const { default: init } = await import('${pathToFileURL(path.join(ROOT, 'examples/edge-image-transform/vendor/webp_enc.mjs')).href}');
      const enc = await init({ instantiateWasm(imp, cb) { const i = new WebAssembly.Instance(mod, imp); cb(i, mod); return i.exports; } });
      const res = enc.encode(rgba, w, h, { quality: 80, target_size: 0, target_PSNR: 0, method: 4, sns_strength: 50, filter_strength: 60, filter_sharpness: 0, filter_type: 1, partitions: 0, segments: 4, pass: 1, show_compressed: 0, preprocessing: 0, autofilter: 0, partition_limit: 0, alpha_compression: 1, alpha_filtering: 1, alpha_quality: 100, lossless: 0, exact: 0, image_hint: 0, emulate_jpeg_size: 0, thread_level: 0, low_memory: 0, near_lossless: 100, use_delta_palette: 0, use_sharp_yuv: 0 });
      fs.writeFileSync('${webpP}', Buffer.from(res));
    `], { stdio: 'pipe' });
  }
}

function runOne(spec) {
  const g = getSystemGate();
  if (g.availMB < 2048 || g.load1 > 24.0) {
    throw new Error(`Gate failed: avail=${g.availMB.toFixed(0)} MB, load1=${g.load1.toFixed(2)}`);
  }
  const r = spawnSync(process.execPath, [import.meta.filename, '--child', JSON.stringify(spec)], {
    encoding: 'utf8',
    timeout: 30000,
    maxBuffer: 4 * 1024 * 1024,
  });
  if (r.status !== 0) {
    throw new Error(`Child failed (${r.status}): ${r.stderr || r.stdout}`);
  }
  return { ...JSON.parse(r.stdout), gate: g };
}

function median(arr) {
  const s = [...arr].sort((a, b) => a - b);
  return s[Math.floor(s.length / 2)];
}

ensureFixtures();

const gateSamples = [];
const runRounds = (label, spec, rounds = 3) => {
  const cold = [], warm = [], rss = [], mem = [];
  let last;
  for (let i = 0; i < rounds; i++) {
    const r = runOne(spec);
    gateSamples.push(r.gate);
    cold.push(r.coldMs);
    warm.push(r.warmMs);
    rss.push(r.rssMiB);
    mem.push(r.wasmMemMiB);
    last = r;
  }
  return {
    label,
    orig: `${last.origW}x${last.origH}`,
    out: `${last.outW}x${last.outH}`,
    inKB: (last.inBytes / 1024).toFixed(1),
    outKB: (last.outBytes / 1024).toFixed(1),
    coldMed: median(cold),
    warmMed: median(warm),
    warmMin: Math.min(...warm),
    warmMax: Math.max(...warm),
    wasmMiB: median(mem),
    rssMiB: median(rss),
  };
};

// A/B Noise floor on identical 1280x720 JPEG -> 640 WebP
const abSpec = { fixturePath: path.join(FIX_DIR, 'img_1280x720.jpg'), ext: 'jpg', width: 640, fmt: 'webp', thumbhash: false };
const abA = [], abB = [];
for (let i = 0; i < 3; i++) {
  const ra = runOne(abSpec); gateSamples.push(ra.gate); abA.push(ra.warmMs);
  const rb = runOne(abSpec); gateSamples.push(rb.gate); abB.push(rb.warmMs);
}

const scenarios = [
  // Scaling by resolution (JPEG -> WebP)
  ['JPEG 256×192 → 128w WebP',     { fixturePath: path.join(FIX_DIR, 'img_256x192.jpg'),   ext: 'jpg',  width: 128, fmt: 'webp', thumbhash: false }],
  ['JPEG 640×480 → 320w WebP',     { fixturePath: path.join(FIX_DIR, 'img_640x480.jpg'),   ext: 'jpg',  width: 320, fmt: 'webp', thumbhash: false }],
  ['JPEG 1280×720 → 640w WebP',    { fixturePath: path.join(FIX_DIR, 'img_1280x720.jpg'),  ext: 'jpg',  width: 640, fmt: 'webp', thumbhash: false }],
  ['JPEG 1920×1080 → 800w WebP',   { fixturePath: path.join(FIX_DIR, 'img_1920x1080.jpg'), ext: 'jpg',  width: 800, fmt: 'webp', thumbhash: false }],
  ['JPEG 2048×1536 → 800w WebP',   { fixturePath: path.join(FIX_DIR, 'img_2048x1536.jpg'), ext: 'jpg',  width: 800, fmt: 'webp', thumbhash: false }],
  ['JPEG 4000×3000 (12MP) → 800w WebP', { fixturePath: path.join(FIX_DIR, 'img_4000x3000.jpg'), ext: 'jpg', width: 800, fmt: 'webp', thumbhash: false }],
  // PNG -> WebP across sizes
  ['PNG 256×192 → 128w WebP',      { fixturePath: path.join(FIX_DIR, 'img_256x192.png'),   ext: 'png',  width: 128, fmt: 'webp', thumbhash: false }],
  ['PNG 1280×720 → 640w WebP',     { fixturePath: path.join(FIX_DIR, 'img_1280x720.png'),  ext: 'png',  width: 640, fmt: 'webp', thumbhash: false }],
  ['PNG 1920×1080 → 800w WebP',    { fixturePath: path.join(FIX_DIR, 'img_1920x1080.png'), ext: 'png',  width: 800, fmt: 'webp', thumbhash: false }],
  // Apple HEIC -> WebP across sizes
  ['HEIC 256×192 → 128w WebP',     { fixturePath: path.join(FIX_DIR, 'img_256x192.heic'),  ext: 'heic', width: 128, fmt: 'webp', thumbhash: false }],
  ['HEIC 1280×720 → 640w WebP',    { fixturePath: path.join(FIX_DIR, 'img_1280x720.heic'), ext: 'heic', width: 640, fmt: 'webp', thumbhash: false }],
  ['HEIC 2048×1536 → 800w WebP',   { fixturePath: path.join(FIX_DIR, 'img_2048x1536.heic'),ext: 'heic', width: 800, fmt: 'webp', thumbhash: false }],
  ['HEIC 4000×3000 (12MP) → 800w WebP', { fixturePath: path.join(FIX_DIR, 'img_4000x3000.heic'), ext: 'heic', width: 800, fmt: 'webp', thumbhash: false }],
  // WebP input -> WebP
  ['WebP 1280×720 → 640w WebP',    { fixturePath: path.join(FIX_DIR, 'img_1280x720.webp'), ext: 'webp', width: 640, fmt: 'webp', thumbhash: false }],
  // Output format & ThumbHash comparison on 1280x720 JPEG -> 640w
  ['JPEG 1280×720 → 640w WebP + ThumbHash', { fixturePath: path.join(FIX_DIR, 'img_1280x720.jpg'), ext: 'jpg', width: 640, fmt: 'webp', thumbhash: true }],
  ['JPEG 1280×720 → 640w JPEG',    { fixturePath: path.join(FIX_DIR, 'img_1280x720.jpg'),  ext: 'jpg',  width: 640, fmt: 'jpeg', thumbhash: false }],
  ['JPEG 1280×720 → 640w PNG',     { fixturePath: path.join(FIX_DIR, 'img_1280x720.jpg'),  ext: 'jpg',  width: 640, fmt: 'png',  thumbhash: false }],
  ['JPEG 1280×720 → 640w AVIF',    { fixturePath: path.join(FIX_DIR, 'img_1280x720.jpg'),  ext: 'jpg',  width: 640, fmt: 'avif', thumbhash: false }],
  ['JPEG 256×192 → 128w AVIF',     { fixturePath: path.join(FIX_DIR, 'img_256x192.jpg'),   ext: 'jpg',  width: 128, fmt: 'avif', thumbhash: false }],
];

const results = [];
for (const [label, spec] of scenarios) {
  try {
    results.push(runRounds(label, spec, 3));
  } catch (err) {
    results.push({ label, error: String(err.message || err).slice(0, 200) });
  }
}

const minAvail = Math.min(...gateSamples.map((g) => g.availMB));
const maxAvail = Math.max(...gateSamples.map((g) => g.availMB));
const minLoad = Math.min(...gateSamples.map((g) => g.load1));
const maxLoad = Math.max(...gateSamples.map((g) => g.load1));

console.log(JSON.stringify({
  gate: { availMB: [Math.round(minAvail), Math.round(maxAvail)], load1: [Number(minLoad.toFixed(2)), Number(maxLoad.toFixed(2))], roundsPerScenario: 3 },
  abNoiseFloor: { medA: Number(median(abA).toFixed(2)), medB: Number(median(abB).toFixed(2)), deltaMs: Number((median(abA) - median(abB)).toFixed(2)) },
  results,
}, null, 2));
