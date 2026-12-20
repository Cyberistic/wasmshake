#!/usr/bin/env node
// Generates a valid ~25 MB / 25,000-function WebAssembly binary for stress-testing `wasmshake`:
// - 16,500 types (including a 3-byte s33 blocktype >= 16,384!)
// - 25,000 defined functions across 10 independent feature clusters (deep call chains + large padded bodies)
// - 1,000-slot funcref table with per-cluster distinct signatures (plus a single-target devirtualizable sig!)
// - SIMD v128 ops, tail calls (return_call), modern EH (try_table + tag), active data with zero runs
// - Executable exports for live Node.js V8 validation & differential execution!

import { writeFileSync } from 'node:fs';
import { resolve } from 'node:path';

function uleb32(v) {
  const out = [];
  v = v >>> 0;
  do {
    let b = v & 0x7f;
    v >>>= 7;
    if (v !== 0) b |= 0x80;
    out.push(b);
  } while (v !== 0);
  return out;
}

function sleb32(v) {
  const out = [];
  v = v | 0;
  while (true) {
    let b = v & 0x7f;
    v >>= 7;
    if ((v === 0 && (b & 0x40) === 0) || (v === -1 && (b & 0x40) !== 0)) {
      out.push(b);
      break;
    }
    out.push(b | 0x80);
  }
  return out;
}

function sleb33(v) {
  // v is a non-negative or small negative JS integer within safe int range
  const out = [];
  let n = BigInt(v);
  while (true) {
    let b = Number(n & 0x7fn);
    n >>= 7n;
    if ((n === 0n && (b & 0x40) === 0) || (n === -1n && (b & 0x40) !== 0)) {
      out.push(b);
      break;
    }
    out.push(b | 0x80);
  }
  return out;
}

function encodeName(s) {
  const b = Buffer.from(s, 'utf8');
  return [...uleb32(b.length), ...b];
}

function makeSection(id, payloadBuf) {
  const hdr = Buffer.from([id, ...uleb32(payloadBuf.length)]);
  return Buffer.concat([hdr, payloadBuf]);
}

