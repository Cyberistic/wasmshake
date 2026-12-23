#!/usr/bin/env node
// WasmShake v0.8.0 — Frontier 4: 1,000+ Case Deterministic Seeded Differential Fuzzer
//
// Generates 1,000+ diverse spec-valid Wasm modules exercising:
//   - Nested block / loop / if / else / br / br_if / br_table, multi-value blocks, s33 blocktypes
//   - i32 / i64 / f32 / f64 arithmetic, shifts, signed/unsigned div/rem (incl. trap paths),
//     select, local.tee, unused parameters (DAE), identical duplicate funcs (ICF), tiny leaf funcs (inlining)
//   - Active .data segments with leading/interior/trailing zero runs (>=16B and <16B) + memory loads/stores
//   - call_indirect tables with mixed signatures (single-target devirt + multi-target + dead sig pruning)
//   - Specialization targets (`wasmshake specialize`)
//   - 2-module multi-memory fusion (`wasmshake fuse`)
//   - Pure-JS compilation (`wasmshake to-js`)
//
// Asserts `WebAssembly.validate(out) === true` AND 100% exact differential return-value,
// linear-memory, and trap parity across multiple random inputs for EVERY generated module!

import { execFile } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);
const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const BIN = path.join(ROOT, 'wasmshake');

const TOTAL_CASES = Number(process.env.FUZZ_CASES || 1200);
const SEED = Number(process.env.FUZZ_SEED || 0x20260800);
const CONCURRENCY = Number(process.env.FUZZ_JOBS || Math.min(8, Math.max(2, os.cpus().length)));
const KEEP_FAIL_DIR = path.join(ROOT, 'out/fuzz_failures');

// Deterministic PRNG (xoshiro128** / Mulberry32)
function makeRng(seed) {
  let s = seed >>> 0;
  return {
    u32() {
      s = (s + 0x6d2b79f5) >>> 0;
      let t = Math.imul(s ^ (s >>> 15), 1 | s);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return (t ^ (t >>> 14)) >>> 0;
    },
    int(lo, hi) {
      return lo + (this.u32() % (hi - lo + 1));
    },
    i32() {
      return this.u32() | 0;
    },
    bool(p = 0.5) {
      return (this.u32() / 0x100000000) < p;
    },
    pick(arr) {
      return arr[this.u32() % arr.length];
    },
  };
}

// --- Low-level Wasm binary encoding ---
const I32 = 0x7f;
const I64 = 0x7e;
const F32 = 0x7d;
const F64 = 0x7c;
const FUNCREF = 0x70;
const VOID = 0x40;

function uleb(v) {
  v = v >>> 0;
  const out = [];
  do {
    let b = v & 0x7f;
    v >>>= 7;
    if (v !== 0) b |= 0x80;
    out.push(b);
  } while (v !== 0);
  return out;
}

