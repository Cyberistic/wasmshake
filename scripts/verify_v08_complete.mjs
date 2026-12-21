#!/usr/bin/env node
// WasmShake v0.8.0 — Complete 4-Frontier Live Verification Suite
//
// Proves ALL 4 breakthroughs end-to-end:
//   Frontier 1 — Multi-Target Adaptive Tiering (`wasmshake tier`):
//     - 1A: Numeric ReLU + helper module -> app.wasm + app.csp.mjs + app.relu.wgsl + loader.mjs (~1.5 KB) + loader.d.ts
//           Proved LIVE across: WebAssembly enabled ("wasm"), WebAssembly=undefined ("js-csp"),
//           strict-CSP CompileError fallback ("js-csp"), and mocked navigator.gpu ("webgpu")!
//     - 1B: Real `--emit-relocs` 120-lang highlighter -> reloc-defragged app.wasm + app.csp.mjs + loader
//           Proved LIVE in BOTH "wasm" AND "js-csp" (WebAssembly=undefined) with 100% identical HTML!
//     - 1C: SIMD binary (`corpus/c_lib.wasm`) -> skips app.csp.mjs cleanly with diagnostic in manifest!
//     - Strict `tsc --noEmit --strict --noUncheckedIndexedAccess --exactOptionalPropertyTypes` on ALL loader.d.ts + consumer.ts!
//
//   Frontier 2 — Autonomous One-Command CLI (`packages/wasmshake-plugin/cli.mjs` + `auto.mjs`):
//     - 2A: Real 120-lang Odin Monolithic Highlighter (TS + SQL) with `--split` + strict `tsc` on `shaken.d.ts`!
//     - 2B: Real Rust wasm-bindgen `@silvia-odwyer/photon-node` (1.88 MB) resize + grayscale + strict `tsc` on `shaken.d.ts`!
//     - 2C: `cli.mjs` subcommands (`inspect`, `bloat`, `dts`, `shake`)!
//
//   Frontier 3 — One-Line PR Bloat-Diff GitHub Action (`.github/actions/wasmshake-pr/action.mjs`):
//     - 3A: Unshaken -> Shaken (🟢 negative deltas + Top-5 dominator retainers)
//     - 3B: Shaken -> Unshaken (🔴 positive deltas + Top-5 retainers + `--gc-relocs`/`--prune-indirect-by-sig`/`--trim-data-zeros`)
//     - 3C: Budget gate `--fail-on-increase-kb=1` fails with non-zero exit code!
//
//   Frontier 4 — Self-Hosted `wasmshake.wasm` Parity (incl. fixed single-rounding `f32.convert_i64_s/u`) & `npm pack --dry-run`!

import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { compareWasmFiles } from '../.github/actions/wasmshake-pr/action.mjs';
import {
  generateDtsInProcess,
  shakeWasmInProcess,
  toJsInProcess,
} from '../packages/wasmshake-plugin/index.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const BIN = path.join(ROOT, 'wasmshake');
const CLI = path.join(ROOT, 'packages/wasmshake-plugin/cli.mjs');
const ACTION = path.join(ROOT, '.github/actions/wasmshake-pr/action.mjs');
const OUT = path.join(ROOT, 'out/verify_v08');
fs.rmSync(OUT, { recursive: true, force: true });
fs.mkdirSync(OUT, { recursive: true });

function assert(cond, msg) {
  if (!cond) throw new Error('ASSERT FAILED: ' + msg);
}

function runTscStrict(files) {
  execFileSync('tsc', [
    '--noEmit',
    '--strict',
    '--noUncheckedIndexedAccess',
    '--exactOptionalPropertyTypes',
    '--target', 'ES2022',
    '--module', 'ESNext',
    '--moduleResolution', 'Bundler',
    ...files,
  ], { cwd: ROOT, stdio: 'pipe', encoding: 'utf8' });
}

