import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

import { splitWasmInProcess } from '../index.mjs';
import { parseWasmInterface } from '../parse-wasm.mjs';
import {
  createMarkovPrefetcher,
  instantiateMultiSplitWasm,
  instantiateMultiSplitWasmSync,
  instantiateSplitWasmESM,
  instantiateSplitWasmJSPI,
  isJspiSupported,
} from '../split-runtime.mjs';
import {
  pruneDeadLocalHelpers,
  runFixedPointDce,
  wasmshakeNitroModule,
  wasmshakeUnwasmPlugin,
} from '../unwasm.mjs';

const pkgDir = fileURLToPath(new URL('..', import.meta.url));

// ---- Minimal Wasm binary encoders for self-contained fixtures ----

function uleb(v) {
  v = v >>> 0;
  const out = [];
  do {
    let b = v & 0x7f;
    v >>>= 7;
    if (v) b |= 0x80;
    out.push(b);
  } while (v);
  return out;
}

function encStr(s) {
  const b = [...Buffer.from(s, 'utf8')];
  return [...uleb(b.length), ...b];
}

function encVec(items) {
  return [...uleb(items.length), ...items.flat()];
}

function encSec(id, body) {
  return [id, ...uleb(body.length), ...body];
}

function funcType(params, results) {
  return [0x60, ...uleb(params.length), ...params, ...uleb(results.length), ...results];
}

function encBody(locals, code) {
  const body = [
    ...uleb(locals.length),
    ...locals.flatMap(([c, t]) => [...uleb(c), t]),
    ...code,
    0x0b,
  ];
  return [...uleb(body.length), ...body];
}

function buildWasm(sections) {
  return new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, ...sections.flat()]);
}

const I32 = 0x7f;
const I64 = 0x7e;
const F64 = 0x7c;

/**
 * Build a small valid Wasm binary with a hot function (`hot_fn`) and a cold function (`cold_fn`),
 * plus exported memory, suitable for real `splitWasmInProcess`.
 */
function buildSplittableWasm() {
  const types = [
    funcType([], [I32]),       // type 0: () -> i32
    funcType([I32], [I32]),    // type 1: (i32) -> i32
  ];
  const funcs = [
    // func 0 (hot_fn): returns 42
    { t: 0, c: [0x41, 42] },
    // func 1 (cold_fn): returns x * 3 + 7
    { t: 1, c: [0x20, 0, 0x41, 3, 0x6c, 0x41, 7, 0x6a] },
  ];
  const secs = [
    encSec(1, encVec(types)),
    encSec(3, [...uleb(funcs.length), ...funcs.flatMap((f) => uleb(f.t))]),
    encSec(5, encVec([[0x00, 1]])),
    encSec(7, encVec([
      [...encStr('memory'), 0x02, 0],
      [...encStr('hot_fn'), 0x00, 0],
      [...encStr('cold_fn'), 0x00, 1],
    ])),
    encSec(10, encVec(funcs.map((f) => encBody([], f.c)))),
  ];
  return buildWasm(secs);
}

/**
 * Build a synthetic 2-chunk multi-split primary + 2 chunk modules matching wasmshake's
 * `__ws_split.load(chunkId)` + `__ws_prim` protocol for testing `instantiateMultiSplitWasm` + Markov prefetcher.
 */
function buildSyntheticMultiSplit() {
  // Primary:
  //   import __ws_split.load : (i32) -> ()
  //   global 0 (mut i32) loaded_0 = 0
  //   global 1 (mut i32) loaded_1 = 0
  //   table 0: funcref min=2 (exported as __ws_cold_tbl)
  //   func 1 (call_c0): if !loaded_0 { call load(0); loaded_0 = 1 }; call_indirect (0) -> i32
  //   func 2 (call_c1): if !loaded_1 { call load(1); loaded_1 = 1 }; call_indirect (1) -> i32
  const types = [
    funcType([I32], []),  // 0: (i32) -> ()
    funcType([], [I32]),  // 1: () -> i32
  ];
  const imports = [
    [...encStr('__ws_split'), ...encStr('load'), 0x00, 0],
  ];
  const primFuncs = [
    // func 1: call_c0
    {
      t: 1,
      c: [
        0x23, 0, 0x45, 0x04, 0x40, // global.get 0; i32.eqz; if
        0x41, 0, 0x10, 0,          // i32.const 0; call 0 (__ws_split.load)
        0x41, 1, 0x24, 0,          // i32.const 1; global.set 0
        0x0b,                      // end
        0x41, 0, 0x11, 1, 0,       // i32.const 0; call_indirect (type 1, table 0)
      ],
    },
    // func 2: call_c1
    {
      t: 1,
      c: [
        0x23, 1, 0x45, 0x04, 0x40, // global.get 1; i32.eqz; if
        0x41, 1, 0x10, 0,          // i32.const 1; call 0 (__ws_split.load)
        0x41, 1, 0x24, 1,          // i32.const 1; global.set 1
        0x0b,                      // end
        0x41, 1, 0x11, 1, 0,       // i32.const 1; call_indirect (type 1, table 0)
      ],
    },
  ];
  const primary = buildWasm([
    encSec(1, encVec(types)),
    encSec(2, encVec(imports)),
    encSec(3, [...uleb(primFuncs.length), ...primFuncs.flatMap((f) => uleb(f.t))]),
    encSec(4, encVec([[0x70, 0x00, 2]])), // funcref table min 2
    encSec(6, encVec([
      [I32, 0x01, 0x41, 0, 0x0b],
      [I32, 0x01, 0x41, 0, 0x0b],
    ])),
    encSec(7, encVec([
      [...encStr('__ws_cold_tbl'), 0x01, 0],
      [...encStr('call_c0'), 0x00, 1],
      [...encStr('call_c1'), 0x00, 2],
    ])),
    encSec(10, encVec(primFuncs.map((f) => encBody([], f.c)))),
  ]);

  function makeChunk(slot, retVal) {
    return buildWasm([
      encSec(1, encVec([funcType([], [I32])])),
      encSec(2, encVec([
        [...encStr('__ws_prim'), ...encStr('__ws_cold_tbl'), 0x01, 0x70, 0x00, 2],
      ])),
      encSec(3, [...uleb(1), ...uleb(0)]),
      // Active elem segment writing func 0 into table 0 at offset `slot`
      encSec(9, encVec([[0x00, 0x41, ...uleb(slot), 0x0b, 1, 0]])),
      encSec(10, encVec([encBody([], [0x41, ...uleb(retVal)])])),
    ]);
  }

  return {
    primary,
    chunks: {
      chunk_a: makeChunk(0, 11),
      chunk_b: makeChunk(1, 22),
    },
    manifest: {
      chunks: [
        { id: 0, name: 'chunk_a', file: 'chunk_a.wasm' },
        { id: 1, name: 'chunk_b', file: 'chunk_b.wasm' },
      ],
      prefetchHints: {
        chunk_a: ['chunk_b'],
      },
    },
  };
}