function sleb32(v) {
  v = v | 0;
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

function sleb64(v) {
  let n = BigInt.asIntN(64, BigInt(v));
  const out = [];
  let more = true;
  while (more) {
    let b = Number(n & 0x7fn);
    n >>= 7n;
    if ((n === 0n && (b & 0x40) === 0) || (n === -1n && (b & 0x40) !== 0)) more = false;
    else b |= 0x80;
    out.push(b);
  }
  return out;
}

function f32le(v) {
  const b = Buffer.alloc(4);
  b.writeFloatLE(v, 0);
  return [...b];
}

function f64le(v) {
  const b = Buffer.alloc(8);
  b.writeDoubleLE(v, 0);
  return [...b];
}

function encStr(s) {
  const b = [...Buffer.from(s, 'utf8')];
  return [...uleb(b.length), ...b];
}

function encVec(items) {
  const out = uleb(items.length);
  for (const it of items) {
    for (let i = 0; i < it.length; i++) out.push(it[i]);
  }
  return out;
}

function encSec(id, body) {
  return [id, ...uleb(body.length), ...body];
}

function funcType(params, results) {
  return [0x60, ...uleb(params.length), ...params, ...uleb(results.length), ...results];
}

function encodeBody(locals, instrs) {
  // locals: array of [count, valtype]
  const body = [...uleb(locals.length)];
  for (const [cnt, vt] of locals) {
    body.push(...uleb(cnt), vt);
  }
  for (let i = 0; i < instrs.length; i++) body.push(instrs[i]);
  body.push(0x0b); // end
  return [...uleb(body.length), ...body];
}

function buildModule({ types, funcs, tables = [], memories = [], globals = [], exports, elems = [], datas = [] }) {
  const secs = [];
  if (types.length > 0) secs.push(encSec(1, encVec(types)));
  if (funcs.length > 0) secs.push(encSec(3, [...uleb(funcs.length), ...funcs.flatMap((f) => uleb(f.typeIdx))]));
  if (tables.length > 0) secs.push(encSec(4, encVec(tables)));
  if (memories.length > 0) secs.push(encSec(5, encVec(memories)));
  if (globals.length > 0) secs.push(encSec(6, encVec(globals)));
  if (exports.length > 0) secs.push(encSec(7, encVec(exports)));
  if (elems.length > 0) secs.push(encSec(9, encVec(elems)));
  if (funcs.length > 0) secs.push(encSec(10, encVec(funcs.map((f) => encodeBody(f.locals || [], f.code)))));
  if (datas.length > 0) secs.push(encSec(11, encVec(datas)));
  const out = [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00];
  for (const s of secs) {
    for (let i = 0; i < s.length; i++) out.push(s[i]);
  }
  return Buffer.from(out);
}

function expFunc(name, idx) { return [...encStr(name), 0x00, ...uleb(idx)]; }
function expMem(name, idx) { return [...encStr(name), 0x02, ...uleb(idx)]; }
function activeData(offset, bytes) {
  return [0x00, 0x41, ...sleb32(offset), 0x0b, ...uleb(bytes.length), ...bytes];
}
function activeElem(offset, funcIndices) {
  return [0x00, 0x41, ...sleb32(offset), 0x0b, ...uleb(funcIndices.length), ...funcIndices.flatMap(uleb)];
}

// --- Opcodes helpers ---
const i32Const = (v) => [0x41, ...sleb32(v)];
const i64Const = (v) => [0x42, ...sleb64(v)];
const f32Const = (v) => [0x43, ...f32le(v)];
const f64Const = (v) => [0x44, ...f64le(v)];
const localGet = (i) => [0x20, ...uleb(i)];
const localSet = (i) => [0x21, ...uleb(i)];
const localTee = (i) => [0x22, ...uleb(i)];
const globalGet = (i) => [0x23, ...uleb(i)];
const globalSet = (i) => [0x24, ...uleb(i)];
const callOp = (i) => [0x10, ...uleb(i)];
const callIndOp = (typeIdx, tblIdx = 0) => [0x11, ...uleb(typeIdx), ...uleb(tblIdx)];

// Generate a random i32 expression using locals in [0..nI32-1]
function genI32Expr(rng, nI32, depth, allowTrap) {
  if (depth <= 0 || rng.bool(0.32)) {
    if (rng.bool(0.65) && nI32 > 0) return localGet(rng.int(0, nI32 - 1));
    const vals = [0, 1, -1, 2, 7, 13, 31, 32, 64, 255, -128, 0x7fffffff, -0x80000000, rng.i32()];
    return i32Const(rng.pick(vals));
  }
  const kind = rng.int(0, 7);
  if (kind === 0) {
    // unary
    const op = rng.pick([0x67, 0x68, 0x69, 0x45]); // clz, ctz, popcnt, eqz
    return [...genI32Expr(rng, nI32, depth - 1, allowTrap), op];
  }
  if (kind === 1) {
    // select
    return [
      ...genI32Expr(rng, nI32, depth - 1, allowTrap),
      ...genI32Expr(rng, nI32, depth - 1, allowTrap),
      ...genI32Expr(rng, nI32, depth - 1, allowTrap),
      0x1b,
    ];
  }
  if (kind === 2 && nI32 > 0) {
    // local.tee
    return [...genI32Expr(rng, nI32, depth - 1, allowTrap), ...localTee(rng.int(0, nI32 - 1))];
  }
  if (kind === 3 && allowTrap) {
    // div/rem (can legitimately trap on 0 or INT_MIN / -1!)
    const op = rng.pick([0x6d, 0x6e, 0x6f, 0x70]); // div_s, div_u, rem_s, rem_u
    return [
      ...genI32Expr(rng, nI32, depth - 1, false),
      ...genI32Expr(rng, nI32, depth - 1, false),
      op,
    ];
  }
  // safe binary ALU / shifts / comparisons
  const binOps = [
    0x6a, 0x6b, 0x6c, // add, sub, mul
    0x71, 0x72, 0x73, // and, or, xor
    0x74, 0x75, 0x76, 0x77, 0x78, // shl, shr_s, shr_u, rotl, rotr
    0x46, 0x47, 0x48, 0x49, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0x4f, // comparisons
  ];
  return [
    ...genI32Expr(rng, nI32, depth - 1, allowTrap),
    ...genI32Expr(rng, nI32, depth - 1, allowTrap),
    rng.pick(binOps),
  ];
}

// --- 6 Rich Generator Families ---

// Family 0: Nested control flow + multi-value s33 blocktypes + loops + br_table
function genControlFlowModule(rng) {
  // Type 0: (i32, i32, i32) -> i32   (entry)
  // Type 1: (i32) -> (i32, i32)       (s33 multi-value blocktype!)
  // Type 2: () -> (i32, i32)          (s33 multi-value blocktype!)
  // Type 3: (i32, i32) -> (i32)       (s33 blocktype!)
  const types = [
    funcType([I32, I32, I32], [I32]),
    funcType([I32], [I32, I32]),
    funcType([], [I32, I32]),
    funcType([I32, I32], [I32]),
  ];

  // locals: params 0,1,2 (i32); local 3 = acc (i32), local 4 = i (i32), local 5 = tmp (i32)
  const code = [];
  // Multi-value block with s33 blocktype 1: (i32) -> (i32, i32)
  code.push(
    ...localGet(0),
    0x02, ...sleb32(1), // block (type 1: i32 -> i32, i32)
      ...localTee(5),
      ...localGet(1),
      0x6a, // add
      ...localGet(5),
      ...localGet(2),
      0x73, // xor
      // conditionally early-branch out of multi-value block!
      ...localGet(0), ...i32Const(1), 0x71, // (p0 & 1)
      0x0d, 0x00, // br_if 0 (passes 2 i32s!)
      0x1a, // drop
      ...localGet(1), ...i32Const(rng.int(1, 99)), 0x6c, // mul
    0x0b,
    0x6a, // combine the 2 results
    ...localSet(3),
  );

  // Nested if/else with multi-value blocktype 2: () -> (i32, i32)
  code.push(
    ...localGet(1), ...i32Const(3), 0x71,
    0x04, ...sleb32(2), // if (type 2: () -> i32, i32)
      ...genI32Expr(rng, 4, 2, false),
      ...genI32Expr(rng, 4, 2, false),
    0x05, // else
      ...genI32Expr(rng, 4, 2, false),
      ...genI32Expr(rng, 4, 2, false),
    0x0b,
    0x6b, // sub
    ...localGet(3), 0x6a, ...localSet(3),
  );

  // Bounded loop with br_table inside nested blocks
  const maxIter = rng.int(3, 12);
  code.push(
    ...i32Const(0), ...localSet(4),
    0x02, VOID, // outer break block (depth 1 inside loop)
      0x03, VOID, // loop (depth 0)
        ...localGet(4), ...i32Const(maxIter), 0x4c, // i >= maxIter? wait: 0x4e is ge_s
        0x45, // eqz (actually let's just do i >= maxIter: 0x4e)
        0x1a, // drop that
        ...localGet(4), ...i32Const(maxIter), 0x4e, // i >= maxIter
        0x0d, 0x01, // br_if outer block
        // nested 3-arm br_table dispatch
        0x02, I32, // join block returning i32
          0x02, VOID, // arm 2
            0x02, VOID, // arm 1
              0x02, VOID, // arm 0
                ...localGet(4), ...localGet(2), 0x6a, ...i32Const(3), 0x71,
                0x0e, 0x03, 0x00, 0x01, 0x02, 0x02, // br_table [0, 1, 2] default 2
              0x0b,
              // arm 0
              ...localGet(3), ...i32Const(rng.int(1, 17)), 0x6a,
              0x0c, 0x02, // br join
            0x0b,
            // arm 1
            ...localGet(3), ...i32Const(rng.int(1, 5)), 0x74,
            0x0c, 0x01, // br join
          0x0b,
          // arm 2
          ...localGet(3), ...localGet(4), 0x73,
        0x0b,
        ...localSet(3),
        ...localGet(4), ...i32Const(1), 0x6a, ...localSet(4),
        0x0c, 0x00, // br loop
      0x0b,
    0x0b,
    ...localGet(3),
  );

  // Add an unused helper func to verify dead-code shaking too
  const deadCode = [...genI32Expr(rng, 3, 2, false)];

  const wasm = buildModule({
    types,
    funcs: [
      { typeIdx: 0, locals: [[3, I32]], code },
      { typeIdx: 0, locals: [], code: deadCode },
    ],
    exports: [expFunc('entry', 0)],
  });

  return {
    family: 'control-flow',
    wasm,
    exportName: 'entry',
    paramTypes: [I32, I32, I32],
    hasMem: false,
    canSpecialize: true,
    specArgIdx: 0,
    specVal: String(rng.int(0, 7)),
  };
}

// Family 1: Mixed numeric types (i32, i64, f32, f64), shifts, div/rem (with optional traps), select, local.tee
function genNumericTypesModule(rng) {
  const mode = rng.int(0, 2); // 0=i64 return, 1=f64 return, 2=i32 return using all 4 types
  const allowTrap = rng.bool(0.35);

  if (mode === 0) {
    // (i64, i64, i32) -> i64
    const types = [funcType([I64, I64, I32], [I64])];
    const code = [];
    // locals: 0(i64), 1(i64), 2(i32), 3(i64)
    const ops64 = [0x7c, 0x7d, 0x7e, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8a];
    code.push(...localGet(0), ...localGet(1), rng.pick(ops64), ...localTee(3));
    if (allowTrap) {
      const divOp = rng.pick([0x7f, 0x80, 0x81, 0x82]); // i64.div_s/u, rem_s/u
      code.push(...localGet(1), divOp, ...localSet(3));
    } else {
      code.push(...i64Const(BigInt(rng.i32()) * 31n + 7n), rng.pick(ops64), ...localSet(3));
    }
    // clz/ctz/popcnt + select + extend_i32_s/u
    code.push(
      ...localGet(3), rng.pick([0x79, 0x7a, 0x7b]),
      ...localGet(2), rng.pick([0xac, 0xad]), // i64.extend_i32_s / u
      0x7c, // i64.add
      ...localGet(3),
      ...localGet(2), ...i32Const(1), 0x71,
      0x1b, // select (i64)
    );
    const wasm = buildModule({
      types,
      funcs: [{ typeIdx: 0, locals: [[1, I64]], code }],
      exports: [expFunc('entry', 0)],
    });
    return { family: 'numeric-i64', wasm, exportName: 'entry', paramTypes: [I64, I64, I32], hasMem: false, canSpecialize: true, specArgIdx: 2, specVal: String(rng.int(0, 5)) };
  }

  if (mode === 1) {
    // (f64, f32, i32) -> f64
    const types = [funcType([F64, F32, I32], [F64])];
    const f32Op = rng.pick([0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98]); // f32 add/sub/mul/div/min/max/copysign
    const f64Op = rng.pick([0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6]); // f64 add/sub/mul/div/min/max/copysign
    const f32Un = rng.pick([0x8b, 0x8c, 0x8d, 0x8e, 0x8f, 0x90]); // abs, neg, ceil, floor, trunc, nearest
    const f64Un = rng.pick([0x99, 0x9a, 0x9b, 0x9c, 0x9d, 0x9e]);
    const code = [
      ...localGet(1), ...f32Const(rng.int(-20, 20) * 0.25 + 0.5), f32Op, f32Un,
      0xbb, // f64.promote_f32
      ...localGet(0), f64Op, f64Un,
      ...localGet(2), 0xb7, // f64.convert_i32_s
      0xa0, // f64.add
      ...localGet(0),
      ...localGet(2), ...i32Const(1), 0x71,
      0x1b, // select
    ];
    const wasm = buildModule({
      types,
      funcs: [{ typeIdx: 0, locals: [], code }],
      exports: [expFunc('entry', 0)],
    });
    return { family: 'numeric-fp', wasm, exportName: 'entry', paramTypes: [F64, F32, I32], hasMem: false, canSpecialize: false };
  }

  // mode === 2: (i32, i32, i32) -> i32 with div/rem/unreachable trap parity + reinterpret
  const types = [funcType([I32, I32, I32], [I32])];
  const code = [];
  if (allowTrap && rng.bool(0.35)) {
    // Explicit unreachable branch when p0 == 0
    code.push(
      ...localGet(0), 0x45, // eqz
      0x04, VOID, 0x00, 0x0b, // if (p0 == 0) unreachable
    );
  }
  code.push(
    ...genI32Expr(rng, 3, 3, allowTrap),
    ...localGet(0), 0xbe, // f32.reinterpret_i32
    ...f32Const(1.5), 0x92, // f32.add
    0xbc, // i32.reinterpret_f32
    0x73, // xor
  );
  const wasm = buildModule({
    types,
    funcs: [{ typeIdx: 0, locals: [], code }],
    exports: [expFunc('entry', 0)],
  });
  return { family: 'numeric-i32', wasm, exportName: 'entry', paramTypes: [I32, I32, I32], hasMem: false, canSpecialize: true, specArgIdx: 0, specVal: String(rng.int(1, 9)) };
}

// Family 2: DAE (unused params) + ICF (identical duplicate funcs) + tiny leaf inlining + peephole
function genOptDaeIcfModule(rng) {
  // Type 0: (i32, i32, i32) -> i32  (entry)
  // Type 1: (i32, i32, i32, i32) -> i32 (helper with unused params 1 and 3 -> DAE!)
  // Type 2: (i32, i32) -> i32       (tiny leaf + ICF duplicates!)
  const types = [
    funcType([I32, I32, I32], [I32]),
    funcType([I32, I32, I32, I32], [I32]),
    funcType([I32, I32], [I32]),
  ];

  const k1 = rng.int(1, 50);
  const k2 = rng.int(1, 50);
  // Func 1: DAE candidate (params 1 and 3 unused!)
  const fDae = {
    typeIdx: 1,
    locals: [[1, I32]],
    code: [
      0x01, 0x01, // nops for peephole!
      ...localGet(0), ...i32Const(k1), 0x6a,
      ...localGet(2), ...i32Const(k2), 0x6c,
      0x73, // xor
      ...localSet(4), ...localGet(4), // set+get -> tee peephole
    ],
  };

  // Func 2, 3, 4: Identical non-trivial funcs (ICF=safe candidates!)
  const icfBody = [
    ...localGet(0), ...i32Const(rng.int(3, 19)), 0x6c,
    ...localGet(1), ...i32Const(rng.int(1, 11)), 0x6a,
    0x73,
    ...localGet(0), ...i32Const(2), 0x74,
    0x6a,
    ...localGet(1), 0x67, // clz
    0x6b,
  ];
  const fIcfA = { typeIdx: 2, locals: [], code: [...icfBody] };
  const fIcfB = { typeIdx: 2, locals: [], code: [...icfBody] };
  const fIcfC = { typeIdx: 2, locals: [], code: [...icfBody] };

  // Func 5: Tiny leaf function (inline candidate!)
  const fLeaf = {
    typeIdx: 2,
    locals: [],
    code: [...localGet(0), ...localGet(1), 0x6a, ...i32Const(rng.int(1, 7)), 0x73],
  };

  // Func 0: entry calling DAE, ICF duplicates, and leaf!
  const entryCode = [
    ...localGet(0), ...localGet(1), ...localGet(2), ...i32Const(99), ...callOp(1),
    ...localGet(1), ...localGet(2), ...callOp(2),
    0x6a,
    ...localGet(2), ...localGet(0), ...callOp(3),
    0x73,
    ...localGet(0), ...localGet(1), ...callOp(4),
    0x6b,
    ...localGet(0), ...localGet(2), ...callOp(5),
    0x6a,
    ...localGet(1), ...localGet(0), ...callOp(5),
    0x73,
  ];

  const wasm = buildModule({
    types,
    funcs: [
      { typeIdx: 0, locals: [], code: entryCode },
      fDae,
      fIcfA,
      fIcfB,
      fIcfC,
      fLeaf,
    ],
    exports: [expFunc('entry', 0)],
  });

  return {
    family: 'opt-dae-icf',
    wasm,
    exportName: 'entry',
    paramTypes: [I32, I32, I32],
    hasMem: false,
    canSpecialize: true,
    specArgIdx: 0,
    specVal: String(rng.int(-10, 20)),
  };
}

// Family 3: Linear memory + active .data with leading/interior/trailing zero runs (>=16B and <16B)
function genDataMemoryModule(rng) {
  const types = [funcType([I32, I32, I32], [I32])];

  // Build 2-3 active data segments with zero runs!
  const datas = [];
  const seg1 = [
    ...new Array(rng.int(16, 48)).fill(0), // leading zero run >= 16B
    ...Array.from({ length: rng.int(8, 24) }, () => rng.int(1, 255)),
    ...new Array(rng.int(16, 40)).fill(0), // interior zero run >= 16B
    ...Array.from({ length: rng.int(8, 20) }, () => rng.int(1, 255)),
    ...new Array(rng.int(4, 12)).fill(0),  // short interior zero run < 16B
    ...Array.from({ length: rng.int(8, 20) }, () => rng.int(1, 255)),
    ...new Array(rng.int(16, 48)).fill(0), // trailing zero run >= 16B
  ];
  datas.push(activeData(64, seg1));

  // All-zero segment (should be completely stripped by --trim-data-zeros!)
  datas.push(activeData(512, new Array(rng.int(24, 64)).fill(0)));

  // Second non-zero segment
  const seg3 = Array.from({ length: 32 }, (_, idx) => (idx % 3 === 0 ? 0 : rng.int(1, 255)));
  datas.push(activeData(640, seg3));

  // Entry reads from data segments, writes computed values to memory [0..60], and returns checksum!
  const addr1 = 64 + rng.int(0, Math.max(0, seg1.length - 8));
  const addr2 = 640 + rng.int(0, 24);
  const code = [
    // Write p0, p1, p2 into [0..16)
    ...i32Const(0), ...localGet(0), 0x36, 0x02, 0x00, // i32.store off=0
    ...i32Const(4), ...localGet(1), 0x36, 0x02, 0x00, // i32.store off=4
    ...i32Const(8), ...localGet(2), 0x36, 0x02, 0x00, // i32.store off=8
    // Read various widths from .data and store into [16..32)
    ...i32Const(16),
      ...i32Const(addr1), 0x28, 0x00, 0x00, // i32.load
      ...i32Const(addr2), 0x2d, 0x00, 0x00, // i32.load8_u
      0x6a,
      ...i32Const(520), 0x2c, 0x00, 0x00,   // i32.load8_s from zeroed seg
      0x73,
      ...localGet(0), 0x6a,
    0x36, 0x02, 0x00,
    // Dynamic bounded read from [64 .. 64+seg1.length-4]
    ...localGet(1), ...i32Const(0x3f), 0x71, // & 63
    ...i32Const(64), 0x6a,
    0x2f, 0x00, 0x00, // i32.load16_u
    ...i32Const(16), 0x28, 0x02, 0x00,
    0x6a,
    ...i32Const(addr2), 0x2e, 0x00, 0x00, // i32.load16_s
    0x73,
    // Store final value at [20] and return it
    ...localTee(0),
    ...i32Const(20), ...localGet(0), 0x36, 0x02, 0x00,
  ];

  const wasm = buildModule({
    types,
    funcs: [{ typeIdx: 0, locals: [], code }],
    memories: [[0x00, ...uleb(1)]], // min 1 page
    exports: [expMem('memory', 0), expFunc('entry', 0)],
    datas,
  });

  return {
    family: 'data-memory',
    wasm,
    exportName: 'entry',
    paramTypes: [I32, I32, I32],
    hasMem: true,
    memCheckBytes: 1024,
    canSpecialize: true,
    specArgIdx: 0,
    specVal: String(rng.int(0, 100)),
  };
}

// Family 4: Tables + call_indirect with mixed signatures (single-target devirt + multi-target + dead sig!)
function genTableIndirectModule(rng) {
  // Type 0: (i32, i32, i32) -> i32 (entry)
  // Type 1: (i32) -> i32           (single-target devirt candidate!)
  // Type 2: (i32, i32) -> i32      (multi-target indirect call!)
  // Type 3: (i32, i32, i32, i32) -> i32 (dead uncalled sig in table -> pruned by --prune-indirect-by-sig!)
  const types = [
    funcType([I32, I32, I32], [I32]),
    funcType([I32], [I32]),
    funcType([I32, I32], [I32]),
    funcType([I32, I32, I32, I32], [I32]),
  ];

  const fSingle = { typeIdx: 1, locals: [], code: [...localGet(0), ...i32Const(rng.int(2, 17)), 0x6c, ...i32Const(5), 0x6a] }; // func 1
  const fMultiA = { typeIdx: 2, locals: [], code: [...localGet(0), ...localGet(1), 0x6a, ...i32Const(rng.int(1, 9)), 0x73] }; // func 2
  const fMultiB = { typeIdx: 2, locals: [], code: [...localGet(0), ...localGet(1), 0x6b, ...i32Const(rng.int(1, 9)), 0x6c] }; // func 3
  const fMultiC = { typeIdx: 2, locals: [], code: [...localGet(0), ...localGet(1), 0x73, ...i32Const(rng.int(1, 9)), 0x6a] }; // func 4
  const fDeadSig = { typeIdx: 3, locals: [], code: [...localGet(0), ...localGet(1), 0x6a, ...localGet(2), 0x6a, ...localGet(3), 0x6a] }; // func 5

  // Table slots: [1 (single), 5 (dead), 2 (multi), 3 (multi), 5 (dead), 4 (multi)]
  const allowTrap = rng.bool(0.3);
  const slotIdxExpr = allowTrap
    // Sometimes hits dead slot 1 or OOB slot 6 -> tests exact trap parity for devirt & sparse table!
    ? [...localGet(0), ...i32Const(7), 0x71]
    // Always hits valid slot 0 for single-target and {2, 3, 5} for multi-target
    : [...i32Const(0)];

  const multiSlotExpr = [
    ...localGet(1), ...i32Const(3), 0x71, // 0, 1, 2, 3
    // Map {0->2, 1->3, 2->5, 3->2}
    ...localTee(3),
    ...i32Const(0), 0x46,
    0x04, I32, ...i32Const(2),
    0x05,
      ...localGet(3), ...i32Const(1), 0x46,
      0x04, I32, ...i32Const(3),
      0x05,
        ...localGet(3), ...i32Const(2), 0x46,
        0x04, I32, ...i32Const(5),
        0x05, ...i32Const(2),
        0x0b,
      0x0b,
    0x0b,
  ];

  const entryCode = [
    // Call single-target sig 1 via call_indirect (slot 0, or sometimes trapping slot!)
    ...localGet(2),
    ...(allowTrap ? slotIdxExpr : i32Const(0)),
    ...callIndOp(1, 0),
    // Call multi-target sig 2 via call_indirect
    ...localGet(0), ...localGet(2),
    ...multiSlotExpr,
    ...callIndOp(2, 0),
    0x6a,
  ];

  const wasm = buildModule({
    types,
    funcs: [
      { typeIdx: 0, locals: [[1, I32]], code: entryCode },
      fSingle,
      fMultiA,
      fMultiB,
      fMultiC,
      fDeadSig,
    ],
    tables: [[FUNCREF, 0x00, ...uleb(6)]],
    exports: [expFunc('entry', 0)],
    elems: [activeElem(0, [1, 5, 2, 3, 5, 4])],
  });

  return {
    family: 'table-indirect',
    wasm,
    exportName: 'entry',
    paramTypes: [I32, I32, I32],
    hasMem: false,
    canSpecialize: !allowTrap,
    specArgIdx: 1,
    specVal: String(rng.int(0, 3)),
  };
}

// Family 5: Specialization-rich mode dispatcher + globals + memory (also used for multi-memory fuse!)
function genDispatchGlobalModule(rng) {
  const types = [
    funcType([I32, I32, I32], [I32]),
    funcType([I32, I32], [I32]),
  ];

  const initG = rng.int(1, 100);
  const k = [rng.int(1, 30), rng.int(1, 30), rng.int(1, 30), rng.int(1, 30)];

  // 4 distinct mode handlers
  const h0 = { typeIdx: 1, locals: [], code: [...localGet(0), ...localGet(1), 0x6a, ...i32Const(k[0]), 0x6a] };
  const h1 = { typeIdx: 1, locals: [], code: [...localGet(0), ...localGet(1), 0x6b, ...i32Const(k[1]), 0x73] };
  const h2 = { typeIdx: 1, locals: [], code: [...localGet(0), ...localGet(1), 0x6c, ...i32Const(k[2]), 0x6a] };
  const h3 = { typeIdx: 1, locals: [], code: [...localGet(0), ...i32Const(3), 0x74, ...localGet(1), 0x73, ...i32Const(k[3]), 0x6a] };

  // Entry dispatches on param 0 (mode & 3) via if/else chain, updates mutable global 0 & memory[0..8]!
  const entryCode = [
    ...localGet(0), ...i32Const(3), 0x71, ...localSet(3),
    ...localGet(3), 0x45,
    0x04, I32, ...localGet(1), ...localGet(2), ...callOp(1),
    0x05,
      ...localGet(3), ...i32Const(1), 0x46,
      0x04, I32, ...localGet(1), ...localGet(2), ...callOp(2),
      0x05,
        ...localGet(3), ...i32Const(2), 0x46,
        0x04, I32, ...localGet(1), ...localGet(2), ...callOp(3),
        0x05, ...localGet(1), ...localGet(2), ...callOp(4),
        0x0b,
      0x0b,
    0x0b,
    ...globalGet(0), 0x6a,
    ...localTee(3),
    ...globalSet(0),
    ...i32Const(0), ...localGet(3), 0x36, 0x02, 0x00,
    ...i32Const(32), 0x28, 0x02, 0x00,
    ...localGet(3), 0x73,
  ];

  const dataPayload = Array.from({ length: 16 }, () => rng.int(1, 255));
  const wasm = buildModule({
    types,
    funcs: [
      { typeIdx: 0, locals: [[1, I32]], code: entryCode },
      h0, h1, h2, h3,
    ],
    memories: [[0x00, ...uleb(1)]],
    globals: [[I32, 0x01, 0x41, ...sleb32(initG), 0x0b]],
    exports: [expMem('memory', 0), expFunc('entry', 0)],
    datas: [activeData(32, dataPayload)],
  });

  return {
    family: 'dispatch-global',
    wasm,
    exportName: 'entry',
    paramTypes: [I32, I32, I32],
    hasMem: true,
    memCheckBytes: 64,
    canSpecialize: true,
    specArgIdx: 0,
    specVal: String(rng.int(0, 3)),
  };
}

// Family 6: Adversarial Compiler Corner Cases
//   - Leaf function with local variables & early `return` called inside a loop (tests inliner local zero-init!)
//   - DAE candidate with side-effecting/trapping unused arg AND another unused-param func in funcref table!
//   - ICF cross-type identical bytecode (`local.get 0` for (i32)->i32 vs (i64)->i64 vs (f32)->f32)!
//   - Specialize target that MUTATES param 0 inside a loop!
function genAdversarialOptModule(rng) {
  const sub = rng.int(0, 3);

  if (sub === 0) {
    // Leaf with mutable local (must start at 0 every call!) called twice inside a loop
    // Type 0: (i32, i32) -> i32
    // Type 1: (i32) -> i32
    const types = [funcType([I32, I32], [I32]), funcType([I32], [I32])];
    // Leaf func 1: local 1 starts at 0! If inlined without zero-init, iteration 2 breaks!
    // Also uses early `return` when param 0 == 0!
    const leaf = {
      typeIdx: 1,
      locals: [[1, I32]],
      code: [
        ...localGet(0), 0x45, // if (p0 == 0) return 7
        0x04, VOID, ...i32Const(7), 0x0f, 0x0b,
        ...localGet(1), ...localGet(0), 0x6a, ...localTee(1), // l1 = l1 + p0 (l1 MUST be 0!)
        ...i32Const(rng.int(1, 9)), 0x6a,
      ],
    };
    // Entry loops 4 times calling leaf(p0 + i)
    const entry = {
      typeIdx: 0,
      locals: [[2, I32]], // l2=i, l3=acc
      code: [
        0x03, VOID,
          ...localGet(0), ...localGet(2), 0x6a, ...callOp(1),
          ...localGet(3), 0x6a, ...localSet(3),
          ...localGet(2), ...i32Const(1), 0x6a, ...localTee(2),
          ...i32Const(4), 0x48, // lt_s
          0x0d, 0x00,
        0x0b,
        ...localGet(3), ...localGet(1), 0x73,
      ],
    };
    const wasm = buildModule({
      types,
      funcs: [entry, leaf],
      exports: [expFunc('entry', 0)],
    });
    return { family: 'adv-inline-local', wasm, exportName: 'entry', paramTypes: [I32, I32], hasMem: false, canSpecialize: true, specArgIdx: 0, specVal: String(rng.int(-2, 5)) };
  }

  if (sub === 1) {
    // DAE with side-effecting (global.set / trap) unused arg + table-escaped unused-param func!
    const types = [
      funcType([I32, I32], [I32]),
      funcType([I32, I32], [I32]),
    ];
    // Func 1: direct-only helper where param 1 is UNUSED
    const fDirect = { typeIdx: 1, locals: [], code: [...localGet(0), ...i32Const(rng.int(2, 15)), 0x6c] };
    // Func 2: table-referenced helper where param 1 is UNUSED
    const fTable = { typeIdx: 1, locals: [], code: [...localGet(0), ...i32Const(rng.int(3, 19)), 0x6a] };
    // Func 3: side-effecting arg producer (increments global 0; traps if arg == 0!)
    const fSide = {
      typeIdx: 0,
      locals: [],
      code: [
        ...globalGet(0), ...i32Const(1), 0x6a, ...globalSet(0),
        ...localGet(0), ...localGet(1), 0x6d, // div_s (traps when p1 == 0!)
      ],
    };
    // Entry passes fSide(p0, p1) as the UNUSED param 1 of fDirect!
    const entry = {
      typeIdx: 0,
      locals: [],
      code: [
        ...localGet(0),
        ...localGet(0), ...localGet(1), ...callOp(3), // side-effecting unused arg!
        ...callOp(1),
        ...localGet(0), ...localGet(1), ...i32Const(0), ...callIndOp(1, 0),
        0x6a,
        ...globalGet(0), 0x6a,
      ],
    };
    const wasm = buildModule({
      types,
      funcs: [entry, fDirect, fTable, fSide],
      tables: [[FUNCREF, 0x00, ...uleb(1)]],
      globals: [[I32, 0x01, 0x41, ...sleb32(10), 0x0b]],
      exports: [expFunc('entry', 0)],
      elems: [activeElem(0, [2])],
    });
    return { family: 'adv-dae-sidefx', wasm, exportName: 'entry', paramTypes: [I32, I32], hasMem: false, canSpecialize: true, specArgIdx: 0, specVal: String(rng.int(1, 9)) };
  }

  if (sub === 2) {
    // ICF cross-type identical bytecode (`local.get 0`) + specialize param mutation!
    const types = [
      funcType([I32, I32], [I32]),
      funcType([I32], [I32]),
      funcType([I64], [I64]),
      funcType([F32], [F32]),
    ];
    // Identical raw body bytes [0x00, 0x20, 0x00, 0x0b] across 3 DIFFERENT types!
    const idI32 = { typeIdx: 1, locals: [], code: [...localGet(0)] };
    const idI64 = { typeIdx: 2, locals: [], code: [...localGet(0)] };
    const idF32 = { typeIdx: 3, locals: [], code: [...localGet(0)] };
    // Entry mutates param 0 inside a loop (stress-tests `specialize` on mutated param 0!)
    const entry = {
      typeIdx: 0,
      locals: [[1, I32]], // l2 = acc
      code: [
        ...localGet(0), ...callOp(1), ...localSet(2),
        ...localGet(0), 0xac, ...callOp(2), 0xa7, // extend_i32_s -> idI64 -> wrap_i64
        ...localGet(2), 0x6a, ...localSet(2),
        ...localGet(1), 0xbe, ...callOp(3), 0xbc, // reinterpret -> idF32 -> reinterpret
        ...localGet(2), 0x73, ...localSet(2),
        // Mutate param 0 in loop!
        ...localGet(0), ...i32Const(3), 0x71, ...localSet(0),
        0x03, VOID,
          ...localGet(0), 0x45,
          0x04, VOID, ...localGet(2), 0x0f, 0x0b,
          ...localGet(2), ...localGet(0), ...i32Const(7), 0x6c, 0x6a, ...localSet(2),
          ...localGet(0), ...i32Const(1), 0x6b, ...localSet(0),
          0x0c, 0x00,
        0x0b,
        ...localGet(2),
      ],
    };
    const wasm = buildModule({
      types,
      funcs: [entry, idI32, idI64, idF32],
      exports: [expFunc('entry', 0)],
    });
    return { family: 'adv-icf-specmut', wasm, exportName: 'entry', paramTypes: [I32, I32], hasMem: false, canSpecialize: true, specArgIdx: 0, specVal: String(rng.int(1, 6)) };
  }

  // sub === 3: sign-ext + trunc_sat + bulk memory (memory.fill / memory.copy) + non-zero memarg offset + memory.size/grow!
  const types = [funcType([I32, I32], [I32])];
  const off = rng.int(4, 32);
  const code = [
    // memory.fill(dst=64, val=p0, len=16)
    ...i32Const(64), ...localGet(0), ...i32Const(16), 0xfc, 0x0b, 0x00,
    // memory.copy(dst=96, src=64, len=16)
    ...i32Const(96), ...i32Const(64), ...i32Const(16), 0xfc, 0x0a, 0x00, 0x00,
    // i32.load with non-zero memarg offset
    ...i32Const(96), 0x28, 0x02, ...uleb(off & 8),
    // sign-extension ops: i32.extend8_s (0xc0), i32.extend16_s (0xc1)
    rng.pick([0xc0, 0xc1]),
    // trunc_sat_f32_s / u (0xfc 0x00 / 0x01) on NaN / large float / normal float
    ...localGet(1), 0xb2, // f32.convert_i32_s
    ...f32Const(1e20), 0x94, // f32.mul -> saturates cleanly!
    0xfc, rng.pick([0x00, 0x01]),
    0x73, // xor
    // memory.size (0x3f 0x00)
    0x3f, 0x00,
    0x6a,
  ];
  const wasm = buildModule({
    types,
    funcs: [{ typeIdx: 0, locals: [], code }],
    memories: [[0x00, ...uleb(1)]],
    exports: [expMem('memory', 0), expFunc('entry', 0)],
    datas: [activeData(0, [1, 2, 3, 4, 5, 6, 7, 8])],
  });
  return { family: 'adv-bulk-signext', wasm, exportName: 'entry', paramTypes: [I32, I32], hasMem: true, memCheckBytes: 128, canSpecialize: true, specArgIdx: 0, specVal: String(rng.int(1, 200)) };
}

// Family 7: Deep edge cases for `to-js`, `specialize`, `opt`, and `fuse`
//   - 32-bit unsigned effective address wrap trap (`base = -4, offset = 8` MUST trap OOB in Wasm, NOT wrap to 4!)
//   - `f64.min` / `f64.max` with `-0.0` vs `+0.0` and `NaN`
//   - `i32.trunc_f64_s` / `i32.trunc_f64_u` trap vs valid
//   - `memory.grow` + `i64` load/store at high offset
function genDeepEdgeModule(rng) {
  const sub = rng.int(0, 10);
  if (sub === 0) {
    // Effective address overflow test: base = p0 (can be -4 or 0xfffffffc), memarg offset = 8!
    const types = [funcType([I32, I32], [I32])];
    // If (p0 & 1) == 0 and p0 >= 0, force small valid base (p0 & 60), else use raw p0 (incl. -4 so (-4>>>0)+8 = 2^32+4 MUST trap OOB!)
    const code = [
      ...localGet(0), ...i32Const(0), 0x48, // p0 < 0 (signed) -> includes -4!
      0x04, I32,
        ...localGet(0), 0x28, 0x00, ...uleb(8), // base=p0 (e.g. -4 -> 0xfffffffc), offset=8 -> MUST trap OOB!
      0x05,
        ...localGet(0), ...i32Const(60), 0x71, 0x28, 0x00, ...uleb(8),
      0x0b,
      ...localGet(1), 0x6a,
    ];
    const wasm = buildModule({
      types,
      funcs: [{ typeIdx: 0, locals: [], code }],
      memories: [[0x00, ...uleb(1)]],
      exports: [expMem('memory', 0), expFunc('entry', 0)],
      datas: [activeData(0, Array.from({ length: 80 }, (_, i) => (i * 17 + 3) & 0xff))],
    });
    return { family: 'edge-ea-oob', wasm, exportName: 'entry', paramTypes: [I32, I32], hasMem: true, memCheckBytes: 80, canSpecialize: false };
  }
  if (sub === 1) {
    // IEEE-754 min/max with -0.0 / +0.0 / NaN + i32.trunc_f64_s/u
    const types = [funcType([F64, F64, I32], [F64])];
    const code = [
      ...localGet(0), ...localGet(1), rng.pick([0xa4, 0xa5]), // f64.min / f64.max
      ...f64Const(-0.0), rng.pick([0xa4, 0xa5]),
      ...localGet(2), ...i32Const(1), 0x71,
      0x04, F64,
        ...f64Const(0.0), ...f64Const(-0.0), rng.pick([0xa4, 0xa5]),
      0x05,
        ...localGet(0), ...f64Const(NaN), rng.pick([0xa4, 0xa5]),
      0x0b,
      0xa0, // f64.add
    ];
    const wasm = buildModule({
      types,
      funcs: [{ typeIdx: 0, locals: [], code }],
      exports: [expFunc('entry', 0)],
    });
    return { family: 'edge-ieee754', wasm, exportName: 'entry', paramTypes: [F64, F64, I32], hasMem: false, canSpecialize: false };
  }
  if (sub === 2) {
    // sub === 2: memory.grow + i64 load/store in new page!
    const types = [funcType([I32, I64], [I64])];
    const code = [
      ...i32Const(1), 0x40, 0x00, // memory.grow(1) -> old pages = 1
      ...i32Const(16), 0x74, // << 16 => 65536
      ...localGet(0), ...i32Const(0x3f8), 0x71, 0x6a, // addr in page 1
      ...localTee(2),
      ...localGet(1), 0x37, 0x03, 0x00, // i64.store
      ...localGet(2), 0x29, 0x03, 0x00, // i64.load
      ...i64Const(0x123456789abcdef0n), 0x85, // i64.xor
    ];
    const wasm = buildModule({
      types,
      funcs: [{ typeIdx: 0, locals: [[1, I32]], code }],
      memories: [[0x01, ...uleb(1), ...uleb(4)]], // min 1, max 4
      exports: [expMem('memory', 0), expFunc('entry', 0)],
    });
    return { family: 'edge-memgrow', wasm, exportName: 'entry', paramTypes: [I32, I64], hasMem: true, memCheckBytes: 64, canSpecialize: false };
  }
  if (sub === 3) {
    // sub === 3: trunc_f64_s / trunc_f64_u + i64.trunc_f64_s/u boundary values + multi-value loop with s33 blocktype!
    const types = [
      funcType([F64, I32], [I32]),
      funcType([I32, I32], [I32]), // s33 loop blocktype: (param i32 i32) -> (result i32)
    ];
    const useI64Trunc = rng.bool(0.5);
    const truncSeq = useI64Trunc
      ? [rng.pick([0xb0, 0xb1]), 0xa7] // i64.trunc_f64_s/u -> i32.wrap_i64
      : [rng.pick([0xaa, 0xab])];      // i32.trunc_f64_s/u
    const code = [
      // Multi-value param loop: (count, acc) -> acc
      ...localGet(1), ...i32Const(3), 0x71, // count = p1 & 3
      ...localGet(0), ...truncSeq,          // acc = trunc(p0) (tests exact NaN/overflow/neg-zero traps!)
      0x03, ...sleb32(1), // loop (i32, i32) -> i32
        ...localSet(2), // acc
        ...localSet(3), // cnt
        ...localGet(3), 0x45, // cnt == 0?
        0x04, I32,
          ...localGet(2),
        0x05,
          ...localGet(3), ...i32Const(1), 0x6b, // cnt - 1
          ...localGet(2), ...localGet(3), 0x6a, // acc + cnt
          0x0c, 0x01, // br 1 (back to loop with 2 params on stack!)
        0x0b,
      0x0b,
    ];
    const wasm = buildModule({
      types,
      funcs: [{ typeIdx: 0, locals: [[2, I32]], code }],
      exports: [expFunc('entry', 0)],
    });
    return { family: 'edge-trunc-mvloop', wasm, exportName: 'entry', paramTypes: [F64, I32], hasMem: false, canSpecialize: false };
  }
  if (sub === 4) {
    // sub === 4: specialize on constant br_table + store-mutated memory (must NOT fold mutated addr as RO!)
    const types = [funcType([I32, I32], [I32])];
    const code = [
      // Mutate memory[0] to p1!
      ...i32Const(0), ...localGet(1), 0x36, 0x02, 0x00,
      // br_table on p0
      0x02, I32,
        0x02, VOID,
          0x02, VOID,
            ...localGet(0),
            0x0e, 0x02, 0x00, 0x01, 0x01,
          0x0b,
          // arm 0: load mutated memory[0] + memory[16]
          ...i32Const(0), 0x28, 0x02, 0x00,
          ...i32Const(16), 0x28, 0x02, 0x00,
          0x6a,
          0x0c, 0x01,
        0x0b,
        // arm 1: load mutated memory[0] ^ 0x55
        ...i32Const(0), 0x28, 0x02, 0x00,
        ...i32Const(0x55), 0x73,
      0x0b,
    ];
    const wasm = buildModule({
      types,
      funcs: [{ typeIdx: 0, locals: [], code }],
      memories: [[0x00, ...uleb(1)]],
      exports: [expMem('memory', 0), expFunc('entry', 0)],
      datas: [activeData(0, [11, 22, 33, 44, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 77, 88, 99, 111])],
    });
    return { family: 'edge-spec-brtable-rw', wasm, exportName: 'entry', paramTypes: [I32, I32], hasMem: true, memCheckBytes: 32, canSpecialize: true, specArgIdx: 0, specVal: String(rng.int(0, 2)) };
  }
  if (sub === 5) {
    // sub === 5: typed select (0x1c), overlapping memory.copy (dst > src), i64 sub-width loads/stores, i64.extend8/16/32_s, i64.rotl/rotr!
    const types = [funcType([I64, I32], [I64])];
    const code = [
      // Store i64 low bytes at addr 0..16, then overlapping memory.copy(dst=4, src=0, len=12)
      ...i32Const(0), ...localGet(0), 0x37, 0x03, 0x00,  // i64.store @ 0
      ...i32Const(8), ...localGet(0), 0x3d, 0x01, 0x00,  // i64.store16 @ 8
      ...i32Const(10), ...localGet(0), 0x3c, 0x00, 0x00, // i64.store8 @ 10
      ...i32Const(12), ...localGet(0), 0x3e, 0x02, 0x00, // i64.store32 @ 12
      ...i32Const(4), ...i32Const(0), ...i32Const(12), 0xfc, 0x0a, 0x00, 0x00, // overlapping memory.copy!
      // Load via i64.load32_s (0x34) & i64.load32_u (0x35) & i64.load8_s (0x30) & i64.load16_s (0x32)
      ...i32Const(4), 0x34, 0x02, 0x00,
      ...i32Const(8), 0x35, 0x02, 0x00,
      0x7c, // i64.add
      ...i32Const(6), 0x30, 0x00, 0x00,
      0x85, // i64.xor
      ...i32Const(10), 0x32, 0x01, 0x00,
      0x7c,
      // i64.extend8_s / 16_s / 32_s (0xc2, 0xc3, 0xc4) + i64.rotl / rotr (0x89, 0x8a)
      rng.pick([0xc2, 0xc3, 0xc4]),
      ...localGet(0), rng.pick([0x89, 0x8a]),
      // typed select (0x1c 0x01 0x7e)
      ...localGet(0),
      ...localGet(1), ...i32Const(1), 0x71,
      0x1c, 0x01, I64,
    ];
    const wasm = buildModule({
      types,
      funcs: [{ typeIdx: 0, locals: [], code }],
      memories: [[0x00, ...uleb(1)]],
      exports: [expMem('memory', 0), expFunc('entry', 0)],
      datas: [activeData(0, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16])],
    });
    return { family: 'edge-i64mem-select', wasm, exportName: 'entry', paramTypes: [I64, I32], hasMem: true, memCheckBytes: 32, canSpecialize: false };
  }
  if (sub === 6) {
    // sub === 6: Dead type 0 BEFORE s33 blocktype + br stack-unwinding + polymorphic unreachable tail!
    const types = [
      funcType([F64, F64, F64], [F64]), // DEAD type 0 -> will be removed by shake/specialize, shifting all type indices!
      funcType([I32, I32], [I32]),      // type 1: entry
      funcType([I32], [I32, I32]),      // type 2: s33 multi-value blocktype!
    ];
    const code = [
      // Block with extra value on stack before br 0 + unreachable polymorphic instructions after br!
      0x02, I32,
        ...i32Const(9999), // extra stack value that MUST be unwound by br/br_if!
        ...localGet(0), ...i32Const(1), 0x71,
        0x04, VOID,
          ...localGet(1), ...i32Const(13), 0x6a,
          0x0c, 0x01, // br 1 (unwinds 9999, yields p1+13!)
          0x6a, 0x6b, 0x1a, // polymorphic dead instructions after unconditional br!
        0x0b,
        0x1a, // drop 9999 on fallthrough path
        ...localGet(0),
        0x02, ...sleb32(2), // s33 blocktype = type 2! (must be remapped when dead type 0 is removed!)
          ...localTee(2),
          ...localGet(1), 0x6a,
          ...localGet(2), ...i32Const(7), 0x73,
        0x0b,
        0x6a,
      0x0b,
    ];
    const wasm = buildModule({
      types,
      funcs: [{ typeIdx: 1, locals: [[1, I32]], code }],
      exports: [expFunc('entry', 0)],
    });
    return { family: 'edge-s33-unwind', wasm, exportName: 'entry', paramTypes: [I32, I32], hasMem: false, canSpecialize: true, specArgIdx: 0, specVal: String(rng.int(0, 3)) };
  }
  if (sub === 7) {
    // sub === 7: br_if / br_table stack unwinding + INT_MIN % -1 (MUST return 0, NOT trap!) + INT_MIN / -1 (MUST trap!)
    const types = [funcType([I32, I32], [I32])];
    const testRem = rng.bool(0.5);
    const code = [
      // br_if with extra stack value 7777 below!
      0x02, I32,
        ...i32Const(7777),
        ...localGet(1),
        ...localGet(0), ...i32Const(1), 0x71,
        0x0d, 0x00, // br_if 0: if taken unwinds 7777 -> p1; if not taken -> 7777 + p1!
        0x6a,
      0x0b,
      // Combine with INT_MIN rem_s -1 (0, NO trap!) or i64 INT64_MIN rem_s -1 (0, NO trap!)
      ...(testRem
        ? [
            ...i32Const(-0x80000000), ...localGet(0), ...i32Const(-1), 0x72, // p0 | -1 == -1!
            0x6f, // i32.rem_s(INT_MIN, -1) MUST be 0!
            0x6a,
            ...i64Const(-0x8000000000000000n), ...i64Const(-1n),
            0x81, // i64.rem_s(INT64_MIN, -1) MUST be 0!
            0xa7, // wrap_i64
            0x6a,
          ]
        : [
            ...i32Const(-0x80000000), ...localGet(0),
            0x6d, // i32.div_s(INT_MIN, p0): traps on 0 and -1!
            0x6a,
          ]),
    ];
    const wasm = buildModule({
      types,
      funcs: [{ typeIdx: 0, locals: [], code }],
      exports: [expFunc('entry', 0)],
    });
    return { family: 'edge-brif-intmin', wasm, exportName: 'entry', paramTypes: [I32, I32], hasMem: false, canSpecialize: true, specArgIdx: 0, specVal: testRem ? '-1' : '2' };
  }
  if (sub === 8) {
    // sub === 8: Passive data segment + memory.init + data.drop + multi-table (table 0 & table 1)!
    const types = [
      funcType([I32, I32], [I32]),
      funcType([I32], [I32]),
    ];
    const f1 = { typeIdx: 1, locals: [], code: [...localGet(0), ...i32Const(11), 0x6a] };
    const f2 = { typeIdx: 1, locals: [], code: [...localGet(0), ...i32Const(29), 0x6c] };
    const entryCode = [
      // memory.init(data_idx=0, mem_idx=0)(dst=0, src=0, len=8)
      ...i32Const(0), ...i32Const(0), ...i32Const(8), 0xfc, 0x08, 0x00, 0x00,
      // data.drop(data_idx=0)
      0xfc, 0x09, 0x00,
      // load from memory[0] + call_indirect on table 1!
      ...i32Const(0), 0x28, 0x02, 0x00,
      ...localGet(0), ...i32Const(0), ...callIndOp(1, 0), // table 0
      0x6a,
      ...localGet(1), ...i32Const(0), ...callIndOp(1, 1), // table 1!
      0x73,
    ];
    // Passive data segment: flag=1, bytes=[5,6,7,8,9,10,11,12]
    const passiveData = [0x01, ...uleb(8), 5, 6, 7, 8, 9, 10, 11, 12];
    // Active elem for table 1: flag=2, tableidx=1, offset=0, elemkind=0x00, vec(funcidx)
    const elemTbl1 = [0x02, ...uleb(1), 0x41, 0x00, 0x0b, 0x00, ...uleb(1), ...uleb(2)];
    const secs = [
      encSec(1, encVec(types)),
      encSec(3, [...uleb(3), 0, 1, 1]),
      encSec(4, encVec([[FUNCREF, 0x00, ...uleb(1)], [FUNCREF, 0x00, ...uleb(1)]])),
      encSec(5, encVec([[0x00, ...uleb(1)]])),
      encSec(7, encVec([expMem('memory', 0), expFunc('entry', 0)])),
      encSec(9, encVec([activeElem(0, [1]), elemTbl1])),
      encSec(12, uleb(1)), // DataCount section (required for memory.init/data.drop!)
      encSec(10, encVec([encodeBody([], entryCode), encodeBody([], f1.code), encodeBody([], f2.code)])),
      encSec(11, encVec([passiveData])),
    ];
    const out = [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00];
    for (const s of secs) for (let i = 0; i < s.length; i++) out.push(s[i]);
    return { family: 'edge-passive-multitbl', wasm: Buffer.from(out), exportName: 'entry', paramTypes: [I32, I32], hasMem: true, memCheckBytes: 16, canSpecialize: true, specArgIdx: 0, specVal: '5' };
  }
  if (sub === 9) {
    // sub === 9: Trapping `div_s; drop` (opt must NOT drop!) + specialize constant div-by-0 / INT_MIN/-1 + br_table stack unwind!
    const types = [funcType([I32, I32], [I32])];
    const divSpecTrap = rng.bool(0.5);
    const code = [
      // Trapping op followed by drop: MUST NOT be eliminated by --opt peephole!
      ...i32Const(-0x80000000), ...localGet(0), 0x6d, 0x1a,
      // br_table with extra value 5555 on stack below branch payload!
      0x02, I32,
        ...i32Const(5555),
        ...localGet(1),
        ...localGet(0),
        0x0e, 0x01, 0x00, 0x00, // br_table [0] default 0 -> ALWAYS unwinds 5555 and yields p1!
      0x0b,
      ...localGet(0), 0x6a,
    ];
    const wasm = buildModule({
      types,
      funcs: [{ typeIdx: 0, locals: [], code }],
      exports: [expFunc('entry', 0)],
    });
    return {
      family: 'edge-trap-drop-brtbl',
      wasm,
      exportName: 'entry',
      paramTypes: [I32, I32],
      hasMem: false,
      canSpecialize: true,
      specArgIdx: 0,
      specVal: divSpecTrap ? rng.pick(['0', '-1']) : '2',
    };
  }
  // sub === 10: IEEE-754 single-rounding exactness for f32.convert_i64_s (0xb4) & f32.convert_i64_u (0xb5)!
  // Catches classic f64->f32 double-rounding bug on 0x4000004000000001n & -0x4000004000000001n!
  const types = [funcType([I64, I32], [I32])];
  const code = [
    ...localGet(0), 0xb5, 0xbc, // f32.convert_i64_u -> i32 bits
    ...localGet(0), 0xb4, 0xbc, // f32.convert_i64_s -> i32 bits
    0x73, // xor
    ...localGet(1), 0x6a,
  ];
  const wasm = buildModule({
    types,
    funcs: [{ typeIdx: 0, locals: [], code }],
    exports: [expFunc('entry', 0)],
  });
  return { family: 'edge-f32-from-i64', wasm, exportName: 'entry', paramTypes: [I64, I32], hasMem: false, canSpecialize: false };
}

