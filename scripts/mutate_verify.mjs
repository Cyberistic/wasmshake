#!/usr/bin/env node
// Mutation test for `wasmshake verify-shake`:
// Flips random bytes inside the Code section (id=10) of verified shaken binaries and
// asserts that `wasmshake verify-shake` rejects EVERY spec-valid mutant.
//
// Usage:
//   node scripts/mutate_verify.mjs [--mutants=150] [--seed=0x20260901] [--concurrency=8]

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

function parseArg(name, fallback) {
  const pref = `--${name}=`;
  const hit = process.argv.find((a) => a.startsWith(pref));
  if (!hit) return fallback;
  const raw = hit.slice(pref.length);
  return raw.startsWith('0x') ? parseInt(raw, 16) : parseInt(raw, 10);
}

const TARGET_VALID = parseArg('mutants', 150);
const SEED = (parseArg('seed', 0x20260901) >>> 0);
const CONCURRENCY = Math.max(1, parseArg('concurrency', Math.min(8, os.cpus().length)));
// --only=<substring>: mutate only targets whose name contains it (e.g. --only=split_blocks).
const ONLY = (process.argv.find((a) => a.startsWith('--only=')) || '').slice('--only='.length);

function makeRng(seed) {
  let s = seed >>> 0;
  return () => {
    s = (s + 0x6d2b79f5) >>> 0;
    let t = Math.imul(s ^ (s >>> 15), 1 | s);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0);
  };
}

// Minimal Wasm binary encoder helpers for deterministic self-contained seed modules.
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

