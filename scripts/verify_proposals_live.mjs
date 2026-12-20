#!/usr/bin/env node
// Live Node.js V8 verification of:
//  1. Guarded `--devirt` trap-on-wrong-index exact semantic preservation (vs `--devirt-unchecked`)
//  2. Modern Exception Handling (`try_table` + `throw` + Tag section 13 compaction & remapping)
//  3. Tail calls (`return_call` + `return_call_indirect` + devirt of `return_call_indirect`)
//  4. Extended Const Expressions (`i32.add`/`i32.mul` in globals & active data/elem offsets)

import { execFileSync } from 'node:child_process';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';

const ROOT = resolve(new URL('..', import.meta.url).pathname);
const BIN = join(ROOT, 'wasmshake');
const OUT = join(ROOT, 'out/proposals');
mkdirSync(OUT, { recursive: true });

function uleb(v) {
  const out = [];
  do { let b = v & 0x7f; v >>>= 7; if (v) b |= 0x80; out.push(b); } while (v);
  return out;
}
function sec(id, bytes) { return Buffer.from([id, ...uleb(bytes.length), ...bytes]); }
function name(s) { const b = Buffer.from(s); return [...uleb(b.length), ...b]; }

function body(instrs) { return [...uleb(1 + instrs.length), 0, ...instrs]; }
// Build a live executable module testing:
// - Types: t0=(i32)->(i32), t1=(i32,i32)->(i32), t2=()->(), t3=(i32)->() [for tag]
// - Tags: tag0=dead(t2), tag1=live(t3)
// - Funcs:
//     f0 (t0): target callback `x => x * 10 + 3` (at table slot 2!)
//     f1 (t2): dead table callback (at table slot 3!)
//     f2 (t1): exported `dispatch(x, slot)` -> `local.get 0; local.get 1; call_indirect t0 tbl0`
//     f3 (t1): exported `tail_dispatch(x, slot)` -> `local.get 0; local.get 1; return_call_indirect t0 tbl0`
//     f4 (t0): exported `eh_catch(x)` -> `block(i32) { try_table() [catch tag1 -> 0] { local.get 0; i32.const 40; i32.add; throw 1 } i32.const -1 }`
//     f5 (t0): dead func throwing tag0
// - Active Elem at extended const offset (`1 + 1 = 2`!): [f0, f1] (f0 at slot 2, f1 at slot 3)
// - Active Data at extended const offset (`2 * 8 = 16`!): [0,0,...,0x77]
const wasm = Buffer.concat([
  Buffer.from([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]),
  sec(1, [
    4,
    0x60, 1, 0x7f, 1, 0x7f,       // t0: (i32)->(i32)
    0x60, 2, 0x7f, 0x7f, 1, 0x7f, // t1: (i32,i32)->(i32)
    0x60, 0, 0,                   // t2: ()->()
    0x60, 1, 0x7f, 0,             // t3: (i32)->()
  ]),
  sec(3, [6, 0, 2, 1, 1, 0, 0]),
  sec(4, [1, 0x70, 0x00, 8]),
  sec(5, [1, 0x00, 1]),
  sec(13, [2, 0x00, 2, 0x00, 3]), // tag0(t2 dead), tag1(t3 live)
  sec(7, [
    4,
    ...name('memory'), 0x02, 0,
    ...name('dispatch'), 0x00, 2,
    ...name('tail_dispatch'), 0x00, 3,
    ...name('eh_catch'), 0x00, 4,
  ]),
  // Active elem at extended const offset `i32.const 1; i32.const 1; i32.add; end` == 2!
  sec(9, [1, 0, 0x41, 1, 0x41, 1, 0x6a, 0x0b, 2, 0, 1]),
  sec(10, [
    6,
    // f0: x * 10 + 3
    ...body([0x20, 0, 0x41, 10, 0x6c, 0x41, 3, 0x6a, 0x0b]),
    // f1: nop
    ...body([0x0b]),
    // f2 (dispatch): local.get 0; local.get 1; call_indirect t0 tbl0
    ...body([0x20, 0, 0x20, 1, 0x11, 0, 0, 0x0b]),
    // f3 (tail_dispatch): local.get 0; local.get 1; return_call_indirect t0 tbl0
    ...body([0x20, 0, 0x20, 1, 0x13, 0, 0, 0x0b]),
    // f4 (eh_catch): block(i32) { try_table() [catch tag=1 -> 0] { local.get 0; i32.const 40; i32.add; throw 1 } i32.const -1 }
    ...body([0x02, 0x7f, 0x1f, 0x40, 1, 0x00, 1, 0, 0x20, 0, 0x41, 40, 0x6a, 0x08, 1, 0x0b, 0x41, 0x7f, 0x0b, 0x0b]),
    // f5 (dead): throw 0; i32.const 0
    ...body([0x08, 0, 0x41, 0, 0x0b]),
  ]),
  // Active data at extended const offset `2 * 8 = 16` with 20 leading zeros + 0x77
  sec(11, [1, 0, 0x41, 2, 0x41, 8, 0x6c, 0x0b, 21, ...Array(20).fill(0), 0x77]),
]);