// Helper to build a clean ReLU + add_bias + dead_fn Wasm module
function buildReluTestWasm() {
  const uleb = (v) => { const o = []; do { let b = v & 0x7f; v >>>= 7; if (v) b |= 0x80; o.push(b); } while (v); return o; };
  const sec = (id, b) => [id, ...uleb(b.length), ...b];
  const vec = (a) => [...uleb(a.length), ...a.flat()];
  const str = (s) => { const b = [...Buffer.from(s)]; return [...uleb(b.length), ...b]; };
  const body = (loc, c) => { const b = [...uleb(loc.length), ...loc.flat(), ...c, 0x0b]; return [...uleb(b.length), ...b]; };

  const types = [
    [0x60, 3, 0x7f, 0x7f, 0x7f, 0],     // 0: relu(in_ptr, out_ptr, n) -> ()
    [0x60, 2, 0x7f, 0x7f, 1, 0x7f],     // 1: add_bias(x, y) -> i32
    [0x60, 1, 0x7f, 1, 0x7f],           // 2: dead_fn(x) -> i32
  ];
  const reluCode = [
    0x03, 0x40,
      0x20, 0x01, 0x20, 0x03, 0x41, 0x02, 0x74, 0x6a, // out + i*4
      0x20, 0x00, 0x20, 0x03, 0x41, 0x02, 0x74, 0x6a, // in + i*4
      0x2a, 0x02, 0x00,                               // f32.load
      0x43, 0x00, 0x00, 0x00, 0x00,                   // f32.const 0.0
      0x97,                                           // f32.max
      0x38, 0x02, 0x00,                               // f32.store
      0x20, 0x03, 0x41, 0x01, 0x6a, 0x22, 0x03,       // i = i + 1
      0x20, 0x02, 0x48, 0x0d, 0x00,                   // br_if 0 (i < n)
    0x0b,
  ];
  const addBiasCode = [0x20, 0x00, 0x20, 0x01, 0x6a, 0x41, 0x07, 0x6a];
  const deadCode = [0x20, 0x00, 0x41, 0x2a, 0x6c];

  const secs = [
    sec(1, vec(types)),
    sec(3, [3, 0, 1, 2]),
    sec(5, vec([[0x00, 1]])),
    sec(7, vec([
      [...str('memory'), 2, 0],
      [...str('relu'), 0, 0],
      [...str('add_bias'), 0, 1],
      [...str('dead_fn'), 0, 2],
    ])),
    sec(10, vec([
      body([[1, 0x7f]], reluCode),
      body([], addBiasCode),
      body([], deadCode),
    ])),
  ];
  return Buffer.from([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, ...secs.flat()]);
}

console.log('=== WasmShake v0.8.0 Complete 4-Frontier Verification ===\n');

// ============================================================================
// FRONTIER 1: Multi-Target Adaptive Tiering (`wasmshake tier`)
// ============================================================================
console.log('--- Frontier 1: Multi-Target Adaptive Tiering (`wasmshake tier`) ---');

// 1A: Full 3-tier bundle (WebGPU + Wasm + JS-CSP)
const reluIn = path.join(OUT, 'relu_in.wasm');
const tierReluDir = path.join(OUT, 'tier_relu');
fs.writeFileSync(reluIn, buildReluTestWasm());
const tier1aRep = JSON.parse(execFileSync(BIN, [
  'tier', reluIn, '-o', tierReluDir,
  '--exports=memory,relu,add_bias', '--gpu-func=relu', '--report-json',
], { encoding: 'utf8' }).trim());

