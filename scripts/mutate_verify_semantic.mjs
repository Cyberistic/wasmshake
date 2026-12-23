#!/usr/bin/env node
// Layer 5 (Plan 007): Semantic Verifier Mutation Testing ("Testing the Tester") + Completeness Gate.
//
// Tests `wasmshake verify-shake` across 9 targeted semantic mutation classes (M1-M9):
//   M1: Signedness flips (div_s<->div_u, rem_s<->rem_u, shr_s<->shr_u, lt_s<->lt_u, load8_s<->load8_u, extend_i32_s<->u)
//   M2: Float / NaN payload & -0.0<->+0.0 bit flips in f32.const / f64.const
//   M3: Trap / side-effect reordering (moving trapping i32.div_s across i32.store / global.set)
//   M4: Exception tag swapping & tag merging (throw 0 <-> throw 1, try_table catch tag swap, collapsing 2 tags into 1)
//   M5: verify_guard.odin guarded-data mutations (drop guard call, clear pruned-bitmap bit, mutate dmin/dmax, mutate width, alter unguarded .data byte)
//   M6: verify_split.odin split-pair mutations (corrupt cold trampoline slot/target, mutate secondary body, corrupt secondary start, add active data to secondary)
//   M7: Control-flow / s33 blocktype / br_table target / br depth mutations
//   M8: Global / memory / table init & elem / export mutations
//   M9: Completeness gate — assert verify-shake ACCEPTS 100% of genuinely-valid shaken outputs across all seed families & configs!
//
// Every mutant in M1-M8 MUST pass WebAssembly.validate() BEFORE being given to verify-shake,
// guaranteeing rejections test real semantic verification rather than parse failures.
//
// Usage:
//   node scripts/mutate_verify_semantic.mjs [--quiet]

import { execFile } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';
import { fileURLToPath, pathToFileURL } from 'node:url';

const execFileAsync = promisify(execFile);
const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const BIN = path.join(ROOT, 'wasmshake');
const QUIET = process.argv.includes('--quiet');

// ============================================================================
// Wasm binary encoding / decoding helpers
// ============================================================================

function uleb(v) {
  const out = [];
  let x = v >>> 0;
  do {
    let b = x & 0x7f;
    x >>>= 7;
    if (x !== 0) b |= 0x80;
    out.push(b);
  } while (x !== 0);
  return out;
}

function sleb32(v) {
  const out = [];
  let x = v | 0;
  while (true) {
    let b = x & 0x7f;
    x >>= 7;
    const done = (x === 0 && (b & 0x40) === 0) || (x === -1 && (b & 0x40) !== 0);
    if (!done) b |= 0x80;
    out.push(b);
    if (done) break;
  }
  return out;
}

function sleb64(v) {
  const out = [];
  let x = BigInt(v);
  while (true) {
    let b = Number(x & 0x7fn);
    x >>= 7n;
    const done = (x === 0n && (b & 0x40) === 0) || (x === -1n && (b & 0x40) !== 0);
    if (!done) b |= 0x80;
    out.push(b);
    if (done) break;
  }
  return out;
}

function readUleb(buf, pos) {
  let v = 0, s = 0;
  while (true) {
    const b = buf[pos++];
    v |= (b & 0x7f) << s;
    if ((b & 0x80) === 0) return { val: v >>> 0, pos };
    s += 7;
  }
}

function readSleb64(buf, pos) {
  let v = 0n, s = 0n;
  while (true) {
    const b = buf[pos++];
    v |= BigInt(b & 0x7f) << s;
    s += 7n;
    if ((b & 0x80) === 0) {
      if (s < 64n && (b & 0x40) !== 0) v |= (~0n) << s;
      return { val: BigInt.asIntN(64, v), pos };
    }
  }
}

function vec(items) {
  const flat = [];
  for (const it of items) flat.push(...it);
  return [...uleb(items.length), ...flat];
}

function section(id, body) {
  return [id, ...uleb(body.length), ...body];
}

function strBytes(s) {
  const b = [...Buffer.from(s, 'utf8')];
  return [...uleb(b.length), ...b];
}

function encodeBody(locals, instrs) {
  const body = [...vec(locals), ...instrs, 0x0b];
  return [...uleb(body.length), ...body];
}

function f32Bytes(u32Bits) {
  return [u32Bits & 0xff, (u32Bits >>> 8) & 0xff, (u32Bits >>> 16) & 0xff, (u32Bits >>> 24) & 0xff];
}

function f64Bytes(u64Bits) {
  const b = BigInt(u64Bits);
  const out = [];
  for (let i = 0; i < 8; i++) out.push(Number((b >> BigInt(i * 8)) & 0xffn));
  return out;
}

function parseSections(buf) {
  const secs = [];
  let pos = 8;
  while (pos < buf.length) {
    const id = buf[pos++];
    const lenR = readUleb(buf, pos);
    pos = lenR.pos;
    secs.push({ id, payload: Buffer.from(buf.subarray(pos, pos + lenR.val)) });
    pos += lenR.val;
  }
  return secs;
}

function buildFromSections(secs) {
  const out = [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00];
  for (const s of secs) out.push(...section(s.id, [...s.payload]));
  return Buffer.from(out);
}

function parseCodeBodies(payload) {
  const cntR = readUleb(payload, 0);
  let pos = cntR.pos;
  const bodies = [];
  for (let i = 0; i < cntR.val; i++) {
    const lenR = readUleb(payload, pos);
    pos = lenR.pos;
    bodies.push(Buffer.from(payload.subarray(pos, pos + lenR.val)));
    pos += lenR.val;
  }
  return bodies;
}

function encodeCodeBodies(bodies) {
  const out = [...uleb(bodies.length)];
  for (const b of bodies) out.push(...uleb(b.length), ...b);
  return Buffer.from(out);
}

function skipLocalsOffset(body) {
  const gR = readUleb(body, 0);
  let pos = gR.pos;
  for (let i = 0; i < gR.val; i++) {
    const cR = readUleb(body, pos);
    pos = cR.pos;
    const vt = body[pos++];
    if (vt === 0x63 || vt === 0x64) {
      while ((body[pos++] & 0x80) !== 0) {}
    }
  }
  return pos;
}

function replaceCodeBody(wasmBuf, fnDefIdx, newBody) {
  const secs = parseSections(wasmBuf);
  const codeSec = secs.find((s) => s.id === 10);
  const bodies = parseCodeBodies(codeSec.payload);
  bodies[fnDefIdx] = Buffer.from(newBody);
  codeSec.payload = encodeCodeBodies(bodies);
  return buildFromSections(secs);
}

function cloneSections(wasmBuf) {
  return parseSections(wasmBuf).map((s) => ({ id: s.id, payload: Buffer.from(s.payload) }));
}

// ============================================================================
// Seed builders for each semantic domain
// ============================================================================