/**
 * Build a Wasm module with a 3-stage JS <-> Wasm cycle:
 *   Imports:
 *     0: env.live_imp  : () -> i32
 *     1: env.dead_imp  : () -> i32
 *     2: env.cycle_imp : () -> i32
 *   Defined funcs:
 *     3 (live_export):    call 0 (env.live_imp)
 *     4 (dead_export):    call 1 (env.dead_imp)
 *     5 (cycle_export):   call 2 (env.cycle_imp)
 *     6 (cycle_export_2): i32.const 99
 */
function buildCyclicWasm() {
  const types = [funcType([], [I32])];
  const imports = [
    [...encStr('env'), ...encStr('live_imp'), 0x00, 0],
    [...encStr('env'), ...encStr('dead_imp'), 0x00, 0],
    [...encStr('env'), ...encStr('cycle_imp'), 0x00, 0],
  ];
  const funcs = [
    { t: 0, c: [0x10, 0] },      // func 3 -> live_imp
    { t: 0, c: [0x10, 1] },      // func 4 -> dead_imp
    { t: 0, c: [0x10, 2] },      // func 5 -> cycle_imp
    { t: 0, c: [0x41, 0xe3, 0x00] }, // func 6 -> i32.const 99 (sleb128: 99 = 0x63 -> 0xe3 0x00)
  ];
  return buildWasm([
    encSec(1, encVec(types)),
    encSec(2, encVec(imports)),
    encSec(3, [...uleb(funcs.length), ...funcs.flatMap((f) => uleb(f.t))]),
    encSec(5, encVec([[0x00, 1]])),
    encSec(7, encVec([
      [...encStr('memory'), 0x02, 0],
      [...encStr('live_export'), 0x00, 3],
      [...encStr('dead_export'), 0x00, 4],
      [...encStr('cycle_export'), 0x00, 5],
      [...encStr('cycle_export_2'), 0x00, 6],
    ])),
    encSec(10, encVec(funcs.map((f) => encBody([], f.c)))),
  ]);
}

// ============================================================================
// 1. Pure-JS `parseWasmInterface` tests
// ============================================================================

test('parseWasmInterface matches WebAssembly.Module.imports/exports 100% on real wasmshake.wasm', () => {
  const bytes = readFileSync(join(pkgDir, 'wasmshake.wasm'));
  const parsed = parseWasmInterface(bytes);
  const v8Mod = new WebAssembly.Module(bytes);
  const v8Imports = WebAssembly.Module.imports(v8Mod);
  const v8Exports = WebAssembly.Module.exports(v8Mod);

  assert.equal(parsed.imports.length, v8Imports.length);
  assert.deepEqual(
    parsed.imports.map(({ module, name, kind }) => ({ module, name, kind })),
    v8Imports,
  );
  for (const imp of parsed.imports) {
    if (imp.kind === 'function') {
      assert.ok(Number.isInteger(imp.typeIndex) && imp.typeIndex >= 0 && imp.typeIndex < parsed.types.length);
    }
  }

  assert.equal(parsed.exports.length, v8Exports.length);
  assert.deepEqual(
    parsed.exports.map(({ name, kind }) => ({ name, kind })),
    v8Exports,
  );
  assert.ok(parsed.funcNames instanceof Map);
  assert.ok(parsed.types.length > 0);
});