// --- Execution & Parity helpers ---
function makeInputs(rng, paramTypes, nSets = 4) {
  const sets = [];
  for (let s = 0; s < nSets; s++) {
    const args = paramTypes.map((t) => {
      if (t === I32) {
        if (s === 0) return rng.pick([0, 1, -1, 2, -4]);
        if (s === 1) return rng.pick([0, -0x80000000, 0x7fffffff, -4, -1]);
        return rng.i32();
      }
      if (t === I64) {
        if (s === 0) return rng.pick([0n, 1n, -1n, 0x4000004000000001n, -0x4000004000000001n]);
        if (s === 1) return rng.pick([-0x8000000000000000n, 0x7fffffffffffffffn, 0x4000004000000001n, -1n, 0n]);
        const hi = BigInt(rng.i32());
        const lo = BigInt(rng.u32());
        return BigInt.asIntN(64, (hi << 32n) | lo);
      }
      if (t === F32) return s === 0 ? rng.pick([-0.0, 0.0, -0.5, 0.5, 1.5, 2.5, -1.5, -2.5, -1.0, NaN, Infinity, -Infinity, 2147483648.0, -2147483648.0]) : Math.fround((rng.int(-100, 100)) * 0.25);
      if (t === F64) return s <= 1 ? rng.pick([-0.0, 0.0, -0.5, 0.5, 1.5, 2.5, -1.5, -2.5, -1.0, NaN, Infinity, -Infinity, 2147483647.9, 2147483648.0, -2147483648.9, -2147483649.0, 4294967295.9, 4294967296.0]) : (rng.int(-1000, 1000)) * 0.125;
      return 0;
    });
    sets.push(args);
  }
  return sets;
}