// Seed 1 (M1/M2/M3): Signedness ops, IEEE-754 floats (NaN payload & -0.0), trapping div_s + store/global.set
function buildArithFloatTrapSeed() {
  const types = [
    [0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f], // 0: (i32, i32) -> i32
    [0x60, 0x01, 0x7f, 0x01, 0x7e],       // 1: (i32) -> i64
    [0x60, 0x00, 0x01, 0x7d],             // 2: () -> f32
    [0x60, 0x00, 0x01, 0x7c],             // 3: () -> f64
  ];

  // f0: signedness showcase (div_s, rem_s, shr_s, lt_s, load8_s)
  const f0 = encodeBody([], [
    0x20, 0x00, 0x20, 0x01, 0x6d, // i32.div_s
    0x20, 0x00, 0x20, 0x01, 0x6f, // i32.rem_s
    0x6a,
    0x20, 0x01, 0x75,             // i32.shr_s
    0x20, 0x00, 0x48,             // i32.lt_s
    0x41, 0x00, 0x2c, 0x00, 0x00, // i32.load8_s align=0 off=0
    0x6a,
  ]);

  // f1: i64.extend_i32_s
  const f1 = encodeBody([], [
    0x20, 0x00, 0xac, // i64.extend_i32_s
  ]);

  // f2: f32.const canonical NaN (0x7fc00001) + f32.const -0.0 (0x80000000)
  const f2 = encodeBody([], [
    0x43, ...f32Bytes(0x7fc00001),
    0x43, ...f32Bytes(0x80000000),
    0x92, // f32.add
  ]);

  // f3: f64.const custom NaN (0x7ff8000000000005n) + f64.const -0.0 (0x8000000000000000n)
  const f3 = encodeBody([], [
    0x44, ...f64Bytes(0x7ff8000000000005n),
    0x44, ...f64Bytes(0x8000000000000000n),
    0xa0, // f64.add
  ]);

  // f4: trap ordering: trapping div_s BEFORE i32.store and global.set
  const f4 = encodeBody([[0x01, 0x7f]], [
    0x20, 0x00, 0x20, 0x01, 0x6d, // i32.div_s (may trap!)
    0x21, 0x02,                   // local.set 2
    0x41, 0x08, 0x20, 0x00, 0x36, 0x02, 0x00, // i32.store addr=8 val=x
    0x20, 0x00, 0x24, 0x00,       // global.set 0 = x
    0x20, 0x02,
  ]);

  return Buffer.from([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vec(types)),
    ...section(3, [0x05, 0x00, 0x01, 0x02, 0x03, 0x00]),
    ...section(5, vec([[0x00, 0x01]])),
    ...section(6, vec([[0x7f, 0x01, 0x41, 0x07, 0x0b]])),
    ...section(7, vec([
      [...strBytes('signed_ops'), 0x00, 0x00],
      [...strBytes('ext64'), 0x00, 0x01],
      [...strBytes('f32_edge'), 0x00, 0x02],
      [...strBytes('f64_edge'), 0x00, 0x03],
      [...strBytes('trap_order'), 0x00, 0x04],
      [...strBytes('memory'), 0x02, 0x00],
    ])),
    ...section(10, vec([f0, f1, f2, f3, f4])),
    ...section(11, vec([[0x00, 0x41, 0x00, 0x0b, 0x04, 0xde, 0xad, 0xbe, 0xef]])),
  ]);
}

// Seed 2 (M4): Exception Handling with 2 distinct tags (same signature () -> ()) + try_table + throw
function buildEhTagsSeed() {
  const types = [
    [0x60, 0x00, 0x00],             // 0: () -> () (tag type)
    [0x60, 0x01, 0x7f, 0x01, 0x7f], // 1: (i32) -> i32
  ];
  const tags = [
    [0x00, 0x00], // tag 0: exception ()
    [0x00, 0x00], // tag 1: exception ()
  ];
  // f0(x): if x == 0 throw 0 else throw 1
  const f0 = encodeBody([], [
    0x20, 0x00, 0x45, 0x04, 0x40,
      0x08, 0x00, // throw 0
    0x05,
      0x08, 0x01, // throw 1
    0x0b,
    0x41, 0x00,
  ]);
  // f1(x): try_table catching tag 0 -> return 10, tag 1 -> return 20
  const f1 = encodeBody([], [
    0x02, 0x40, // block $c1
      0x02, 0x40, // block $c0
        0x1f, 0x40, 0x02, // try_table (void), 2 clauses:
          0x00, 0x00, 0x00, // catch tag 0 -> label 0 ($c0)
          0x00, 0x01, 0x01, // catch tag 1 -> label 1 ($c1)
          0x20, 0x00, 0x10, 0x00, 0x1a, // call f0; drop
        0x0b, // end try_table
        0x41, 0x01, 0x0f, // return 1
      0x0b, // end $c0
      0x41, 0x0a, 0x0f, // return 10
    0x0b, // end $c1
    0x41, 0x14, // return 20
  ]);

  return Buffer.from([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vec(types)),
    ...section(3, [0x02, 0x01, 0x01]),
    ...section(13, vec(tags)), // Tag section (id=13, between Memory and Global)
    ...section(7, vec([
      [...strBytes('thrower'), 0x00, 0x00],
      [...strBytes('catcher'), 0x00, 0x01],
    ])),
    ...section(10, vec([f0, f1])),
  ]);
}

// Seed 3 (M5): Guarded-data PGO target (256B active .data at offset 64 = 4 blocks of 64B)
// Training only loads block 0 (addr 64..127); blocks 1..3 (addr 128..319) are untouched -> pruned & guarded!
function buildGuardedDataSeed() {
  const types = [
    [0x60, 0x01, 0x7f, 0x01, 0x7f], // 0: (i32) -> i32
  ];
  // f0(addr): i32.load(addr) + i32.load(addr + 4)
  const f0 = encodeBody([], [
    0x20, 0x00, 0x28, 0x02, 0x00, // i32.load off=0
    0x20, 0x00, 0x28, 0x02, 0x04, // i32.load off=4
    0x6a,
  ]);
  const dataBytes = Array.from({ length: 256 }, (_, i) => ((i * 37 + 19) & 0xff) | 1);
  return Buffer.from([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vec(types)),
    ...section(3, [0x01, 0x00]),
    ...section(5, vec([[0x00, 0x01]])),
    ...section(7, vec([
      [...strBytes('read2'), 0x00, 0x00],
      [...strBytes('memory'), 0x02, 0x00],
    ])),
    ...section(10, vec([f0])),
    ...section(11, vec([[0x00, 0x41, ...sleb32(64), 0x0b, ...uleb(dataBytes.length), ...dataBytes]])),
  ]);
}