test('parseWasmInterface decodes all import/export kinds, types, name section, and sliced buffers', () => {
  const types = [
    funcType([I32, F64], [I64]),
    funcType([], []),
  ];
  const imports = [
    [...encStr('env'), ...encStr('fn_imp'), 0x00, 0],            // function (type 0)
    [...encStr('env'), ...encStr('tbl_imp'), 0x01, 0x70, 0x01, 1, 4], // table funcref 1..4
    [...encStr('env'), ...encStr('mem_imp'), 0x02, 0x00, 1],     // memory min 1
    [...encStr('env'), ...encStr('glob_imp'), 0x03, I32, 0x00],  // immutable i32 global
  ];
  const funcs = [{ t: 1, c: [] }];
  const funcNameSubBody = encVec([
    [...uleb(0), ...encStr('imported_fn')],
    [...uleb(1), ...encStr('defined_noop')],
  ]);
  const nameSecBody = [
    ...encStr('name'),
    1, ...uleb(funcNameSubBody.length), ...funcNameSubBody,
  ];

  const wasm = buildWasm([
    encSec(1, encVec(types)),
    encSec(2, encVec(imports)),
    encSec(3, [...uleb(1), ...uleb(1)]),
    encSec(7, encVec([
      [...encStr('noop'), 0x00, 1],
      [...encStr('tbl'), 0x01, 0],
      [...encStr('mem'), 0x02, 0],
      [...encStr('glob'), 0x03, 0],
    ])),
    encSec(10, encVec(funcs.map((f) => encBody([], f.c)))),
    encSec(0, nameSecBody),
  ]);

  assert.ok(WebAssembly.validate(wasm));
  const v8Mod = new WebAssembly.Module(wasm);

  // Test with a non-zero byteOffset slice inside a larger buffer
  const padded = new Uint8Array(wasm.length + 10);
  padded.set(wasm, 5);
  const view = padded.subarray(5, 5 + wasm.length);

  const parsed = parseWasmInterface(view);
  assert.deepEqual(
    parsed.imports,
    [
      { module: 'env', name: 'fn_imp', kind: 'function', typeIndex: 0 },
      { module: 'env', name: 'tbl_imp', kind: 'table', typeIndex: null },
      { module: 'env', name: 'mem_imp', kind: 'memory', typeIndex: null },
      { module: 'env', name: 'glob_imp', kind: 'global', typeIndex: null },
    ],
  );
  assert.deepEqual(
    parsed.imports.map(({ module, name, kind }) => ({ module, name, kind })),
    WebAssembly.Module.imports(v8Mod),
  );
  assert.deepEqual(
    parsed.exports,
    [
      { name: 'noop', kind: 'function', index: 1 },
      { name: 'tbl', kind: 'table', index: 0 },
      { name: 'mem', kind: 'memory', index: 0 },
      { name: 'glob', kind: 'global', index: 0 },
    ],
  );
  assert.deepEqual(
    parsed.exports.map(({ name, kind }) => ({ name, kind })),
    WebAssembly.Module.exports(v8Mod),
  );
  assert.equal(parsed.funcNames.get(0), 'imported_fn');
  assert.equal(parsed.funcNames.get(1), 'defined_noop');
  assert.deepEqual(parsed.types[0], { kind: 'func', params: ['i32', 'f64'], results: ['i64'] });

  // Also works with ArrayBuffer directly
  const fromAb = parseWasmInterface(wasm.buffer.slice(wasm.byteOffset, wasm.byteOffset + wasm.byteLength));
  assert.equal(fromAb.exports.length, 4);
});

test('parseWasmInterface enforces strict magic, LEB128, and section bounds checks', () => {
  assert.throws(() => parseWasmInterface(new Uint8Array([0, 97, 115])), /too short/i);
  assert.throws(() => parseWasmInterface(new Uint8Array([1, 2, 3, 4, 1, 0, 0, 0])), /magic/i);
  assert.throws(() => parseWasmInterface(new Uint8Array([0, 97, 115, 109, 2, 0, 0, 0])), /version/i);

  // Section length exceeds module length
  assert.throws(
    () => parseWasmInterface(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 1, 99, 0])),
    RangeError,
  );

  // Overlong / overflow u32 LEB128 (5th byte with high bits set)
  assert.throws(
    () => parseWasmInterface(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 1, 0x80, 0x80, 0x80, 0x80, 0x10])),
    RangeError,
  );

  // Unknown section ID (99)
  assert.throws(
    () => parseWasmInterface(new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 99, 0])),
    RangeError,
  );

  // Truncated custom `name` subsection
  const badNameSec = [...encStr('name'), 1, 50, 0];
  assert.throws(
    () => parseWasmInterface(buildWasm([encSec(0, badNameSec)])),
    RangeError,
  );
});

// ============================================================================
// 2. TAGE / Markov Chunk Prefetcher tests + multi-split wiring
// ============================================================================

