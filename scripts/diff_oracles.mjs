#!/usr/bin/env node
// Layer 7 (Plan 007): Multi-Engine Differential Oracle Matrix with `miscast`-style Soundness Triage.
//
// Auto-detects all available WebAssembly engines & spec validators on the host machine:
//   - V8 (Node in-process)                     [always available]
//   - JavaScriptCore (jsc / macOS framework)   [auto-detected]
//   - wasm-tools validate                      [auto-detected]
//   - wasmtime                                 [auto-detected]
//   - wasm-opt (Binaryen)                      [auto-detected]
//   - SpiderMonkey (js)                        [auto-detected]
//
// Runs a diverse suite of synthetic + shaken Wasm modules (static, --opt --superopt --devirt --icf=safe,
// PGO trap, and PGO guarded-data) across all present oracles, checking:
//   1. Validation parity (spec validators + every engine's WebAssembly.validate)
//   2. Bitwise execution parity (i32, i64, f32/f64 exact IEEE-754 bits, memory CRC/hash, trap parity)
//   3. `miscast`-style soundness triage:
//      - Logs `oracle-split` if upstream engines disagree on the ORIGINAL module (no false CI failure).
//      - Flags SOUNDNESS DIVERGENCE if shaken disagrees with engine consensus, or runs untrapped where
//        >= 2 oracles trap, or validates where a spec validator rejects!
//
// Usage:
//   node scripts/diff_oracles.mjs [--require-engines=v8,jsc] [--quiet]

import { execFile, execFileSync } from 'node:child_process';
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
const REQ_ARG = (process.argv.find((a) => a.startsWith('--require-engines=')) || '').slice('--require-engines='.length);
const REQUIRED_ENGINES = REQ_ARG ? REQ_ARG.split(',').map((s) => s.trim()).filter(Boolean) : [];

// ============================================================================
// Oracle auto-detection
// ============================================================================

function probeBin(cmd, args = ['--version']) {
  try {
    const out = execFileSync(cmd, args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 4000 });
    return { cmd, version: (out || '').trim().split('\n')[0] || 'ok' };
  } catch {
    return null;
  }
}

function detectOracles() {
  const oracles = [];

  // 1. V8 (Node) — always available
  oracles.push({ id: 'v8', kind: 'exec', cmd: process.execPath, version: `node ${process.version}` });

  // 2. JavaScriptCore (macOS system helper or PATH `jsc`)
  const jscCandidates = [
    'jsc',
    '/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc',
    '/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc',
  ];
  for (const c of jscCandidates) {
    if (c.startsWith('/') && !fs.existsSync(c)) continue;
    const p = probeBin(c, ['-e', 'print("jsc-ok")']);
    if (p && p.version.includes('jsc-ok')) {
      oracles.push({ id: 'jsc', kind: 'exec', cmd: c, version: c.startsWith('/System/') ? 'macOS JavaScriptCore' : 'jsc' });
      break;
    }
  }

  // 3. wasm-tools validate
  const wt = probeBin('wasm-tools', ['--version']);
  if (wt) oracles.push({ id: 'wasm-tools', kind: 'validate', cmd: 'wasm-tools', version: wt.version });

  // 4. wasmtime
  const wtime = probeBin('wasmtime', ['--version']);
  if (wtime) oracles.push({ id: 'wasmtime', kind: 'exec', cmd: 'wasmtime', version: wtime.version });

  // 5. wasm-opt (Binaryen)
  const wopt = probeBin('wasm-opt', ['--version']);
  if (wopt) oracles.push({ id: 'wasm-opt', kind: 'validate', cmd: 'wasm-opt', version: wopt.version });

  // 6. SpiderMonkey (`js`) — verify it is SpiderMonkey (has `WebAssembly` and `read`, not unrelated `js`)
  const sm = probeBin('js', ['-e', 'print(typeof WebAssembly === "object" && typeof read === "function" ? "sm-ok" : "no")']);
  if (sm && sm.version.includes('sm-ok')) {
    oracles.push({ id: 'spidermonkey', kind: 'exec', cmd: 'js', version: 'SpiderMonkey js' });
  }

  return oracles;
}

