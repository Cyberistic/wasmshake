#!/usr/bin/env node
// Live Strict `workerd` Sandbox Verification for WasmShake v0.10.0 Cloudflare Workers
// Pre-Compiled Callback Trampoline Pool (`--cf-trampolines`, DEFAULT ON in `wasmshake edge`)
// & `wasmshake-plugin/cf-workers` (`createCfTrampolineRuntime` + `patchEmscriptenForWorkers`):
//
// Proves the `dot-do/pglite` Cloudflare Workers fix with ZERO C/C++ source forks:
//   1. Builds a Wasm module with an existing indirect `funcref` table (`table 0`) containing
//      an existing Wasm function at slot 1 AND `call_indirect` callback dispatchers
//      (simulating Emscripten's `addFunction` callback registration for PGlite `read`/`write` hooks!).
//   2. Runs `wasmshake edge` (DEFAULT `--cf-trampolines` ON!) AND verifies:
//      - Existing table slot 1 is NOT shifted (0 shift!)
//      - Default 22-slot trampoline pool is appended cleanly (~200-350 B overhead!)
//      - Strict `tsc --noEmit --strict --noUncheckedIndexedAccess --exactOptionalPropertyTypes`
//        passes on generated `worker.ts` + `shaken.d.ts` + `env.d.ts`!
//      - `--no-cf-trampolines` cleanly opts out; `--cf-trampolines=vi:8,iii:4` customizes slots!
//   3. Installs a STRICT Cloudflare Workers `workerd` lockdown that THROWS on:
//      - `WebAssembly.Module`, `WebAssembly.compile`, `WebAssembly.compileStreaming`,
//        `WebAssembly.instantiateStreaming`, `WebAssembly.instantiate(ArrayBuffer)`,
//        `eval`, and `new Function`!
//   4. Registers live JS callbacks via `addFunction(fn, 'iii')` and `addFunction(fn, 'vi')`,
//      invokes them FROM INSIDE Wasm via `call_indirect`, verifies existing slot 1 STILL works,
//      removes & reuses slots via `removeFunction`, verifies pool exhaustion error, and verifies
//      `patchEmscriptenForWorkers()` rewrites unmodified Emscripten glue cleanly with 0 runtime Wasm codegen!

import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  createCfTrampolineRuntime,
  patchEmscriptenForWorkers,
} from '../packages/wasmshake-plugin/cf-workers.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const BIN = path.join(ROOT, 'wasmshake');
const TSC_BIN = fs.existsSync(path.join(ROOT, 'examples/ts-e2e/node_modules/.bin/tsc'))
  ? path.join(ROOT, 'examples/ts-e2e/node_modules/.bin/tsc')
  : 'tsc';

const TMP = fs.mkdtempSync(path.join(os.tmpdir(), 'wasmshake-v010-tramp-'));

function uleb(v) {
  v = v >>> 0;
  const out = [];
  do { let b = v & 0x7f; v >>>= 7; if (v) b |= 0x80; out.push(b); } while (v);
  return out;
}
function sleb32(v) {
  v = v | 0;
  const out = [];
  let more = true;
  while (more) {
    let b = v & 0x7f; v >>= 7;
    if ((v === 0 && (b & 0x40) === 0) || (v === -1 && (b & 0x40) !== 0)) more = false;
    else b |= 0x80;
    out.push(b);
  }
  return out;
}
function encStr(s) { const b = [...Buffer.from(s, 'utf8')]; return [...uleb(b.length), ...b]; }
function encVec(items) { return [...uleb(items.length), ...items.flat()]; }
function encSec(id, body) { return [id, ...uleb(body.length), ...body]; }
function funcType(p, r) { return [0x60, ...uleb(p.length), ...p, ...uleb(r.length), ...r]; }
function encBody(locals, code) {
  const b = [...uleb(locals.length), ...locals.flatMap(([c, t]) => [...uleb(c), t]), ...code, 0x0b];
  return [...uleb(b.length), ...b];
}