test('createMarkovPrefetcher: static fallback when cold, TAGE order-1/2/3 deepest-hit, confidence gate', () => {
  const prefetched = [];
  const p = createMarkovPrefetcher(
    { A: ['STATIC_B'], R: ['STATIC_FALLBACK'] },
    (name) => { prefetched.push(name); },
    { orders: [1, 2, 3], minConfidence: 0.6, maxInFlight: 2 },
  );

  // Cold start: falls back to static hints
  const coldPred = p.record('A');
  assert.equal(coldPred.length, 1);
  assert.equal(coldPred[0].chunk, 'STATIC_B');
  assert.equal(coldPred[0].source, 'static');
  assert.equal(coldPred[0].order, 0);
  assert.deepEqual(prefetched, ['STATIC_B']);

  // Train order-1: A -> B (twice)
  p.record('B');
  p.record('A');
  const ord1 = p.record('A');
  // Wait: last was A, history is [B, A, A]; let's reset cleanly to test exact order-1 / order-2 / order-3!
  p.reset();
  prefetched.length = 0;

  // Train order-1: K -> M
  p.record('K');
  p.record('M');
  const predOrd1 = p.record('K');
  assert.equal(predOrd1[0].chunk, 'M');
  assert.equal(predOrd1[0].source, 'markov');
  assert.equal(predOrd1[0].order, 1);
  assert.equal(predOrd1[0].confidence, 1);

  // Train order-2 override over order-1:
  //   X -> A -> B (2x)
  //   Y -> A -> C (3x)
  // Order-1 [A] prefers C (3/5 = 0.6), but Order-2 [X, A] prefers B (2/2 = 1.0)!
  p.reset();
  for (let i = 0; i < 2; i++) {
    p.record('X'); p.record('A'); p.record('B');
  }
  for (let i = 0; i < 3; i++) {
    p.record('Y'); p.record('A'); p.record('C');
  }
  p.record('X');
  const predOrd2 = p.record('A');
  assert.equal(predOrd2[0].chunk, 'B');
  assert.equal(predOrd2[0].order, 2);
  assert.equal(predOrd2[0].confidence, 1);

  p.record('Y');
  const predOrd2Y = p.record('A');
  assert.equal(predOrd2Y[0].chunk, 'C');
  assert.equal(predOrd2Y[0].order, 2);

  // Train order-3 override over order-2:
  //   [P, Q, R] -> Z (1x) vs [U, Q, R] -> W (3x)
  // Order-2 [Q, R] prefers W (3/4 = 0.75), but Order-3 [P, Q, R] prefers Z (1/1 = 1.0)!
  p.reset();
  for (let i = 0; i < 3; i++) {
    p.record('U'); p.record('Q'); p.record('R'); p.record('W');
  }
  p.record('P'); p.record('Q'); p.record('R'); p.record('Z');

  p.record('P'); p.record('Q');
  const predOrd3 = p.record('R');
  assert.equal(predOrd3[0].chunk, 'Z');
  assert.equal(predOrd3[0].order, 3);
  assert.equal(predOrd3[0].confidence, 1);

  // Confidence threshold fallback: 50/50 split fails minConfidence=0.6 and falls back to static hint
  p.reset();
  p.record('R'); p.record('S1');
  p.record('R'); p.record('S2');
  const lowConf = p.record('R');
  assert.equal(lowConf[0].source, 'static');
  assert.equal(lowConf[0].chunk, 'STATIC_FALLBACK');
});

test('createMarkovPrefetcher caps in-flight concurrency and supports idle scheduling + storage', async () => {
  const resolvers = [];
  const started = [];
  let maxObservedInFlight = 0;

  const p = createMarkovPrefetcher(
    { A: ['B', 'C', 'D'] },
    (name) => {
      started.push(name);
      return new Promise((resolve) => {
        resolvers.push(resolve);
      });
    },
    { maxInFlight: 1, topK: 3 },
  );

  p.record('A');
  maxObservedInFlight = Math.max(maxObservedInFlight, p.getInFlightCount());
  assert.equal(p.getInFlightCount(), 1, 'must cap in-flight prefetches at maxInFlight=1');
  assert.deepEqual(started, ['B']);

  // Attempting another dispatch while B is in-flight must be blocked
  assert.equal(p.dispatchPrefetch('C'), false);
  assert.equal(p.getInFlightCount(), 1);

  // Once B finishes, slot frees up and C can be dispatched
  resolvers.shift()();
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(p.getInFlightCount(), 0);
  assert.equal(p.dispatchPrefetch('C'), true);
  assert.equal(p.getInFlightCount(), 1);
  resolvers.shift()();
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(p.getInFlightCount(), 0);
  assert.equal(maxObservedInFlight, 1);

  // Idle scheduling + storage round-trip
  const store = new Map();
  const storage = {
    getItem: (k) => store.get(k) ?? null,
    setItem: (k, v) => store.set(k, v),
  };
  const idleDispatched = [];
  const pIdle = createMarkovPrefetcher(
    { start: ['next'] },
    (name) => { idleDispatched.push(name); },
    { idle: true, storage, storageKey: 'test-markov' },
  );
  pIdle.record('start');
  assert.equal(idleDispatched.length, 0, 'idle mode defers prefetch execution');
  await new Promise((r) => setTimeout(r, 25));
  assert.deepEqual(idleDispatched, ['next']);

  pIdle.record('next');
  const pRestored = createMarkovPrefetcher(null, () => {}, { storage, storageKey: 'test-markov' });
  const restoredPred = pRestored.record('start');
  assert.equal(restoredPred[0].chunk, 'next');
  assert.equal(restoredPred[0].source, 'markov');
});

test('instantiateMultiSplitWasm + instantiateMultiSplitWasmSync wire optional Markov prefetcher', async () => {
  const { primary, chunks, manifest } = buildSyntheticMultiSplit();
  const loadedByLoader = [];
  const loadChunk = (meta) => {
    loadedByLoader.push(meta.name);
    return chunks[meta.name];
  };

  const inst = await instantiateMultiSplitWasm(primary, manifest, loadChunk, {}, { prefetcher: true });
  assert.ok(inst.prefetcher, 'prefetcher must be attached when options.prefetcher is true');
  assert.equal(inst.exports.call_c0(), 11);
  // Allow async prefetchChunk('chunk_b') triggered by manifest.prefetchHints to settle
  await new Promise((r) => setTimeout(r, 20));
  assert.ok(inst.getStats().prefetchedChunks.includes('chunk_b'), 'chunk_b must be prefetched after chunk_a loads');
  assert.equal(inst.exports.call_c1(), 22);

  // Sync variant also wires prefetcher cleanly
  const syncInst = instantiateMultiSplitWasmSync(primary, manifest, (meta) => chunks[meta.name], {}, { prefetcher: { maxInFlight: 1 } });
  assert.equal(syncInst.exports.call_c0(), 11);
  await new Promise((r) => setTimeout(r, 20));
  assert.ok(syncInst.getStats().prefetchedChunks.includes('chunk_b'));
  assert.equal(syncInst.exports.call_c1(), 22);
});