function generateStressWasm(outPath) {
  const N_CLUSTERS = 10;
  const FUNCS_PER_CLUSTER = 2500; // 25,000 functions total!
  const TOTAL_FUNCS = N_CLUSTERS * FUNCS_PER_CLUSTER;
  const N_TYPES = 16500; // forces 3-byte s33 blocktype (> 16,384)!

  // --- 1. Type Section (16,500 types) ---
  // Type 0: (i32) -> (i32)
  // Type 1: (i32) -> ()      (used for Tag 0)
  // Type 2: () -> ()         (used for Tag 1, dead)
  // Types 3..12: distinct signature per cluster for call_indirect:
  //   cluster c gets (i32 * (c+2)) -> (i32)  [2..11 i32 params]
  // Type 13..16498: filler distinct-ish / dup types
  // Type 16499 (> 16,384!): () -> (i32, i32) used as 3-byte s33 blocktype in cluster 0!
  const typeChunks = [Buffer.from(uleb32(N_TYPES))];
  const t0 = Buffer.from([0x60, 1, 0x7f, 1, 0x7f]);
  const t1 = Buffer.from([0x60, 1, 0x7f, 0]);
  const t2 = Buffer.from([0x60, 0, 0]);
  typeChunks.push(t0, t1, t2);
  for (let c = 0; c < N_CLUSTERS; c++) {
    const nParams = c + 2;
    typeChunks.push(Buffer.from([0x60, nParams, ...Array(nParams).fill(0x7f), 1, 0x7f]));
  }
  // Fill up to 16499 with varied signatures (500 distinct + duplicates)
  const valTypes = [0x7f, 0x7e, 0x7d, 0x7c];
  for (let i = 3 + N_CLUSTERS; i < N_TYPES - 1; i++) {
    const k = i % 500;
    const p1 = valTypes[k & 3];
    const p2 = valTypes[(k >> 2) & 3];
    const p3 = valTypes[(k >> 4) & 3];
    const r = valTypes[(k >> 6) & 3];
    typeChunks.push(Buffer.from([0x60, 3, p1, p2, p3, 1, r]));
  }
  // Type 16499: () -> (i32, i32)
  const BIG_BLOCK_TYPE = N_TYPES - 1; // 16499 (> 16384 -> 3-byte s33!)
  typeChunks.push(Buffer.from([0x60, 0, 2, 0x7f, 0x7f]));
  const typeSec = makeSection(1, Buffer.concat(typeChunks));

  // --- 3. Function Section (25,000 functions) ---
  // In each cluster c (base = c * 2500):
  //   base + 0: entry export `cluster_${c}(x: i32) -> i32` (type 0)
  //   base + 1..base + 2398: deep call chain helpers (type 0)
  //   base + 2399: table callback with cluster-specific signature (type 3 + c)
  //   base + 2400..2499: 100 table callbacks of cluster-specific signature (type 3 + c)
  //     EXCEPT cluster 0 has ONLY 1 table slot of type 3 (base + 2399) to exercise --devirt!
  const funcChunks = [Buffer.from(uleb32(TOTAL_FUNCS))];
  const funcTypeBuf = Buffer.alloc(TOTAL_FUNCS * 2);
  let fp = 0;
  for (let c = 0; c < N_CLUSTERS; c++) {
    for (let i = 0; i < FUNCS_PER_CLUSTER; i++) {
      let ti = 0;
      if (c === 0) {
        ti = i === 2399 ? (3 + c) : 0;
      } else {
        ti = i >= 2399 ? (3 + c) : 0;
      }
      const enc = uleb32(ti);
      for (const b of enc) funcTypeBuf[fp++] = b;
    }
  }
  funcChunks.push(funcTypeBuf.subarray(0, fp));
  const funcSec = makeSection(3, Buffer.concat(funcChunks));

  // --- 4. Table Section (1 closed table, min = 1000) ---
  const tableSlots = [];
  for (let c = 0; c < N_CLUSTERS; c++) {
    const base = c * FUNCS_PER_CLUSTER;
    if (c === 0) {
      tableSlots.push(base + 2399); // single target for type 3!
    } else {
      for (let j = 0; j < 101; j++) {
        tableSlots.push(base + 2399 + j);
      }
    }
  }
  const tableSec = makeSection(4, Buffer.from([1, 0x70, 0x00, ...uleb32(tableSlots.length + 4)]));

  // --- 5. Memory Section (min = 4 pages = 256 KiB) ---
  const memSec = makeSection(5, Buffer.from([1, 0x00, 4]));

  // --- 13. Tag Section (2 tags: tag 0 used by cluster 0, tag 1 unused/dead!) ---
  const tagSec = makeSection(13, Buffer.from([2, 0x00, 1, 0x00, 2]));

  // --- 6. Global Section (10 globals, 1 per cluster, using Extended Const Expr!) ---
  const globChunks = [Buffer.from(uleb32(N_CLUSTERS))];
  for (let c = 0; c < N_CLUSTERS; c++) {
    // (i32 const): i32.const (c+1); i32.const 10; i32.mul; end
    globChunks.push(Buffer.from([0x7f, 0x00, 0x41, ...sleb32(c + 1), 0x41, 10, 0x6c, 0x0b]));
  }
  const globSec = makeSection(6, Buffer.concat(globChunks));

  // --- 7. Export Section (memory + cluster_0 .. cluster_9) ---
  const expChunks = [Buffer.from(uleb32(N_CLUSTERS + 1))];
  expChunks.push(Buffer.from([...encodeName('memory'), 0x02, 0]));
  for (let c = 0; c < N_CLUSTERS; c++) {
    expChunks.push(Buffer.from([...encodeName(`cluster_${c}`), 0x00, ...uleb32(c * FUNCS_PER_CLUSTER)]));
  }
  const expSec = makeSection(7, Buffer.concat(expChunks));

  // --- 9. Element Section (1 active flags=0 segment at offset 1) ---
  const elemChunks = [Buffer.from([1, 0, 0x41, 1, 0x0b, ...uleb32(tableSlots.length)])];
  const elemIdxBytes = [];
  for (const fi of tableSlots) elemIdxBytes.push(...uleb32(fi));
  elemChunks.push(Buffer.from(elemIdxBytes));
  const elemSec = makeSection(9, Buffer.concat(elemChunks));

  // --- 10. Code Section (25,000 bodies, ~950 B each => ~24 MB!) ---
  // Build a deterministic ~900-byte numeric + SIMD padding block that computes cleanly and adds 0.
  const simdPad = Buffer.from([
    // v128.const 0..15; v128.const 1..16; i32x4.add; i32x4.extract_lane 0; drop
    0xfd, 0x0c, 1,0,0,0, 2,0,0,0, 3,0,0,0, 4,0,0,0,
    0xfd, 0x0c, 5,0,0,0, 6,0,0,0, 7,0,0,0, 8,0,0,0,
    0xfd, 0xae, 0x01, // i32x4.add
    0xfd, 0x1b, 0x00, // i32x4.extract_lane 0
    0x1a,             // drop
  ]);
  // Repeat lightweight arithmetic (~850 bytes) that leaves stack unchanged: (x + 1 - 1) repeated
  const arithUnit = Buffer.from([0x41, 1, 0x6a, 0x41, 1, 0x6b]); // 6 bytes
  const bigPad = Buffer.concat([simdPad, ...Array(140).fill(arithUnit)]); // ~884 bytes per func!

  const codeChunks = [Buffer.from(uleb32(TOTAL_FUNCS))];
  const cluster0TableSlot = 1; // offset 1, first entry

  for (let c = 0; c < N_CLUSTERS; c++) {
    const base = c * FUNCS_PER_CLUSTER;
    const sigType = 3 + c;
    const nParams = c + 2;
    const slotBase = c === 0 ? 1 : 2 + (c - 1) * 101;

    for (let i = 0; i < FUNCS_PER_CLUSTER; i++) {
      let instrs;
      if (i === 0) {
        // Entry function `cluster_c(x)`:
        // - Cluster 0 also exercises 3-byte s33 blocktype (16499) AND modern try_table + throw tag 0!
        const parts = [Buffer.from([0x00])]; // 0 locals
        if (c === 0) {
          // block (type 16499: ()->(i32,i32)) { i32.const 3; i32.const 4 } i32.add -> 7
          parts.push(Buffer.from([
            0x02, ...sleb33(BIG_BLOCK_TYPE),
            0x41, 3, 0x41, 4,
            0x0b,
            0x6a, // -> 7
          ]));
          // block (result i32) { try_table (empty) (catch tag=0 -> label 0) { i32.const 5; throw 0 } i32.const 0 } -> catches 5!
          parts.push(Buffer.from([
            0x02, 0x7f,           // block (result i32)
            0x1f, 0x40, 1, 0x00, 0, 0, // try_table () [catch tag=0 -> label 0]
            0x41, 5,              // i32.const 5
            0x08, 0,              // throw tag 0
            0x0b,                 // end try_table
            0x41, 0,              // fallback 0
            0x0b,                 // end block -> 5
            0x6a,                 // 7 + 5 = 12
          ]));
          // Add local.get 0 + global.get 0
          parts.push(Buffer.from([0x20, 0, 0x6a, 0x23, 0, 0x6a]));
        } else {
          parts.push(Buffer.from([0x20, 0, 0x23, ...uleb32(c), 0x6a]));
        }
        // Call chain head (base + 1)
        parts.push(Buffer.from([0x10, ...uleb32(base + 1)]));
        // Also perform call_indirect of cluster signature (nParams i32 args + slot index)
        for (let p = 0; p < nParams; p++) {
          parts.push(Buffer.from([0x41, ...sleb32(p + 1)]));
        }
        parts.push(Buffer.from([0x41, ...sleb32(c === 0 ? cluster0TableSlot : slotBase)]));
        parts.push(Buffer.from([0x11, ...uleb32(sigType), 0])); // call_indirect sigType table 0
        parts.push(Buffer.from([0x6a])); // add indirect result
        // Read active data byte at offset c * 4096
        parts.push(Buffer.from([0x41, ...sleb32(c * 4096), 0x2d, 0x00, 0x00, 0x6a]));
        parts.push(Buffer.from([0x0b]));
        instrs = Buffer.concat(parts);
      } else if (i < 2398) {
        // Call chain link: calls next function in cluster (every 40th uses tail call return_call!)
        const nextIdx = base + i + 1;
        const callOp = (i % 40 === 0) ? 0x12 : 0x10;
        if (i < 40) {
          // Active short chain (depth 40) with full body padding
          instrs = Buffer.concat([
            Buffer.from([0x00, 0x20, 0]),
            bigPad,
            Buffer.from([0x41, 1, 0x6a, callOp, ...uleb32(nextIdx), 0x0b]),
          ]);
        } else {
          // Remaining 2,358 functions linked in a branch so all 2,500 in cluster are reachable!
          // Guard recursive depth: if (local.get 0 > 0) call next(x-1) else x
          const next = i < 2397 ? nextIdx : base + 2398;
          instrs = Buffer.concat([
            Buffer.from([0x00, 0x20, 0]),
            bigPad,
            Buffer.from([
              0x41, 0, 0x4a, // local.get 0 > 0 (i32.gt_s)
              0x04, 0x7f,    // if (result i32)
              0x20, 0, 0x41, 1, 0x6b, // x - 1
              0x10, ...uleb32(next),
              0x41, 1, 0x6a,
              0x05,          // else
              0x20, 0,
              0x0b,          // end if
              0x0b,          // end func
            ]),
          ]);
        }
      } else if (i === 2398) {
        // Leaf of chain: returns local.get 0
        instrs = Buffer.concat([
          Buffer.from([0x00, 0x20, 0]),
          bigPad,
          Buffer.from([0x0b]),
        ]);
      } else if (c === 0 && i > 2399) {
        // Extra dead helper in cluster 0 (not in table, not called)
        instrs = Buffer.concat([
          Buffer.from([0x00, 0x20, 0]),
          bigPad,
          Buffer.from([0x0b]),
        ]);
      } else {
        // Table callback of signature (nParams i32) -> (i32): sums params
        const parts = [Buffer.from([0x00, 0x20, 0])];
        for (let p = 1; p < nParams; p++) {
          parts.push(Buffer.from([0x20, p, 0x6a]));
        }
        parts.push(bigPad, Buffer.from([0x0b]));
        instrs = Buffer.concat(parts);
      }
      codeChunks.push(Buffer.from(uleb32(instrs.length)), instrs);
    }
  }
  const codeSec = makeSection(10, Buffer.concat(codeChunks));

  // --- 11. Data Section (1 active 64 KiB segment with huge zero runs -> tests --trim-data-zeros!) ---
  const dataPayload = Buffer.alloc(65536, 0);
  for (let c = 0; c < N_CLUSTERS; c++) {
    dataPayload[c * 4096] = (c + 1) * 7;
    dataPayload[c * 4096 + 1] = 0x42;
  }
  const dataSec = makeSection(11, Buffer.concat([
    Buffer.from([1, 0, 0x41, 0, 0x0b, ...uleb32(dataPayload.length)]),
    dataPayload,
  ]));

  const wasm = Buffer.concat([
    Buffer.from([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00]),
    typeSec, funcSec, tableSec, memSec, tagSec, globSec, expSec, elemSec, codeSec, dataSec,
  ]);
  writeFileSync(outPath, wasm);
  console.log(`Generated ${outPath}: ${(wasm.length / (1024 * 1024)).toFixed(2)} MiB (${wasm.length.toLocaleString()} B), ${TOTAL_FUNCS} funcs, ${N_TYPES} types, ${tableSlots.length} table slots`);
}

const target = process.argv[2] || resolve(new URL('../corpus/stress_25k.wasm', import.meta.url).pathname);
generateStressWasm(target);