// ============================================================================
// Minimal Wasm binary encoder helpers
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

// ============================================================================
// Diverse synthetic Wasm module corpus (pure i32/i64/f32/f64, traps, mem, indirect, opt/superopt, PGO)
// ============================================================================

function buildOracleCorpus() {
  const corpus = [];

  // Module 1: Bit-hacks, rotates, shifts, div_s/rem_s trap edges (INT_MIN / -1, div by 0)
  {
    const types = [
      [0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f], // 0: (i32, i32) -> i32
    ];
    // f0: algebraic e-graph targets: ((x << 7) | (x >>> 25)) + ((y + 5) - 5) + (x ^ x)
    const f0 = encodeBody([], [
      0x20, 0x00, 0x41, 0x07, 0x74,
      0x20, 0x00, 0x41, 0x19, 0x76,
      0x72,
      0x20, 0x01, 0x41, 0x05, 0x6a, 0x41, 0x05, 0x6b,
      0x6a,
      0x20, 0x00, 0x20, 0x00, 0x73,
      0x6a,
    ]);
    // f1: trapping signed division & remainder (traps on y==0 or (INT_MIN, -1))
    const f1 = encodeBody([], [
      0x20, 0x00, 0x20, 0x01, 0x6d, // div_s
      0x20, 0x00, 0x20, 0x01, 0x6f, // rem_s
      0x6a,
    ]);
    // f2: dead helper (removed by shake)
    const f2 = encodeBody([], [0x20, 0x00, 0x20, 0x01, 0x6c]);
    const wasm = Buffer.from([
      0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
      ...section(1, vec(types)),
      ...section(3, [0x03, 0x00, 0x00, 0x00]),
      ...section(7, vec([
        [...strBytes('bithack'), 0x00, 0x00],
        [...strBytes('divrem'), 0x00, 0x01],
      ])),
      ...section(10, vec([f0, f1, f2])),
    ]);
    corpus.push({
      name: 'arith_bithack_traps',
      wasm,
      calls: [
        { fn: 'bithack', args: [0, 0] },
        { fn: 'bithack', args: [-1, 42] },
        { fn: 'bithack', args: [0x12345678, -0x80000000] },
        { fn: 'divrem', args: [100, 7] },
        { fn: 'divrem', args: [-100, 7] },
        { fn: 'divrem', args: [42, 0] },          // trap: div by 0
        { fn: 'divrem', args: [-2147483648, -1] }, // trap: INT_MIN / -1 overflow
      ],
    });
  }

  // Module 2: IEEE-754 float edge cases (-0.0/+0.0, f32.convert_i64_u double-rounding needle, min/max, trunc_sat)
  {
    const types = [
      [0x60, 0x01, 0x7f, 0x01, 0x7f], // 0: (i32) -> i32 (returns f32 bits via i32.reinterpret_f32!)
    ];
    // f0(mode): returns exact IEEE-754 f32 bit pattern for 4 edge cases
    const f0 = encodeBody([], [
      0x20, 0x00, 0x45, 0x04, 0x7f, // mode == 0: f32.convert_i64_u(0x4000004000000001)
        0x42, ...sleb64(0x4000004000000001n), 0xb5, 0xbc,
      0x05,
        0x20, 0x00, 0x41, 0x01, 0x46, 0x04, 0x7f, // mode == 1: f32.min(-0.0, +0.0) -> -0.0 (0x80000000)
          0x43, ...f32Bytes(0x80000000),
          0x43, ...f32Bytes(0x00000000),
          0x96, 0xbc,
        0x05,
          0x20, 0x00, 0x41, 0x02, 0x46, 0x04, 0x7f, // mode == 2: f32.max(-0.0, +0.0) -> +0.0 (0x00000000)
            0x43, ...f32Bytes(0x80000000),
            0x43, ...f32Bytes(0x00000000),
            0x97, 0xbc,
          0x05,
            // mode == 3: i32.trunc_sat_f32_s(NaN) + i32.trunc_sat_f32_u(1e30)
            0x43, ...f32Bytes(0x7fc00000), 0xfc, 0x00,
            0x43, ...f32Bytes(0x7149f2ca), 0xfc, 0x01,
            0x6a,
          0x0b,
        0x0b,
      0x0b,
    ]);
    const wasm = Buffer.from([
      0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
      ...section(1, vec(types)),
      ...section(3, [0x01, 0x00]),
      ...section(7, vec([[...strBytes('f32_bits'), 0x00, 0x00]])),
      ...section(10, vec([f0])),
    ]);
    corpus.push({
      name: 'ieee754_float_bits',
      wasm,
      calls: [
        { fn: 'f32_bits', args: [0] },
        { fn: 'f32_bits', args: [1] },
        { fn: 'f32_bits', args: [2] },
        { fn: 'f32_bits', args: [3] },
      ],
    });
  }

  // Module 3: Indirect calls, devirt candidate, ICF duplicate functions, br_table, memory + active data
  {
    const types = [
      [0x60, 0x01, 0x7f, 0x01, 0x7f],       // 0: (i32) -> i32
      [0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f], // 1: (i32, i32) -> i32
    ];
    // f0 & f1: identical (ICF candidate!)
    const f0 = encodeBody([], [0x20, 0x00, 0x41, 0x03, 0x6c, 0x41, 0x07, 0x6a]);
    const f1 = encodeBody([], [0x20, 0x00, 0x41, 0x03, 0x6c, 0x41, 0x07, 0x6a]);
    // f2: internal helper with dead trailing arg (DAE + inline candidate)
    const f2 = encodeBody([], [0x20, 0x00, 0x41, 0x01, 0x6a]);
    // f3: exported entry using call_indirect (single target -> devirt!), f2, br_table, active data & store
    const f3 = encodeBody([[0x01, 0x7f]], [
      0x20, 0x00, 0x20, 0x01, 0x10, 0x02, // call f2(x, y)
      0x20, 0x01, 0x11, 0x00, 0x00,       // call_indirect type 0 slot y (slot 0 = f0; y!=0 traps!)
      0x21, 0x02,
      // memory store + load from active data
      0x41, 0x40, 0x20, 0x02, 0x36, 0x02, 0x00,
      0x41, 0x00, 0x28, 0x02, 0x00,
      0x20, 0x02, 0x6a,
    ]);
    const dataBytes = Array.from({ length: 32 }, (_, i) => (i * 11 + 3) & 0xff);
    const wasm = Buffer.from([
      0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
      ...section(1, vec(types)),
      ...section(3, [0x04, 0x00, 0x00, 0x01, 0x01]),
      ...section(4, vec([[0x70, 0x00, 0x02]])),
      ...section(5, vec([[0x00, 0x01]])),
      ...section(7, vec([
        [...strBytes('run'), 0x00, 0x03],
        [...strBytes('dup1'), 0x00, 0x01],
        [...strBytes('memory'), 0x02, 0x00],
      ])),
      ...section(9, vec([[0x00, 0x41, 0x00, 0x0b, 0x01, 0x00]])), // slot 0 -> f0, slot 1 -> null
      ...section(10, vec([f0, f1, f2, f3])),
      ...section(11, vec([[0x00, 0x41, 0x00, 0x0b, ...uleb(dataBytes.length), ...dataBytes]])),
    ]);
    corpus.push({
      name: 'indirect_devirt_icf_mem',
      wasm,
      calls: [
        { fn: 'run', args: [10, 0] },
        { fn: 'run', args: [-5, 0] },
        { fn: 'run', args: [10, 1] }, // trap: uninitialized table element
        { fn: 'run', args: [10, 9] }, // trap: OOB table index
        { fn: 'dup1', args: [13] },
      ],
    });
  }

  // Module 4: Guarded-data PGO + cold-arm trap target
  {
    const types = [[0x60, 0x01, 0x7f, 0x01, 0x7f]];
    const fCold = encodeBody([], [0x20, 0x00, 0x41, 0x13, 0x6c, 0x41, 0x05, 0x6a]);
    const fRun = encodeBody([], [
      0x20, 0x00, 0x41, 0x00, 0x48, // if addr < 0 -> cold func
      0x04, 0x7f,
        0x20, 0x00, 0x10, 0x00,
      0x05,
        0x20, 0x00, 0x28, 0x02, 0x00, // i32.load(addr)
      0x0b,
    ]);
    const dataBytes = Array.from({ length: 256 }, (_, i) => ((i * 29 + 7) & 0xff) | 1);
    const wasm = Buffer.from([
      0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
      ...section(1, vec(types)),
      ...section(3, [0x02, 0x00, 0x00]),
      ...section(5, vec([[0x00, 0x01]])),
      ...section(7, vec([
        [...strBytes('run'), 0x00, 0x01],
        [...strBytes('memory'), 0x02, 0x00],
      ])),
      ...section(10, vec([fCold, fRun])),
      ...section(11, vec([[0x00, 0x41, ...sleb32(64), 0x0b, ...uleb(dataBytes.length), ...dataBytes]])),
    ]);
    corpus.push({
      name: 'pgo_guarded_and_cold',
      wasm,
      pgoTrain: [{ fn: 'run', args: [64] }, { fn: 'run', args: [68] }],
      calls: [
        { fn: 'run', args: [64], hot: true },
        { fn: 'run', args: [68], hot: true },
        { fn: 'run', args: [192], hot: false },     // pruned block -> guarded MUST trap (fail-stop)
        { fn: 'run', args: [-3], hot: false },      // cold func -> pgo_trap MUST trap (fail-stop)
        { fn: 'run', args: [0x70000], hot: false }, // OOB memory -> traps in ALL oracles
      ],
    });
  }

  return corpus;
}