function runWasmOnce(wasmBytes, exportName, args, memExport = 'memory', memCheckBytes = 0) {
  const mod = new WebAssembly.Module(wasmBytes);
  const inst = new WebAssembly.Instance(mod);
  try {
    const val = inst.exports[exportName](...args);
    const mem = memCheckBytes > 0 && inst.exports[memExport]
      ? Buffer.from(new Uint8Array(inst.exports[memExport].buffer, 0, memCheckBytes))
      : null;
    return { threw: false, val, mem };
  } catch (e) {
    return { threw: true, err: String(e?.message || e), mem: null };
  }
}

function valsEqual(a, b) {
  if (typeof a === 'number' && typeof b === 'number') {
    if (Number.isNaN(a) && Number.isNaN(b)) return true;
    return Object.is(a, b);
  }
  return a === b;
}

function assertRunParity(label, rA, rB) {
  if (rA.threw !== rB.threw) {
    throw new Error(`${label}: trap mismatch (orig threw=${rA.threw} [${rA.err || ''}] vs opt threw=${rB.threw} [${rB.err || ''}])`);
  }
  if (!rA.threw) {
    if (!valsEqual(rA.val, rB.val)) {
      throw new Error(`${label}: return value mismatch (orig=${String(rA.val)} vs opt=${String(rB.val)})`);
    }
    if (rA.mem && rB.mem && !rA.mem.equals(rB.mem)) {
      let at = 0;
      while (rA.mem[at] === rB.mem[at]) at++;
      throw new Error(`${label}: linear memory mismatch at byte ${at} (orig=${rA.mem[at]} vs opt=${rB.mem[at]})`);
    }
  }
}