// ============================================================================
// 3. Universal `esmImport` loader (`instantiateSplitWasmESM`) tests
// ============================================================================

test('instantiateSplitWasmESM instantiates precompiled CompiledWasm modules without new WebAssembly.Module()', async () => {
  const orig = buildSplittableWasm();
  // Profile: only func 0 (hot_fn) executed; func 1 (cold_fn) splits into secondary!
  const { primaryBytes, secondaryBytes } = splitWasmInProcess(orig, { definedFuncs: 2, executed_funcs: [0] });
  const primaryMod = new WebAssembly.Module(primaryBytes);
  const secondaryMod = new WebAssembly.Module(secondaryBytes);

  // Guard wasmApi to prove ZERO runtime compilation occurs (CF Workers / workerd invariant!)
  const noCompileWasmApi = {
    Module: class ForbiddenCompileModule {
      constructor() {
        throw new Error('Forbidden: new WebAssembly.Module() must never be called in ESM mode');
      }
      static imports(m) { return WebAssembly.Module.imports(m); }
      static exports(m) { return WebAssembly.Module.exports(m); }
    },
    Instance: WebAssembly.Instance,
    instantiate: WebAssembly.instantiate.bind(WebAssembly),
    compile() {
      throw new Error('Forbidden: WebAssembly.compile() must never be called in ESM mode');
    },
  };

  // Case 1: Direct precompiled WebAssembly.Module objects (CF Workers `import mod from './x.wasm'`)
  const direct = await instantiateSplitWasmESM(
    primaryMod,
    secondaryMod,
    {},
    { wasmApi: noCompileWasmApi, useJspi: false },
  );
  assert.equal(direct.mode, 'esm-sync');
  assert.equal(direct.exports.hot_fn(), 42);
  assert.equal(direct.getStats().loadCount, 0, 'hot call must not instantiate secondary');
  assert.equal(direct.exports.cold_fn(10), 37);
  assert.equal(direct.getStats().loadCount, 1, 'cold call must instantiate secondary once');
  assert.equal(direct.exports.cold_fn(5), 22);
  assert.equal(direct.getStats().loadCount, 1, 'subsequent cold calls must reuse secondary');

  // Case 2: Simulated `unwasm({ esmImport: true })` URL dynamic import returning `{ default: WebAssembly.Module }`
  const importedSpecs = [];
  const esmByUrl = await instantiateSplitWasmESM(
    'virtual:wasm/primary.wasm',
    'virtual:wasm/secondary.wasm',
    {},
    {
      wasmApi: noCompileWasmApi,
      useJspi: false,
      importModule: async (spec) => {
        importedSpecs.push(spec);
        if (spec.includes('primary')) return { default: primaryMod };
        return { default: secondaryMod };
      },
    },
  );
  assert.deepEqual(importedSpecs, ['virtual:wasm/primary.wasm', 'virtual:wasm/secondary.wasm']);
  assert.equal(esmByUrl.exports.hot_fn(), 42);
  assert.equal(esmByUrl.exports.cold_fn(4), 19);

  // Case 3: Rejects raw bytes (enforcing precompiled-only contract)
  await assert.rejects(
    () => instantiateSplitWasmESM(primaryBytes, secondaryBytes),
    /precompiled WebAssembly\.Module/i,
  );

  // Case 4: Lazy ESM + JSPI URL import (secondary URL is NOT imported until cold call!)
  if (isJspiSupported()) {
    const lazySpecs = [];
    const lazyEsm = await instantiateSplitWasmESM(
      'virtual:wasm/lazy-primary.wasm',
      'virtual:wasm/lazy-secondary.wasm',
      {},
      {
        useJspi: true,
        importModule: async (spec) => {
          lazySpecs.push(spec);
          await new Promise((r) => setTimeout(r, 10));
          return { default: spec.includes('primary') ? primaryMod : secondaryMod };
        },
      },
    );
    assert.equal(lazyEsm.mode, 'esm-jspi');
    assert.deepEqual(lazySpecs, ['virtual:wasm/lazy-primary.wasm'], 'secondary URL must not be imported before cold call');
    assert.equal(await lazyEsm.exports.hot_fn(), 42);
    assert.deepEqual(lazySpecs, ['virtual:wasm/lazy-primary.wasm']);
    assert.equal(await lazyEsm.exports.cold_fn(3), 16);
    assert.deepEqual(lazySpecs, ['virtual:wasm/lazy-primary.wasm', 'virtual:wasm/lazy-secondary.wasm']);
    assert.equal(lazyEsm.getStats().loadCount, 1);
  }
});

// ============================================================================
// 4. JSPI Async Lazy Splitting (`instantiateSplitWasmJSPI`) tests
// ============================================================================