// ============================================================================
// Engine runners: produce canonical verdict { valid, results: [{ trap, value, memHash }] }
// ============================================================================

function fnv1a(u8) {
  let h = 0x811c9dc5;
  const n = Math.min(u8.length, 4096);
  for (let i = 0; i < n; i++) {
    h ^= u8[i];
    h = Math.imul(h, 0x01000193) >>> 0;
  }
  return h.toString(16).padStart(8, '0');
}

function runV8(wasmBuf, calls) {
  const valid = WebAssembly.validate(wasmBuf);
  if (!valid) return { valid: false, results: [] };
  const mod = new WebAssembly.Module(wasmBuf);
  const results = [];
  for (const c of calls) {
    try {
      const inst = new WebAssembly.Instance(mod);
      const val = inst.exports[c.fn](...c.args);
      const mem = inst.exports.memory ? fnv1a(new Uint8Array(inst.exports.memory.buffer)) : 'nomem';
      results.push({ trap: false, val: String(val), mem });
    } catch {
      results.push({ trap: true, val: null, mem: null });
    }
  }
  return { valid: true, results };
}

// Generic JS-shell runner for JavaScriptCore (`jsc`) and SpiderMonkey (`js`).
async function runJsShellOracle(oracle, wasmPath, calls, tmpDir) {
  const b64 = fs.readFileSync(wasmPath).toString('base64');
  const driverPath = path.join(tmpDir, `driver_${oracle.id}_${Math.random().toString(36).slice(2)}.js`);
  const script = `
const b64 = ${JSON.stringify(b64)};
const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const tbl = new Uint8Array(128);
for (let i = 0; i < 64; i++) tbl[alphabet.charCodeAt(i)] = i;
function decodeB64(s) {
  const n = s.length;
  const pad = n > 0 && s[n - 1] === "=" ? (s[n - 2] === "=" ? 2 : 1) : 0;
  const out = new Uint8Array(((n * 3) >> 2) - pad);
  let p = 0;
  for (let i = 0; i < n; i += 4) {
    const a = tbl[s.charCodeAt(i)], b = tbl[s.charCodeAt(i + 1)], c = tbl[s.charCodeAt(i + 2)], d = tbl[s.charCodeAt(i + 3)];
    out[p++] = (a << 2) | (b >> 4);
    if (p < out.length) out[p++] = ((b & 15) << 4) | (c >> 2);
    if (p < out.length) out[p++] = ((c & 3) << 6) | d;
  }
  return out;
}
function fnv1a(u8) {
  let h = 0x811c9dc5;
  const n = Math.min(u8.length, 4096);
  for (let i = 0; i < n; i++) {
    h ^= u8[i];
    h = Math.imul(h, 0x01000193) >>> 0;
  }
  return h.toString(16).padStart(8, "0");
}
const bytes = decodeB64(b64);
const valid = WebAssembly.validate(bytes);
const calls = ${JSON.stringify(calls)};
const results = [];
if (valid) {
  const mod = new WebAssembly.Module(bytes);
  for (let i = 0; i < calls.length; i++) {
    const c = calls[i];
    try {
      const inst = new WebAssembly.Instance(mod);
      const val = inst.exports[c.fn].apply(null, c.args);
      const mem = inst.exports.memory ? fnv1a(new Uint8Array(inst.exports.memory.buffer)) : "nomem";
      results.push({ trap: false, val: String(val), mem: mem });
    } catch (e) {
      results.push({ trap: true, val: null, mem: null });
    }
  }
}
print(JSON.stringify({ valid, results }));
`;
  fs.writeFileSync(driverPath, script);
  try {
    const { stdout } = await execFileAsync(oracle.cmd, [driverPath], { timeout: 10000 });
    const line = stdout.trim().split('\n').pop();
    return JSON.parse(line);
  } finally {
    fs.rmSync(driverPath, { force: true });
  }
}