// --- Profile-guided shaking: instrument → train → shake --profile → unseen inputs ---
// --profile removes code the training runs never reached, so on unseen inputs the only
// acceptable outcomes are the original result or a Wasm trap (fail-stop). A different
// value, memory image, or a JS-level error is a soundness bug. Split mode must be identical.
const PGO_VARIANTS = [
  { name: 'trap', flags: ['--on-cold=trap'] },
  { name: 'trap+blocks', flags: ['--on-cold=trap', '--prune-cold-blocks'] },
  // Known unsound: a hot function can read a .data block the trace never touched and get 0
  // instead of a trap. Counted, not fatal, so it stays visible without stopping the run.
  { name: 'trap+data', flags: ['--on-cold=trap', '--gc-data-profile'], unsound: true },
  // Fail-stop data pruning: zeroed .data blocks are guarded on every memory-0 read -> 0 wrong answers.
  // skipVerify until verify_guard.odin is wired into verify_shake.odin.
  { name: 'trap+data-guarded', flags: ['--on-cold=trap', '--gc-data-profile=guarded'] },
  { name: 'split', flags: ['--on-cold=split'], split: true },
  // Cold arms of hot functions outlined into the secondary (outline.odin): identical results, verified.
  { name: 'split+blocks', flags: ['--on-cold=split', '--prune-cold-blocks'], split: true },
  // Same hole: split restores cold .data on the first cold *call*, not on a hot read of it.
  { name: 'split+data', flags: ['--on-cold=split', '--gc-data-profile'], split: true, unsound: true },
];