// Build diverse valid Wasm modules covering arithmetic, branches, loops, calls, memory, globals, tables.
function buildSeedModule(kind, rng) {
  const k = () => ((rng() % 29) - 14);
  const types = [
    [0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f], // 0: (i32, i32) -> i32
    [0x60, 0x01, 0x7f, 0x01, 0x7f],       // 1: (i32) -> i32
  ];

  // Helper functions (f0 = hot helper, f1 = cold helper, f2 = table helper, f3 = entry)
  const f0 = encodeBody([[0x01, 0x7f]], [
    0x20, 0x00, 0x41, ...sleb(k() | 1), 0x6c, // x * c
    0x20, 0x01, 0x6a,                         // + y
    0x22, 0x02,                               // local.tee 2
    0x41, ...sleb((rng() % 7) + 1), 0x74,     // << s
    0x20, 0x02, 0x73,                         // ^ local2
  ]);
  const f1 = encodeBody([], [
    0x20, 0x00, 0x41, ...sleb(k() + 33), 0x6b,
    0x20, 0x01, 0x72,
    0x41, ...sleb(17), 0x6a,
  ]);
  const f2 = encodeBody([], [
    0x20, 0x00, 0x41, ...sleb(3), 0x6c,
    0x41, ...sleb(5), 0x6a,
  ]);

  let entry;
  if (kind % 4 === 3) {
    // Cold regions the split outlines (outline.odin): a cold arm that writes locals and leaves both
    // to a value-less block and, carrying a value, to the return block; and a cold early return.
    entry = encodeBody([[0x02, 0x7f]], [
      0x02, 0x7f,                                     // block (result i32)  $ret
        0x02, 0x40,                                   //   block $A
          0x20, 0x00, 0x41, 0x00, 0x48, 0x04, 0x40,   //     if x < 0 (cold)
            0x20, 0x01, 0x41, ...sleb(3 + (kind % 5)), 0x6c, 0x21, 0x02,
            0x20, 0x02, 0x41, ...sleb(100), 0x4a, 0x04, 0x40, // if x2 > 100
              0x20, 0x02, 0x0c, 0x03,                 //         br $ret (carries x2)
            0x0b,
            0x20, 0x02, 0x20, 0x01, 0x6a, 0x21, 0x03,
            0x0c, 0x01,                               //       br $A
          0x0b,
          0x20, 0x00, 0x20, 0x01, 0x10, 0x00, 0x21, 0x03,
        0x0b,
        0x20, 0x03, 0x20, 0x02, 0x6a,
        0x20, 0x00, 0x41, ...sleb(1000), 0x4a, 0x04, 0x7f, // if x > 1000 (cold): early return
          0x20, 0x03, 0x41, ...sleb(7), 0x6c, 0x0f,
        0x05,
          0x20, 0x03,
        0x0b,
        0x6a,
      0x0b,
    ]);
  } else if (kind % 3 === 0) {
    // Branch + hot/cold call + memory load/store + global
    entry = encodeBody([[0x01, 0x7f]], [
      0x20, 0x00, 0x41, 0x00, 0x48, // if x < 0 (cold on positive train inputs)
      0x04, 0x7f,
        0x20, 0x00, 0x20, 0x01, 0x10, 0x01, // call f1 (cold)
      0x05,
        0x20, 0x00, 0x20, 0x01, 0x10, 0x00, // call f0 (hot)
      0x0b,
      0x21, 0x02,
      // memory store + load
      0x41, 0x10, 0x20, 0x02, 0x36, 0x02, 0x00,
      0x41, 0x10, 0x28, 0x02, 0x00,
      0x23, 0x00, 0x6a, // + global.get 0
      0x22, 0x02, 0x24, 0x00, // global.set 0
      0x20, 0x02,
    ]);
  } else if (kind % 3 === 1) {
    // Loop + indirect call + memory read from active data segment
    entry = encodeBody([[0x02, 0x7f]], [
      0x41, 0x00, 0x21, 0x02, // acc = 0
      0x41, 0x00, 0x21, 0x03, // i = 0
      0x03, 0x40,             // loop
        0x20, 0x02,
        0x20, 0x03, 0x41, 0x02, 0x74, 0x28, 0x02, 0x00, // i32.load (i << 2)
        0x6a,
        0x20, 0x03, 0x41, 0x00, 0x11, 0x01, 0x00, // call_indirect type 1 slot 0 (f2)
        0x73, // xor
        0x21, 0x02,
        0x20, 0x03, 0x41, 0x01, 0x6a, 0x22, 0x03,
        0x20, 0x00, 0x41, 0x07, 0x71, 0x41, 0x01, 0x6a, // (x & 7) + 1
        0x49, 0x0d, 0x00, // br_if 0 (i <u bound)
      0x0b,
      0x20, 0x02, 0x20, 0x01, 0x10, 0x00,
    ]);
  } else {
    // Multi-branch select + arithmetic + global + call
    entry = encodeBody([[0x01, 0x7f]], [
      0x20, 0x00, 0x20, 0x01, 0x10, 0x00,
      0x20, 0x00, 0x41, ...sleb(k()), 0x6a,
      0x20, 0x01, 0x41, 0x01, 0x71,
      0x1b, // select
      0x22, 0x02,
      0x41, 0x20, 0x28, 0x02, 0x00, // load from data
      0x6a,
      0x20, 0x02, 0x73,
    ]);
  }

  const funcTypes = [0, 0, 1, 0];
  const tables = [[0x70, 0x00, 0x02]]; // funcref, min 2
  const memories = [[0x00, 0x01]];     // min 1 page
  const globals = [[0x7f, 0x01, 0x41, ...sleb(7 + (kind % 11)), 0x0b]];
  const exports = [
    [...strBytes('run'), 0x00, 0x03],
    [...strBytes('memory'), 0x02, 0x00],
  ];
  const elems = [[0x00, 0x41, 0x00, 0x0b, 0x02, 0x02, 0x02]]; // slots 0,1 -> f2
  const dataBytes = Array.from({ length: 64 }, (_, i) => (i * 13 + kind * 7 + 5) & 0xff);
  const datas = [[0x00, 0x41, 0x00, 0x0b, ...uleb(dataBytes.length), ...dataBytes]];

  return Buffer.from([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vec(types)),
    ...section(3, [...uleb(funcTypes.length), ...funcTypes]),
    ...section(4, vec(tables)),
    ...section(5, vec(memories)),
    ...section(6, vec(globals)),
    ...section(7, vec(exports)),
    ...section(9, vec(elems)),
    ...section(10, vec([f0, f1, f2, entry])),
    ...section(11, vec(datas)),
  ]);
}

// Find byte range [start, end) of the Code section (id=10) payload in a Wasm binary.
function findCodeSectionPayload(buf) {
  let pos = 8;
  while (pos < buf.length) {
    const id = buf[pos++];
    let len = 0, shift = 0;
    while (true) {
      const b = buf[pos++];
      len |= (b & 0x7f) << shift;
      if ((b & 0x80) === 0) break;
      shift += 7;
    }
    const start = pos;
    const end = pos + len;
    if (id === 10) return { start, end };
    pos = end;
  }
  return null;
}