// Seed 4 (M6): Split-pair target with 2 distinct cold functions of the same signature (so slot swap is type-valid!)
function buildSplitPairSeed() {
  const types = [
    [0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f], // 0: (i32, i32) -> i32
  ];
  const fHot = encodeBody([], [0x20, 0x00, 0x20, 0x01, 0x6a, 0x41, 0x03, 0x6c]);
  const fCold1 = encodeBody([], [0x20, 0x00, 0x20, 0x01, 0x6b, 0x41, 0x11, 0x6a]); // (x - y) + 17
  const fCold2 = encodeBody([], [0x20, 0x00, 0x20, 0x01, 0x73, 0x41, 0x29, 0x6a]); // (x ^ y) + 41
  const entry = encodeBody([], [
    0x20, 0x00, 0x41, 0x00, 0x48, // x < 0 -> cold1
    0x04, 0x7f,
      0x20, 0x00, 0x20, 0x01, 0x10, 0x01,
    0x05,
      0x20, 0x00, 0x41, ...sleb32(1000), 0x4a, // x > 1000 -> cold2
      0x04, 0x7f,
        0x20, 0x00, 0x20, 0x01, 0x10, 0x02,
      0x05,
        0x20, 0x00, 0x20, 0x01, 0x10, 0x00,
      0x0b,
    0x0b,
  ]);
  return Buffer.from([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vec(types)),
    ...section(3, [0x04, 0x00, 0x00, 0x00, 0x00]),
    ...section(5, vec([[0x00, 0x01]])),
    ...section(7, vec([
      [...strBytes('run'), 0x00, 0x03],
      [...strBytes('memory'), 0x02, 0x00],
    ])),
    ...section(10, vec([fHot, fCold1, fCold2, entry])),
  ]);
}

// Seed 5 (M7 & M8): Control flow (s33 multi-value blocktype, br_table, nested br) + Globals + Table/Elem + Memory/Data
function buildControlAndSectionsSeed() {
  const types = [
    [0x60, 0x01, 0x7f, 0x01, 0x7f],       // 0: (i32) -> i32 (used as s33 blocktype AND table callee sig!)
    [0x60, 0x01, 0x7f, 0x01, 0x7f],       // 1: duplicate (i32) -> i32
    [0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f], // 2: (i32, i32) -> i32
  ];
  // f0(x): x + 10
  const f0 = encodeBody([], [0x20, 0x00, 0x41, 0x0a, 0x6a]);
  // f1(x): x + 20
  const f1 = encodeBody([], [0x20, 0x00, 0x41, 0x14, 0x6a]);
  // f2(x, y): s33 blocktype + br_table + nested br + global + call_indirect + data load
  const f2 = encodeBody([[0x01, 0x7f]], [
    // s33 blocktype: block (type 0: i32 -> i32)
    0x20, 0x00,
    0x02, 0x00, // block (type 0)
      0x41, 0x01, 0x6a,
    0x0b,
    0x21, 0x02,

    // br_table with 3 arms
    0x02, 0x40, // $out
      0x02, 0x40, // $b1
        0x02, 0x40, // $b0
          0x20, 0x00,
          0x0e, 0x02, 0x00, 0x01, 0x02, // br_table [0, 1] default 2
        0x0b,
        0x20, 0x02, 0x41, 0x05, 0x6a, 0x21, 0x02,
        0x0c, 0x01, // br $out
      0x0b,
      0x20, 0x02, 0x41, 0x09, 0x6a, 0x21, 0x02,
    0x0b,

    // nested void blocks with br 1
    0x02, 0x40, // $outer
      0x02, 0x40, // $inner
        0x20, 0x01, 0x0d, 0x01, // br_if 1 ($outer)
        0x20, 0x02, 0x41, 0x03, 0x6a, 0x21, 0x02,
      0x0b,
      0x20, 0x02, 0x41, 0x07, 0x6a, 0x21, 0x02,
    0x0b,

    // call_indirect + global + data load
    0x20, 0x02, 0x20, 0x01, 0x41, 0x01, 0x71, 0x11, 0x00, 0x00, // call_indirect type 0 slot (y&1)
    0x23, 0x00, 0x6a, // + global 0
    0x41, 0x00, 0x28, 0x02, 0x00, // + i32.load 0
    0x6a,
  ]);

  return Buffer.from([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vec(types)),
    ...section(3, [0x03, 0x00, 0x00, 0x02]),
    ...section(4, vec([[0x70, 0x00, 0x04]])), // funcref table min=4
    ...section(5, vec([[0x00, 0x01]])),       // memory min=1
    ...section(6, vec([[0x7f, 0x00, 0x41, 0x2a, 0x0b]])), // immutable i32 global = 42
    ...section(7, vec([
      [...strBytes('run'), 0x00, 0x02],
      [...strBytes('memory'), 0x02, 0x00],
    ])),
    ...section(9, vec([[0x00, 0x41, 0x00, 0x0b, 0x02, 0x00, 0x01]])), // active elem off=0: [f0, f1]
    ...section(10, vec([f0, f1, f2])),
    ...section(11, vec([[0x00, 0x41, 0x00, 0x0b, 0x04, 0x11, 0x22, 0x33, 0x44]])),
  ]);
}

// ============================================================================
// Verification runner helper
// ============================================================================

async function runVerifyShake(args) {
  try {
    const res = await execFileAsync(BIN, ['verify-shake', ...args]);
    return { accepted: true, stdout: res.stdout, stderr: res.stderr };
  } catch (err) {
    return { accepted: false, stdout: err.stdout || '', stderr: err.stderr || '', msg: String(err.message || '') };
  }
}