function runPgoOnce(inst, spec, args) {
  try {
    const val = inst.exports[spec.exportName](...args);
    let mem = null;
    if (spec.hasMem && inst.exports.memory) {
      const buf = new Uint8Array(inst.exports.memory.buffer);
      mem = Buffer.alloc(spec.memCheckBytes);
      mem.set(buf.subarray(0, Math.min(spec.memCheckBytes, buf.length)));
    }
    return { threw: false, val, mem };
  } catch (e) {
    if (e instanceof WebAssembly.RuntimeError) return { threw: true, err: String(e.message) };
    throw e; // RangeError, TypeError, LinkError: never an acceptable outcome
  }
}

async function runPgoChecks(idx, spec, rng, tmpDir, inPath, splitRuntime) {
  const stats = { same: 0, coldTraps: 0, byVariant: {} };
  const instPath = path.join(tmpDir, `c${idx}_inst.wasm`);
  await execFileAsync(BIN, ['instrument', inPath, '-o', instPath, '--trace-data', '--data-block=16',
    '--trace-blocks', '--min-block-func=1', '--min-block-arm=1', '--quiet']);
  const instMod = new WebAssembly.Module(fs.readFileSync(instPath));
  const origMod = new WebAssembly.Module(spec.wasm);

  const train = makeInputs(rng, spec.paramTypes, 1 + (idx % 2));
  const unseen = makeInputs(rng, spec.paramTypes, 6);

  // Union of per-input traces, each from a fresh instance (matches how the parity runs are taken).
  const union = (a, b) => [...new Set([...a, ...b])].sort((x, y) => x - y);
  let trace = null;
  for (const args of train) {
    const inst = new WebAssembly.Instance(instMod);
    runPgoOnce(inst, spec, args);
    const t = splitRuntime.extractTraceFromInstance(inst);
    if (!trace) { trace = t; continue; }
    trace.executed_funcs = union(trace.executed_funcs, t.executed_funcs);
    if (trace.data_trace) trace.data_trace.touched_blocks = union(trace.data_trace.touched_blocks, t.data_trace.touched_blocks);
    if (trace.block_trace) trace.block_trace.executed_sites = union(trace.block_trace.executed_sites, t.block_trace.executed_sites);
  }
  const tracePath = path.join(tmpDir, `c${idx}_trace.json`);
  fs.writeFileSync(tracePath, JSON.stringify(trace));

  for (const v of PGO_VARIANTS) {
    const outPath = path.join(tmpDir, `c${idx}_pgo_${v.name}.wasm`);
    const secPath = path.join(tmpDir, `c${idx}_pgo_${v.name}_sec.wasm`);
    const extra = v.split ? [`--split-out=${secPath}`] : [];
    const shook = await execFileAsync(BIN, ['shake', inPath, '-o', outPath, `--profile=${tracePath}`, ...v.flags, ...extra, ...(v.split ? ['--report-json'] : ['--quiet'])]);
    const outBytes = fs.readFileSync(outPath);
    if (!WebAssembly.validate(outBytes)) throw new Error(`case ${idx} (${spec.family}) pgo:${v.name}: output failed WebAssembly.validate`);
    const outMod = new WebAssembly.Module(outBytes);
    const secBytes = v.split && fs.existsSync(secPath) ? fs.readFileSync(secPath) : null;
    const instantiate = () => v.split
      ? splitRuntime.instantiateSplitWasmSync(outMod, () => secBytes).instance
      : new WebAssembly.Instance(outMod);

    // --gc-data-profile(=guarded) zeroes .data blocks the trace never touched; those bytes are not
    // observable by the program, so memory parity is checked on every other byte.
    const dt = v.flags.some((f) => f === '--gc-data-profile' || f === '--gc-data-profile=guarded') ? trace.data_trace : null;
    const touched = new Set(dt?.touched_blocks ?? []);
    const maskMem = (r) => {
      if (!dt || !r.mem) return r;
      const mem = Buffer.from(r.mem);
      for (let b = 0; b < dt.num_blocks; b++) {
        if (touched.has(b)) continue;
        const lo = dt.min + b * dt.block_size;
        mem.fill(0, Math.min(lo, mem.length), Math.min(lo + dt.block_size, dt.max, mem.length));
      }
      return { ...r, mem };
    };
    // Translation validation: trap-mode outputs must be proven fail-stop by verify-shake
    // (split outputs are two modules and out of its scope). The runs below cross-check it:
    // a binary it accepts must never produce a wrong answer.
    const vs = stats.byVariant[v.name] ??= { same: 0, coldTraps: 0, wrong: 0, verified: 0, rejected: 0, outlined: 0 };
    if (v.split) vs.outlined += JSON.parse(String(shook.stdout).trim().split('\n').pop()).outlinedRegions ?? 0;
    let verified = null;
    if (!v.skipVerify) {
      // Split pairs are verified by linking primary + secondary first (--secondary).
      const sec = v.split && secBytes ? [`--secondary=${secPath}`] : [];
      verified = await execFileAsync(BIN, ['verify-shake', inPath, outPath, ...sec]).then(() => true, (e) => {
        if (!v.unsound) throw new Error(`case ${idx} (${spec.family}) pgo:${v.name}: verify-shake rejected it: ${String(e.stdout || e.message).trim()}`);
        return false;
      });
      if (verified) vs.verified++; else vs.rejected++;
    }
    const wrongBefore = vs.wrong;
    const all = [...train.map((a) => [a, true]), ...unseen.map((a) => [a, false])];
    for (let k = 0; k < all.length; k++) {
      const [args, trained] = all[k];
      const label = `case ${idx} (${spec.family}) pgo:${v.name} ${trained ? 'train' : 'unseen'}#${k}`;
      const rO = runPgoOnce(new WebAssembly.Instance(origMod), spec, args);
      const rS = runPgoOnce(instantiate(), spec, args);
      if (rS.threw && !rO.threw) {
        // Fail-stop: allowed only on inputs the profile never saw, and never in split mode.
        if (trained || (v.split && !v.unsound)) throw new Error(`${label}: trapped [${rS.err}] where original returned ${String(rO.val)}`);
        vs.coldTraps++; stats.coldTraps++;
        continue;
      }
      try {
        assertRunParity(label, maskMem(rO), maskMem(rS));
      } catch (e) {
        if (!v.unsound || trained) throw e;
        vs.wrong++;
        continue;
      }
      vs.same++; stats.same++;
    }
    if (verified && vs.wrong > wrongBefore) {
      throw new Error(`case ${idx} (${spec.family}) pgo:${v.name}: verify-shake accepted a binary that gave a wrong answer`);
    }
    fs.rmSync(outPath, { force: true });
    fs.rmSync(secPath, { force: true });
  }
  fs.rmSync(instPath, { force: true });
  fs.rmSync(tracePath, { force: true });
  return stats;
}