// Build an Emscripten-style module simulating PGlite callback hooks:
//   - Table 0 (exported `__indirect_function_table`): funcref, min = 4
//   - Slot 1: `native_mul(a, b) -> a * b` (existing compiled Wasm callback, MUST stay at slot 1!)
//   - Export `invoke_rw_cb(cb_ptr, a, b) -> i32`: calls `call_indirect (type iii)` on table 0
//   - Export `invoke_notify_cb(cb_ptr, code) -> void`: calls `call_indirect (type vi)` on table 0
//   - Export `call_native_slot1(a, b) -> i32`: invokes table slot 1 via `call_indirect (type iii)`
//   - Export `dead_unused() -> i32`: pruned by `wasmshake edge`
function buildEmscriptenCallbackModule() {
  const I32 = 0x7f;
  const types = [
    funcType([I32, I32], [I32]),      // t0: iii (i32, i32) -> i32
    funcType([I32], []),              // t1: vi  (i32) -> void
    funcType([I32, I32, I32], [I32]), // t2: (cb_ptr, a, b) -> i32
    funcType([I32, I32], []),         // t3: (cb_ptr, code) -> void
    funcType([], [I32]),              // t4: () -> i32
  ];
  const funcs = [
    // f0 (t0): native_mul(a, b) = a * b (placed in table slot 1!)
    { t: 0, c: [0x20, 0, 0x20, 1, 0x6c] },
    // f1 (t2): invoke_rw_cb(cb, a, b) => call_indirect(t0, table 0)(a, b, cb)
    { t: 2, c: [0x20, 1, 0x20, 2, 0x20, 0, 0x11, 0, 0] },
    // f2 (t3): invoke_notify_cb(cb, code) => call_indirect(t1, table 0)(code, cb)
    { t: 3, c: [0x20, 1, 0x20, 0, 0x11, 1, 0] },
    // f3 (t0): call_native_slot1(a, b) => call_indirect(t0, table 0)(a, b, 1)
    { t: 0, c: [0x20, 0, 0x20, 1, 0x41, 1, 0x11, 0, 0] },
    // f4 (t4): dead_unused() => 999
    { t: 4, c: [0x41, ...sleb32(999)] },
  ];
  const secs = [
    encSec(1, encVec(types)),
    encSec(3, [...uleb(funcs.length), ...funcs.flatMap((f) => uleb(f.t))]),
    encSec(4, encVec([[0x70, 0x00, 4]])), // table 0: funcref, min=4
    encSec(5, encVec([[0x00, 1]])),       // memory 0: min=1
    encSec(7, encVec([
      [...encStr('memory'), 0x02, 0],
      [...encStr('__indirect_function_table'), 0x01, 0],
      [...encStr('invoke_rw_cb'), 0x00, 1],
      [...encStr('invoke_notify_cb'), 0x00, 2],
      [...encStr('call_native_slot1'), 0x00, 3],
      [...encStr('dead_unused'), 0x00, 4],
    ])),
    // Active elem flags=0, offset=1, [f0] -> native_mul sits at slot 1!
    encSec(9, encVec([[0x00, 0x41, 1, 0x0b, 1, 0]])),
    encSec(10, encVec(funcs.map((f) => encBody([], f.c)))),
  ];
  return new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, ...secs.flat()]);
}