async function main() {
  const t0 = performance.now();
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wasmshake-semmut-'));
  const splitRuntime = await import(pathToFileURL(path.join(ROOT, 'packages/wasmshake-plugin/split-runtime.mjs')).href);

  const results = []; // { cls, name, expected: 'reject'|'accept', ok, detail }
  const record = (cls, name, expected, ok, detail = '') => {
    results.push({ cls, name, expected, ok, detail });
    if (!QUIET) {
      const tag = ok ? 'PASS' : 'FAIL';
      console.log(`  [${tag}] ${cls} :: ${name}${detail ? ` (${detail})` : ''}`);
    }
  };

  async function assertRejectsMutant(cls, name, mutantBuf, verifyArgsForPath) {
    if (!WebAssembly.validate(mutantBuf)) {
      record(cls, name, 'reject', false, 'INVALID MUTANT: failed WebAssembly.validate()!');
      return;
    }
    const p = path.join(tmpDir, `mut_${cls}_${results.length}.wasm`);
    fs.writeFileSync(p, mutantBuf);
    const res = await runVerifyShake(verifyArgsForPath(p));
    fs.rmSync(p, { force: true });
    if (!res.accepted) {
      const reason = (res.stderr || res.stdout || res.msg || 'rejected').trim().split('\n')[0].slice(0, 120);
      record(cls, name, 'reject', true, reason);
    } else {
      record(cls, name, 'reject', false, 'ESCAPE: verify-shake ACCEPTED semantic mutant!');
    }
  }

  async function assertAcceptsBaseline(cls, name, verifyArgs) {
    const res = await runVerifyShake(verifyArgs);
    if (res.accepted) {
      record(cls, name, 'accept', true, 'verified');
    } else {
      const reason = (res.stderr || res.stdout).trim().split('\n')[0].slice(0, 120);
      record(cls, name, 'accept', false, `FALSE REJECT: ${reason}`);
    }
  }

  try {
    // ========================================================================
    // Build & shake all 5 seed families (and assert M9 baseline completeness)
    // ========================================================================
    const seedArith = buildArithFloatTrapSeed();
    const seedEh = buildEhTagsSeed();
    const seedGuard = buildGuardedDataSeed();
    const seedSplit = buildSplitPairSeed();
    const seedCtrl = buildControlAndSectionsSeed();

    for (const [nm, b] of [
      ['arith', seedArith], ['eh', seedEh], ['guard', seedGuard], ['split', seedSplit], ['ctrl', seedCtrl],
    ]) {
      if (!WebAssembly.validate(b)) throw new Error(`Seed '${nm}' failed WebAssembly.validate()!`);
    }

    const pArithOrig = path.join(tmpDir, 'arith_orig.wasm');
    const pArithShk = path.join(tmpDir, 'arith_shk.wasm');
    fs.writeFileSync(pArithOrig, seedArith);
    await execFileAsync(BIN, ['shake', pArithOrig, '-o', pArithShk, '--quiet']);
    await assertAcceptsBaseline('M9', 'completeness: arith/float/trap static', [pArithOrig, pArithShk]);
    const arithShk = fs.readFileSync(pArithShk);

    const pEhOrig = path.join(tmpDir, 'eh_orig.wasm');
    const pEhShk = path.join(tmpDir, 'eh_shk.wasm');
    fs.writeFileSync(pEhOrig, seedEh);
    await execFileAsync(BIN, ['shake', pEhOrig, '-o', pEhShk, '--quiet']);
    await assertAcceptsBaseline('M9', 'completeness: EH tags static', [pEhOrig, pEhShk]);
    const ehShk = fs.readFileSync(pEhShk);

    // Guarded-data PGO baseline
    const pGuardOrig = path.join(tmpDir, 'guard_orig.wasm');
    const pGuardInst = path.join(tmpDir, 'guard_inst.wasm');
    const pGuardTrace = path.join(tmpDir, 'guard_trace.json');
    const pGuardShk = path.join(tmpDir, 'guard_shk.wasm');
    fs.writeFileSync(pGuardOrig, seedGuard);
    await execFileAsync(BIN, ['instrument', pGuardOrig, '-o', pGuardInst, '--trace-data', '--data-block=64', '--quiet']);
    {
      const inst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(pGuardInst)));
      inst.exports.read2(64); // touch ONLY block 0 [64..127]; blocks 1..3 [128..319] stay untouched!
      fs.writeFileSync(pGuardTrace, JSON.stringify(splitRuntime.extractTraceFromInstance(inst)));
    }
    await execFileAsync(BIN, ['shake', pGuardOrig, '-o', pGuardShk, `--profile=${pGuardTrace}`, '--gc-data-profile=guarded', '--quiet']);
    await assertAcceptsBaseline('M9', 'completeness: pgo_data_guarded', [pGuardOrig, pGuardShk]);
    const guardShk = fs.readFileSync(pGuardShk);

    // Split-pair PGO baseline (+ pgo_trap + pgo_blocks completeness!)
    const pSplitOrig = path.join(tmpDir, 'split_orig.wasm');
    const pSplitInst = path.join(tmpDir, 'split_inst.wasm');
    const pSplitTrace = path.join(tmpDir, 'split_trace.json');
    const pSplitPrim = path.join(tmpDir, 'split_prim.wasm');
    const pSplitSec = path.join(tmpDir, 'split_sec.wasm');
    const pSplitTrap = path.join(tmpDir, 'split_trap.wasm');
    const pSplitBlocks = path.join(tmpDir, 'split_blocks.wasm');
    fs.writeFileSync(pSplitOrig, seedSplit);
    await execFileAsync(BIN, ['instrument', pSplitOrig, '-o', pSplitInst, '--trace-blocks', '--min-block-func=1', '--min-block-arm=1', '--quiet']);
    {
      const inst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(pSplitInst)));
      inst.exports.run(5, 3);
      inst.exports.run(42, 7);
      fs.writeFileSync(pSplitTrace, JSON.stringify(splitRuntime.extractTraceFromInstance(inst)));
    }
    await execFileAsync(BIN, ['shake', pSplitOrig, '-o', pSplitTrap, `--profile=${pSplitTrace}`, '--on-cold=trap', '--quiet']);
    await execFileAsync(BIN, ['shake', pSplitOrig, '-o', pSplitBlocks, `--profile=${pSplitTrace}`, '--on-cold=trap', '--prune-cold-blocks', '--quiet']);
    await execFileAsync(BIN, ['shake', pSplitOrig, '-o', pSplitPrim, `--split-out=${pSplitSec}`, `--profile=${pSplitTrace}`, '--on-cold=split', '--prune-cold-blocks', '--quiet']);
    await assertAcceptsBaseline('M9', 'completeness: pgo_trap', [pSplitOrig, pSplitTrap]);
    await assertAcceptsBaseline('M9', 'completeness: pgo_blocks', [pSplitOrig, pSplitBlocks]);
    await assertAcceptsBaseline('M9', 'completeness: pgo_split_blocks pair', [pSplitOrig, pSplitPrim, `--secondary=${pSplitSec}`]);
    const splitPrim = fs.readFileSync(pSplitPrim);
    const splitSec = fs.readFileSync(pSplitSec);

    // Control-flow & non-Code sections static baseline
    const pCtrlOrig = path.join(tmpDir, 'ctrl_orig.wasm');
    const pCtrlShk = path.join(tmpDir, 'ctrl_shk.wasm');
    fs.writeFileSync(pCtrlOrig, seedCtrl);
    await execFileAsync(BIN, ['shake', pCtrlOrig, '-o', pCtrlShk, '--prune-indirect-by-sig', '--trim-data-zeros', '--quiet']);
    await assertAcceptsBaseline('M9', 'completeness: ctrl/table/global static', [pCtrlOrig, pCtrlShk]);
    const ctrlShk = fs.readFileSync(pCtrlShk);

    // ========================================================================
    // M1: Signedness flips
    // ========================================================================
    {
      const bodies = parseCodeBodies(parseSections(arithShk).find((s) => s.id === 10).payload);
      const flips = [
        { name: 'i32.div_s -> i32.div_u', fn: 0, from: 0x6d, to: 0x6e },
        { name: 'i32.rem_s -> i32.rem_u', fn: 0, from: 0x6f, to: 0x70 },
        { name: 'i32.shr_s -> i32.shr_u', fn: 0, from: 0x75, to: 0x76 },
        { name: 'i32.lt_s -> i32.lt_u', fn: 0, from: 0x48, to: 0x49 },
        { name: 'i32.load8_s -> i32.load8_u', fn: 0, from: 0x2c, to: 0x2d },
        { name: 'i64.extend_i32_s -> i64.extend_i32_u', fn: 1, from: 0xac, to: 0xad },
      ];
      for (const fl of flips) {
        const b = Buffer.from(bodies[fl.fn]);
        const idx = b.indexOf(fl.from, skipLocalsOffset(b));
        if (idx < 0) throw new Error(`M1 opcode 0x${fl.from.toString(16)} not found in f${fl.fn}`);
        b[idx] = fl.to;
        await assertRejectsMutant('M1', fl.name, replaceCodeBody(arithShk, fl.fn, b), (p) => [pArithOrig, p]);
      }
    }

    // ========================================================================
    // M2: IEEE-754 Float / NaN payload & -0.0 <-> +0.0 bit flips
    // ========================================================================
    {
      const bodies = parseCodeBodies(parseSections(arithShk).find((s) => s.id === 10).payload);
      // f2: f32.const NaN payload bit flip (0x7fc00001 -> 0x7fc00003)
      {
        const b = Buffer.from(bodies[2]);
        const off = skipLocalsOffset(b);
        if (b[off] !== 0x43) throw new Error('M2 f32.const not found');
        b[off + 1] ^= 0x02; // flip NaN payload bit 1
        await assertRejectsMutant('M2', 'f32.const NaN payload bit flip', replaceCodeBody(arithShk, 2, b), (p) => [pArithOrig, p]);
      }
      // f2: f32.const -0.0 -> +0.0 sign bit flip
      {
        const b = Buffer.from(bodies[2]);
        const off = skipLocalsOffset(b) + 5; // second f32.const
        if (b[off] !== 0x43) throw new Error('M2 second f32.const not found');
        b[off + 4] ^= 0x80; // flip sign bit of -0.0 -> +0.0
        await assertRejectsMutant('M2', 'f32.const -0.0 -> +0.0 sign flip', replaceCodeBody(arithShk, 2, b), (p) => [pArithOrig, p]);
      }
      // f3: f64.const NaN payload bit flip
      {
        const b = Buffer.from(bodies[3]);
        const off = skipLocalsOffset(b);
        if (b[off] !== 0x44) throw new Error('M2 f64.const not found');
        b[off + 1] ^= 0x08; // flip NaN payload bit 3
        await assertRejectsMutant('M2', 'f64.const NaN payload bit flip', replaceCodeBody(arithShk, 3, b), (p) => [pArithOrig, p]);
      }
      // f3: f64.const -0.0 -> +0.0 sign bit flip
      {
        const b = Buffer.from(bodies[3]);
        const off = skipLocalsOffset(b) + 9; // second f64.const
        if (b[off] !== 0x44) throw new Error('M2 second f64.const not found');
        b[off + 8] ^= 0x80;
        await assertRejectsMutant('M2', 'f64.const -0.0 -> +0.0 sign flip', replaceCodeBody(arithShk, 3, b), (p) => [pArithOrig, p]);
      }
    }

    // ========================================================================
    // M3: Trap / side-effect reordering (move i32.store / global.set BEFORE trapping div_s!)
    // ========================================================================
    {
      // Move i32.store before div_s (observably mutates linear memory before trap!)
      const reorderedStore = Buffer.from([
        0x01, 0x01, 0x7f, // 1 i32 local (local 2)
        0x41, 0x08, 0x20, 0x00, 0x36, 0x02, 0x00, // i32.store MOVED BEFORE div_s!
        0x20, 0x00, 0x20, 0x01, 0x6d, // i32.div_s
        0x21, 0x02,
        0x20, 0x00, 0x24, 0x00,
        0x20, 0x02,
        0x0b,
      ]);
      await assertRejectsMutant('M3', 'move i32.store before trapping i32.div_s', replaceCodeBody(arithShk, 4, reorderedStore), (p) => [pArithOrig, p]);

      // Move global.set before div_s (observably mutates global before trap!)
      const reorderedGlobal = Buffer.from([
        0x01, 0x01, 0x7f,
        0x20, 0x00, 0x24, 0x00, // global.set MOVED BEFORE div_s!
        0x20, 0x00, 0x20, 0x01, 0x6d,
        0x21, 0x02,
        0x41, 0x08, 0x20, 0x00, 0x36, 0x02, 0x00,
        0x20, 0x02,
        0x0b,
      ]);
      await assertRejectsMutant('M3', 'move global.set before trapping i32.div_s', replaceCodeBody(arithShk, 4, reorderedGlobal), (p) => [pArithOrig, p]);
    }

    // ========================================================================
    // M4: Exception tag swapping & tag merging (pair_tag / tag_rev soundness)
    // ========================================================================
    {
      const bodies = parseCodeBodies(parseSections(ehShk).find((s) => s.id === 10).payload);
      // M4a: Swap throw 0 <-> throw 1 in f0
      {
        const b = Buffer.from(bodies[0]);
        const i0 = b.indexOf(Buffer.from([0x08, 0x00]), skipLocalsOffset(b));
        const i1 = b.indexOf(Buffer.from([0x08, 0x01]), skipLocalsOffset(b));
        if (i0 < 0 || i1 < 0) throw new Error('M4 throw instructions not found');
        b[i0 + 1] = 0x01;
        b[i1 + 1] = 0x00;
        await assertRejectsMutant('M4', 'swap throw 0 <-> throw 1', replaceCodeBody(ehShk, 0, b), (p) => [pEhOrig, p]);
      }
      // M4b: Merge tags: rewrite throw 1 -> throw 0 in f0 AND catch tag 1 -> catch tag 0 in f1!
      //      Tests verify_shake's tag_rev injectivity check (two distinct original tags cannot merge to 1 tag!).
      {
        const secs = cloneSections(ehShk);
        const codeSec = secs.find((s) => s.id === 10);
        const bs = parseCodeBodies(codeSec.payload);
        const b0 = Buffer.from(bs[0]);
        const i1 = b0.indexOf(Buffer.from([0x08, 0x01]), skipLocalsOffset(b0));
        b0[i1 + 1] = 0x00; // merge throw 1 -> throw 0
        const b1 = Buffer.from(bs[1]);
        const c1 = b1.indexOf(Buffer.from([0x00, 0x01, 0x01]), skipLocalsOffset(b1));
        if (c1 < 0) throw new Error('M4 try_table catch tag 1 not found');
        b1[c1 + 1] = 0x00; // merge catch tag 1 -> catch tag 0
        bs[0] = b0;
        bs[1] = b1;
        codeSec.payload = encodeCodeBodies(bs);
        await assertRejectsMutant('M4', 'merge tag 0 and tag 1 into single tag 0 (tag_rev)', buildFromSections(secs), (p) => [pEhOrig, p]);
      }
      // M4c: Swap catch clauses in try_table (catch tag 0 <-> catch tag 1)
      {
        const b1 = Buffer.from(bodies[1]);
        const c0 = b1.indexOf(Buffer.from([0x00, 0x00, 0x00]), skipLocalsOffset(b1));
        const c1 = b1.indexOf(Buffer.from([0x00, 0x01, 0x01]), skipLocalsOffset(b1));
        if (c0 < 0 || c1 < 0) throw new Error('M4 try_table catch clauses not found');
        b1[c0 + 1] = 0x01;
        b1[c1 + 1] = 0x00;
        await assertRejectsMutant('M4', 'swap try_table catch tag 0 <-> tag 1', replaceCodeBody(ehShk, 1, b1), (p) => [pEhOrig, p]);
      }
    }

    // ========================================================================
    // M5: verify_guard.odin guarded-data mutations
    // ========================================================================
    {
      const gSecs = parseSections(guardShk);
      const gBodies = parseCodeBodies(gSecs.find((s) => s.id === 10).payload);
      // Find fn_guard_load & fn_guard_word indices in gBodies.
      // In our 1-func seed: f0 = read2, f1 = $__ws_guard_word, f2 = $__ws_guard_load (or vice versa).
      let fnGuardWord = -1;
      let fnGuardLoad = -1;
      for (let i = 1; i < gBodies.length; i++) {
        // guard_word returns i64 (short body with 0x42 <sleb64> 0x0b), guard_load has loop (0x03) + unreachable (0x00)
        if (gBodies[i].includes(0x03) && gBodies[i].includes(0x5a)) fnGuardLoad = i;
        else if (gBodies[i].includes(0x42)) fnGuardWord = i;
      }
      if (fnGuardWord < 0 || fnGuardLoad < 0) {
        throw new Error(`M5: failed to locate guard helpers in guard_shk.wasm (bodies=${gBodies.length})`);
      }

      // M5a: Drop a guard call before i32.load in f0 (replace `i32.const off; i32.const 4; call $guard_load` with nops)
      {
        const b0 = Buffer.from(gBodies[0]);
        // Match pattern: 0x41 0x00 0x41 0x04 0x10 <fnGuardLoad>
        const pat = Buffer.from([0x41, 0x00, 0x41, 0x04, 0x10, ...uleb(fnGuardLoad)]);
        const idx = b0.indexOf(pat, skipLocalsOffset(b0));
        if (idx < 0) throw new Error('M5a: guard call site not found in f0');
        for (let k = 0; k < pat.length; k++) b0[idx + k] = 0x01; // nop out guard call!
        await assertRejectsMutant('M5', 'drop $__ws_guard_load call before i32.load', replaceCodeBody(guardShk, 0, b0), (p) => [pGuardOrig, p]);
      }

      // M5b: Mutate width argument passed to $__ws_guard_load (4 -> 3)
      {
        const b0 = Buffer.from(gBodies[0]);
        const pat = Buffer.from([0x41, 0x00, 0x41, 0x04, 0x10, ...uleb(fnGuardLoad)]);
        const idx = b0.indexOf(pat, skipLocalsOffset(b0));
        if (idx < 0) throw new Error('M5b: guard call site not found in f0');
        b0[idx + 3] = 0x03; // width 4 -> 3 (leaves last byte unguarded!)
        await assertRejectsMutant('M5', 'shrink guard_load width arg (4 -> 3)', replaceCodeBody(guardShk, 0, b0), (p) => [pGuardOrig, p]);
      }

      // M5c: Clear 1 pruned bit in $__ws_guard_word bitmap i64.const literal
      {
        const bw = Buffer.from(gBodies[fnGuardWord]);
        const off = skipLocalsOffset(bw);
        if (bw[off] !== 0x42) throw new Error('M5c: expected i64.const in guard_word');
        const r = readSleb64(bw, off + 1);
        const origWord = BigInt.asUintN(64, r.val);
        // Clear the lowest set bit!
        const lsb = origWord & (~origWord + 1n);
        if (lsb === 0n) throw new Error('M5c: pruned word had 0 bits set');
        const mutWord = BigInt.asIntN(64, origWord ^ lsb);
        const newBw = Buffer.concat([bw.subarray(0, off + 1), Buffer.from(sleb64(mutWord)), bw.subarray(r.pos)]);
        await assertRejectsMutant('M5', 'clear 1 pruned bit in $__ws_guard_word bitmap', replaceCodeBody(guardShk, fnGuardWord, newBw), (p) => [pGuardOrig, p]);
      }

      // M5d: Mutate dmax constant (-1) inside $__ws_guard_load
      {
        const bl = Buffer.from(gBodies[fnGuardLoad]);
        // Find first `0x42 <sleb64(dmax)> 0x5a` (i64.ge_u)
        let pos = skipLocalsOffset(bl);
        let found = -1;
        let endPos = -1;
        let origVal = 0n;
        for (let i = pos; i < bl.length - 2; i++) {
          if (bl[i] === 0x42) {
            const r = readSleb64(bl, i + 1);
            if (r.pos < bl.length && bl[r.pos] === 0x5a) {
              found = i;
              endPos = r.pos;
              origVal = r.val;
              break;
            }
          }
        }
        if (found < 0) throw new Error('M5d: dmax i64.const before i64.ge_u not found');
        const newBl = Buffer.concat([bl.subarray(0, found + 1), Buffer.from(sleb64(origVal - 1n)), bl.subarray(endPos)]);
        await assertRejectsMutant('M5', 'mutate dmax (-1) inside $__ws_guard_load', replaceCodeBody(guardShk, fnGuardLoad, newBl), (p) => [pGuardOrig, p]);
      }

      // M5e: Mutate dmin (+1) inside $__ws_guard_load
      {
        const bl = Buffer.from(gBodies[fnGuardLoad]);
        // Find `0x42 <sleb64(dmin)> 0x58` (i64.le_u)
        let pos = skipLocalsOffset(bl);
        let found = -1;
        let endPos = -1;
        let origVal = 0n;
        for (let i = pos; i < bl.length - 2; i++) {
          if (bl[i] === 0x42) {
            const r = readSleb64(bl, i + 1);
            if (r.pos < bl.length && bl[r.pos] === 0x58) {
              found = i;
              endPos = r.pos;
              origVal = r.val;
              break;
            }
          }
        }
        if (found < 0) throw new Error('M5e: dmin i64.const before i64.le_u not found');
        const newBl = Buffer.concat([bl.subarray(0, found + 1), Buffer.from(sleb64(origVal + 1n)), bl.subarray(endPos)]);
        await assertRejectsMutant('M5', 'mutate dmin (+1) inside $__ws_guard_load', replaceCodeBody(guardShk, fnGuardLoad, newBl), (p) => [pGuardOrig, p]);
      }

      // M5f: Zero/corrupt an unguarded byte in active .data (hot block 0, not in pruned bitmap!)
      {
        const secs = cloneSections(guardShk);
        const dataSec = secs.find((s) => s.id === 11);
        if (!dataSec) throw new Error('M5e: Data section missing');
        // Flip the last byte of the surviving hot data segment (inside block 0)
        dataSec.payload[dataSec.payload.length - 1] ^= 0xff;
        await assertRejectsMutant('M5', 'corrupt unguarded byte in active .data', buildFromSections(secs), (p) => [pGuardOrig, p]);
      }
    }

    // ========================================================================
    // M6: verify_split.odin split-pair mutations
    // ========================================================================
    {
      const pSecs = parseSections(splitPrim);
      const pBodies = parseCodeBodies(pSecs.find((s) => s.id === 10).payload);
      const sSecs = parseSections(splitSec);
      const sBodies = parseCodeBodies(sSecs.find((s) => s.id === 10).payload);

      // M6a: Corrupt cold trampoline slot index in primary (swap slot 0 -> slot 1 in a trampoline!)
      {
        let trampIdx = -1;
        let slotBytePos = -1;
        for (let i = 0; i < pBodies.length; i++) {
          const b = pBodies[i];
          // Trampoline pattern ends with: 0x41 <slot> 0x11 <type> <tbl> 0x0b
          if (b.length >= 6 && b[b.length - 6] === 0x41 && b[b.length - 4] === 0x11 && b[b.length - 1] === 0x0b) {
            trampIdx = i;
            slotBytePos = b.length - 5;
            break;
          }
        }
        if (trampIdx < 0) throw new Error('M6a: cold trampoline not found in split primary');
        const b = Buffer.from(pBodies[trampIdx]);
        b[slotBytePos] = b[slotBytePos] === 0 ? 1 : 0; // swap slot 0 <-> 1 (same signature!)
        await assertRejectsMutant(
          'M6',
          'corrupt primary cold trampoline slot index (0 <-> 1)',
          replaceCodeBody(splitPrim, trampIdx, b),
          (p) => [pSplitOrig, p, `--secondary=${pSplitSec}`],
        );
      }

      // M6b: Mutate secondary cold function body (change constant / opcode)
      {
        // Find a secondary body that is NOT the start function (`00 41 01 24 <g> 0b`)
        let coldIdx = -1;
        for (let i = 0; i < sBodies.length; i++) {
          const b = sBodies[i];
          if (!(b.length === 6 && b[0] === 0x00 && b[1] === 0x41 && b[2] === 0x01 && b[3] === 0x24)) {
            coldIdx = i;
            break;
          }
        }
        if (coldIdx < 0) throw new Error('M6b: secondary cold function not found');
        const b = Buffer.from(sBodies[coldIdx]);
        // Flip i32.add (0x6a) -> i32.sub (0x6b) or vice versa
        const pos = b.indexOf(0x6a, skipLocalsOffset(b));
        if (pos < 0) throw new Error('M6b: i32.add not found in secondary cold body');
        b[pos] = 0x6b;
        await assertRejectsMutant(
          'M6',
          'mutate secondary cold function body (i32.add -> i32.sub)',
          replaceCodeBody(splitSec, coldIdx, b),
          (p) => [pSplitOrig, pSplitPrim, `--secondary=${p}`],
        );
      }

      // M6c: Corrupt secondary start function (`i32.const 1; global.set $__ws_loaded` -> `i32.const 0; global.set $__ws_loaded`)
      {
        let startIdx = -1;
        for (let i = 0; i < sBodies.length; i++) {
          const b = sBodies[i];
          if (b.length === 6 && b[0] === 0x00 && b[1] === 0x41 && b[2] === 0x01 && b[3] === 0x24) {
            startIdx = i;
            break;
          }
        }
        if (startIdx < 0) throw new Error('M6c: secondary start function not found');
        const b = Buffer.from(sBodies[startIdx]);
        b[2] = 0x00; // i32.const 0 instead of 1!
        await assertRejectsMutant(
          'M6',
          'corrupt secondary start function (set $__ws_loaded = 0)',
          replaceCodeBody(splitSec, startIdx, b),
          (p) => [pSplitOrig, pSplitPrim, `--secondary=${p}`],
        );
      }

      // M6d: Swap two cold functions in secondary active elem segment
      {
        const secs = cloneSections(splitSec);
        const elemSec = secs.find((s) => s.id === 9);
        if (!elemSec) throw new Error('M6d: secondary elem section not found');
        // Active elem seg ends with func_indices vector [fA, fB]; swap last 2 bytes!
        const p = elemSec.payload;
        if (p.length >= 2 && p[p.length - 1] !== p[p.length - 2]) {
          const tmp = p[p.length - 1];
          p[p.length - 1] = p[p.length - 2];
          p[p.length - 2] = tmp;
          await assertRejectsMutant(
            'M6',
            'swap cold function targets in secondary elem segment',
            buildFromSections(secs),
            (pPath) => [pSplitOrig, pSplitPrim, `--secondary=${pPath}`],
          );
        }
      }

      // M6e: Add an unauthorized active data segment to secondary (if secondary imports memory)
      {
        const secs = cloneSections(splitSec);
        const impSec = secs.find((s) => s.id === 2);
        // Check if secondary imports memory; if not, skip gracefully, otherwise append active Data section (id=11)
        const hasMemImport = impSec && impSec.payload.includes(Buffer.from('memory'));
        if (hasMemImport) {
          const dataPayload = Buffer.from([0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 0x42]); // 1 active seg at off 0, byte 0x42
          const existing = secs.find((s) => s.id === 11);
          if (existing) existing.payload = dataPayload;
          else secs.push({ id: 11, payload: dataPayload });
          await assertRejectsMutant(
            'M6',
            'add unauthorized active data segment to secondary',
            buildFromSections(secs),
            (pPath) => [pSplitOrig, pSplitPrim, `--secondary=${pPath}`],
          );
        }
      }
    }

    // ========================================================================
    // M7: Control-flow / s33 blocktype / br_table target / br depth mutations
    // ========================================================================
    {
      const cBodies = parseCodeBodies(parseSections(ctrlShk).find((s) => s.id === 10).payload);
      // Find f2 (the longest body with br_table 0x0e)
      const f2Idx = cBodies.findIndex((b) => b.includes(0x0e));
      if (f2Idx < 0) throw new Error('M7: br_table body not found in ctrlShk');

      // M7a: Swap br_table targets [0, 1] default 2 -> [1, 0] default 2
      {
        const b = Buffer.from(cBodies[f2Idx]);
        const pos = b.indexOf(Buffer.from([0x0e, 0x02, 0x00, 0x01, 0x02]), skipLocalsOffset(b));
        if (pos < 0) throw new Error('M7a: br_table pattern not found');
        b[pos + 2] = 0x01;
        b[pos + 3] = 0x00;
        await assertRejectsMutant('M7', 'swap br_table target labels [0,1] -> [1,0]', replaceCodeBody(ctrlShk, f2Idx, b), (p) => [pCtrlOrig, p]);
      }

      // M7b: Mutate br_table default target (2 -> 0)
      {
        const b = Buffer.from(cBodies[f2Idx]);
        const pos = b.indexOf(Buffer.from([0x0e, 0x02, 0x00, 0x01, 0x02]), skipLocalsOffset(b));
        b[pos + 4] = 0x00;
        await assertRejectsMutant('M7', 'mutate br_table default label (2 -> 0)', replaceCodeBody(ctrlShk, f2Idx, b), (p) => [pCtrlOrig, p]);
      }

      // M7c: Decrement br_if depth (br_if 1 -> br_if 0)
      {
        const b = Buffer.from(cBodies[f2Idx]);
        const pos = b.indexOf(Buffer.from([0x0d, 0x01]), skipLocalsOffset(b));
        if (pos < 0) throw new Error('M7c: br_if 1 not found');
        b[pos + 1] = 0x00;
        await assertRejectsMutant('M7', 'decrement br_if depth (1 -> 0)', replaceCodeBody(ctrlShk, f2Idx, b), (p) => [pCtrlOrig, p]);
      }

      // M7d: Mutate s33 blocktype (block (type 0: i32->i32) -> block (result i32) with param dropped via pop)
      //      Wait: to stay 100% stack-valid with `block (result i32)`, change `local.get 0; block (type 0) i32.const 1; i32.add; end`
      //      to `block (result i32) local.get 0; i32.const 1; i32.add; end` (different s33 blocktype -1 = 0x7f vs type 0!)
      //      Even cleaner: add a 2nd distinct type or test s33 blocktype change `0x02 0x00` -> `0x02 0x7f` with local.get 0 moved inside!
      {
        const b = Buffer.from(cBodies[f2Idx]);
        const off = skipLocalsOffset(b);
        // Original starts: 0x20 0x00 0x02 0x00 0x41 0x01 0x6a 0x0b
        const pat = Buffer.from([0x20, 0x00, 0x02, 0x00, 0x41, 0x01, 0x6a, 0x0b]);
        const pos = b.indexOf(pat, off);
        if (pos < 0) throw new Error('M7d: s33 blocktype pattern not found');
        // Mutate to `0x02 0x7f 0x20 0x00 0x41 0x02 0x6a 0x0b` (s33 blocktype changed 0 -> -1 AND const 1 -> 2)
        // Also test pure s33 blocktype change `0x02 0x00` -> `0x02 0x7f` with `drop`? No, changing `0x20 0x00 0x02 0x00` to `0x02 0x7f 0x20 0x00` tests s33 blocktype mismatch directly!
        const repl = Buffer.from([0x02, 0x7f, 0x20, 0x00, 0x41, 0x01, 0x6a, 0x0b]);
        repl.copy(b, pos);
        await assertRejectsMutant('M7', 'mutate s33 blocktype (type 0 -> valtype i32 0x7f)', replaceCodeBody(ctrlShk, f2Idx, b), (p) => [pCtrlOrig, p]);
      }
    }

    // ========================================================================
    // M8: Global / Memory / Table init & Elem / Export mutations
    // ========================================================================
    {
      // M8a: Mutate global init constant (42 -> 43)
      {
        const secs = cloneSections(ctrlShk);
        const gSec = secs.find((s) => s.id === 6);
        const idx = gSec.payload.indexOf(0x2a);
        if (idx < 0) throw new Error('M8a: global init 42 not found');
        gSec.payload[idx] = 0x2b;
        await assertRejectsMutant('M8', 'mutate global init constant (42 -> 43)', buildFromSections(secs), (p) => [pCtrlOrig, p]);
      }

      // M8b: Flip global mutability (immutable 0 -> mutable 1)
      {
        const secs = cloneSections(ctrlShk);
        const gSec = secs.find((s) => s.id === 6);
        // Global section: [count=1, valtype=0x7f, mut=0x00, ...]
        if (gSec.payload[1] !== 0x7f || gSec.payload[2] !== 0x00) throw new Error('M8b: unexpected global layout');
        gSec.payload[2] = 0x01;
        await assertRejectsMutant('M8', 'flip global mutability (0 -> 1)', buildFromSections(secs), (p) => [pCtrlOrig, p]);
      }

      // M8c: Swap 2 same-signature functions in active elem segment ([f0, f1] -> [f1, f0])
      {
        const secs = cloneSections(ctrlShk);
        const eSec = secs.find((s) => s.id === 9);
        const p = eSec.payload;
        const tmp = p[p.length - 1];
        p[p.length - 1] = p[p.length - 2];
        p[p.length - 2] = tmp;
        await assertRejectsMutant('M8', 'swap same-signature funcs in active elem segment', buildFromSections(secs), (pPath) => [pCtrlOrig, pPath]);
      }

      // M8d: Shift active elem offset (0 -> 1)
      {
        const secs = cloneSections(ctrlShk);
        const eSec = secs.find((s) => s.id === 9);
        // Active elem flag 0: [count=1, flags=0, 0x41, off=0, 0x0b, ...]
        if (eSec.payload[2] !== 0x41 || eSec.payload[3] !== 0x00) throw new Error('M8d: unexpected elem offset layout');
        eSec.payload[3] = 0x01;
        await assertRejectsMutant('M8', 'shift active elem offset (0 -> 1)', buildFromSections(secs), (pPath) => [pCtrlOrig, pPath]);
      }

      // M8e: Mutate memory min pages (1 -> 2)
      {
        const secs = cloneSections(ctrlShk);
        const mSec = secs.find((s) => s.id === 5);
        if (mSec.payload[1] !== 0x00 || mSec.payload[2] !== 0x01) throw new Error('M8e: unexpected memory limits');
        mSec.payload[2] = 0x02;
        await assertRejectsMutant('M8', 'mutate memory min pages (1 -> 2)', buildFromSections(secs), (pPath) => [pCtrlOrig, pPath]);
      }

      // M8f: Mutate active .data byte in static shake
      {
        const secs = cloneSections(ctrlShk);
        const dSec = secs.find((s) => s.id === 11);
        dSec.payload[dSec.payload.length - 1] ^= 0x01;
        await assertRejectsMutant('M8', 'mutate active .data byte in static shake', buildFromSections(secs), (pPath) => [pCtrlOrig, pPath]);
      }

      // M8g: Mutate table min size (4 -> 5)
      {
        const secs = cloneSections(ctrlShk);
        const tSec = secs.find((s) => s.id === 4);
        // [count=1, 0x70, 0x00, min=4]
        if (tSec.payload[1] !== 0x70 || tSec.payload[2] !== 0x00) throw new Error('M8g: unexpected table limits');
        tSec.payload[3] += 1;
        await assertRejectsMutant('M8', 'mutate table min size (+1)', buildFromSections(secs), (pPath) => [pCtrlOrig, pPath]);
      }
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }

  // ========================================================================
  // Summary & exit status
  // ========================================================================
  const dt = ((performance.now() - t0) / 1000).toFixed(2);
  const byClass = new Map();
  for (const r of results) {
    if (!byClass.has(r.cls)) byClass.set(r.cls, { total: 0, passed: 0, failed: [] });
    const entry = byClass.get(r.cls);
    entry.total++;
    if (r.ok) entry.passed++;
    else entry.failed.push(r);
  }

  const total = results.length;
  const failed = results.filter((r) => !r.ok);
  const rejectTotal = results.filter((r) => r.expected === 'reject').length;
  const rejectOk = results.filter((r) => r.expected === 'reject' && r.ok).length;
  const acceptTotal = results.filter((r) => r.expected === 'accept').length;
  const acceptOk = results.filter((r) => r.expected === 'accept' && r.ok).length;

  console.log(`\n=== WasmShake Semantic Verifier Mutation Suite (M1-M9) ===`);
  for (const [cls, info] of [...byClass.entries()].sort()) {
    console.log(`  [${cls}] ${info.passed}/${info.total} passed`);
  }
  console.log(`  Soundness (M1-M8 mutants rejected): ${rejectOk}/${rejectTotal}`);
  console.log(`  Completeness (M9 baselines accepted): ${acceptOk}/${acceptTotal}`);
  console.log(`  Elapsed: ${dt}s`);

  if (failed.length > 0) {
    console.error(`\nFAILED CHECKS (${failed.length}/${total}):`);
    for (const f of failed) {
      console.error(`  [FAIL] ${f.cls} :: ${f.name} -> ${f.detail}`);
    }
    process.exit(1);
  }
  console.log(`ALL ${total}/${total} SEMANTIC VERIFIER MUTATION & COMPLETENESS CHECKS PASSED!`);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