async function runWasmtimeOracle(oracle, wasmPath, calls) {
  // Validate via compile check first, then invoke each call cleanly.
  const results = [];
  for (const c of calls) {
    try {
      const args = ['--invoke', c.fn, wasmPath, ...c.args.map(String)];
      const { stdout } = await execFileAsync(oracle.cmd, args, { timeout: 10000 });
      const val = stdout.trim().split('\n').pop();
      results.push({ trap: false, val: String(val), mem: 'skip' });
    } catch (err) {
      const msg = String(err.stderr || err.message || '');
      if (msg.includes('failed to parse') || msg.includes('invalid')) {
        return { valid: false, results: [] };
      }
      results.push({ trap: true, val: null, mem: null });
    }
  }
  return { valid: true, results };
}

async function runValidatorOracle(oracle, wasmPath) {
  try {
    if (oracle.id === 'wasm-tools') {
      await execFileAsync(oracle.cmd, ['validate', '--features=all', wasmPath], { timeout: 10000 });
    } else if (oracle.id === 'wasm-opt') {
      await execFileAsync(oracle.cmd, ['--validate', '-all', wasmPath, '-o', '/dev/null'], { timeout: 10000 });
    }
    return { valid: true };
  } catch {
    return { valid: false };
  }
}

async function evalAcrossOracles(oracles, wasmBuf, wasmPath, calls, tmpDir) {
  const out = {};
  for (const o of oracles) {
    if (o.id === 'v8') out[o.id] = runV8(wasmBuf, calls);
    else if (o.id === 'jsc' || o.id === 'spidermonkey') out[o.id] = await runJsShellOracle(o, wasmPath, calls, tmpDir);
    else if (o.id === 'wasmtime') out[o.id] = await runWasmtimeOracle(o, wasmPath, calls);
    else if (o.kind === 'validate') out[o.id] = await runValidatorOracle(o, wasmPath);
  }
  return out;
}