const inPath = join(OUT, 'proposals.wasm');
writeFileSync(inPath, wasm);
if (!WebAssembly.validate(wasm)) throw new Error('Original proposal fixture invalid in V8!');

// 1. Shake with guarded `--devirt` + `--trim-data-zeros` + `--prune-indirect-by-sig`
const guardedPath = join(OUT, 'proposals.devirt.wasm');
const gJson = JSON.parse(execFileSync(BIN, [
  'shake', inPath, '-o', guardedPath,
  '--exports=dispatch,tail_dispatch,eh_catch',
  '--prune-indirect-by-sig', '--devirt', '--trim-data-zeros', '--report-json',
], { encoding: 'utf8' }));

// 2. Shake with `--devirt-unchecked`
const unchkPath = join(OUT, 'proposals.devirt_unchecked.wasm');
const uJson = JSON.parse(execFileSync(BIN, [
  'shake', inPath, '-o', unchkPath,
  '--exports=dispatch,tail_dispatch,eh_catch',
  '--prune-indirect-by-sig', '--devirt-unchecked', '--trim-data-zeros', '--report-json',
], { encoding: 'utf8' }));

const origInst = new WebAssembly.Instance(new WebAssembly.Module(wasm));
const guardBuf = readFileSync(guardedPath);
const unchkBuf = readFileSync(unchkPath);
if (!WebAssembly.validate(guardBuf)) throw new Error('Guarded devirt wasm invalid in V8!');
if (!WebAssembly.validate(unchkBuf)) throw new Error('Unchecked devirt wasm invalid in V8!');
const guardInst = new WebAssembly.Instance(new WebAssembly.Module(guardBuf));
const unchkInst = new WebAssembly.Instance(new WebAssembly.Module(unchkBuf));

// Valid calls MUST match 100% across orig, guarded devirt, and unchecked devirt!
for (const [label, inst] of [['orig', origInst], ['guarded-devirt', guardInst], ['unchecked-devirt', unchkInst]]) {
  if (inst.exports.dispatch(5, 2) !== 53) throw new Error(`${label} dispatch(5,2) failed`);
  if (inst.exports.tail_dispatch(7, 2) !== 73) throw new Error(`${label} tail_dispatch(7,2) failed`);
  if (inst.exports.eh_catch(12) !== 52) throw new Error(`${label} eh_catch(12) failed`);
  const mem = new Uint8Array(inst.exports.memory.buffer);
  if (mem[36] !== 0x77) throw new Error(`${label} extended-const data byte at 16+20=36 mismatch: ${mem[36]}`);
}

// Wrong table index (slot 0, slot 1, slot 3, slot 99) MUST TRAP on BOTH orig AND guarded `--devirt`!
for (const badSlot of [0, 1, 3, 99]) {
  for (const fn of ['dispatch', 'tail_dispatch']) {
    let origTrapped = false, guardTrapped = false;
    try { origInst.exports[fn](5, badSlot); } catch { origTrapped = true; }
    try { guardInst.exports[fn](5, badSlot); } catch { guardTrapped = true; }
    if (!origTrapped || !guardTrapped) {
      throw new Error(`Trap semantics mismatch on ${fn}(5, ${badSlot}): origTrapped=${origTrapped}, guardTrapped=${guardTrapped}`);
    }
  }
}

if (gJson.devirtSites !== 2 || gJson.liveTableSlots !== 0 || gJson.keptTags !== 1 || gJson.dataZeroBytesTrimmed !== 20) {
  throw new Error(`Unexpected guarded report: ${JSON.stringify(gJson)}`);
}
if (uJson.devirtSites !== 2 || uJson.liveTableSlots !== 0) {
  throw new Error(`Unexpected unchecked report: ${JSON.stringify(uJson)}`);
}

console.log('LIVE V8 PROPOSAL & DEVIRT VERIFICATION: 100% PASS!');
console.log(`  Guarded --devirt:   devirtSites=${gJson.devirtSites}, liveTableSlots=${gJson.liveTableSlots}, keptTags=${gJson.keptTags}/2, zerosTrimmed=${gJson.dataZeroBytesTrimmed} B, trap-on-wrong-slot=EXACT`);
console.log(`  Unchecked --devirt: devirtSites=${uJson.devirtSites}, liveTableSlots=${uJson.liveTableSlots}, outBytes=${uJson.outBytes} B (vs orig ${uJson.origBytes} B)`);