try {
  console.log('=== WasmShake v0.10.0 CF Trampolines & Strict workerd Sandbox Verification ===\n');

  const rawMod = buildEmscriptenCallbackModule();
  assert.ok(WebAssembly.validate(rawMod), 'Synthetic Emscripten callback module must validate');
  const inPath = path.join(TMP, 'pglite_sim.wasm');
  fs.writeFileSync(inPath, rawMod);

  // 1. Run `wasmshake edge` (CF trampolines ENABLED BY DEFAULT!)
  const edgeDir = path.join(TMP, 'edge_out');
  const manifest = JSON.parse(execFileSync(BIN, [
    'edge', inPath, '-o', edgeDir,
    '--exports=memory,__indirect_function_table,invoke_rw_cb,invoke_notify_cb,call_native_slot1',
    '--worker-name=pglite-cf-edge',
    '--report-json',
  ], { encoding: 'utf8' }).trim());

  assert.equal(manifest.cfTrampolinesApplied, true, 'edge must enable CF trampolines by default!');
  assert.equal(manifest.trampolines.baseSlot, 4, 'baseSlot must equal existing table.min (4 -> 0 slot shift!)');
  assert.equal(manifest.trampolines.totalSlots, 22, 'default trampoline pool must have 22 slots');
  assert.equal(manifest.budgetOk, true);
  assert.equal(manifest.ramOk, true);

  const shakenWasm = fs.readFileSync(path.join(edgeDir, 'shaken.wasm'));
  assert.ok(WebAssembly.validate(shakenWasm), 'edge shaken.wasm with CF trampolines must validate');

  // Compare size against `--no-cf-trampolines` to measure exact binary overhead!
  const edgeNoTrampDir = path.join(TMP, 'edge_no_tramp');
  const noTrampManifest = JSON.parse(execFileSync(BIN, [
    'edge', inPath, '-o', edgeNoTrampDir,
    '--exports=memory,__indirect_function_table,invoke_rw_cb,invoke_notify_cb,call_native_slot1',
    '--no-cf-trampolines',
    '--report-json',
  ], { encoding: 'utf8' }).trim());
  assert.equal(noTrampManifest.cfTrampolinesApplied, false);
  assert.equal(noTrampManifest.trampolines, undefined);
  const overheadBytes = manifest.shakenWasmBytes - noTrampManifest.shakenWasmBytes;
  const overheadGz = manifest.shakenWasmGzipBytes - noTrampManifest.shakenWasmGzipBytes;
  console.log(`[PASS] wasmshake edge default CF trampolines: +${overheadBytes} B raw (+${overheadGz} B gz) for 22 slots across 7 sigs (${noTrampManifest.shakenWasmBytes} B -> ${manifest.shakenWasmBytes} B, baseSlot=${manifest.trampolines.baseSlot})`);
  assert.ok(overheadBytes > 100 && overheadBytes < 600, `Expected compact trampoline overhead (<600 B raw), got ${overheadBytes} B`);

  // Verify strict TypeScript on generated `worker.ts` + `shaken.d.ts` + `env.d.ts`!
  fs.writeFileSync(path.join(edgeDir, 'tsconfig.json'), JSON.stringify({
    compilerOptions: {
      target: 'ES2022', module: 'ES2022', moduleResolution: 'bundler', lib: ['ES2022', 'DOM'],
      strict: true, noUncheckedIndexedAccess: true, exactOptionalPropertyTypes: true, noEmit: true, skipLibCheck: true,
    },
    include: ['env.d.ts', 'worker.ts', 'shaken.d.ts'],
  }));
  execFileSync(TSC_BIN, ['--noEmit', '--strict', '--noUncheckedIndexedAccess', '--exactOptionalPropertyTypes', '-p', path.join(edgeDir, 'tsconfig.json')], { stdio: 'inherit' });
  console.log('[PASS] Generated edge worker.ts (with wired CF trampoline pool) passed strict tsc: 0 errors');

  // Also test `wasmshake shake --cf-trampolines=vi:2,iii:2` custom spec!
  const customOut = path.join(TMP, 'custom.wasm');
  const customRep = JSON.parse(execFileSync(BIN, [
    'shake', inPath, '-o', customOut,
    '--exports=memory,__indirect_function_table,invoke_rw_cb,invoke_notify_cb,call_native_slot1',
    '--cf-trampolines=vi:2,iii:2',
    '--report-json',
  ], { encoding: 'utf8' }).trim());
  assert.equal(customRep.trampolines.totalSlots, 4);
  assert.deepEqual(customRep.trampolines.sigs, {
    vi: { baseSlot: 4, count: 2 },
    iii: { baseSlot: 6, count: 2 },
  });
  console.log('[PASS] wasmshake shake --cf-trampolines=vi:2,iii:2 custom spec verified');

  // 2. Test `patchEmscriptenForWorkers()` on realistic Emscripten JS glue!
  const emscriptenGlueSample = `
function convertJsFunctionToWasm(func, sig) {
  var bytes = [0x00, 0x61, 0x73, 0x6d];
  var module = new WebAssembly.Module(new Uint8Array(bytes));
  return new WebAssembly.Instance(module).exports.f;
}
function addFunction(func, sig) {
  var ret = getEmptyTableSlot();
  setWasmTableEntry(ret, convertJsFunctionToWasm(func, sig));
  return ret;
}
function removeFunction(index) {
  freeTableIndexes.push(index);
}
async function instantiateArrayBuffer(binaryFile, imports) {
  if (typeof WebAssembly.instantiateStreaming === 'function') {
    return WebAssembly.instantiateStreaming(fetch(binaryFile), imports);
  }
  return WebAssembly.instantiate(binary, imports);
}
`;
  const patchedGlue = patchEmscriptenForWorkers(emscriptenGlueSample);
  assert.ok(patchedGlue.includes('Module.__wsAddFunction'), 'Patched glue must delegate addFunction');
  assert.ok(patchedGlue.includes('Module.__wsRemoveFunction'), 'Patched glue must delegate removeFunction');
  assert.ok(patchedGlue.includes('Module.wasmModule'), 'Patched glue must use pre-compiled Module.wasmModule');
  assert.equal(/\bnew\s+WebAssembly\.Module\s*\(/.test(patchedGlue), false, 'Patched glue must contain ZERO live new WebAssembly.Module() calls!');

  // Compile `shaken.wasm` ONCE (simulating Cloudflare Workers static `CompiledWasm` upload at deploy time!)
  const precompiledModule = new WebAssembly.Module(shakenWasm);

  // 3. LOCK DOWN THE SANDBOX — exact Cloudflare Workers `workerd` runtime restrictions!
  const OrigModule = WebAssembly.Module;
  const OrigCompile = WebAssembly.compile;
  const OrigCompileStreaming = WebAssembly.compileStreaming;
  const OrigInstantiateStreaming = WebAssembly.instantiateStreaming;
  const OrigInstantiate = WebAssembly.instantiate;
  const OrigEval = globalThis.eval;
  const OrigFunction = globalThis.Function;

  const denyCodegen = (name) => () => {
    throw new WebAssembly.CompileError(`workerd violation: ${name}: Wasm/JS code generation disallowed by embedder`);
  };

  WebAssembly.Module = new Proxy(OrigModule, {
    construct: denyCodegen('WebAssembly.Module()'),
    apply: denyCodegen('WebAssembly.Module()'),
  });
  WebAssembly.compile = denyCodegen('WebAssembly.compile()');
  WebAssembly.compileStreaming = denyCodegen('WebAssembly.compileStreaming()');
  WebAssembly.instantiateStreaming = denyCodegen('WebAssembly.instantiateStreaming()');
  WebAssembly.instantiate = async function (modOrBuf, imports) {
    if (!(modOrBuf instanceof OrigModule)) {
      throw new WebAssembly.CompileError('workerd violation: WebAssembly.instantiate(ArrayBuffer) disallowed!');
    }
    return OrigInstantiate.call(WebAssembly, modOrBuf, imports);
  };
  globalThis.eval = denyCodegen('eval()');
  globalThis.Function = new Proxy(OrigFunction, {
    construct: denyCodegen('new Function()'),
    apply: denyCodegen('Function()'),
  });

  try {
    // Confirm the lockdown actually rejects dynamic WebAssembly.Module() and eval()!
    assert.throws(() => new WebAssembly.Module(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0])), /disallowed by embedder/);
    assert.throws(() => globalThis.eval('1+1'), /disallowed by embedder/);
    assert.throws(() => new globalThis.Function('return 1'), /disallowed by embedder/);

    // Instantiate the pre-compiled static module with `createCfTrampolineRuntime(manifest)`!
    const rt = createCfTrampolineRuntime(manifest);
    const inst = await WebAssembly.instantiate(precompiledModule, rt.imports);
    const ex = inst.exports;

    // A. Prove existing table slot 1 (`native_mul`) was NEVER shifted!
    assert.equal(ex.call_native_slot1(6, 7), 42, 'Existing slot 1 must remain intact (0 shift!)');

    // B. Register live JS callbacks via `addFunction(fn, 'iii')` & `addFunction(fn, 'vi')`
    //    (ZERO `WebAssembly.Module()` calls!)
    const readEvents = [];
    const writeSlot = rt.addFunction((ptr, len) => ptr * 100 + len, 'iii');
    const readSlot = rt.addFunction((ptr, len) => (ptr ^ len) + 7, 'iii');
    const notifySlot = rt.addFunction((code) => { readEvents.push(code); }, 'vi');

    assert.ok(writeSlot >= 4 && readSlot >= 4 && notifySlot >= 4, 'Trampoline slots must sit after original table');
    assert.deepEqual(rt.activeSlots(), [notifySlot, writeSlot, readSlot].sort((a, b) => a - b));

    // C. Invoke JS callbacks FROM INSIDE Wasm via `call_indirect`!
    assert.equal(ex.invoke_rw_cb(writeSlot, 12, 34), 1234);
    assert.equal(ex.invoke_rw_cb(readSlot, 15, 6), (15 ^ 6) + 7);
    ex.invoke_notify_cb(notifySlot, 200);
    ex.invoke_notify_cb(notifySlot, 404);
    assert.deepEqual(readEvents, [200, 404]);

    // D. Remove & reuse slot cleanly!
    rt.removeFunction(writeSlot);
    assert.equal(rt.activeSlots().includes(writeSlot), false);
    const reusedSlot = rt.addFunction((a, b) => a - b, 'iii');
    assert.equal(reusedSlot, writeSlot, 'removeFunction must return freed slot for reuse!');
    assert.equal(ex.invoke_rw_cb(reusedSlot, 50, 8), 42);

    // E. Verify pool exhaustion throws a clean actionable error!
    const extra1 = rt.addFunction((a, b) => a + b, 'iii');
    const extra2 = rt.addFunction((a, b) => a + b, 'iii');
    assert.throws(() => rt.addFunction((a, b) => a + b, 'iii'), /pool exhausted/);
    rt.removeFunction(extra1);
    rt.removeFunction(extra2);
    rt.removeFunction(reusedSlot);
    rt.removeFunction(readSlot);
    rt.removeFunction(notifySlot);
    assert.deepEqual(rt.activeSlots(), []);

    // F. Run patched Emscripten glue end-to-end inside the SAME locked-down sandbox!
    //    Write the patched glue to an ESM temp file (no eval/new Function!) and execute it.
    const emsTestPath = path.join(TMP, 'patched_ems_test.mjs');
    fs.writeFileSync(emsTestPath, `
export async function runPatchedEmscripten(Module) {
  var binary = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0]);
  ${patchedGlue}
  const result = await instantiateArrayBuffer('ignored.wasm', Module.imports);
  if (!result || !result.instance || result.module !== Module.wasmModule) {
    throw new Error('Expected WebAssembly.instantiate(BufferSource, imports) { instance, module } contract');
  }
  const inst = result.instance;
  const cb = addFunction((a, b) => a * 10 + b, 'iii');
  const res = inst.exports.invoke_rw_cb(cb, 4, 2);
  removeFunction(cb);
  return { cb, res, hasModule: result.module === Module.wasmModule };
}
`);
    const { runPatchedEmscripten } = await import(`file://${emsTestPath}`);
    const emsRes = await runPatchedEmscripten({
      wasmModule: precompiledModule,
      imports: rt.imports,
      __wsAddFunction: rt.addFunction,
      __wsRemoveFunction: rt.removeFunction,
    });
    assert.equal(emsRes.hasModule, true, 'Patched Emscripten glue must resolve to { instance, module }');
    assert.equal(emsRes.res, 42, 'Patched Emscripten glue must execute live JS callback in locked-down workerd!');
    assert.deepEqual(rt.activeSlots(), []);

    console.log('[PASS] Strict workerd lockdown (NO WebAssembly.Module, NO compile, NO eval, NO new Function):');
    console.log('       - Existing table slot 1 preserved (0 shift): call_native_slot1(6, 7) === 42');
    console.log('       - Live JS callbacks invoked FROM Wasm via call_indirect (iii + vi): 100% PASS');
    console.log('       - Slot removal & exact reuse + pool exhaustion guard: 100% PASS');
    console.log('       - Patched Emscripten glue (addFunction/removeFunction/instantiate) live in lockdown: 100% PASS');
  } finally {
    WebAssembly.Module = OrigModule;
    WebAssembly.compile = OrigCompile;
    WebAssembly.compileStreaming = OrigCompileStreaming;
    WebAssembly.instantiateStreaming = OrigInstantiateStreaming;
    WebAssembly.instantiate = OrigInstantiate;
    globalThis.eval = OrigEval;
    globalThis.Function = OrigFunction;
  }

  console.log('\n=== v0.10.0 CF TRAMPOLINES VERIFICATION: 100% PASS ===');
} finally {
  fs.rmSync(TMP, { recursive: true, force: true });
}