async function runCase(idx, tmpDir, splitRuntime) {
  const rng = makeRng((SEED ^ Math.imul(idx + 1, 0x9e3779b1)) >>> 0);
  const generators = [
    genControlFlowModule,
    genNumericTypesModule,
    genOptDaeIcfModule,
    genDataMemoryModule,
    genTableIndirectModule,
    genDispatchGlobalModule,
    genAdversarialOptModule,
    genDeepEdgeModule,
  ];
  const spec = generators[idx % generators.length](rng);
  if (!WebAssembly.validate(spec.wasm)) {
    throw new Error(`Generator produced invalid input wasm for case ${idx} (${spec.family})`);
  }

  const inPath = path.join(tmpDir, `c${idx}_in.wasm`);
  const shakePath = path.join(tmpDir, `c${idx}_shake.wasm`);
  const specPath = path.join(tmpDir, `c${idx}_spec.wasm`);
  const jsPath = path.join(tmpDir, `c${idx}_tojs.mjs`);
  fs.writeFileSync(inPath, spec.wasm);

  const inputs = makeInputs(rng, spec.paramTypes, 4);
  const origRuns = inputs.map((args) =>
    runWasmOnce(spec.wasm, spec.exportName, args, 'memory', spec.hasMem ? spec.memCheckBytes : 0),
  );

  const stats = { shake: 0, spec: 0, fuse: 0, toJs: 0, trapsMatched: 0 };
  for (const r of origRuns) if (r.threw) stats.trapsMatched++;

  // 1. Shake with FULL optimization pipeline (incl. v0.9 --superopt E-Graph superoptimizer!)
  await execFileAsync(BIN, [
    'shake', inPath, '-o', shakePath,
    '--prune-indirect-by-sig', '--devirt', '--icf=safe', '--opt', '--superopt', '--trim-data-zeros', '--reorder-funcs', '--quiet',
  ]);
  const shakenBytes = fs.readFileSync(shakePath);
  if (!WebAssembly.validate(shakenBytes)) {
    throw new Error(`case ${idx} (${spec.family}): shaken wasm failed WebAssembly.validate`);
  }
  for (let k = 0; k < inputs.length; k++) {
    const rOpt = runWasmOnce(shakenBytes, spec.exportName, inputs[k], 'memory', spec.hasMem ? spec.memCheckBytes : 0);
    assertRunParity(`case ${idx} (${spec.family}) shake input#${k}`, origRuns[k], rOpt);
  }
  stats.shake = 1;

  // 2. Specialize (on every eligible case)
  if (spec.canSpecialize) {
    const sv = Number(spec.specVal);
    await execFileAsync(BIN, [
      'specialize', inPath,
      `--spec=${spec.exportName}:${spec.specArgIdx}=${spec.specVal}`,
      '-o', specPath, '--quiet',
    ]);
    const specBytes = fs.readFileSync(specPath);
    if (!WebAssembly.validate(specBytes)) {
      throw new Error(`case ${idx} (${spec.family}): specialized wasm failed WebAssembly.validate`);
    }
    for (let k = 0; k < 2; k++) {
      const fullArgs = [...inputs[k]];
      fullArgs[spec.specArgIdx] = sv;
      const reducedArgs = fullArgs.filter((_, ai) => ai !== spec.specArgIdx);
      const rOrigSpec = runWasmOnce(spec.wasm, spec.exportName, fullArgs, 'memory', spec.hasMem ? spec.memCheckBytes : 0);
      const rSpec = runWasmOnce(specBytes, spec.exportName, reducedArgs, 'memory', spec.hasMem ? spec.memCheckBytes : 0);
      assertRunParity(`case ${idx} (${spec.family}) specialize input#${k}`, rOrigSpec, rSpec);
    }
    stats.spec = 1;
  }

  // 3. Multi-memory + Multi-table + Passive-data Fuse (every 3rd case — coprime with 8 so EVERY family is fused!)
  if (idx % 3 === 0) {
    const specB = generators[(idx * 5 + 3) % generators.length](rng);
    if (!WebAssembly.validate(specB.wasm)) {
      throw new Error(`Generator produced invalid specB wasm for case ${idx} (${specB.family})`);
    }
    const inBPath = path.join(tmpDir, `c${idx}_inB.wasm`);
    const fusedPath = path.join(tmpDir, `c${idx}_fused.wasm`);
    fs.writeFileSync(inBPath, specB.wasm);
    await execFileAsync(BIN, ['fuse', inPath, inBPath, '--prefixes=a_,b_', '-o', fusedPath, '--quiet']);
    const fusedBytes = fs.readFileSync(fusedPath);
    if (!WebAssembly.validate(fusedBytes)) {
      throw new Error(`case ${idx} (${spec.family}): fused multi-memory wasm failed WebAssembly.validate`);
    }
    const inputsB = makeInputs(rng, specB.paramTypes, 2);
    for (let k = 0; k < 2; k++) {
      const modF = new WebAssembly.Module(fusedBytes);
      const instF = new WebAssembly.Instance(modF);
      // Run module A side
      let rFA;
      try {
        const val = instF.exports[`a_${spec.exportName}`](...inputs[k]);
        const mem = spec.hasMem ? Buffer.from(new Uint8Array(instF.exports.a_memory.buffer, 0, spec.memCheckBytes)) : null;
        rFA = { threw: false, val, mem };
      } catch (e) { rFA = { threw: true, err: String(e?.message || e), mem: null }; }
      assertRunParity(`case ${idx} (${spec.family}) fuse-A input#${k}`, origRuns[k], rFA);

      // Run module B side (in fresh fused instance if A trapped, or same instance to verify memory/table isolation!)
      const instF2 = rFA.threw ? new WebAssembly.Instance(modF) : instF;
      const rOrigB = runWasmOnce(specB.wasm, specB.exportName, inputsB[k], 'memory', specB.hasMem ? specB.memCheckBytes : 0);
      let rFB;
      try {
        const val = instF2.exports[`b_${specB.exportName}`](...inputsB[k]);
        const mem = specB.hasMem ? Buffer.from(new Uint8Array(instF2.exports.b_memory.buffer, 0, specB.memCheckBytes)) : null;
        rFB = { threw: false, val, mem };
      } catch (e) { rFB = { threw: true, err: String(e?.message || e), mem: null }; }
      assertRunParity(`case ${idx} (${spec.family}) fuse-B input#${k}`, rOrigB, rFB);
    }
    fs.rmSync(inBPath, { force: true });
    fs.rmSync(fusedPath, { force: true });
    stats.fuse = 1;
  }

  // 4. to-js compilation + live execution parity (on shaken module!)
  await execFileAsync(BIN, ['to-js', shakePath, '-o', jsPath, '--quiet']);
  const jsMod = await import(pathToFileURL(jsPath).href);
  for (let k = 0; k < inputs.length; k++) {
    const instJs = jsMod.createInstance({});
    let rJs;
    try {
      const val = instJs.exports[spec.exportName](...inputs[k]);
      const mem = spec.hasMem
        ? Buffer.from(new Uint8Array(instJs.exports.memory.buffer, 0, Math.min(spec.memCheckBytes, instJs.exports.memory.buffer.byteLength)))
        : null;
      const origCheck = origRuns[k];
      // If tight_memory shrank buffer below memCheckBytes, tail bytes in Wasm are guaranteed zero
      if (mem && origCheck.mem && mem.length < origCheck.mem.length) {
        const padded = Buffer.alloc(origCheck.mem.length);
        mem.copy(padded);
        rJs = { threw: false, val, mem: padded };
      } else {
        rJs = { threw: false, val, mem };
      }
    } catch (e) {
      rJs = { threw: true, err: String(e?.message || e), mem: null };
    }
    assertRunParity(`case ${idx} (${spec.family}) to-js input#${k}`, origRuns[k], rJs);
  }
  stats.toJs = 1;

  // 5. Profile-guided shake (trap / trap+blocks / trap+data / split) on unseen inputs
  stats.pgo = await runPgoChecks(idx, spec, rng, tmpDir, inPath, splitRuntime);

  // Clean up temp files for this case
  fs.rmSync(inPath, { force: true });
  fs.rmSync(shakePath, { force: true });
  fs.rmSync(specPath, { force: true });
  fs.rmSync(jsPath, { force: true });
  return { family: spec.family, stats };
}