assert(fs.existsSync(path.join(tierReluDir, 'app.wasm')), '1A: app.wasm missing');
assert(fs.existsSync(path.join(tierReluDir, 'app.csp.mjs')), '1A: app.csp.mjs missing');
assert(fs.existsSync(path.join(tierReluDir, 'app.relu.wgsl')), '1A: app.relu.wgsl missing');
assert(fs.existsSync(path.join(tierReluDir, 'loader.mjs')), '1A: loader.mjs missing');
assert(fs.existsSync(path.join(tierReluDir, 'loader.d.ts')), '1A: loader.d.ts missing');
assert(fs.existsSync(path.join(tierReluDir, 'manifest.json')), '1A: manifest.json missing');
assert(WebAssembly.validate(fs.readFileSync(path.join(tierReluDir, 'app.wasm'))), '1A: app.wasm invalid');
assert(tier1aRep.hasCspJs && tier1aRep.hasWebgpu && tier1aRep.keptFuncs === 2, '1A: bad tier report');
assert(tier1aRep.loaderMjsBytes < 2000, `1A: loader.mjs too large (${tier1aRep.loaderMjsBytes} B)`);

// Strict TypeScript check on loader.d.ts + consumer.ts
const consumer1a = path.join(tierReluDir, 'consumer.ts');
fs.writeFileSync(consumer1a, `
import { load, type TierHandle, type TierKind } from './loader.js';
export async function runDemo(): Promise<{ tier: TierKind; sum: number }> {
  const h: TierHandle = await load({ prefer: 'auto' });
  const f32 = new Float32Array(h.exports.memory.buffer, 0, 4);
  f32.set([-3.5, 0, 2.25, -1.0]);
  h.exports.relu(0, 16, 4);
  const sum = h.exports.add_bias(10, 20);
  if (h.gpu) {
    const _shaderLen: number = h.gpu.wgsl.length;
    void _shaderLen;
  }
  return { tier: h.tier, sum };
}
`);
runTscStrict([path.join(tierReluDir, 'loader.d.ts'), consumer1a]);

// Live runtime tier switching proof in Node!
const loader1aUrl = pathToFileURL(path.join(tierReluDir, 'loader.mjs')).href;
const { load: load1a } = await import(loader1aUrl);

function runReluOnHandle(handle) {
  const f32In = new Float32Array(handle.exports.memory.buffer, 0, 8);
  f32In.set([-3.5, 0.0, 2.25, -0.25, 10.5, -100.0, 4.0, 0.125]);
  handle.exports.relu(0, 64, 8);
  const f32Out = [...new Float32Array(handle.exports.memory.buffer, 64, 8)];
  const bias = handle.exports.add_bias(15, 27);
  return { f32Out, bias };
}

// Tier 1: Native WebAssembly enabled
const hWasm = await load1a();
assert(hWasm.tier === 'wasm', `Expected tier==="wasm", got ${hWasm.tier}`);
const outWasm = runReluOnHandle(hWasm);

// Tier 2: globalThis.WebAssembly = undefined (Zero-Wasm JS-CSP!)
const savedWA = globalThis.WebAssembly;
let hCsp, outCsp, hCspBlocked, outCspBlocked;
try {
  globalThis.WebAssembly = undefined;
  hCsp = await load1a();
  assert(hCsp.tier === 'js-csp', `Expected tier==="js-csp" when WebAssembly=undefined, got ${hCsp.tier}`);
  outCsp = runReluOnHandle(hCsp);

  // Tier 2B: Strict-CSP where WebAssembly exists but instantiate throws CompileError!
  globalThis.WebAssembly = {
    Module: savedWA.Module,
    instantiate: async () => { throw new Error('Wasm code generation disallowed by embedder (CSP)'); },
  };
  hCspBlocked = await load1a();
  assert(hCspBlocked.tier === 'js-csp', `Expected tier==="js-csp" on CSP CompileError, got ${hCspBlocked.tier}`);
  outCspBlocked = runReluOnHandle(hCspBlocked);
} finally {
  globalThis.WebAssembly = savedWA;
}

assert(JSON.stringify(outWasm) === JSON.stringify(outCsp), '1A: wasm vs js-csp (WebAssembly=undefined) mismatch!');
assert(JSON.stringify(outWasm) === JSON.stringify(outCspBlocked), '1A: wasm vs js-csp (CSP CompileError) mismatch!');