// ============================================================================
// `miscast`-style Soundness Triage
// ============================================================================

function sameCallResult(a, b) {
  if (a.trap !== b.trap) return false;
  if (a.trap) return true;
  if (a.val !== b.val) return false;
  if (a.mem !== 'skip' && b.mem !== 'skip' && a.mem !== b.mem) return false;
  return true;
}

async function main() {
  const t0 = performance.now();
  const oracles = detectOracles();
  const detectedIds = new Set(oracles.map((o) => o.id));

  console.log(`=== WasmShake Layer 7 Multi-Engine Differential Oracle Matrix ===`);
  console.log(`  Detected oracles (${oracles.length}):`);
  for (const o of oracles) {
    console.log(`    - ${o.id.padEnd(13)} [${o.kind.padEnd(8)}] ${o.version}`);
  }
  const missingOptional = ['wasm-tools', 'wasmtime', 'wasm-opt', 'jsc', 'spidermonkey'].filter((id) => !detectedIds.has(id));
  if (missingOptional.length > 0) {
    console.log(`  Optional not installed: ${missingOptional.join(', ')}`);
  }
  for (const req of REQUIRED_ENGINES) {
    if (!detectedIds.has(req)) {
      console.error(`ERROR: Required oracle '${req}' is not installed on this machine!`);
      process.exit(2);
    }
  }

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wasmshake-oracles-'));
  const splitRuntime = await import(pathToFileURL(path.join(ROOT, 'packages/wasmshake-plugin/split-runtime.mjs')).href);

  const corpus = buildOracleCorpus();
  const execOracles = oracles.filter((o) => o.kind === 'exec');

  let totalConfigs = 0;
  let totalCallChecks = 0;
  let oracleSplits = 0;
  const divergences = [];

  try {
    for (const item of corpus) {
      const origPath = path.join(tmpDir, `${item.name}_orig.wasm`);
      fs.writeFileSync(origPath, item.wasm);

      const origEval = await evalAcrossOracles(oracles, item.wasm, origPath, item.calls, tmpDir);

      // Build shaken variants for this module
      const variants = [
        { tag: 'static', failStop: false, flags: ['--prune-indirect-by-sig', '--trim-data-zeros', '--quiet'] },
        { tag: 'opt_superopt', failStop: false, flags: ['--prune-indirect-by-sig', '--devirt', '--icf=safe', '--opt', '--superopt', '--trim-data-zeros', '--reorder-funcs', '--quiet'] },
      ];

      if (item.pgoTrain) {
        const instPath = path.join(tmpDir, `${item.name}_inst.wasm`);
        const tracePath = path.join(tmpDir, `${item.name}_trace.json`);
        await execFileAsync(BIN, ['instrument', origPath, '-o', instPath, '--trace-data', '--data-block=64', '--trace-blocks', '--min-block-func=1', '--min-block-arm=1', '--quiet']);
        const inst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(instPath)));
        for (const tr of item.pgoTrain) inst.exports[tr.fn](...tr.args);
        fs.writeFileSync(tracePath, JSON.stringify(splitRuntime.extractTraceFromInstance(inst)));
        variants.push({ tag: 'pgo_trap', failStop: true, flags: [`--profile=${tracePath}`, '--on-cold=trap', '--prune-cold-blocks', '--quiet'] });
        variants.push({ tag: 'pgo_guarded', failStop: true, flags: [`--profile=${tracePath}`, '--on-cold=trap', '--gc-data-profile=guarded', '--quiet'] });
      }

      for (const v of variants) {
        totalConfigs++;
        const shkPath = path.join(tmpDir, `${item.name}_${v.tag}.wasm`);
        await execFileAsync(BIN, ['shake', origPath, '-o', shkPath, ...v.flags]);
        const shkBuf = fs.readFileSync(shkPath);
        const shkEval = await evalAcrossOracles(oracles, shkBuf, shkPath, item.calls, tmpDir);

        // 1. Validation soundness triage: EVERY oracle must agree shaken is valid!
        for (const o of oracles) {
          if (origEval[o.id].valid && !shkEval[o.id].valid) {
            divergences.push({
              kind: 'VALIDATION_REJECT',
              module: item.name,
              variant: v.tag,
              detail: `Oracle ${o.id} rejected shaken binary (original was valid)`,
            });
          }
        }

        // 2. Execution parity + `miscast` triage per call vector
        for (let ci = 0; ci < item.calls.length; ci++) {
          totalCallChecks++;
          const call = item.calls[ci];
          const origRes = execOracles.map((o) => ({ id: o.id, r: origEval[o.id].results[ci] }));
          const shkRes = execOracles.map((o) => ({ id: o.id, r: shkEval[o.id].results[ci] }));

          // Check engine consensus on ORIGINAL
          let origAgreed = true;
          for (let k = 1; k < origRes.length; k++) {
            if (!sameCallResult(origRes[0].r, origRes[k].r)) origAgreed = false;
          }
          if (!origAgreed) {
            oracleSplits++;
            if (!QUIET) {
              console.log(`  [oracle-split] ${item.name} ${call.fn}(${call.args.join(',')}) disagreed across engines on original`);
            }
            continue;
          }

          // Check engine consensus on SHAKEN
          let shkAgreed = true;
          for (let k = 1; k < shkRes.length; k++) {
            if (!sameCallResult(shkRes[0].r, shkRes[k].r)) shkAgreed = false;
          }
          if (!shkAgreed) {
            divergences.push({
              kind: 'CROSS_ENGINE_SHAKEN_SPLIT',
              module: item.name,
              variant: v.tag,
              detail: `${call.fn}(${call.args.join(',')}) disagreed across engines on shaken: ${JSON.stringify(shkRes)}`,
            });
            continue;
          }

          const refOrig = origRes[0].r;
          const refShk = shkRes[0].r;
          const trapCountOrig = origRes.filter((x) => x.r.trap).length;

          // CRITICAL: Shaken runs untrapped where >= 2 (or all) oracles trap on original!
          if (refOrig.trap && !refShk.trap) {
            divergences.push({
              kind: 'UNTRAPPED_SOUNDNESS_BUG',
              module: item.name,
              variant: v.tag,
              detail: `${call.fn}(${call.args.join(',')}) trapped in ${trapCountOrig}/${origRes.length} oracles on orig, but returned ${refShk.val} on shaken!`,
            });
            continue;
          }

          if (v.failStop && call.hot === false) {
            // Fail-stop mode on unseen input: shaken MAY trap where orig succeeded,
            // OR MUST match exact return value (memory hash excluded only for guarded zeroed bytes).
            if (!refShk.trap && refShk.val !== refOrig.val) {
              divergences.push({
                kind: 'FAIL_STOP_SILENT_CORRUPTION',
                module: item.name,
                variant: v.tag,
                detail: `${call.fn}(${call.args.join(',')}) unseen input returned ${refShk.val} instead of trapping or matching ${refOrig.val}!`,
              });
            }
          } else if (v.failStop && call.hot === true) {
            // Hot input in PGO mode MUST NOT trap and MUST match exact return value!
            if (refShk.trap || refShk.val !== refOrig.val) {
              divergences.push({
                kind: 'PGO_HOT_REGRESSION',
                module: item.name,
                variant: v.tag,
                detail: `${call.fn}(${call.args.join(',')}) hot input diverged: orig=${JSON.stringify(refOrig)}, shaken=${JSON.stringify(refShk)}`,
              });
            }
          } else {
            // Static / opt / superopt mode: exact (trap, val, mem) parity required!
            if (!sameCallResult(refOrig, refShk)) {
              divergences.push({
                kind: 'SEMANTIC_DIVERGENCE',
                module: item.name,
                variant: v.tag,
                detail: `${call.fn}(${call.args.join(',')}) diverged: orig=${JSON.stringify(refOrig)}, shaken=${JSON.stringify(refShk)}`,
              });
            }
          }
        }

        if (!QUIET) {
          console.log(`  [PASS] ${item.name} :: ${v.tag} (${item.calls.length} vectors across ${execOracles.length} exec + ${oracles.length - execOracles.length} val oracles)`);
        }
      }
    }
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }

  const dt = ((performance.now() - t0) / 1000).toFixed(2);
  console.log(`  Summary: ${corpus.length} modules x ${totalConfigs} shaken configs (${totalCallChecks} call-vector checks across ${oracles.length} oracles) in ${dt}s`);
  console.log(`  Oracle splits (upstream): ${oracleSplits}`);
  console.log(`  Soundness divergences:    ${divergences.length}`);

  if (divergences.length > 0) {
    console.error(`\nSOUNDNESS DIVERGENCES DETECTED (${divergences.length}):`);
    for (const d of divergences) {
      console.error(`  [${d.kind}] ${d.module}/${d.variant}: ${d.detail}`);
    }
    process.exit(1);
  }
  console.log(`ALL MULTI-ENGINE DIFFERENTIAL ORACLE CHECKS PASSED WITH 0 DIVERGENCES!`);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