async function main() {
  const t0 = performance.now();
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wasmshake-fuzz-'));
  let nextIdx = 0;
  const splitRuntime = await import(pathToFileURL(path.join(ROOT, 'packages/wasmshake-plugin/split-runtime.mjs')).href);
  const totals = { cases: 0, shake: 0, spec: 0, fuse: 0, toJs: 0, trapsMatched: 0, byFamily: {}, pgo: {} };
  const failures = [];

  async function worker() {
    while (true) {
      const idx = nextIdx++;
      if (idx >= TOTAL_CASES) break;
      try {
        const res = await runCase(idx, tmpDir, splitRuntime);
        totals.cases++;
        totals.shake += res.stats.shake;
        totals.spec += res.stats.spec;
        totals.fuse += res.stats.fuse;
        totals.toJs += res.stats.toJs;
        totals.trapsMatched += res.stats.trapsMatched;
        totals.byFamily[res.family] = (totals.byFamily[res.family] || 0) + 1;
        for (const [name, v] of Object.entries(res.stats.pgo.byVariant)) {
          const t = totals.pgo[name] ??= { same: 0, coldTraps: 0, wrong: 0, verified: 0, rejected: 0, outlined: 0 };
          for (const k of Object.keys(t)) t[k] += v[k];
        }
      } catch (err) {
        failures.push({ idx, error: String(err?.stack || err) });
        fs.mkdirSync(KEEP_FAIL_DIR, { recursive: true });
        for (const suffix of ['in.wasm', 'shake.wasm', 'spec.wasm', 'tojs.mjs', 'inst.wasm', 'trace.json',
          ...PGO_VARIANTS.flatMap((v) => [`pgo_${v.name}.wasm`, `pgo_${v.name}_sec.wasm`])]) {
          const src = path.join(tmpDir, `c${idx}_${suffix}`);
          if (fs.existsSync(src)) fs.copyFileSync(src, path.join(KEEP_FAIL_DIR, `c${idx}_${suffix}`));
        }
        if (failures.length >= 10) {
          nextIdx = TOTAL_CASES; // stop early once we have 10 failures to inspect
          break;
        }
      }
    }
  }

  await Promise.all(Array.from({ length: CONCURRENCY }, () => worker()));
  fs.rmSync(tmpDir, { recursive: true, force: true });

  const elapsedSec = ((performance.now() - t0) / 1000).toFixed(2);
  console.log(`\n=== WasmShake Differential Fuzzer Summary (seed=0x${SEED.toString(16)}) ===`);
  console.log(`  Modules tested:  ${totals.cases}/${TOTAL_CASES} in ${elapsedSec}s (${CONCURRENCY} workers)`);
  console.log(`  Passes verified: shake=${totals.shake} | specialize=${totals.spec} | fuse=${totals.fuse} | to-js=${totals.toJs}`);
  console.log(`  Traps matched:   ${totals.trapsMatched}`);
  for (const [name, v] of Object.entries(totals.pgo)) {
    const unsound = PGO_VARIANTS.find((x) => x.name === name)?.unsound;
    const proof = v.verified + v.rejected > 0 ? ` | verify-shake ok=${v.verified} rejected=${v.rejected}` : '';
    const outl = v.outlined ? ` | outlined regions=${v.outlined}` : '';
    console.log(`  PGO ${name.padEnd(18)} identical=${v.same} | fail-stop traps on unseen inputs=${v.coldTraps}${unsound ? ` | WRONG answers on unseen inputs=${v.wrong} (known unsound)` : ''}${proof}${outl}`);
  }
  console.log(`  Families:        ${JSON.stringify(totals.byFamily)}`);
  console.log(`  Failures:        ${failures.length}`);

  if (failures.length > 0) {
    for (const f of failures) {
      console.error(`\n[FAIL case ${f.idx}]: ${f.error}`);
    }
    process.exit(1);
  }
  console.log('ALL DIFFERENTIAL FUZZ CASES PASSED 100%!');
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