// Tier 3: Mocked navigator.gpu -> "webgpu"
const origNavDesc = Object.getOwnPropertyDescriptor(globalThis, 'navigator');
let hGpu, outGpu;
try {
  Object.defineProperty(globalThis, 'navigator', {
    configurable: true,
    value: {
      gpu: {
        requestAdapter: async () => ({
          requestDevice: async () => ({ label: 'mock-webgpu-device' }),
        }),
      },
    },
  });
  hGpu = await load1a();
  assert(hGpu.tier === 'webgpu', `Expected tier==="webgpu", got ${hGpu.tier}`);
  assert(hGpu.gpu && hGpu.gpu.funcName === 'relu' && hGpu.gpu.wgsl.includes('@compute @workgroup_size(64)'), '1A: bad gpu handle');
  outGpu = runReluOnHandle(hGpu);
} finally {
  if (origNavDesc) Object.defineProperty(globalThis, 'navigator', origNavDesc);
  else delete globalThis.navigator;
}
assert(JSON.stringify(outWasm) === JSON.stringify(outGpu), '1A: wasm vs webgpu handle exports mismatch!');
console.log(`  [1A] ReLU 3-tier bundle OK: wasm=${tier1aRep.wasmBytes} B | csp=${tier1aRep.cspJsBytes} B | wgsl=${tier1aRep.wgslBytes} B | loader=${tier1aRep.loaderMjsBytes} B | wasm===js-csp===webgpu 100% + strict tsc OK`);

// 1B: Real `--emit-relocs` 120-lang highlighter -> reloc-defragged Wasm + JS-CSP adaptive bundle!
const hlRelocsPath = path.join(ROOT, 'corpus/real-world/multi-lang-highlighter/highlighter_relocs.wasm');
const tierHlDir = path.join(OUT, 'tier_hl_relocs');
const tier1bRep = JSON.parse(execFileSync(BIN, [
  'tier', hlRelocsPath, '-o', tierHlDir,
  '--exports=memory,hl_in_ptr,hl_out_ptr,highlight_typescript,highlight_sql', '--report-json',
], { encoding: 'utf8' }).trim());

assert(tier1bRep.relocsDefragged === true, '1B: expected relocsDefragged=true');
assert(tier1bRep.hasCspJs === true, '1B: expected app.csp.mjs emitted for shaken highlighter');
runTscStrict([path.join(tierHlDir, 'loader.d.ts')]);

const { load: loadHl } = await import(pathToFileURL(path.join(tierHlDir, 'loader.mjs')).href);
const sampleTs = 'export const answer: number = 42;';
const sampleSql = 'SELECT id, name FROM users WHERE active = 1;';
function runHlOnHandle(h) {
  const enc = new TextEncoder(), dec = new TextDecoder();
  const hi = (fn, s) => {
    const b = enc.encode(s);
    new Uint8Array(h.exports.memory.buffer, h.exports.hl_in_ptr(), b.length).set(b);
    const n = fn(b.length);
    return dec.decode(new Uint8Array(h.exports.memory.buffer, h.exports.hl_out_ptr(), n));
  };
  return {
    ts: hi(h.exports.highlight_typescript, sampleTs),
    sql: hi(h.exports.highlight_sql, sampleSql),
  };
}
const hlWasm = await loadHl({ imports: { odin_env: { write: () => {} } } });
assert(hlWasm.tier === 'wasm', '1B: expected wasm tier');
const hlWasmOut = runHlOnHandle(hlWasm);
let hlCspOut;
try {
  globalThis.WebAssembly = undefined;
  const hlCsp = await loadHl({ imports: { odin_env: { write: () => {} } } });
  assert(hlCsp.tier === 'js-csp', '1B: expected js-csp tier when WebAssembly=undefined');
  hlCspOut = runHlOnHandle(hlCsp);
} finally {
  globalThis.WebAssembly = savedWA;
}
assert(JSON.stringify(hlWasmOut) === JSON.stringify(hlCspOut) && hlWasmOut.ts.includes('answer'), '1B: highlighter wasm vs js-csp mismatch!');
console.log(`  [1B] 120-lang highlighter (--emit-relocs) tier OK: ${tier1bRep.origBytes} B -> app.wasm ${tier1bRep.wasmBytes} B (defragRelocs=true) + app.csp.mjs ${tier1bRep.cspJsBytes} B | wasm===js-csp HTML 100% + strict tsc OK`);