test('instantiateSplitWasmJSPI: mocked WebAssembly.Suspending/promising contract test (runs on every Node)', async () => {
  const orig = buildSplittableWasm();
  const { primaryBytes, secondaryBytes } = splitWasmInProcess(orig, { definedFuncs: 2, executed_funcs: [0] });

  let suspendingWrappedFn = null;
  const promisedExportNames = [];

  class MockSuspending {
    constructor(fn) {
      this.fn = fn;
      suspendingWrappedFn = fn;
    }
  }

  const mockWasmApi = {
    Module: WebAssembly.Module,
    Instance: WebAssembly.Instance,
    compile: WebAssembly.compile.bind(WebAssembly),
    instantiate: async (modOrBytes, imports) => {
      // Replace MockSuspending instance with a harmless stub so WebAssembly.instantiate accepts it in mock mode
      const cleanImports = { ...imports };
      if (cleanImports.__ws_split && cleanImports.__ws_split.load instanceof MockSuspending) {
        cleanImports.__ws_split = { load: () => {} };
      }
      return WebAssembly.instantiate(modOrBytes, cleanImports);
    },
    Suspending: MockSuspending,
    promising: (fn) => {
      promisedExportNames.push(fn.name);
      return async (...args) => fn(...args);
    },
  };

  assert.equal(isJspiSupported(mockWasmApi), true);
  const res = await instantiateSplitWasmJSPI(
    primaryBytes,
    async () => secondaryBytes,
    {},
    { wasmApi: mockWasmApi },
  );

  assert.equal(res.mode, 'jspi');
  assert.equal(typeof suspendingWrappedFn, 'function', '__ws_split.load must be wrapped in WebAssembly.Suspending');
  assert.ok(promisedExportNames.length >= 2, 'callable exports must be wrapped in WebAssembly.promising');
  assert.ok(res.exports.memory instanceof WebAssembly.Memory, 'non-function exports (memory) must NOT be wrapped');
  assert.equal(await res.exports.hot_fn(), 42);

  // Manually invoke the suspended async loader to verify it instantiates secondary asynchronously
  assert.equal(res.getStats().loadCount, 0);
  await suspendingWrappedFn();
  assert.equal(res.getStats().secondaryLoaded, true);
  assert.equal(res.getStats().loadCount, 1);
});

test('instantiateSplitWasmJSPI: fallback and descriptive error when JSPI is unavailable', async () => {
  const orig = buildSplittableWasm();
  const { primaryBytes, secondaryBytes } = splitWasmInProcess(orig, { definedFuncs: 2, executed_funcs: [0] });

  const noJspiApi = {
    Module: WebAssembly.Module,
    Instance: WebAssembly.Instance,
    compile: WebAssembly.compile.bind(WebAssembly),
    instantiate: WebAssembly.instantiate.bind(WebAssembly),
  };
  assert.equal(isJspiSupported(noJspiApi), false);

  // Async loader without syncSecondarySource must fail with clear actionable error
  await assert.rejects(
    () => instantiateSplitWasmJSPI(primaryBytes, async () => secondaryBytes, {}, { wasmApi: noJspiApi }),
    /JSPI.*unavailable|syncSecondarySource/i,
  );

  // With options.syncSecondarySource, falls back cleanly to sync mode
  const fallback = await instantiateSplitWasmJSPI(
    primaryBytes,
    async () => secondaryBytes,
    {},
    { wasmApi: noJspiApi, syncSecondarySource: secondaryBytes },
  );
  assert.equal(fallback.mode, 'sync');
  assert.equal(fallback.exports.hot_fn(), 42);
  assert.equal(fallback.getStats().loadCount, 0);
  assert.equal(fallback.exports.cold_fn(10), 37);
  assert.equal(fallback.getStats().loadCount, 1);

  // With a synchronous loader function () => secondaryBytes, also falls back cleanly
  const syncLoaderFallback = await instantiateSplitWasmJSPI(
    primaryBytes,
    () => secondaryBytes,
    {},
    { wasmApi: noJspiApi },
  );
  assert.equal(syncLoaderFallback.mode, 'sync');
  assert.equal(syncLoaderFallback.exports.cold_fn(2), 13);
});

test(
  'instantiateSplitWasmJSPI: LIVE JSPI suspension, streaming instantiation, ArrayBuffer fallback, and retry',
  { skip: !isJspiSupported() },
  async () => {
    const orig = buildSplittableWasm();
    const { primaryBytes, secondaryBytes } = splitWasmInProcess(orig, { definedFuncs: 2, executed_funcs: [0] });

    // 1. Live JSPI + async Response with `application/wasm` -> WebAssembly.instantiateStreaming!
    let fetchCalls = 0;
    const streamingRes = await instantiateSplitWasmJSPI(
      primaryBytes,
      async () => {
        fetchCalls += 1;
        await new Promise((r) => setTimeout(r, 15));
        return new Response(secondaryBytes, {
          status: 200,
          headers: { 'content-type': 'application/wasm' },
        });
      },
    );

    assert.equal(streamingRes.mode, 'jspi');
    assert.ok(streamingRes.exports.memory instanceof WebAssembly.Memory);
    assert.equal(await streamingRes.exports.hot_fn(), 42);
    assert.equal(fetchCalls, 0, 'hot call must NOT trigger secondary load');
    assert.equal(streamingRes.getStats().loadCount, 0);

    // Cold call suspends Wasm, awaits setTimeout + instantiateStreaming, resumes and returns 10 * 3 + 7 = 37!
    const coldVal = await streamingRes.exports.cold_fn(10);
    assert.equal(coldVal, 37);
    assert.equal(fetchCalls, 1);
    assert.equal(streamingRes.getStats().secondaryLoaded, true);
    assert.equal(streamingRes.getStats().loadCount, 1);
    assert.equal(streamingRes.getStats().usedStreaming, true);

    // Subsequent cold call does not reload secondary
    assert.equal(await streamingRes.exports.cold_fn(5), 22);
    assert.equal(fetchCalls, 1);

    // 2. Live JSPI + wrong MIME Response -> falls back cleanly from instantiateStreaming to ArrayBuffer!
    const fallbackRes = await instantiateSplitWasmJSPI(
      primaryBytes,
      async () =>
        new Response(secondaryBytes, {
          status: 200,
          headers: { 'content-type': 'application/octet-stream' },
        }),
    );
    assert.equal(await fallbackRes.exports.cold_fn(4), 19);
    assert.equal(fallbackRes.getStats().usedStreaming, false);
    assert.equal(fallbackRes.getStats().loadCount, 1);

    // 3. Live JSPI + retry on transient network failure!
    let attempts = 0;
    const retryRes = await instantiateSplitWasmJSPI(
      primaryBytes,
      async () => {
        attempts += 1;
        if (attempts < 3) throw new Error(`transient failure #${attempts}`);
        return secondaryBytes;
      },
      {},
      { retries: 2, retryDelayMs: 5 },
    );
    assert.equal(await retryRes.exports.cold_fn(6), 25);
    assert.equal(attempts, 3);
    assert.equal(retryRes.getStats().retryCount, 2);
    assert.equal(retryRes.getStats().loadCount, 1);
  },
);