// Parse each function body's instruction byte ranges [exprStart, bodyEnd) inside the Code section.
function findCodeBodyRanges(buf, codeSec) {
  let pos = codeSec.start;
  const readUleb = () => {
    let v = 0, s = 0;
    while (true) {
      const b = buf[pos++];
      v |= (b & 0x7f) << s;
      if ((b & 0x80) === 0) return v;
      s += 7;
    }
  };
  const count = readUleb();
  const ranges = [];
  for (let i = 0; i < count; i++) {
    const bsize = readUleb();
    const bstart = pos;
    const bend = pos + bsize;
    const ngroups = readUleb();
    for (let g = 0; g < ngroups; g++) {
      readUleb(); // count
      pos++;      // valtype (single byte in our modules)
    }
    ranges.push({ bstart, exprStart: pos, bend });
    pos = bend;
  }
  return ranges;
}

async function main() {
  const t0 = performance.now();
  const rng = makeRng(SEED);
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wasmshake-mutate-'));
  const splitRuntime = await import(pathToFileURL(path.join(ROOT, 'packages/wasmshake-plugin/split-runtime.mjs')).href);

  // 1. Prepare verified shaken binaries (static + profile-guided trap + trap+blocks).
  const targets = [];
  let outlined = 0;
  const NUM_SEEDS = 12;
  for (let i = 0; i < NUM_SEEDS; i++) {
    const origBytes = buildSeedModule(i, rng);
    if (!WebAssembly.validate(origBytes)) throw new Error(`seed ${i} invalid`);
    const origPath = path.join(tmpDir, `orig_${i}.wasm`);
    const instPath = path.join(tmpDir, `inst_${i}.wasm`);
    const tracePath = path.join(tmpDir, `trace_${i}.json`);
    fs.writeFileSync(origPath, origBytes);

    // Instrument and trace positive inputs so f1 stays cold.
    await execFileAsync(BIN, ['instrument', origPath, '-o', instPath, '--trace-blocks', '--min-block-func=1', '--min-block-arm=1', '--quiet']);
    const inst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(instPath)));
    inst.exports.run(5, 3);
    inst.exports.run(12, 7);
    const trace = splitRuntime.extractTraceFromInstance(inst);
    fs.writeFileSync(tracePath, JSON.stringify(trace));

    const configs = [
      { tag: 'static', flags: ['--prune-indirect-by-sig', '--trim-data-zeros', '--quiet'] },
      { tag: 'pgo_trap', flags: [`--profile=${tracePath}`, '--on-cold=trap', '--prune-indirect-by-sig', '--quiet'] },
      { tag: 'pgo_blocks', flags: [`--profile=${tracePath}`, '--on-cold=trap', '--prune-cold-blocks', '--quiet'] },
      // Split with cold arms outlined into the secondary: mutate either half, verify the pair.
      { tag: 'pgo_split_blocks', split: true, flags: [`--profile=${tracePath}`, '--on-cold=split', '--prune-cold-blocks', '--report-json'] },
    ];
    for (const cfg of configs) {
      const shakenPath = path.join(tmpDir, `shaken_${i}_${cfg.tag}.wasm`);
      const secPath = path.join(tmpDir, `shaken_${i}_${cfg.tag}_sec.wasm`);
      const shook = await execFileAsync(BIN, ['shake', origPath, '-o', shakenPath, ...cfg.flags, ...(cfg.split ? [`--split-out=${secPath}`] : [])]);
      if (cfg.split) outlined += JSON.parse(String(shook.stdout).trim().split('\n').pop()).outlinedRegions ?? 0;
      const halves = cfg.split ? [[shakenPath, 'primary'], [secPath, 'secondary']] : [[shakenPath, '']];
      for (const [p, half] of halves) {
        const shakenBytes = fs.readFileSync(p);
        if (!WebAssembly.validate(shakenBytes)) throw new Error(`shaken ${i}/${cfg.tag} ${half} invalid`);
        // verify-shake arguments with the mutant in place of this half.
        const args = (mut) => (!cfg.split ? [origPath, mut]
          : half === 'primary' ? [origPath, mut, `--secondary=${secPath}`] : [origPath, shakenPath, `--secondary=${mut}`]);
        // Baseline MUST pass verify-shake!
        await execFileAsync(BIN, ['verify-shake', ...args(p)]);
        const codeSec = findCodeSectionPayload(shakenBytes);
        if (!codeSec) continue;
        const bodyRanges = findCodeBodyRanges(shakenBytes, codeSec);
        const name = `seed${i}_${cfg.tag}${half ? '_' + half : ''}`;
        if (!ONLY || name.includes(ONLY)) targets.push({ name, args, shakenBytes, codeSec, bodyRanges });
      }
    }
  }

  // 2. Generate TARGET_VALID spec-valid random byte-flip mutants in the Code section.
  //    Exclude mutations that turn a byte directly into `0x00` (unreachable) or `0x01` (nop) since
  //    inserting a trap (`unreachable`) is fail-stop by definition; every other valid mutation
  //    alters semantics and MUST be rejected by verify-shake.
  const validMutants = [];
  let attempts = 0;
  const maxAttempts = TARGET_VALID * 400;
  while (validMutants.length < TARGET_VALID && attempts < maxAttempts) {
    attempts++;
    const tgt = targets[rng() % targets.length];
    const mutant = Buffer.from(tgt.shakenBytes);
    // Pick a byte inside a function body's expression bytes (or anywhere in Code section payload)
    const r = tgt.bodyRanges[rng() % tgt.bodyRanges.length];
    const lo = r.exprStart;
    const hi = Math.max(lo + 1, r.bend - 1); // exclude trailing 0x0b end
    if (lo >= hi) continue;
    const pos = lo + (rng() % (hi - lo));
    const origByte = mutant[pos];
    const nextByte = mutant[pos + 1];
    // Exclude byte flips that directly synthesize `unreachable` (0x00) or `nop; unreachable` (0x01 0x00),
    // which are fail-stop traps accepted by verify-shake by design.
    const isTrivialTrap = (b) => b === 0x00 || (b === 0x01 && nextByte === 0x00);
    let newByte = rng() & 0xff;
    if (newByte === origByte || isTrivialTrap(newByte)) {
      newByte = (origByte ^ (1 << (rng() % 8))) & 0xff;
      if (newByte === origByte || isTrivialTrap(newByte)) continue;
    }
    mutant[pos] = newByte;
    if (!WebAssembly.validate(mutant)) continue;
    validMutants.push({ id: validMutants.length, tgt, pos, origByte, newByte, mutant });
  }

  if (validMutants.length < TARGET_VALID) {
    fs.rmSync(tmpDir, { recursive: true, force: true });
    throw new Error(`Only generated ${validMutants.length}/${TARGET_VALID} valid mutants after ${attempts} attempts`);
  }

  // 3. Assert `verify-shake` rejects EVERY spec-valid mutant!
  let next = 0;
  let rejected = 0;
  const escaped = [];

  async function worker() {
    while (true) {
      const idx = next++;
      if (idx >= validMutants.length) break;
      const m = validMutants[idx];
      const mutPath = path.join(tmpDir, `mut_${idx}.wasm`);
      fs.writeFileSync(mutPath, m.mutant);
      const accepted = await execFileAsync(BIN, ['verify-shake', ...m.tgt.args(mutPath)]).then(
        () => true,
        () => false,
      );
      fs.rmSync(mutPath, { force: true });
      if (accepted) {
        escaped.push({ id: m.id, name: m.tgt.name, pos: m.pos, origByte: m.origByte, newByte: m.newByte });
      } else {
        rejected++;
      }
    }
  }

  await Promise.all(Array.from({ length: CONCURRENCY }, () => worker()));
  fs.rmSync(tmpDir, { recursive: true, force: true });

  const elapsedSec = ((performance.now() - t0) / 1000).toFixed(2);
  console.log(`=== WasmShake verify-shake Mutation Test (seed=0x${SEED.toString(16)}) ===`);
  console.log(`  Verified seeds:  ${targets.length} (split pairs hold ${outlined} outlined regions)`);
  console.log(`  Attempts:        ${attempts} -> ${validMutants.length} spec-valid Code-section mutants`);
  console.log(`  Rejected:        ${rejected}/${validMutants.length} in ${elapsedSec}s`);
  console.log(`  Escaped:         ${escaped.length}`);

  if (escaped.length > 0) {
    for (const e of escaped.slice(0, 10)) {
      console.error(`  [ESCAPE] mutant #${e.id} (${e.name}) @0x${e.pos.toString(16)}: 0x${e.origByte.toString(16)} -> 0x${e.newByte.toString(16)}`);
    }
    process.exit(1);
  }
  console.log(`ALL ${rejected}/${validMutants.length} SPEC-VALID MUTANTS REJECTED BY verify-shake!`);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