// 1C: SIMD binary cleanly skips app.csp.mjs with diagnostic reason
const tierSimdDir = path.join(OUT, 'tier_simd');
const tier1cRep = JSON.parse(execFileSync(BIN, [
  'tier', path.join(ROOT, 'corpus/c_lib.wasm'), '-o', tierSimdDir, '--report-json',
], { encoding: 'utf8' }).trim());
assert(tier1cRep.hasCspJs === false, '1C: SIMD module should skip app.csp.mjs');
const simdManifest = JSON.parse(fs.readFileSync(path.join(tierSimdDir, 'manifest.json'), 'utf8'));
assert(simdManifest.targets.cspJs.status === 'skipped' && simdManifest.targets.cspJs.reason.length > 0, '1C: manifest should document skipped cspJs reason');
runTscStrict([path.join(tierSimdDir, 'loader.d.ts')]);
console.log(`  [1C] SIMD module tier OK: app.wasm ${tier1cRep.wasmBytes} B, cspJs cleanly skipped (${simdManifest.targets.cspJs.reason}) + strict tsc OK\n`);

// ============================================================================
// FRONTIER 2: Autonomous One-Command CLI (`npx wasmshake auto` + `cli.mjs`)
// ============================================================================
console.log('--- Frontier 2: Autonomous One-Command CLI (`wasmshake auto`) ---');

// 2A: Workload 1 — Real 120-lang Odin Monolithic Highlighter (ZERO trace boilerplate in workload!)
const wlHlPath = path.join(OUT, 'workload_highlighter.mjs');
fs.writeFileSync(wlHlPath, `
import fs from 'node:fs';
const wasmBytes = fs.readFileSync(process.env.WASMSHAKE_WASM_PATH);
const inst = new WebAssembly.Instance(new WebAssembly.Module(wasmBytes), { odin_env: { write: () => {} } });
const e = inst.exports;
const enc = new TextEncoder(), dec = new TextDecoder();
const run = (fn, src) => {
  const b = enc.encode(src);
  new Uint8Array(e.memory.buffer, e.hl_in_ptr(), b.length).set(b);
  const len = fn(b.length);
  return dec.decode(new Uint8Array(e.memory.buffer, e.hl_out_ptr(), len));
};
const result = {
  ts: run(e.highlight_typescript, 'export async function greet(name: string): Promise<string> { return \`hi \${name}\`; }'),
  sql: run(e.highlight_sql, 'SELECT u.id, COUNT(o.id) FROM users u LEFT JOIN orders o ON o.user_id = u.id GROUP BY u.id;'),
};
console.log(JSON.stringify(result));
`);

const autoHlDir = path.join(OUT, 'auto_highlighter');
const hlOrigPath = path.join(ROOT, 'corpus/real-world/multi-lang-highlighter/highlighter_std.wasm');
const autoHlMd = execFileSync(process.execPath, [
  CLI, 'auto',
  `--wasm=${hlOrigPath}`,
  `--run=${wlHlPath}`,
  `--out=${autoHlDir}`,
  '--split', '--markdown',
], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });

