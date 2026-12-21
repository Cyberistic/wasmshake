// Wizer-style build-time startup & session pre-initialization helpers for WasmShake v0.5.0.
// Works purely `.wasm -> .wasm` in Node.js (zero external dependencies, zero source code needed).

import { exposeGlobalsInProcess, preinitWasmInProcess } from './index.mjs';

const ZERO_SPLIT_THRESHOLD = 16;

function readUleb32(bytes, state) {
  let result = 0;
  let shift = 0;
  for (let i = 0; i < 5; i++) {
    const b = bytes[state.pos++];
    result |= (b & 0x7f) << shift;
    if ((b & 0x80) === 0) return result >>> 0;
    shift += 7;
  }
  throw new Error('Wasm LEB128 overflow');
}

function skipLimits(bytes, state) {
  const flags = bytes[state.pos++];
  readUleb32(bytes, state);
  if ((flags & 0x01) !== 0) readUleb32(bytes, state);
}

function readValtype(bytes, state) {
  const b = bytes[state.pos++];
  if (b === 0x63 || b === 0x64) {
    // s33 heaptype
    for (let i = 0; i < 5; i++) {
      if ((bytes[state.pos++] & 0x80) === 0) break;
    }
  }
  return b;
}

function skipConstExpr(bytes, state) {
  // Const expr ends at 0x0B (end); handle immediates safely.
  while (state.pos < bytes.length) {
    const op = bytes[state.pos++];
    if (op === 0x0b) return;
    if (op === 0x41 || op === 0x23 || op === 0xd2) {
      for (let i = 0; i < 5; i++) if ((bytes[state.pos++] & 0x80) === 0) break;
    } else if (op === 0x42) {
      for (let i = 0; i < 10; i++) if ((bytes[state.pos++] & 0x80) === 0) break;
    } else if (op === 0x43) {
      state.pos += 4;
    } else if (op === 0x44) {
      state.pos += 8;
    } else if (op === 0xd0) {
      for (let i = 0; i < 5; i++) if ((bytes[state.pos++] & 0x80) === 0) break;
    } else if (op === 0xfd) {
      const sub = readUleb32(bytes, state);
      if (sub === 0x0c) state.pos += 16;
    }
  }
}

/**
 * Parse the exact valtypes of all globals (imported + defined) from a `.wasm` binary.
 * Returns a Map<globalIdx, valtypeByte>.
 */
export function parseGlobalValtypes(wasmBytes) {
  const bytes = wasmBytes instanceof Uint8Array ? wasmBytes : new Uint8Array(wasmBytes);
  const map = new Map();
  const state = { pos: 8 };
  let globalIdx = 0;

  while (state.pos < bytes.length) {
    const secId = bytes[state.pos++];
    const secLen = readUleb32(bytes, state);
    const secEnd = state.pos + secLen;

    if (secId === 2) {
      // Import section: count imported globals so indices match Wasm global index space.
      const cnt = readUleb32(bytes, state);
      for (let i = 0; i < cnt; i++) {
        const mlen = readUleb32(bytes, state); state.pos += mlen;
        const flen = readUleb32(bytes, state); state.pos += flen;
        const kind = bytes[state.pos++];
        if (kind === 0) {
          readUleb32(bytes, state);
        } else if (kind === 1) {
          readValtype(bytes, state);
          skipLimits(bytes, state);
        } else if (kind === 2) {
          skipLimits(bytes, state);
        } else if (kind === 3) {
          const vt = readValtype(bytes, state);
          state.pos += 1; // mutability
          map.set(globalIdx++, vt);
        } else if (kind === 4) {
          state.pos += 1; // attr
          readUleb32(bytes, state);
        }
      }
    } else if (secId === 6) {
      // Global section
      const cnt = readUleb32(bytes, state);
      for (let i = 0; i < cnt; i++) {
        const vt = readValtype(bytes, state);
        state.pos += 1; // mutability
        map.set(globalIdx++, vt);
        skipConstExpr(bytes, state);
      }
      break;
    }
    state.pos = secEnd;
  }
  return map;
}

/**
 * Capture a compact `WSS1` binary snapshot of every exported `__ws_g_<idx>` mutable global
 * and sparse non-zero linear memory chunks from a live post-init WebAssembly.Instance.
 *
 * @param {WebAssembly.Instance} instance
 * @param {{ wasmBytes?: Uint8Array, memory?: WebAssembly.Memory }} [options]
 * @returns {Uint8Array}
 */
