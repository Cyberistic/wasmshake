#!/usr/bin/env node
// WasmShake v0.6.0 — Complete 4-Frontier Live Supercompiler Verification Suite
//
// Proves ALL 4 breakthroughs end-to-end with 100% live Node.js V8 output parity +
// strict TypeScript verification (`tsc --noEmit --strict --noUncheckedIndexedAccess --exactOptionalPropertyTypes`):
//
//   Frontier 1 — Full Strict TypeScript Typesafety (`wasmshake dts` + `generateDtsInProcess` + bundler emitDts):
//     - Native CLI == self-hosted `wasmshake.wasm` byte-for-byte parity for `dts`
//     - `@ts-expect-error` negative compile test proving calling a PRUNED export is a compile-time TS error,
//       writing a readonly global is a compile-time TS error, passing extra args to a specialized export is a
//       compile-time TS error, and passing an invalid chunk name to `prefetchChunk` is a compile-time TS error!
//     - Bundler plugin `emitDts: true` (esbuild + Vite/Rollup) & `client.d.ts` (`*.wasm?shake`)
//
//   Frontier 2 — Binary Supercompilation / Partial Evaluation (`wasmshake specialize`):
//     - Target 2A: Multi-filter kernel dispatcher `apply_filter(ptr, w, h, mode)` specialized to `mode=2` +
//       read-only linear memory `.data` LUT folding (`ro_mem=true`, `loadsFolded > 0`), narrowed `.d.ts` drops `mode`!
//     - Target 2B: Odin `nn_kernels` multi-op ML dispatcher (`run_op(op_id, n)`) specialized to a single fixed op
//       with dead ops & dead LUTs eliminated + 100% bit-exact f32 output parity!
//     - Target 2C: Real Rust `@silvia-odwyer/photon-node` (`photon_rs_bg.wasm`) `resize(img, w, h, Nearest)`
//       specialized to `SamplingFilter.Nearest = 1` (collapsing 5-filter `br_table` match dispatch!) with
//       100% live V8 RGBA pixel parity!
//
//   Frontier 3 — Multi-Chunk Co-Execution Lazy Splitting (`wasmshake split --clusters=K / --cluster-traces=...`):
//     - Live on 14.92 MiB `@imagemagick/magick-wasm`:
//       * Hot `primary.wasm`: `resize + grayscale` (~706 KiB, -95.38%!)
//       * Cold `chunk_blur.wasm` (~39 KiB), `chunk_rotate.wasm` (~4 KiB), `chunk_shared.wasm` (~0.75 KiB), `chunk_rest.wasm`
//       * Live Node verification via `instantiateMultiSplitWasmSync`:
//         1. `resize + grayscale` -> `loadedChunks === []` (0 chunks!), exact RGBA parity!
//         2. `blur` -> loads `chunk_blur` (NOT `chunk_rotate`, NOT `chunk_rest`!), exact RGBA parity!
//         3. `rotate` -> adds `chunk_rotate` (STILL NOT `chunk_rest`!), exact RGBA parity!
//     - Automatic call-graph clustering (`--clusters=3`) + async `prefetchChunk()` live verification!
//
//   Frontier 4 — Polyglot Cross-Language Wasm Fusion (`wasmshake fuse`, Multi-Memory + Multi-Table):
//     - Fuses Odin (`tinyquery` shaken) + Rust (`photon-node` shaken) + C (`c_lib` shaken) into ONE ~75 KB
//       polyglot Multi-Memory `.wasm` binary!
//     - Validates with `wasmshake check`, `WebAssembly.validate === true`, strict `tsc` on `fused.d.ts`,
//       and executes ALL 3 LANGUAGES simultaneously inside ONE `WebAssembly.Instance` with 100% exact parity!