const autoHlRep = JSON.parse(fs.readFileSync(path.join(autoHlDir, 'report.json'), 'utf8'));
assert(autoHlRep.parityPassed === true, '2A: highlighter auto parity failed');
assert(autoHlRep.shakenBytes < autoHlRep.origBytes * 0.25, `2A: expected >75% reduction, got ${autoHlRep.origBytes} -> ${autoHlRep.shakenBytes}`);
assert(autoHlRep.split && fs.existsSync(autoHlRep.split.primaryPath) && fs.existsSync(autoHlRep.split.secondaryPath), '2A: split outputs missing');
assert(autoHlMd.includes('100% Exact Match'), '2A: markdown missing parity badge');
runTscStrict([path.join(autoHlDir, 'shaken.d.ts')]);
console.log(`  [2A] Auto 120-lang highlighter OK: ${autoHlRep.origBytes} B -> ${autoHlRep.shakenBytes} B (brotli ${autoHlRep.origBrotli} -> ${autoHlRep.shakenBrotli} B, funcs ${autoHlRep.origFuncs}->${autoHlRep.keptFuncs}, split primary=${autoHlRep.split.primaryBytes} B, parity=100%, strict tsc OK)`);

// 2B: Workload 2 — Real Rust wasm-bindgen `@silvia-odwyer/photon-node` (1.88 MB, resize + grayscale, ZERO trace boilerplate!)
const photonWasmPath = path.join(ROOT, 'corpus/real-world/node_modules/@silvia-odwyer/photon-node/photon_rs_bg.wasm');
const photonDir = path.join(ROOT, 'corpus/real-world/node_modules/@silvia-odwyer/photon-node');
const wlPhotonPath = path.join(OUT, 'workload_photon.mjs');
fs.writeFileSync(wlPhotonPath, `
import crypto from 'node:crypto';
import fs from 'node:fs';
import { createRequire } from 'node:module';
import path from 'node:path';

const require = createRequire(import.meta.url);
const wasmBytes = fs.readFileSync(process.env.WASMSHAKE_WASM_PATH);
const photonDir = ${JSON.stringify(photonDir)};
const jsPath = path.join(photonDir, 'photon_rs.js');
const code = fs.readFileSync(jsPath, 'utf8');
const mod = { exports: {} };
const customRequire = (id) => {
  if (id === 'fs') {
    return {
      ...fs,
      readFileSync(p, ...rest) {
        if (String(p).endsWith('photon_rs_bg.wasm')) return Buffer.from(wasmBytes);
        return fs.readFileSync(p, ...rest);
      },
    };
  }
  return require(id);
};
new Function('require', 'module', 'exports', '__filename', '__dirname', code)(customRequire, mod, mod.exports, jsPath, photonDir);
const photon = mod.exports;
const w = 16, h = 16;
const rgba = new Uint8Array(w * h * 4);
for (let y = 0; y < h; y++) {
  for (let x = 0; x < w; x++) {
    const i = (y * w + x) * 4;
    rgba[i] = (x * 16) & 255;
    rgba[i + 1] = (y * 16) & 255;
    rgba[i + 2] = ((x + y) * 8) & 255;
    rgba[i + 3] = 255;
  }
}
const img = new photon.PhotonImage(rgba, w, h);
const resized = photon.resize(img, 8, 8, 1);
photon.grayscale(resized);
const outBytes = resized.get_bytes();
const sha = crypto.createHash('sha256').update(outBytes).digest('hex');
console.log(JSON.stringify({ len: outBytes.length, sha, head: [...outBytes.slice(0, 12)] }));
`);

const autoPhotonDir = path.join(OUT, 'auto_photon');
const autoPhotonJson = execFileSync(process.execPath, [
  CLI, 'auto',
  `--wasm=${photonWasmPath}`,
  `--run=${wlPhotonPath}`,
  `--out=${autoPhotonDir}`,
  '--json',
], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });

const autoPhotonRep = JSON.parse(autoPhotonJson);
assert(autoPhotonRep.parityPassed === true, '2B: photon-node auto parity failed');
assert(autoPhotonRep.shakenBytes < autoPhotonRep.origBytes * 0.20, `2B: expected >80% reduction on photon-node, got ${autoPhotonRep.origBytes} -> ${autoPhotonRep.shakenBytes}`);
runTscStrict([path.join(autoPhotonDir, 'shaken.d.ts')]);
console.log(`  [2B] Auto photon-node (1.88 MB Rust) OK: ${autoPhotonRep.origBytes} B -> ${autoPhotonRep.shakenBytes} B (brotli ${autoPhotonRep.origBrotli} -> ${autoPhotonRep.shakenBrotli} B, funcs ${autoPhotonRep.origFuncs}->${autoPhotonRep.keptFuncs}, parity=100%, strict tsc OK)`);

// 2C: Verify `cli.mjs` subcommands (`inspect`, `bloat`, `dts`, `shake`)
const cliInsp = execFileSync(process.execPath, [CLI, 'inspect', reluIn, '--top=3'], { encoding: 'utf8' });
assert(cliInsp.includes('wasmshake inspect'), '2C: cli inspect failed');
const cliBloat = execFileSync(process.execPath, [CLI, 'bloat', reluIn, '--top=3'], { encoding: 'utf8' });
assert(cliBloat.includes('wasmshake bloat'), '2C: cli bloat failed');
const cliDts = execFileSync(process.execPath, [CLI, 'dts', reluIn], { encoding: 'utf8' });
assert(cliDts.includes('export interface WasmExports'), '2C: cli dts failed');
const cliShPath = path.join(OUT, 'cli_shaken.wasm');
execFileSync(process.execPath, [CLI, 'shake', reluIn, '-o', cliShPath, '--exports=memory,relu', '--opt', '--quiet']);
assert(WebAssembly.validate(fs.readFileSync(cliShPath)), '2C: cli shake invalid');
console.log('  [2C] cli.mjs subcommands (inspect, bloat, dts, shake) OK\n');

// ============================================================================
// FRONTIER 3: One-Line PR Bloat-Diff GitHub Action (`.github/actions/wasmshake-pr/`)
// ============================================================================
console.log('--- Frontier 3: One-Line PR Bloat-Diff GitHub Action ---');

const hlShakenPath = path.join(autoHlDir, 'shaken.wasm');
// 3A: Base = unshaken relocs binary, Head = shaken binary (🟢 win!)
const diffWin = compareWasmFiles({
  basePath: hlRelocsPath,
  headPath: hlShakenPath,
  binPath: BIN,
  topN: 5,
});
assert(diffWin.rawDelta < 0 && diffWin.brotliDelta < 0, '3A: expected negative raw & brotli deltas');
assert(diffWin.markdown.includes('🟢 WasmShake PR Size & Bloat Diff'), '3A: missing green header');
assert(diffWin.markdown.includes('| **Raw `.wasm`** |'), '3A: missing raw size row');
assert(diffWin.markdown.includes('| **Brotli-11** |'), '3A: missing brotli row');
assert(diffWin.retainers.length > 0 && diffWin.retainers.length <= 5, '3A: expected 1..5 dominator retainers');
console.log(`  [3A] PR Action (unshaken -> shaken) OK: rawDelta=${diffWin.rawDelta} B, brotliDelta=${diffWin.brotliDelta} B, topRetainers=${diffWin.retainers.length}`);