export function captureSnapshotFromInstance(instance, options = {}) {
  const exp = instance && instance.exports;
  if (!exp) throw new Error('wasmshake preinit: invalid WebAssembly.Instance');

  const mem = options.memory || exp.__ws_mem || exp.memory;
  if (!mem || !mem.buffer) {
    throw new Error('wasmshake preinit: no linear memory found (export __ws_mem via expose-globals or pass options.memory)');
  }

  const valtypeMap = options.wasmBytes ? parseGlobalValtypes(options.wasmBytes) : null;

  // Collect all `__ws_g_<idx>` globals sorted by global index.
  const globals = [];
  for (const [name, val] of Object.entries(exp)) {
    if (!name.startsWith('__ws_g_')) continue;
    const idx = Number(name.slice(7));
    if (!Number.isInteger(idx) || idx < 0) continue;
    const rawVal = val instanceof WebAssembly.Global ? val.value : val;
    let vt = valtypeMap ? valtypeMap.get(idx) : undefined;
    if (vt === undefined) {
      if (typeof rawVal === 'bigint') vt = 0x7e;
      else if (Number.isInteger(rawVal) && rawVal >= -2147483648 && rawVal <= 4294967295) vt = 0x7f;
      else vt = 0x7c;
    }
    if (vt !== 0x7f && vt !== 0x7e && vt !== 0x7d && vt !== 0x7c) continue;
    globals.push({ idx, vt, val: rawVal });
  }
  globals.sort((a, b) => a.idx - b.idx);

  // Extract sparse non-zero memory chunks (splitting runs of >= 16 consecutive zero bytes).
  const memBytes = new Uint8Array(mem.buffer);
  const memPages = (memBytes.byteLength >>> 16) >>> 0;
  const chunks = [];
  let totalChunkBytes = 0;
  let p = 0;
  const n = memBytes.length;

  while (p < n) {
    while (p < n && memBytes[p] === 0) p++;
    if (p >= n) break;
    const runStart = p;
    let runEnd = n;
    while (p < n) {
      if (memBytes[p] === 0) {
        const zStart = p;
        while (p < n && memBytes[p] === 0) p++;
        if (p >= n || (p - zStart) >= ZERO_SPLIT_THRESHOLD) {
          runEnd = zStart;
          break;
        }
      } else {
        p++;
      }
    }
    const len = runEnd - runStart;
    chunks.push({ offset: runStart, len });
    totalChunkBytes += len;
  }

  // Compute exact output buffer size.
  let globalsByteLen = 0;
  for (const g of globals) {
    globalsByteLen += 4 + 1 + (g.vt === 0x7f || g.vt === 0x7d ? 4 : 8);
  }
  const totalLen = 16 + globalsByteLen + chunks.length * 8 + totalChunkBytes;
  const out = new Uint8Array(totalLen);
  const dv = new DataView(out.buffer);

  // Header: "WSS1", memPages, numGlobals, numChunks
  out[0] = 0x57; // 'W'
  out[1] = 0x53; // 'S'
  out[2] = 0x53; // 'S'
  out[3] = 0x31; // '1'
  dv.setUint32(4, memPages, true);
  dv.setUint32(8, globals.length, true);
  dv.setUint32(12, chunks.length, true);

  let off = 16;
  for (const g of globals) {
    dv.setUint32(off, g.idx >>> 0, true); off += 4;
    out[off++] = g.vt;
    if (g.vt === 0x7f) {
      dv.setInt32(off, g.val | 0, true); off += 4;
    } else if (g.vt === 0x7e) {
      dv.setBigInt64(off, BigInt.asIntN(64, BigInt(g.val)), true); off += 8;
    } else if (g.vt === 0x7d) {
      dv.setFloat32(off, Number(g.val), true); off += 4;
    } else if (g.vt === 0x7c) {
      dv.setFloat64(off, Number(g.val), true); off += 8;
    }
  }

  for (const ch of chunks) {
    dv.setUint32(off, ch.offset >>> 0, true); off += 4;
    dv.setUint32(off, ch.len >>> 0, true); off += 4;
    out.set(memBytes.subarray(ch.offset, ch.offset + ch.len), off);
    off += ch.len;
  }

  return out;
}

/**
 * End-to-end Wizer-style pre-initialization in one call:
 *   1. Exposes internal mutable globals & memory via `wasmshake.wasm`
 *   2. Calls `runInit(exposedWasmBytes)` which must return `{ instance, memory?, result? }`
 *   3. Snapshots exact post-init globals + sparse non-zero linear memory (`WSS1`)
 *   4. Rewrites the original `.wasm` with pre-initialized memory/globals + neutralized init functions!
 *
 * @param {Uint8Array} wasmBytes
 * @param {(exposedBytes: Uint8Array) => Promise<{ instance: WebAssembly.Instance, memory?: WebAssembly.Memory, result?: unknown }> | { instance: WebAssembly.Instance, memory?: WebAssembly.Memory, result?: unknown }} runInit
 * @param {{ noopFuncs?: string[], dropStart?: boolean }} [options]
 */
export async function preinitWasm(wasmBytes, runInit, options = {}) {
  const { bytes: exposedBytes } = exposeGlobalsInProcess(wasmBytes);
  const initOut = await runInit(exposedBytes);
  if (!initOut || !initOut.instance) {
    throw new Error('wasmshake preinitWasm: runInit callback must return { instance, memory?, result? }');
  }
  const snapshotBytes = captureSnapshotFromInstance(initOut.instance, {
    wasmBytes,
    memory: initOut.memory,
  });
  const pre = preinitWasmInProcess(wasmBytes, snapshotBytes, {
    noopFuncs: options.noopFuncs || [],
    dropStart: Boolean(options.dropStart),
  });
  return {
    bytes: pre.bytes,
    snapshotBytes,
    report: pre.report,
    initResult: initOut.result,
  };
}

export { exposeGlobalsInProcess, preinitWasmInProcess };