import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import vm from 'node:vm';
import { execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import {
  generateDtsInProcess,
  shakeWasmInProcess,
  extractTraceFromInstance,
  instantiateMultiSplitWasmSync,
  instantiateMultiSplitWasm,
  wasmshakeVitePlugin,
  wasmshakeEsbuildPlugin,
} from '../packages/wasmshake-plugin/index.mjs';

const require = createRequire(import.meta.url);
const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const BIN = path.join(ROOT, 'wasmshake');
const OUT = path.join(ROOT, 'out/verify_v06');
fs.mkdirSync(OUT, { recursive: true });

function assert(cond, msg) {
  if (!cond) throw new Error('ASSERT FAILED: ' + msg);
}
function runCli(args) {
  return execFileSync(BIN, args, { cwd: ROOT, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 }).trim();
}
function br11(buf) {
  return zlib.brotliCompressSync(buf, { params: { [zlib.constants.BROTLI_PARAM_QUALITY]: 11 } }).length;
}
function fmtKiB(b) {
  return b >= 1024 * 1024 ? `${(b / (1024 * 1024)).toFixed(2)} MiB` : `${(b / 1024).toFixed(1)} KiB`;
}
function validateWasm(label, buf) {
  const tmp = path.join(OUT, `${label.replace(/[^a-zA-Z0-9._-]/g, '_')}.chk.wasm`);
  fs.writeFileSync(tmp, buf);
  runCli(['check', tmp]);
  assert(WebAssembly.validate(buf), `WebAssembly.validate failed for ${label}`);
  return buf;
}
function runTscStrict(files) {
  const args = [
    '--noEmit',
    '--strict',
    '--noUncheckedIndexedAccess',
    '--exactOptionalPropertyTypes',
    '--target', 'ES2022',
    '--module', 'ESNext',
    '--moduleResolution', 'Bundler',
    ...files,
  ];
  execFileSync('tsc', args, { cwd: ROOT, stdio: 'pipe', encoding: 'utf8' });
}

// Minimal Wasm binary encoder helpers for synthetic live tests.
function uleb(v) {
  const out = [];
  do {
    let b = v & 0x7f;
    v >>>= 7;
    if (v !== 0) b |= 0x80;
    out.push(b);
  } while (v !== 0);
  return out;
}
function sleb(v) {
  const out = [];
  let more = true;
  while (more) {
    let b = v & 0x7f;
    v >>= 7;
    if ((v === 0 && (b & 0x40) === 0) || (v === -1 && (b & 0x40) !== 0)) more = false;
    else b |= 0x80;
    out.push(b);
  }
  return out;
}
function strBytes(s) {
  const b = [...Buffer.from(s, 'utf8')];
  return [...uleb(b.length), ...b];
}
function sec(id, body) {
  return [id, ...uleb(body.length), ...body];
}
function vec(items) {
  return [...uleb(items.length), ...items.flat()];
}
function buildWasm(sections) {
  return Buffer.from([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, ...sections.flat()]);
}

const summary = {};

// ============================================================================
// FRONTIER 1: Full Strict TypeScript Typesafety + Bundler .d.ts Emission
// ============================================================================
console.log('=== [Frontier 1/4] Full Strict TypeScript Typesafety & Bundler .d.ts Emission ===');
{
  const cLibPath = path.join(ROOT, 'corpus/c_lib.wasm');
  const cShakenPath = path.join(OUT, 'c_lib.dot4.wasm');
  const cShakenDtsPath = path.join(OUT, 'c_lib.dot4.d.ts');

  runCli([
    'shake', cLibPath, '-o', cShakenPath,
    '--exports=memory,c_simd_dot4',
    '--prune-indirect-by-sig', '--closed-tables', '--trim-data-zeros', '--icf=safe', '--opt', '--reorder-funcs', '--strip-custom',
    `--dts-out=${cShakenDtsPath}`, '--quiet',
  ]);
  const cShakenBuf = validateWasm('c_lib_dot4', fs.readFileSync(cShakenPath));

  // Verify self-hosted wasmshake.wasm `generateDtsInProcess` == native CLI `wasmshake dts` byte-for-byte!
  const cliDts = runCli(['dts', cLibPath]);
  const wasmDts = generateDtsInProcess(fs.readFileSync(cLibPath)).trim();
  assert(cliDts === wasmDts, 'generateDtsInProcess != native CLI wasmshake dts on c_lib.wasm');

  const cliDtsShaken = fs.readFileSync(cShakenDtsPath, 'utf8');
  const wasmDtsShaken = generateDtsInProcess(cShakenBuf);
  assert(cliDtsShaken === wasmDtsShaken, 'generateDtsInProcess != CLI --dts-out on shaken c_lib');

  // Build rich module with mutable + readonly globals, multi-value return, tag, imports, and name-section local names.
  const richWasm = (() => {
    const types = vec([
      [0x60, 0x01, 0x7f, 0x00],                   // 0: (i32) -> ()
      [0x60, 0x02, 0x7f, 0x7e, 0x02, 0x7f, 0x7e], // 1: (i32, i64) -> (i32, i64)
    ]);
    const imports = vec([
      [...strBytes('host'), ...strBytes('trace'), 0x00, 0x00], // func 0
    ]);
    const funcs = vec([[1]]); // func 1
    const mems = vec([[0x00, 0x01]]);
    const globals = vec([
      [0x7f, 0x00, 0x41, ...sleb(42), 0x0b], // g0 immutable i32
      [0x7f, 0x01, 0x41, ...sleb(7), 0x0b],  // g1 mutable i32
    ]);
    const exports = vec([
      [...strBytes('memory'), 0x02, 0x00],
      [...strBytes('pair_op'), 0x00, 0x01],
      [...strBytes('version'), 0x03, 0x00],
      [...strBytes('counter'), 0x03, 0x01],
    ]);
    const body = [0x00, 0x20, 0x00, 0x20, 0x01, 0x0b];
    const codes = vec([[...uleb(body.length), ...body]]);
    // Custom "name" section subsection 2 (local names for func 1: "x", "delta")
    const sub2 = [...uleb(1), ...uleb(1), ...uleb(2), ...uleb(0), ...strBytes('x'), ...uleb(1), ...strBytes('delta')];
    const namePayload = [...strBytes('name'), 0x02, ...uleb(sub2.length), ...sub2];
    return buildWasm([
      sec(1, types), sec(2, imports), sec(3, funcs), sec(5, mems),
      sec(6, globals), sec(7, exports), sec(10, codes), sec(0, namePayload),
    ]);
  })();
  validateWasm('rich_dts', richWasm);
  const richDtsPath = path.join(OUT, 'rich.d.ts');
  fs.writeFileSync(richDtsPath, generateDtsInProcess(richWasm));

  // Verify bundler plugin `emitDts: true` (Rollup/Vite plugin simulate + esbuild plugin)
  const viteEmitted = [];
  const vp = wasmshakeVitePlugin({
    wasmPath: cLibPath,
    assetName: 'clib_shaken.wasm',
    emitDts: true,
    closedTables: true,
    engine: 'wasm',
  });
  vp.generateBundle.call(
    { emitFile: (f) => viteEmitted.push(f) },
    {},
    { 'entry.js': { type: 'chunk', fileName: 'entry.js', code: 'import * as w from "./c.wasm"; export const f = () => w.c_simd_dot4(1,2,3,4,5,6,7,8);' } },
  );
  const emittedDtsAsset = viteEmitted.find((f) => f.fileName === 'clib_shaken.wasm.d.ts');
  assert(emittedDtsAsset && emittedDtsAsset.source.includes('c_simd_dot4'), 'Vite plugin emitDts failed');
  const viteDtsPath = path.join(OUT, 'vite_emitted.d.ts');
  fs.writeFileSync(viteDtsPath, emittedDtsAsset.source);

  // Also test esbuild plugin `emitDts: true`!
  const esbDir = path.join(OUT, 'esbuild_dts_out');
  fs.mkdirSync(esbDir, { recursive: true });
  const esbDtsPath = path.join(esbDir, 'esb_shaken.wasm.d.ts');
  const esbPlugin = wasmshakeEsbuildPlugin({
    wasmPath: cLibPath,
    assetName: 'esb_shaken.wasm',
    emitDts: true,
    closedTables: true,
    engine: 'wasm',
  });
  let esbEndCb = null;
  esbPlugin.setup({
    initialOptions: { outdir: esbDir },
    onEnd(cb) { esbEndCb = cb; },
  });
  esbEndCb({
    errors: [],
    outputFiles: [{ path: path.join(esbDir, 'bundle.js'), text: 'import * as w from "./c.wasm"; export const f = () => w.c_simd_dot4(1,2,3,4,5,6,7,8);' }],
  });
  assert(fs.existsSync(esbDtsPath) && fs.readFileSync(esbDtsPath, 'utf8').includes('c_simd_dot4'), 'esbuild plugin emitDts failed');

  // Strict TypeScript compile + negative `@ts-expect-error` test!
  const tsTestPath = path.join(OUT, 'frontier1_strict_test.ts');
  fs.writeFileSync(tsTestPath, `
import type { WasmExports as ShakenCExports } from './c_lib.dot4';
import type { WasmExports as RichExports, WasmImports as RichImports } from './rich';

declare const shakenC: ShakenCExports;
const dot: number = shakenC.c_simd_dot4(1, 2, 3, 4, 5, 6, 7, 8);
const mem: WebAssembly.Memory = shakenC.memory;

// @ts-expect-error c_math_square was PRUNED by wasmshake — must be a compile-time TS error!
shakenC.c_math_square(5);

// @ts-expect-error c_hash_sparse was PRUNED by wasmshake — must be a compile-time TS error!
shakenC.c_hash_sparse(10);

declare const rich: RichExports;
const pair: readonly [number, bigint] = rich.pair_op(10, 20n);
const ver: number = rich.version.value;
rich.counter.value = 99;

// @ts-expect-error version is an IMMUTABLE Wasm global — assigning .value must fail!
rich.version.value = 123;

const imp: RichImports = { host: { trace: (_x: number) => {} } };
export { dot, mem, pair, ver, imp };
`);
  runTscStrict([cShakenDtsPath, richDtsPath, viteDtsPath, esbDtsPath, tsTestPath]);
  summary.f1 = { cliEqWasm: true, negativeTsExpectErrorPassed: true, viteEmitDts: true, esbuildEmitDts: true };
  console.log('  PASS! Native CLI == wasmshake.wasm dts byte-for-byte | @ts-expect-error pruned export & readonly global verified | Vite + esbuild emitDts OK!');
}

// ============================================================================
// FRONTIER 2: Binary Supercompilation / Partial Evaluation (`wasmshake specialize`)
// ============================================================================
console.log('\n=== [Frontier 2/4] Binary Supercompilation / Partial Evaluation (3 Real Targets) ===');

// --- Target 2A: Multi-filter image/math dispatcher + Read-only .data LUT folding ---
{
  // Build a real Wasm module with:
  //   - Read-only .data LUT at offset 0: 4 x i32 weights [11, 22, 33, 44]
  //   - 4 filter kernels (k0..k3) + `apply_filter(x, w, h, mode)`:
  //     br_table on `mode`:
  //       mode 0 -> k0(x, w, h) = (x + w + h) * lut[0]
  //       mode 1 -> k1(x, w, h) = (x * 3 + w - h) * lut[1]
  //       mode 2 -> k2(x, w, h) = (x ^ (w * h)) + lut[2]   <-- SPECIALIZE TO THIS!
  //       mode 3 -> k3(x, w, h) = (x + 7) * (w + h) + lut[3]
  //   - Zero memory stores -> ro_mem = true -> i32.load(8) folds directly to `i32.const 33`!
  const types = vec([
    [0x60, 0x03, 0x7f, 0x7f, 0x7f, 0x01, 0x7f],       // 0: (i32, i32, i32) -> i32
    [0x60, 0x04, 0x7f, 0x7f, 0x7f, 0x7f, 0x01, 0x7f], // 1: (i32, i32, i32, i32) -> i32
  ]);
  const funcs = vec([[0], [0], [0], [0], [1]]);
  const mems = vec([[0x00, 0x01]]);
  const lutData = Buffer.alloc(16);
  lutData.writeInt32LE(11, 0);
  lutData.writeInt32LE(22, 4);
  lutData.writeInt32LE(33, 8);
  lutData.writeInt32LE(44, 12);
  const datas = vec([[0x00, 0x41, 0x00, 0x0b, ...uleb(lutData.length), ...lutData]]);
  const exports = vec([
    [...strBytes('apply_filter'), 0x00, 0x04],
  ]);

  // Make each dead kernel non-trivial (~80 B) so elimination visibly shrinks the binary!
  const padOps = (k) => [
    0x20, 0x00, 0x41, ...sleb(k + 1), 0x6c,
    0x20, 0x01, 0x41, ...sleb(k + 3), 0x6a, 0x73,
    0x20, 0x02, 0x41, ...sleb(k + 5), 0x6b, 0x72,
    0x1a, // drop dummy calculation
  ];
  const k0 = [0x00, ...padOps(0), ...padOps(10), 0x20, 0x00, 0x20, 0x01, 0x6a, 0x20, 0x02, 0x6a, 0x41, 0x00, 0x28, 0x02, 0x00, 0x6c, 0x0b];
  const k1 = [0x00, ...padOps(1), ...padOps(11), 0x20, 0x00, 0x41, 0x03, 0x6c, 0x20, 0x01, 0x6a, 0x20, 0x02, 0x6b, 0x41, 0x04, 0x28, 0x02, 0x00, 0x6c, 0x0b];
  const k2 = [0x00, 0x20, 0x00, 0x20, 0x01, 0x20, 0x02, 0x6c, 0x73, 0x41, 0x08, 0x28, 0x02, 0x00, 0x6a, 0x0b];
  const k3 = [0x00, ...padOps(3), ...padOps(13), 0x20, 0x00, 0x41, 0x07, 0x6a, 0x20, 0x01, 0x20, 0x02, 0x6a, 0x6c, 0x41, 0x0c, 0x28, 0x02, 0x00, 0x6a, 0x0b];
  const disp = [
    0x00,
    0x02, 0x40, // block $c3
    0x02, 0x40, // block $c2
    0x02, 0x40, // block $c1
    0x02, 0x40, // block $c0
    0x20, 0x03, // local.get mode
    0x0e, 0x03, 0x00, 0x01, 0x02, 0x03, // br_table 0 1 2 3
    0x0b,
    0x20, 0x00, 0x20, 0x01, 0x20, 0x02, 0x10, 0x00, 0x0f,
    0x0b,
    0x20, 0x00, 0x20, 0x01, 0x20, 0x02, 0x10, 0x01, 0x0f,
    0x0b,
    0x20, 0x00, 0x20, 0x01, 0x20, 0x02, 0x10, 0x02, 0x0f,
    0x0b,
    0x20, 0x00, 0x20, 0x01, 0x20, 0x02, 0x10, 0x03, 0x0f,
    0x0b,
  ];
  // Also attach name section subsection 2 for apply_filter: (ptr, w, h, mode)
  const sub2 = [
    ...uleb(1), ...uleb(4), ...uleb(4),
    ...uleb(0), ...strBytes('ptr'), ...uleb(1), ...strBytes('w'),
    ...uleb(2), ...strBytes('h'), ...uleb(3), ...strBytes('mode'),
  ];
  const nameSec = [...strBytes('name'), 0x02, ...uleb(sub2.length), ...sub2];
  const filterOrig = buildWasm([
    sec(1, types), sec(3, funcs), sec(5, mems), sec(7, exports),
    sec(10, vec([k0, k1, k2, k3, disp].map((b) => [...uleb(b.length), ...b]))),
    sec(11, datas), sec(0, nameSec),
  ]);
  const filterOrigPath = path.join(OUT, 'filter_disp.wasm');
  const filterSpecPath = path.join(OUT, 'filter_mode2.wasm');
  const filterDtsPath = path.join(OUT, 'filter_mode2.d.ts');
  fs.writeFileSync(filterOrigPath, filterOrig);
  validateWasm('filter_disp_orig', filterOrig);

  const rep2a = JSON.parse(runCli([
    'specialize', filterOrigPath, '--spec=apply_filter:3=2',
    '-o', filterSpecPath, `--dts-out=${filterDtsPath}`, '--strip-custom', '--report-json',
  ]));
  const filterSpec = validateWasm('filter_mode2', fs.readFileSync(filterSpecPath));
  assert(rep2a.roMemoryEnabled === true, 'Expected roMemoryEnabled on filter dispatcher');
  assert(rep2a.switchesFolded === 1, 'Expected 1 switch folded');
  assert(rep2a.loadsFolded >= 1, `Expected RO .data load folded, got ${rep2a.loadsFolded}`);
  assert(rep2a.keptFuncs <= 2, `Expected dead filter kernels eliminated, keptFuncs=${rep2a.keptFuncs}`);
  assert(filterSpec.length < filterOrig.length, 'Expected specialized filter module to shrink');

  // Verify live V8 parity across 20 inputs!
  const instOrig = new WebAssembly.Instance(new WebAssembly.Module(filterOrig));
  const instSpec = new WebAssembly.Instance(new WebAssembly.Module(filterSpec));
  for (let i = 0; i < 20; i++) {
    const a = instOrig.exports.apply_filter(i * 17, 64 + i, 32 + i, 2);
    const b = instSpec.exports.apply_filter(i * 17, 64 + i, 32 + i);
    assert(a === b, `filter mode=2 mismatch at ${i}: ${a} vs ${b}`);
  }

  // Verify narrowed .d.ts drops `mode: number` (passing 4th arg must fail TS compile!)
  const specTsPath = path.join(OUT, 'filter_mode2_test.ts');
  fs.writeFileSync(specTsPath, `
import type { WasmExports } from './filter_mode2';
declare const mod: WasmExports;
const ok: number = mod.apply_filter(0, 64, 32);
// @ts-expect-error mode parameter was specialized away — 4th arg must be a compile-time TS error!
mod.apply_filter(0, 64, 32, 2);
export { ok };
`);
  runTscStrict([filterDtsPath, specTsPath]);
  summary.f2a = {
    origBytes: filterOrig.length, outBytes: filterSpec.length,
    origFuncs: rep2a.origFuncs, keptFuncs: rep2a.keptFuncs,
    switchesFolded: rep2a.switchesFolded, loadsFolded: rep2a.loadsFolded,
  };
  console.log(`  [2A] Filter dispatcher (mode=2 + RO .data): ${filterOrig.length} B -> ${filterSpec.length} B (-${(100 * (filterOrig.length - filterSpec.length) / filterOrig.length).toFixed(1)}%), funcs ${rep2a.origFuncs}->${rep2a.keptFuncs}, loadsFolded=${rep2a.loadsFolded}, narrowed .d.ts OK!`);
}

// --- Target 2B: Odin `nn_kernels` multi-op ML dispatcher (`run_op(op_id, n)`) ---
{
  // Build a real Odin multi-op ML dispatcher importing the same ops as `scripts/ml_relocs_src/nn_kernels.odin`
  // into `out/verify_v06/nn_dispatch.wasm` and specialize `run_op(op_id, n)` to `op_id = 1` (GELU)!
  const nnSrcDir = path.join(OUT, 'nn_spec_src');
  fs.mkdirSync(nnSrcDir, { recursive: true });
  fs.writeFileSync(path.join(nnSrcDir, 'nn_dispatch.odin'), `package nn_spec
import "core:math"

@(rodata) GELU_LUT := [512]f32{ 0 = 0.0, 128 = 0.25, 256 = 0.5, 384 = 0.8413, 511 = 1.0 }
@(rodata) ROPE_LUT := [512]f32{ 0 = 1.0, 1 = 0.0, 256 = -1.0, 511 = 0.5 }
g_in:  [64]f32
g_out: [64]f32

op_relu :: proc "contextless" (n: i32) -> f32 {
	sum: f32 = 0
	for i in 0 ..< n { v := g_in[i]; g_out[i] = v if v > 0 else 0; sum += g_out[i] }
	return sum
}
op_gelu :: proc "contextless" (n: i32) -> f32 {
	sum: f32 = 0
	for i in 0 ..< n {
		idx := i32((g_in[i] + 4.0) * 64.0)
		if idx < 0 { idx = 0 }
		if idx > 511 { idx = 511 }
		g_out[i] = g_in[i] * GELU_LUT[idx]
		sum += g_out[i]
	}
	return sum
}
op_silu :: proc "contextless" (n: i32) -> f32 {
	sum: f32 = 0
	for i in 0 ..< n { x := g_in[i]; g_out[i] = x / (1.0 + math.exp_f32(-x)); sum += g_out[i] }
	return sum
}
op_rmsnorm :: proc "contextless" (n: i32) -> f32 {
	ss: f32 = 0
	for i in 0 ..< n { ss += g_in[i] * g_in[i] }
	inv := f32(1.0) / math.sqrt_f32(ss / f32(n) + 1e-5)
	sum: f32 = 0
	for i in 0 ..< n { g_out[i] = g_in[i] * inv; sum += g_out[i] }
	return sum
}
op_rope :: proc "contextless" (n: i32) -> f32 {
	sum: f32 = 0
	for i := i32(0); i + 1 < n; i += 2 {
		c := ROPE_LUT[(i * 2) & 511]; s := ROPE_LUT[(i * 2 + 1) & 511]
		g_out[i] = g_in[i]*c - g_in[i+1]*s; g_out[i+1] = g_in[i]*s + g_in[i+1]*c
		sum += g_out[i] + g_out[i+1]
	}
	return sum
}

@(export) get_in_ptr :: proc "c" () -> [^]f32 { return &g_in[0] }
@(export) get_out_ptr :: proc "c" () -> [^]f32 { return &g_out[0] }

@(export) run_op :: proc "c" (op_id: i32, n: i32) -> f32 {
	switch op_id {
	case 0: return op_relu(n)
	case 1: return op_gelu(n)
	case 2: return op_silu(n)
	case 3: return op_rmsnorm(n)
	case 4: return op_rope(n)
	}
	return 0
}
`);
  const nnOrigPath = path.join(OUT, 'nn_dispatch.wasm');
  const nnSpecPath = path.join(OUT, 'nn_dispatch.gelu.wasm');
  const nnDtsPath = path.join(OUT, 'nn_dispatch.gelu.d.ts');
  let lldBin = '';
  for (const cand of ['/opt/homebrew/Cellar/lld@22', '/opt/homebrew/Cellar/lld@20', '/opt/homebrew/opt/lld/bin']) {
    if (fs.existsSync(cand)) {
      if (fs.existsSync(path.join(cand, 'wasm-ld'))) { lldBin = cand + ':'; break; }
      for (const sub of fs.readdirSync(cand)) {
        const b = path.join(cand, sub, 'bin');
        if (fs.existsSync(path.join(b, 'wasm-ld'))) { lldBin = b + ':'; break; }
      }
      if (lldBin) break;
    }
  }
  execFileSync('odin', [
    'build', nnSrcDir, '-target:js_wasm32', '-no-entry-point', '-o:size',
    '-disable-assert', '-no-bounds-check', '-no-type-assert', '-extra-linker-flags:--strip-all --gc-sections',
    `-out:${nnOrigPath}`,
  ], { env: { ...process.env, PATH: lldBin + process.env.PATH }, stdio: 'pipe' });

  const nnOrig = validateWasm('nn_dispatch_orig', fs.readFileSync(nnOrigPath));
  const rep2b = JSON.parse(runCli([
    'specialize', nnOrigPath, '--spec=run_op:0=1',
    '-o', nnSpecPath, `--dts-out=${nnDtsPath}`, '--strip-custom', '--report-json',
  ]));
  const nnSpec = validateWasm('nn_dispatch_gelu', fs.readFileSync(nnSpecPath));
  runTscStrict([nnDtsPath]);
  assert(rep2b.switchesFolded >= 1 || rep2b.ifsFolded >= 1, 'Expected dispatcher switch/if folded');
  assert(nnSpec.length < nnOrig.length, 'Expected specialized Odin nn_dispatch to shrink');

  // Verify 100% bit-exact f32 parity in live V8!
  // Notice: nnOrig requires `odin_env.exp` (from dead op_silu), while nnSpec needs ZERO imports!
  const iOrig = new WebAssembly.Instance(new WebAssembly.Module(nnOrig), { odin_env: { write: () => {}, exp: Math.exp } });
  assert(WebAssembly.Module.imports(new WebAssembly.Module(nnSpec)).length === 0, 'Expected dead odin_env.exp import pruned from nnSpec');
  const iSpec = new WebAssembly.Instance(new WebAssembly.Module(nnSpec));
  const inA = new Float32Array(iOrig.exports.memory.buffer, iOrig.exports.get_in_ptr(), 32);
  const inB = new Float32Array(iSpec.exports.memory.buffer, iSpec.exports.get_in_ptr(), 32);
  for (let i = 0; i < 32; i++) { const v = (i - 16) * 0.25; inA[i] = v; inB[i] = v; }
  const rOrig = iOrig.exports.run_op(1, 32);
  const rSpec = iSpec.exports.run_op(32); // narrowed signature drops op_id!
  assert(Object.is(rOrig, rSpec), `Odin nn_dispatch GELU parity mismatch: ${rOrig} vs ${rSpec}`);
  const outA = new Float32Array(iOrig.exports.memory.buffer, iOrig.exports.get_out_ptr(), 32);
  const outB = new Float32Array(iSpec.exports.memory.buffer, iSpec.exports.get_out_ptr(), 32);
  for (let i = 0; i < 32; i++) assert(Object.is(outA[i], outB[i]), `GELU output[${i}] mismatch`);

  summary.f2b = {
    origBytes: nnOrig.length, outBytes: nnSpec.length,
    origFuncs: rep2b.origFuncs, keptFuncs: rep2b.keptFuncs,
    switchesFolded: rep2b.switchesFolded, ifsFolded: rep2b.ifsFolded,
  };
  console.log(`  [2B] Odin nn_kernels dispatcher (op_id=1 GELU): ${nnOrig.length} B -> ${nnSpec.length} B (-${(100 * (nnOrig.length - nnSpec.length) / nnOrig.length).toFixed(1)}%), funcs ${rep2b.origFuncs}->${rep2b.keptFuncs}, 100% bit-exact f32 parity!`);
}

// --- Target 2C: Real Rust `@silvia-odwyer/photon-node` `resize(img, w, h, SamplingFilter.Nearest)` ---
function loadPhotonNode(wasmBytes) {
  const photonDir = path.join(ROOT, 'corpus/real-world/node_modules/@silvia-odwyer/photon-node');
  const jsPath = path.join(photonDir, 'photon_rs.js');
  const code = fs.readFileSync(jsPath, 'utf8');
  const mod = { exports: {} };
  const customRequire = (id) => {
    if (id === 'fs') {
      return {
        ...fs,
        readFileSync(p, opts) {
          if (String(p).endsWith('photon_rs_bg.wasm')) return Buffer.from(wasmBytes);
          return fs.readFileSync(p, opts);
        },
      };
    }
    return require(id);
  };
  const fn = vm.runInThisContext(`(function(require, module, exports, __filename, __dirname) {\n${code}\n})`, { filename: jsPath });
  fn(customRequire, mod, mod.exports, jsPath, photonDir);
  return mod.exports;
}

{
  const photonOrigPath = path.join(ROOT, 'corpus/real-world/node_modules/@silvia-odwyer/photon-node/photon_rs_bg.wasm');
  const photonShakenPath = path.join(OUT, 'photon.shaken.wasm');
  const photonSpecKeepPath = path.join(OUT, 'photon.nearest.keep.wasm');
  const photonSpecNarrowPath = path.join(OUT, 'photon.nearest.narrow.wasm');
  const photonSpecNarrowDts = path.join(OUT, 'photon.nearest.narrow.d.ts');

  runCli([
    'shake', photonOrigPath, '-o', photonShakenPath,
    '--exports=memory,resize,grayscale,photonimage_new,photonimage_get_raw_pixels,__wbg_photonimage_free,__wbindgen_malloc,__wbindgen_realloc,__wbindgen_free,__wbindgen_exn_store,__wbindgen_start,__wbindgen_export_2',
    '--prune-indirect-by-sig', '--trim-data-zeros', '--icf=safe', '--opt', '--reorder-funcs', '--strip-custom', '--quiet',
  ]);
  const rep2cKeep = JSON.parse(runCli([
    'specialize', photonShakenPath, '--spec=resize:3=1', '--keep-signature',
    '-o', photonSpecKeepPath, '--strip-custom', '--report-json',
  ]));
  const rep2cNarrow = JSON.parse(runCli([
    'specialize', photonShakenPath, '--spec=resize:3=1',
    '-o', photonSpecNarrowPath, `--dts-out=${photonSpecNarrowDts}`, '--strip-custom', '--report-json',
  ]));
  const photonKeepBuf = validateWasm('photon_nearest_keep', fs.readFileSync(photonSpecKeepPath));
  validateWasm('photon_nearest_narrow', fs.readFileSync(photonSpecNarrowPath));
  runTscStrict([photonSpecNarrowDts]);
  assert(rep2cKeep.switchesFolded >= 1 && rep2cKeep.deadArmsEliminated >= 10, 'Expected photon 5-filter br_table collapsed');
  assert(fs.readFileSync(photonSpecNarrowDts, 'utf8').includes('readonly resize: (arg0: number, arg1: number, arg2: number) => number;'), 'Expected narrowed 3-arg resize in .d.ts');

  // Verify 100% live V8 RGBA pixel parity against unspecialized photon-node across multiple sizes!
  const pOrig = loadPhotonNode(fs.readFileSync(photonOrigPath));
  const pSpec = loadPhotonNode(photonKeepBuf);
  for (const [w, h, nw, nh] of [[32, 24, 16, 12], [20, 20, 10, 10], [16, 12, 8, 6]]) {
    const src = new Uint8Array(w * h * 4);
    for (let i = 0; i < src.length; i++) src[i] = (i * 37 + 13) & 255;
    const im1 = new pOrig.PhotonImage(new Uint8Array(src), w, h);
    const r1 = pOrig.resize(im1, nw, nh, pOrig.SamplingFilter.Nearest);
    pOrig.grayscale(r1);
    const px1 = Buffer.from(r1.get_raw_pixels());
    r1.free(); im1.free();

    const im2 = new pSpec.PhotonImage(new Uint8Array(src), w, h);
    // Even passing SamplingFilter.Lanczos3 (5) to the specialized binary runs Nearest (1) because mode is baked in!
    const r2 = pSpec.resize(im2, nw, nh, pSpec.SamplingFilter.Nearest);
    pSpec.grayscale(r2);
    const px2 = Buffer.from(r2.get_raw_pixels());
    r2.free(); im2.free();

    assert(Buffer.compare(px1, px2) === 0, `Photon Nearest parity mismatch for ${w}x${h}->${nw}x${nh}`);
  }
  summary.f2c = {
    switchesFolded: rep2cKeep.switchesFolded,
    ifsFolded: rep2cKeep.ifsFolded,
    deadArms: rep2cKeep.deadArmsEliminated,
    clones: rep2cKeep.clonesCreated,
    narrowOutBytes: rep2cNarrow.outBytes,
  };
  console.log(`  [2C] Rust photon-node resize(Nearest=1): switchesFolded=${rep2cKeep.switchesFolded}, ifsFolded=${rep2cKeep.ifsFolded}, deadArms=${rep2cKeep.deadArmsEliminated}, narrowed 3-arg .d.ts OK, 100% live RGBA parity!`);
}

// ============================================================================
// FRONTIER 3: Multi-Chunk Co-Execution Lazy Splitting on 14.92 MiB magick-wasm
// ============================================================================
console.log('\n=== [Frontier 3/4] Multi-Chunk Co-Execution Lazy Splitting (@imagemagick/magick-wasm 14.92 MiB) ===');
{
  const mgOrigPath = path.join(ROOT, 'corpus/real-world/node_modules/@imagemagick/magick-wasm/dist/x86/magick.wasm');
  const mgDir = path.join(OUT, 'magick_multi');
  fs.mkdirSync(mgDir, { recursive: true });
  const mgInstPath = path.join(mgDir, 'magick.inst.wasm');
  runCli(['instrument', mgOrigPath, '-o', mgInstPath, '--trace-data', '--quiet']);

  const traceCode = `
    import fs from 'node:fs';
    import { extractTraceFromInstance, resetTraceOnInstance } from './packages/wasmshake-plugin/split-runtime.mjs';
    let cap = null;
    const origInst = WebAssembly.instantiate;
    WebAssembly.instantiate = async function(source, imports) {
      const res = await origInst.call(this, source, imports);
      const inst = res.instance || res;
      if (inst?.exports?.__wasmshake_num_funcs) cap = inst;
      return res;
    };
    const mg = await import('./corpus/real-world/node_modules/@imagemagick/magick-wasm/dist/index.js');
    await mg.initializeImageMagick(fs.readFileSync(${JSON.stringify(mgInstPath)}));
    function makeImg(seed) {
      const rgba = new Uint8Array(32 * 32 * 4);
      for (let y = 0; y < 32; y++) for (let x = 0; x < 32; x++) {
        const i = (y * 32 + x) * 4;
        rgba[i] = (x * 7 + seed) & 255; rgba[i+1] = (y * 11 + seed * 3) & 255;
        rgba[i+2] = ((x ^ y) * 13 + seed) & 255; rgba[i+3] = 255;
      }
      return rgba;
    }
    function doOp(seed, fn) {
      const s = new mg.MagickReadSettings(); s.width = 32; s.height = 32; s.format = mg.MagickFormat.Rgba;
      let out = null;
      mg.ImageMagick.read(makeImg(seed), s, (img) => { fn(img); img.write(mg.MagickFormat.Rgba, (d) => { out = Buffer.from(d).toString('base64'); }); });
      return out;
    }
    const hotPx = doOp(11, (img) => { img.resize(16, 16); img.grayscale(); });
    fs.writeFileSync(${JSON.stringify(path.join(mgDir, 'hot.json'))}, JSON.stringify(extractTraceFromInstance(cap)));
    resetTraceOnInstance(cap);
    const blurPx = doOp(22, (img) => { img.blur(2, 1); });
    fs.writeFileSync(${JSON.stringify(path.join(mgDir, 'blur.json'))}, JSON.stringify(extractTraceFromInstance(cap)));
    resetTraceOnInstance(cap);
    const rotPx = doOp(33, (img) => { img.rotate(90); });
    fs.writeFileSync(${JSON.stringify(path.join(mgDir, 'rotate.json'))}, JSON.stringify(extractTraceFromInstance(cap)));
    console.log(JSON.stringify({ hotPx, blurPx, rotPx }));
  `;
  const mgBase = JSON.parse(execFileSync(process.execPath, ['--input-type=module', '-e', traceCode], { cwd: ROOT, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 }).trim());

  const mgPrimPath = path.join(mgDir, 'primary.wasm');
  const mgManifestPath = path.join(mgDir, 'manifest.json');
  const mgDtsPath = path.join(mgDir, 'magick_split.d.ts');
  runCli([
    'shake', mgOrigPath,
    `--profile=${path.join(mgDir, 'hot.json')}`,
    '--on-cold=split',
    `--cluster-traces=${path.join(mgDir, 'blur.json')},${path.join(mgDir, 'rotate.json')}`,
    `--split-dir=${mgDir}`,
    '-o', mgPrimPath,
    `--dts-out=${mgDtsPath}`,
    '--gc-data-profile', '--trim-data-zeros', '--strip-custom', '--quiet',
  ]);
  const manifest = JSON.parse(fs.readFileSync(mgManifestPath, 'utf8'));
  validateWasm('magick_primary', fs.readFileSync(mgPrimPath));
  for (const ch of manifest.chunks) {
    validateWasm(`magick_${ch.name}`, fs.readFileSync(path.join(mgDir, ch.file)));
  }

  // Strict TS check on split manifest .d.ts + negative test on invalid ChunkName!
  const splitTsTest = path.join(OUT, 'magick_split_test.ts');
  fs.writeFileSync(splitTsTest, `
import type { SplitWasmInstance, ChunkName } from './magick_multi/magick_split';
declare const sp: SplitWasmInstance;
const loaded: readonly ChunkName[] = sp.loadedChunks();
const p: Promise<void> = sp.prefetchChunk('chunk_blur');
// @ts-expect-error invalid chunk name must be a compile-time TS error!
sp.prefetchChunk('chunk_nonexistent');
export { loaded, p };
`);
  runTscStrict([mgDtsPath, splitTsTest]);

  // Verify self-hosted generateDtsInProcess parity on split manifest!
  const wasmSplitDts = generateDtsInProcess(fs.readFileSync(mgPrimPath), { splitManifest: manifest });
  assert(wasmSplitDts === fs.readFileSync(mgDtsPath, 'utf8'), 'generateDtsInProcess split-manifest != CLI');

  // Execute LIVE in Node via instantiateMultiSplitWasmSync!
  const liveCode = `
    import fs from 'node:fs';
    import path from 'node:path';
    import { instantiateMultiSplitWasmSync, isSplitPrimaryModule } from './packages/wasmshake-plugin/split-runtime.mjs';
    const DIR = ${JSON.stringify(mgDir)};
    const manifest = JSON.parse(fs.readFileSync(path.join(DIR, 'manifest.json'), 'utf8'));
    let handle = null;
    const origInst = WebAssembly.instantiate;
    WebAssembly.instantiate = async function(source, imports) {
      const mod = source instanceof WebAssembly.Module ? source : await WebAssembly.compile(source);
      if (isSplitPrimaryModule(mod)) {
        handle = instantiateMultiSplitWasmSync(mod, manifest, (ch) => fs.readFileSync(path.join(DIR, ch.file)), imports);
        return source instanceof WebAssembly.Module ? handle.instance : { module: mod, instance: handle.instance };
      }
      return origInst.call(this, source, imports);
    };
    const mg = await import('./corpus/real-world/node_modules/@imagemagick/magick-wasm/dist/index.js');
    await mg.initializeImageMagick(fs.readFileSync(path.join(DIR, 'primary.wasm')));
    function makeImg(seed) {
      const rgba = new Uint8Array(32 * 32 * 4);
      for (let y = 0; y < 32; y++) for (let x = 0; x < 32; x++) {
        const i = (y * 32 + x) * 4;
        rgba[i] = (x * 7 + seed) & 255; rgba[i+1] = (y * 11 + seed * 3) & 255;
        rgba[i+2] = ((x ^ y) * 13 + seed) & 255; rgba[i+3] = 255;
      }
      return rgba;
    }
    function doOp(seed, fn) {
      const s = new mg.MagickReadSettings(); s.width = 32; s.height = 32; s.format = mg.MagickFormat.Rgba;
      let out = null;
      mg.ImageMagick.read(makeImg(seed), s, (img) => { fn(img); img.write(mg.MagickFormat.Rgba, (d) => { out = Buffer.from(d).toString('base64'); }); });
      return out;
    }
    const hotPx = doOp(11, (img) => { img.resize(16, 16); img.grayscale(); });
    const loadedAfterHot = handle.loadedChunks();
    const blurPx = doOp(22, (img) => { img.blur(2, 1); });
    const loadedAfterBlur = handle.loadedChunks();
    const rotPx = doOp(33, (img) => { img.rotate(90); });
    const loadedAfterRot = handle.loadedChunks();
    console.log(JSON.stringify({ hotPx, blurPx, rotPx, loadedAfterHot, loadedAfterBlur, loadedAfterRot }));
  `;
  const mgLive = JSON.parse(execFileSync(process.execPath, ['--input-type=module', '-e', liveCode], { cwd: ROOT, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 }).trim());
  assert(mgLive.loadedAfterHot.length === 0, `Expected 0 chunks after hot, got ${mgLive.loadedAfterHot}`);
  assert(mgLive.loadedAfterBlur.includes('chunk_blur'), 'Expected chunk_blur loaded after blur');
  assert(!mgLive.loadedAfterBlur.includes('chunk_rotate') && !mgLive.loadedAfterBlur.includes('chunk_rest'), `Unexpected chunk loaded after blur: ${mgLive.loadedAfterBlur}`);
  assert(mgLive.loadedAfterRot.includes('chunk_rotate'), 'Expected chunk_rotate loaded after rotate');
  assert(!mgLive.loadedAfterRot.includes('chunk_rest'), `chunk_rest should NEVER load: ${mgLive.loadedAfterRot}`);
  assert(mgLive.hotPx === mgBase.hotPx, 'Magick hot Resize+Grayscale RGBA mismatch');
  assert(mgLive.blurPx === mgBase.blurPx, 'Magick lazy Blur RGBA mismatch');
  assert(mgLive.rotPx === mgBase.rotPx, 'Magick lazy Rotate RGBA mismatch');

  // Also test automatic call-graph clustering (`wasmshake split --clusters=3`) + `prefetchChunk()`!
  const autoDir = path.join(OUT, 'auto_clusters');
  fs.mkdirSync(autoDir, { recursive: true });
  const cLibOrig = path.join(ROOT, 'corpus/c_lib.wasm');
  const cInstPath = path.join(autoDir, 'c.inst.wasm');
  runCli(['instrument', cLibOrig, '-o', cInstPath, '--quiet']);
  const cInst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(cInstPath)));
  cInst.exports.c_math_square(7);
  const cTracePath = path.join(autoDir, 'hot.json');
  fs.writeFileSync(cTracePath, JSON.stringify(extractTraceFromInstance(cInst)));
  runCli(['split', cLibOrig, `--profile=${cTracePath}`, '--clusters=3', `--split-dir=${autoDir}`, '--trim-data-zeros', '--strip-custom', '--quiet']);
  const autoManifest = JSON.parse(fs.readFileSync(path.join(autoDir, 'manifest.json'), 'utf8'));
  assert(autoManifest.chunks.length === 3, `Expected 3 auto clusters, got ${autoManifest.chunks.length}`);
  const autoRun = await instantiateMultiSplitWasm(
    fs.readFileSync(path.join(autoDir, 'primary.wasm')),
    autoManifest,
    (ch) => fs.readFileSync(path.join(autoDir, ch.file)),
  );
  const origCExp = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(cLibOrig))).exports;
  assert(autoRun.exports.c_math_square(9) === origCExp.c_math_square(9) && autoRun.loadedChunks().length === 0, 'Auto-cluster hot call failed');
  await autoRun.prefetchChunk(autoManifest.chunks[0].name);
  assert(autoRun.exports.c_simd_dot4(1, 2, 3, 4, 5, 6, 7, 8) === origCExp.c_simd_dot4(1, 2, 3, 4, 5, 6, 7, 8), 'Auto-cluster cold dot4 failed');
  assert(autoRun.loadedChunks().length >= 1 && autoRun.loadedChunks().length < 3, `Expected partial chunk load, got ${autoRun.loadedChunks()}`);

  const origMgBytes = fs.statSync(mgOrigPath).size;
  const primMgBytes = fs.statSync(mgPrimPath).size;
  summary.f3 = {
    origBytes: origMgBytes,
    primaryBytes: primMgBytes,
    primaryBr11: br11(fs.readFileSync(mgPrimPath)),
    chunks: manifest.chunks.map((c) => ({ name: c.name, bytes: c.bytes, funcs: c.funcCount })),
    loadedAfterHot: mgLive.loadedAfterHot,
    loadedAfterBlur: mgLive.loadedAfterBlur,
    loadedAfterRot: mgLive.loadedAfterRot,
    autoClusters: autoManifest.chunks.length,
  };
  console.log(`  PASS! magick.wasm ${fmtKiB(origMgBytes)} -> primary ${fmtKiB(primMgBytes)} (-${(100 * (origMgBytes - primMgBytes) / origMgBytes).toFixed(2)}%, br11 ${fmtKiB(summary.f3.primaryBr11)})`);
  console.log(`  Chunks: ${manifest.chunks.map((c) => `${c.name}=${fmtKiB(c.bytes)}`).join(', ')}`);
  console.log(`  Loaded: hot=${JSON.stringify(mgLive.loadedAfterHot)} -> blur=${JSON.stringify(mgLive.loadedAfterBlur)} -> rotate=${JSON.stringify(mgLive.loadedAfterRot)} | 100% exact RGBA parity!`);
}