// ============================================================================
// 5. Bidirectional JS <-> Wasm Fixed-Point DCE + Post-unwasm + Nitro tests
// ============================================================================

test('runFixedPointDce resolves a multi-hop JS <-> Wasm dead cycle to convergence', () => {
  const cyclicWasm = buildCyclicWasm();
  assert.ok(WebAssembly.validate(cyclicWasm));

  const jsCode = `
function deadLeafHelper() {
  return inst.exports.cycle_export_2();
}
const deadMidHelper = () => deadLeafHelper();
function deadCycleHelper() {
  return inst.exports.cycle_export();
}
function unrelatedKeptHelper() {
  return 123;
}
const imports = {
  env: {
    live_imp: () => 7,
    dead_imp: () => deadCycleHelper(),
    cycle_imp: () => deadMidHelper(),
  },
};
const inst = new WebAssembly.Instance(mod, imports);
export function runApp() {
  return inst.exports.live_export() + unrelatedKeptHelper();
}
`;

  const result = runFixedPointDce({
    chunks: [{ fileName: 'entry.mjs', code: jsCode }],
    wasmBytes: cyclicWasm,
    implicitExports: ['memory'],
    maxIterations: 8,
  });

  assert.equal(result.converged, true);
  assert.equal(result.failedOpen, false);
  assert.ok(result.iterations >= 3, `expected >= 3 iterations for 3-hop cycle, got ${result.iterations}`);

  // Monotonic export shrinking across iterations:
  // iter 1 keeps [cycle_export, cycle_export_2, live_export, memory]
  // iter 2 drops cycle_export -> keeps [cycle_export_2, live_export, memory]
  // iter 3 drops cycle_export_2 -> keeps [live_export, memory]
  assert.ok(result.history[0].exportsCount > result.history[1].exportsCount);
  assert.ok(result.history[1].exportsCount > result.history[2].exportsCount);
  assert.deepEqual(result.extractedExports, ['live_export', 'memory']);

  // Verify final shaken Wasm binary via pure-JS parseWasmInterface AND live WebAssembly execution!
  assert.ok(WebAssembly.validate(result.bytes));
  const finalIface = parseWasmInterface(result.bytes);
  assert.deepEqual(
    finalIface.exports.map((e) => e.name).sort(),
    ['live_export', 'memory'],
  );
  assert.deepEqual(
    finalIface.imports.map((i) => `${i.module}.${i.name}`),
    ['env.live_imp'],
  );

  const liveInst = new WebAssembly.Instance(new WebAssembly.Module(result.bytes), {
    env: { live_imp: () => 7 },
  });
  assert.equal(liveInst.exports.live_export(), 7);

  // Verify dead import stubs AND dead transitive local helpers were stripped from JS chunk!
  const finalJs = result.chunks[0].code;
  assert.equal(finalJs.includes('dead_imp'), false, 'dead_imp stub must be stripped');
  assert.equal(finalJs.includes('cycle_imp'), false, 'cycle_imp stub must be stripped');
  assert.equal(finalJs.includes('deadCycleHelper'), false, 'deadCycleHelper must be pruned');
  assert.equal(finalJs.includes('deadMidHelper'), false, 'deadMidHelper must be pruned');
  assert.equal(finalJs.includes('deadLeafHelper'), false, 'deadLeafHelper must be pruned');
  assert.equal(finalJs.includes('live_imp'), true, 'live_imp must be preserved');
  assert.equal(finalJs.includes('unrelatedKeptHelper'), true, 'live helper must be preserved');
  assert.deepEqual(result.prunedHelpers, ['deadCycleHelper', 'deadLeafHelper', 'deadMidHelper']);

  // Bounded maxIterations: 1 stops cleanly after 1 pass and reports converged === false
  const bounded = runFixedPointDce({
    chunks: [jsCode],
    wasmBytes: cyclicWasm,
    implicitExports: ['memory'],
    maxIterations: 1,
  });
  assert.equal(bounded.iterations, 1);
  assert.equal(bounded.converged, false);
  assert.equal(typeof bounded.chunks[0], 'string');
});