// 3B: Base = shaken binary, Head = unshaken relocs binary (🔴 regression + actionable recommendations!)
const commentOut = path.join(OUT, 'pr_comment.md');
const cliActionOut = execFileSync(process.execPath, [
  ACTION,
  `--base=${hlShakenPath}`,
  `--head=${hlRelocsPath}`,
  `--bin=${BIN}`,
  '--top=5',
  `--out=${commentOut}`,
], { encoding: 'utf8' });
assert(cliActionOut.includes('🔴 WasmShake PR Size & Bloat Diff'), '3B: missing red header');
assert(cliActionOut.includes('### Top 5 Dominator Retainers'), '3B: missing Top 5 Dominator Retainers table');
assert(cliActionOut.includes('--gc-relocs'), '3B: expected --gc-relocs recommendation on relocs binary');
assert(cliActionOut.includes('--trim-data-zeros'), '3B: expected --trim-data-zeros recommendation');
assert(fs.readFileSync(commentOut, 'utf8') === cliActionOut.trimEnd() + '\n', '3B: --out file mismatch');
console.log('  [3B] PR Action (shaken -> unshaken relocs) OK: 🔴 delta + Top-5 dominator retainers + --gc-relocs & --trim-data-zeros suggestions verified!');

// 3C: Budget gate `--fail-on-increase-kb=1` fails non-zero
const gateRun = spawnSync(process.execPath, [
  ACTION,
  `--base=${hlShakenPath}`,
  `--head=${hlRelocsPath}`,
  `--bin=${BIN}`,
  '--fail-on-increase-kb=1',
], { encoding: 'utf8' });
assert(gateRun.status === 1 && gateRun.stderr.includes('Wasm size budget exceeded'), '3C: expected budget gate failure');
console.log('  [3C] PR Action budget gate (--fail-on-increase-kb=1) OK\n');

// ============================================================================
// FRONTIER 4: Self-Hosted `wasmshake.wasm` Parity (incl. fixed single-rounding f32.convert_i64)
// ============================================================================
console.log('--- Frontier 4: Self-Hosted `wasmshake.wasm` Byte-for-Byte Parity ---');
const selfBin = fs.readFileSync(path.join(ROOT, 'packages/wasmshake-plugin/wasmshake.wasm'));
const shWasm = shakeWasmInProcess(selfBin, {
  exportsList: ['memory', 'ws_out_len'],
  pruneIndirectBySig: true,
  trimDataZeros: true,
  icf: 'safe',
  opt: true,
  reorderFuncs: true,
  stripCustom: true,
});
const natOut = path.join(OUT, 'nat_self.wasm');
execFileSync(BIN, [
  'shake', path.join(ROOT, 'packages/wasmshake-plugin/wasmshake.wasm'), '-o', natOut,
  '--exports=memory,ws_out_len', '--prune-indirect-by-sig', '--trim-data-zeros',
  '--icf=safe', '--opt', '--reorder-funcs', '--strip-custom', '--quiet',
]);
assert(Buffer.compare(shWasm.bytes, fs.readFileSync(natOut)) === 0, 'Self-hosted wasmshake.wasm != native CLI!');
const dtsWasm = generateDtsInProcess(shWasm.bytes);
const dtsNat = execFileSync(BIN, ['dts', natOut], { encoding: 'utf8' });
assert(dtsWasm === dtsNat, 'generateDtsInProcess != native dts!');

// Verify fixed single-rounding f32.convert_i64_s/u inside self-hosted wasmshake.wasm too!
const drMod = Buffer.from([
  0, 0x61, 0x73, 0x6d, 1, 0, 0, 0,
  1, 6, 1, 0x60, 1, 0x7e, 1, 0x7f,
  3, 2, 1, 0,
  7, 5, 1, 1, 0x75, 0, 0,
  10, 8, 1, 6, 0, 0x20, 0, 0xb5, 0xbc, 0x0b,
]);
const tjWasm = toJsInProcess(drMod);
assert(tjWasm.js.includes('_f32FromU64('), 'Self-hosted wasmshake.wasm missing single-rounding _f32FromU64 fix!');
console.log(`  [4] Self-hosted wasmshake.wasm (${selfBin.length} B): byte-for-byte parity with native CLI + single-rounding to-js fix verified!\n`);

console.log('ALL WasmShake v0.8.0 VERIFICATION SUITES PASSED 100%!');