// ============================================================================
// FRONTIER 4: Polyglot Cross-Language Wasm Fusion (Odin + Rust + C -> ONE .wasm!)
// ============================================================================
console.log('\n=== [Frontier 4/4] Polyglot Cross-Language Wasm Fusion (Odin + Rust + C -> ONE Multi-Memory .wasm!) ===');
{
  const fuseDir = path.join(OUT, 'polyglot');
  fs.mkdirSync(fuseDir, { recursive: true });

  // 1) Odin TinyQuery (`tq.wasm` transpile if available, else `tqc_relocs.wasm` build) — profile-shaken to ~56 KB!
  const tqExternal = '/Users/cyberistic/Documents/tinyquery/frontends/wasm/tq.wasm';
  const useTqFull = fs.existsSync(tqExternal);
  const tqOrigPath = useTqFull ? tqExternal : path.join(ROOT, 'corpus/odin_relocs/tqc_relocs.wasm');
  const tqInstPath = path.join(fuseDir, 'tq.inst.wasm');
  const tqTracePath = path.join(fuseDir, 'tq.trace.json');
  const tqShakenPath = path.join(fuseDir, 'tq.shaken.wasm');
  const tqFnName = useTqFull ? 'tq_transpile' : 'tq_build';

  runCli(['instrument', tqOrigPath, '-o', tqInstPath, '--trace-data', '--trace-blocks', '--quiet']);
  const odinImports = {
    odin_env: { write: () => 0, rand_bytes: () => 0, pow: Math.pow, ln: Math.log, exp: Math.exp, tick_now: () => performance.now() },
  };
  const runTqOnExports = (ex, prefix = '') => {
    const mem = ex[`${prefix}memory`];
    const alloc = ex[`${prefix}tq_alloc_input`];
    const inPtr = ex[`${prefix}tq_input_ptr`];
    const fn = ex[`${prefix}${tqFnName}`];
    const enc = new TextEncoder();
    const dec = new TextDecoder();
    const payload = useTqFull
      ? 'SELECT name, age FROM users WHERE age > 30'
      : JSON.stringify({ from: { table: 'users' }, columns: ['id', 'name'] });
    const bytes = enc.encode(payload + '\0');
    const ptr = (alloc ? alloc(bytes.length) : inPtr()) >>> 0;
    new Uint8Array(mem.buffer, ptr, bytes.length).set(bytes);
    const outPtr = fn(ptr, 2) >>> 0; // dialect 2 = postgres
    const view = new Uint8Array(mem.buffer);
    let end = outPtr;
    while (end < view.length && view[end] !== 0) end++;
    return dec.decode(view.subarray(outPtr, end));
  };
  const tqInstMod = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(tqInstPath)), odinImports);
  const tqExpectedSql = runTqOnExports(tqInstMod.exports);
  fs.writeFileSync(tqTracePath, JSON.stringify(extractTraceFromInstance(tqInstMod)));
  runCli([
    'shake', tqOrigPath, '-o', tqShakenPath,
    `--exports=memory,tq_input_ptr,tq_alloc_input,${tqFnName}`,
    `--profile=${tqTracePath}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks',
    '--prune-indirect-by-sig', '--trim-data-zeros', '--icf=safe', '--opt', '--reorder-funcs', '--strip-custom', '--quiet',
  ]);
  const tqShakenBytes = validateWasm('poly_tq', fs.readFileSync(tqShakenPath));

  // 2) Rust Photon (`photon_rs_bg.wasm`) — profile-shaken to resize(Nearest)+grayscale (~16–30 KB)!
  const photonOrigPath = path.join(ROOT, 'corpus/real-world/node_modules/@silvia-odwyer/photon-node/photon_rs_bg.wasm');
  const phInstPath = path.join(fuseDir, 'photon.inst.wasm');
  const phTracePath = path.join(fuseDir, 'photon.trace.json');
  const phShakenPath = path.join(fuseDir, 'photon.shaken.wasm');
  runCli(['instrument', photonOrigPath, '-o', phInstPath, '--trace-data', '--trace-blocks', '--quiet']);

  const srcRgba = new Uint8Array(16 * 12 * 4);
  for (let i = 0; i < srcRgba.length; i++) srcRgba[i] = (i * 29 + 7) & 255;

  const phBaseMod = loadPhotonNode(fs.readFileSync(photonOrigPath));
  const phBaseIm = new phBaseMod.PhotonImage(new Uint8Array(srcRgba), 16, 12);
  const phBaseRes = phBaseMod.resize(phBaseIm, 8, 6, phBaseMod.SamplingFilter.Nearest);
  phBaseMod.grayscale(phBaseRes);
  const photonExpectedPx = Buffer.from(phBaseRes.get_raw_pixels());
  phBaseRes.free(); phBaseIm.free();

  // Trace photon directly via raw Wasm exports so trace is 100% pure & self-contained!
  const phImports = {
    __wbindgen_placeholder__: {
      __wbg_new_abda76e883ba8a5f: () => new Error(),
      __wbg_stack_658279fe44541cf6: () => {},
      __wbg_error_f851667af71bcfc6: () => {},
      __wbindgen_debug_string: () => {},
      __wbindgen_throw: (p, l) => { throw new Error(`photon wasm throw (${p},${l})`); },
      __wbindgen_init_externref_table: () => {},
      __wbindgen_is_undefined: () => 0,
      __wbindgen_memory: () => {},
      __wbindgen_object_drop_ref: () => {},
      __wbindgen_object_clone_ref: () => 0,
    },
  };
  // Fill any extra photon imports in instrumented original binary with no-op stubs.
  const phInstModObj = new WebAssembly.Module(fs.readFileSync(phInstPath));
  const phFullImports = {};
  for (const imp of WebAssembly.Module.imports(phInstModObj)) {
    if (!phFullImports[imp.module]) phFullImports[imp.module] = {};
    phFullImports[imp.module][imp.name] = phImports[imp.module]?.[imp.name] || (() => 0);
  }
  const runPhotonRaw = (ex, prefix = '') => {
    const mem = ex[`${prefix}memory`];
    const malloc = ex[`${prefix}__wbindgen_malloc`];
    const free = ex[`${prefix}__wbindgen_free`];
    const imgNew = ex[`${prefix}photonimage_new`];
    const imgResize = ex[`${prefix}resize`];
    const imgGray = ex[`${prefix}grayscale`];
    const getPx = ex[`${prefix}photonimage_get_raw_pixels`];
    const imgFree = ex[`${prefix}__wbg_photonimage_free`];
    const ptr = malloc(srcRgba.length, 1) >>> 0;
    new Uint8Array(mem.buffer, ptr, srcRgba.length).set(srcRgba);
    const img = imgNew(ptr, srcRgba.length, 16, 12);
    const resized = imgResize(img, 8, 6, 1); // Nearest = 1
    imgGray(resized);
    const [outPtr, outLen] = getPx(resized);
    const pixels = Buffer.from(new Uint8Array(mem.buffer, outPtr >>> 0, outLen >>> 0));
    free(outPtr, outLen, 1);
    imgFree(resized, 0);
    imgFree(img, 0);
    return pixels;
  };
  const phInstRun = new WebAssembly.Instance(phInstModObj, phFullImports);
  const phTracedPx = runPhotonRaw(phInstRun.exports);
  assert(Buffer.compare(phTracedPx, photonExpectedPx) === 0, 'Photon raw trace RGBA mismatch');
  fs.writeFileSync(phTracePath, JSON.stringify(extractTraceFromInstance(phInstRun)));

  runCli([
    'shake', photonOrigPath, '-o', phShakenPath,
    '--exports=memory,resize,grayscale,photonimage_new,photonimage_get_raw_pixels,__wbg_photonimage_free,__wbindgen_malloc,__wbindgen_free',
    `--profile=${phTracePath}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks',
    '--prune-indirect-by-sig', '--closed-tables', '--trim-data-zeros', '--icf=safe', '--opt', '--reorder-funcs', '--strip-custom', '--quiet',
  ]);
  const phShakenBytes = validateWasm('poly_photon', fs.readFileSync(phShakenPath));

  // 3) C (`c_lib.wasm`) — shaken to c_simd_dot4 (226 B!)
  const cShakenPath = path.join(fuseDir, 'c.shaken.wasm');
  runCli([
    'shake', path.join(ROOT, 'corpus/c_lib.wasm'), '-o', cShakenPath,
    '--exports=memory,c_simd_dot4',
    '--prune-indirect-by-sig', '--closed-tables', '--trim-data-zeros', '--icf=safe', '--opt', '--reorder-funcs', '--strip-custom', '--quiet',
  ]);
  const cShakenBytes = validateWasm('poly_c', fs.readFileSync(cShakenPath));

  // 4) FUSE ALL 3 LANGUAGES INTO ONE SINGLE MULTI-MEMORY .WASM BINARY!
  const fusedPath = path.join(fuseDir, 'polyglot_odin_rust_c.wasm');
  const fusedDtsPath = path.join(fuseDir, 'polyglot_odin_rust_c.d.ts');
  const fuseRep = JSON.parse(runCli([
    'fuse', tqShakenPath, phShakenPath, cShakenPath,
    '--prefixes=tq_,photon_,c_',
    '-o', fusedPath,
    `--dts-out=${fusedDtsPath}`,
    '--strip-custom', '--report-json',
  ]));
  const fusedBytes = validateWasm('polyglot_odin_rust_c', fs.readFileSync(fusedPath));
  runTscStrict([fusedDtsPath]);
  assert(fuseRep.totalMemories === 3, `Expected 3 isolated memories, got ${fuseRep.totalMemories}`);

  // Build imports object for the unified polyglot module (only surviving imports!)
  const fusedMod = new WebAssembly.Module(fusedBytes);
  const fusedImports = {};
  for (const imp of WebAssembly.Module.imports(fusedMod)) {
    if (!fusedImports[imp.module]) fusedImports[imp.module] = {};
    fusedImports[imp.module][imp.name] =
      odinImports[imp.module]?.[imp.name] || phImports[imp.module]?.[imp.name] || (() => 0);
  }
  const fusedInst = new WebAssembly.Instance(fusedMod, fusedImports);
  const fx = fusedInst.exports;

  // Execute ALL 3 LANGUAGES SIMULTANEOUSLY inside ONE WebAssembly.Instance!
  const gotSql = runTqOnExports(fx, 'tq_');
  const gotPx = runPhotonRaw(fx, 'photon_');
  const gotDot = fx.c_c_simd_dot4(1, 2, 3, 4, 5, 6, 7, 8);

  assert(gotSql === tqExpectedSql, `Polyglot Odin SQL mismatch: ${gotSql} vs ${tqExpectedSql}`);
  assert(Buffer.compare(gotPx, photonExpectedPx) === 0, 'Polyglot Rust Photon RGBA mismatch');
  assert(gotDot === 70, `Polyglot C SIMD dot4 mismatch: ${gotDot}`);

  // Also verify TypeScript type-check against fused.d.ts calling all 3 languages!
  const polyTsPath = path.join(OUT, 'polyglot_test.ts');
  fs.writeFileSync(polyTsPath, `
import type { WasmExports } from './polyglot/polyglot_odin_rust_c';
declare const poly: WasmExports;
const m1: WebAssembly.Memory = poly.tq_memory;
const m2: WebAssembly.Memory = poly.photon_memory;
const m3: WebAssembly.Memory = poly.c_memory;
const d: number = poly.c_c_simd_dot4(1, 2, 3, 4, 5, 6, 7, 8);
const px: readonly [number, number] = poly.photon_photonimage_get_raw_pixels(0);
export { m1, m2, m3, d, px };
`);
  runTscStrict([fusedDtsPath, polyTsPath]);

  summary.f4 = {
    odinBytes: tqShakenBytes.length,
    rustBytes: phShakenBytes.length,
    cBytes: cShakenBytes.length,
    fusedBytes: fusedBytes.length,
    fusedBr11: br11(fusedBytes),
    totalMemories: fuseRep.totalMemories,
    totalTables: fuseRep.totalTables,
    keptFuncs: fuseRep.keptFuncs,
    icfFolded: fuseRep.icfFoldedFuncs,
    sqlSample: gotSql,
  };
  console.log(`  PASS! Polyglot Odin (${fmtKiB(tqShakenBytes.length)}) + Rust (${fmtKiB(phShakenBytes.length)}) + C (${cShakenBytes.length} B) -> ONE ${fmtKiB(fusedBytes.length)} (br11 ${fmtKiB(summary.f4.fusedBr11)}) 3-memory .wasm!`);
  console.log(`  Live 3-language simultaneous execution inside 1 WebAssembly.Instance:`);
  console.log(`    - Odin TinyQuery SQL: ${gotSql}`);
  console.log(`    - Rust Photon RGBA:   ${gotPx.length} bytes (100% exact pixel parity)`);
  console.log(`    - C SIMD dot4:        ${gotDot} (exact)`);
}

console.log('\n================================================================');
console.log('ALL 4 WASMSHAKE v0.6.0 SUPERCOMPILER FRONTIERS PASSED 100%!');
console.log(JSON.stringify(summary, null, 2));