test('runFixedPointDce fails open safely on dynamic export access and pruneDeadLocalHelpers respects eval/exports', () => {
  const cyclicWasm = buildCyclicWasm();
  const dynamicJs = `
const inst = new WebAssembly.Instance(mod, { env: { live_imp: () => 1, dead_imp: () => 2, cycle_imp: () => 3 } });
export function callDynamic(k) {
  return inst.exports[k]();
}
`;
  const res = runFixedPointDce({
    chunks: [dynamicJs],
    wasmBytes: cyclicWasm,
  });
  assert.equal(res.failedOpen, true);
  assert.equal(res.converged, true);
  assert.equal(res.iterations, 1);
  // All exports must be preserved when failing open
  const iface = parseWasmInterface(res.bytes);
  assert.equal(iface.exports.length, 5);

  // pruneDeadLocalHelpers must NOT remove exported functions or when eval() is present
  const evalCode = `function helper() { return 1; }\nexport function run(x) { return eval(x); }\n`;
  assert.deepEqual(pruneDeadLocalHelpers(evalCode, ['helper']).prunedHelpers, []);

  const exportedCode = `export function helper() { return 1; }\n`;
  assert.deepEqual(pruneDeadLocalHelpers(exportedCode, ['helper']).prunedHelpers, []);
});

test('wasmshakeUnwasmPlugin auto-discovers emitted .wasm assets in generateBundle, swaps in place, and emits .d.ts', () => {
  const cyclicWasm = buildCyclicWasm();
  const reports = [];
  const emittedFiles = [];

  const plugin = wasmshakeUnwasmPlugin({
    emitDts: true,
    exclude: /ignored\.wasm$/,
    onReport: (r) => reports.push(r),
  });
  plugin.configResolved({ command: 'build' });

  const bundle = {
    'entry.mjs': {
      type: 'chunk',
      fileName: 'entry.mjs',
      code: `
function deadCycleHelper() { return inst.exports.cycle_export(); }
const imports = { env: { live_imp: () => 11, dead_imp: () => deadCycleHelper(), cycle_imp: () => 0 } };
const inst = new WebAssembly.Instance(mod, imports);
export const ans = inst.exports.live_export();
`,
    },
    'wasm/app-deadbeef.wasm': {
      type: 'asset',
      fileName: 'wasm/app-deadbeef.wasm',
      source: cyclicWasm,
    },
    'wasm/ignored.wasm': {
      type: 'asset',
      fileName: 'wasm/ignored.wasm',
      source: cyclicWasm,
    },
  };

  plugin.generateBundle.call(
    {
      emitFile(file) {
        emittedFiles.push(file);
      },
    },
    {},
    bundle,
  );

  // Auto-discovered app-deadbeef.wasm and skipped ignored.wasm
  assert.equal(reports.length, 1);
  assert.equal(reports[0].fileName, 'wasm/app-deadbeef.wasm');
  assert.ok(reports[0].shakenBytes < reports[0].originalBytes);

  // Swapped in place without changing asset filename
  const swapped = bundle['wasm/app-deadbeef.wasm'].source;
  assert.ok(swapped instanceof Uint8Array);
  assert.ok(swapped.length < cyclicWasm.length);
  const iface = parseWasmInterface(swapped);
  assert.deepEqual(iface.exports.map((e) => e.name).sort(), ['live_export', 'memory']);

  // Excluded asset untouched
  assert.equal(bundle['wasm/ignored.wasm'].source, cyclicWasm);

  // Chunk had dead stubs and dead helper removed
  assert.equal(bundle['entry.mjs'].code.includes('dead_imp'), false);
  assert.equal(bundle['entry.mjs'].code.includes('deadCycleHelper'), false);

  // .d.ts emitted for swapped asset
  assert.equal(emittedFiles.length, 1);
  assert.equal(emittedFiles[0].fileName, 'wasm/app-deadbeef.wasm.d.ts');
  assert.ok(emittedFiles[0].source.includes('live_export'));

  // Serve mode is a safe no-op
  const servePlugin = wasmshakeUnwasmPlugin();
  servePlugin.configResolved({ command: 'serve' });
  const serveBundle = {
    'wasm/dev.wasm': { type: 'asset', fileName: 'wasm/dev.wasm', source: cyclicWasm },
  };
  servePlugin.generateBundle.call({}, {}, serveBundle);
  assert.equal(serveBundle['wasm/dev.wasm'].source, cyclicWasm);
});

test('wasmshakeNitroModule hooks rollup:before and inserts wasmshakeUnwasmPlugin right after unwasm', () => {
  const registeredHooks = new Map();
  const mockNitro = {
    hooks: {
      hook(name, cb) {
        registeredHooks.set(name, cb);
      },
    },
  };

  const nitroMod = wasmshakeNitroModule({ opt: true });
  assert.equal(nitroMod.name, '@wasmshake/nitro');
  nitroMod.setup(mockNitro);
  assert.ok(registeredHooks.has('rollup:before'));

  // Case 1: inserts right after `unwasm` when present
  const rollupConfig = {
    plugins: [
      { name: 'node-resolve' },
      { name: 'unwasm' },
      { name: 'terser' },
    ],
  };
  registeredHooks.get('rollup:before')(mockNitro, rollupConfig);
  assert.deepEqual(
    rollupConfig.plugins.map((p) => p.name),
    ['node-resolve', 'unwasm', 'wasmshake-unwasm', 'terser'],
  );

  // Case 2: appends when no `unwasm` plugin is listed yet
  const rollupConfigNoUnwasm = { plugins: [{ name: 'esbuild' }] };
  registeredHooks.get('rollup:before')(mockNitro, rollupConfigNoUnwasm);
  assert.deepEqual(
    rollupConfigNoUnwasm.plugins.map((p) => p.name),
    ['esbuild', 'wasmshake-unwasm'],
  );
});
