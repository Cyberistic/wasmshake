#!/usr/bin/env node
// WasmShake v0.5.0 End-to-End Live V8 Verification Suite:
//   1. Self-hosted wasmshake.wasm == native CLI byte-for-byte parity (shake --opt --reorder-funcs, expose-globals, preinit)
//   2. Live V8 execution of preinitWasm (`packages/wasmshake-plugin/preinit.mjs`) on synthetic module (i32/i64/f32/f64 globals, memory growth, drop-start, --noop)
//   3. Live V8 execution of --opt (peephole + DAE + tiny leaf inlining) & --reorder-funcs
//   4. Live Wizer-style preinit + inference-only trace + shake on:
//      - onnxruntime-web Vision CNN (14.16 MiB -> ~166 KiB / ~54 KiB br, 5 unseen inputs bit-exact!)
//      - libheif-js C-API preinit (1.39 MiB -> ~244 KiB / ~77 KiB br, unseen 80x80 HEIC exact RGBA!)
//      - @tensorflow/tfjs-backend-wasm preinit (414.6 KiB -> ~24 KiB / ~10.7 KiB br, 5 unseen inputs bit-exact!)

import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import {
  shakeWasmInProcess,
  exposeGlobalsInProcess,
  preinitWasmInProcess,
} from '../packages/wasmshake-plugin/index.mjs';
import { preinitWasm, captureSnapshotFromInstance } from '../packages/wasmshake-plugin/preinit.mjs';
import { buildVisionCnnOnnx } from './make_onnx_models.mjs';

const require = createRequire(import.meta.url);
const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const BIN = path.join(ROOT, 'wasmshake');
const OUT = path.join(ROOT, 'out/verify_v05');
fs.mkdirSync(OUT, { recursive: true });

function runCli(args) {
  return execFileSync(BIN, args, { cwd: ROOT, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 }).trim();
}
function br11(buf) {
  return zlib.brotliCompressSync(buf, { params: { [zlib.constants.BROTLI_PARAM_QUALITY]: 11 } }).length;
}
function assert(cond, msg) {
  if (!cond) throw new Error('ASSERT FAILED: ' + msg);
}
function validateWasm(label, buf) {
  const tmp = path.join(OUT, `${label.replace(/[^a-zA-Z0-9._-]/g, '_')}.chk.wasm`);
  fs.writeFileSync(tmp, buf);
  runCli(['check', tmp]);
  assert(WebAssembly.validate(buf), `WebAssembly.validate failed for ${label}`);
}

// Helper to encode minimal Wasm sections for live synthetic tests.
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

console.log('=== [1/5] Self-Hosted wasmshake.wasm == Native CLI Parity (v0.5 flags) ===');
{
  const selfPath = path.join(ROOT, 'packages/wasmshake-plugin/wasmshake.wasm');
  const selfBytes = fs.readFileSync(selfPath);

  // 1a. shake --opt --reorder-funcs parity
  const wasmShake = shakeWasmInProcess(selfBytes, {
    exportsList: ['memory', 'ws_out_len'],
    pruneIndirectBySig: true,
    trimDataZeros: true,
    icf: 'safe',
    opt: true,
    reorderFuncs: true,
    stripCustom: true,
  });
  const natOutPath = path.join(OUT, 'self_nat_opt.wasm');
  runCli([
    'shake', selfPath, '-o', natOutPath,
    '--exports=memory,ws_out_len',
    '--prune-indirect-by-sig', '--trim-data-zeros', '--icf=safe', '--opt', '--reorder-funcs', '--strip-custom', '--quiet',
  ]);
  const natBytes = fs.readFileSync(natOutPath);
  validateWasm('self_nat_opt', natBytes);
  assert(Buffer.compare(wasmShake.bytes, natBytes) === 0, 'wasmshake.wasm != native CLI for --opt --reorder-funcs');

  // 1b. expose-globals parity
  const wasmExp = exposeGlobalsInProcess(selfBytes);
  const natExpPath = path.join(OUT, 'self_nat_exp.wasm');
  runCli(['expose-globals', selfPath, '-o', natExpPath, '--quiet']);
  const natExpBytes = fs.readFileSync(natExpPath);
  validateWasm('self_nat_exp', natExpBytes);
  assert(Buffer.compare(wasmExp.bytes, natExpBytes) === 0, 'wasmshake.wasm != native CLI for expose-globals');

  console.log(`  PASS! selfBin=${selfBytes.length} B | shake(--opt --reorder-funcs)=${natBytes.length} B | expose-globals=${natExpBytes.length} B (100% byte-for-byte parity)`);
}

console.log('\n=== [2/5] Live V8 preinitWasm (`wasmshake-plugin/preinit`) on Synthetic Module ===');
{
  // Module with:
  //   - memory min=1
  //   - mutable globals: g0 (i32=0), g1 (i64=0), g2 (f32=0), g3 (f64=0)
  //   - start func (f0): sets g0=100, writes 0x12345678 to mem[64]
  //   - exported `init()` (f1): grows memory by 1 page (to 2 pages!), sets g0=42, g1=9000000000001n, g2=2.5, g3=-3.75, writes 0xCAFEBABE to mem[65536+16]
  //   - exported `check()` (f2) -> i32: verifies g0==42, g1==9000000000001n, g2==2.5, g3==-3.75, mem[64]==0x12345678, mem[65552]==0xCAFEBABE, returns 1337!
  const types = vec([
    [0x60, 0x00, 0x00],             // 0: () -> ()
    [0x60, 0x00, 0x01, 0x7f],       // 1: () -> i32
  ]);
  const funcs = vec([[0], [0], [1]]);
  const mems = vec([[0x00, 0x01]]); // min=1
  const globals = vec([
    [0x7f, 0x01, 0x41, 0x00, 0x0b],
    [0x7e, 0x01, 0x42, 0x00, 0x0b],
    [0x7d, 0x01, 0x43, 0, 0, 0, 0, 0x0b],
    [0x7c, 0x01, 0x44, 0, 0, 0, 0, 0, 0, 0, 0, 0x0b],
  ]);
  const exportsSec = vec([
    [...strBytes('init'), 0x00, 0x01],
    [...strBytes('check'), 0x00, 0x02],
  ]);
  const startSec = [0x00];

  const f32Bytes = (v) => { const b = new Uint8Array(4); new DataView(b.buffer).setFloat32(0, v, true); return [...b]; };
  const f64Bytes = (v) => { const b = new Uint8Array(8); new DataView(b.buffer).setFloat64(0, v, true); return [...b]; };
  const sleb32 = (v) => {
    const out = [];
    let more = true;
    while (more) {
      let b = v & 0x7f; v >>= 7;
      if ((v === 0 && (b & 0x40) === 0) || (v === -1 && (b & 0x40) !== 0)) more = false; else b |= 0x80;
      out.push(b);
    }
    return out;
  };
  const sleb64 = (v) => {
    const out = [];
    let n = BigInt(v);
    while (true) {
      let b = Number(n & 0x7fn); n >>= 7n;
      const done = (n === 0n && (b & 0x40) === 0) || (n === -1n && (b & 0x40) !== 0);
      if (!done) b |= 0x80;
      out.push(b);
      if (done) break;
    }
    return out;
  };

  // f0 (start): g0 = 100; mem[64] = 0x12345678
  const b0 = [
    0x00,
    0x41, ...sleb32(100), 0x24, 0x00,
    0x41, ...sleb32(64), 0x41, ...sleb32(0x12345678), 0x36, 0x02, 0x00,
    0x0b,
  ];
  // f1 (init): drop(memory.grow(1)); g0=42; g1=9000000000001n; g2=2.5; g3=-3.75; mem[65552]=0xCAFEBABE
  const b1 = [
    0x00,
    0x41, 0x01, 0x40, 0x00, 0x1a,
    0x41, ...sleb32(42), 0x24, 0x00,
    0x42, ...sleb64(9000000000001n), 0x24, 0x01,
    0x43, ...f32Bytes(2.5), 0x24, 0x02,
    0x44, ...f64Bytes(-3.75), 0x24, 0x03,
    0x41, ...sleb32(65552), 0x41, ...sleb32(0xcafebabe | 0), 0x36, 0x02, 0x00,
    0x0b,
  ];
  // f2 (check): sum boolean checks -> if all 6 pass return 1337 else 0
  const b2 = [
    0x00,
    0x23, 0x00, 0x41, ...sleb32(42), 0x46,                                        // g0 == 42
    0x23, 0x01, 0x42, ...sleb64(9000000000001n), 0x51, 0x71,                       // && g1 == 9000000000001
    0x23, 0x02, 0x43, ...f32Bytes(2.5), 0x5b, 0x71,                                // && g2 == 2.5
    0x23, 0x03, 0x44, ...f64Bytes(-3.75), 0x61, 0x71,                              // && g3 == -3.75
    0x41, ...sleb32(64), 0x28, 0x02, 0x00, 0x41, ...sleb32(0x12345678), 0x46, 0x71,// && mem[64] == 0x12345678
    0x41, ...sleb32(65552), 0x28, 0x02, 0x00, 0x41, ...sleb32(0xcafebabe | 0), 0x46, 0x71,
    0x04, 0x7f, 0x41, ...sleb32(1337), 0x05, 0x41, 0x00, 0x0b,
    0x0b,
  ];
  const codes = vec([[...uleb(b0.length), ...b0], [...uleb(b1.length), ...b1], [...uleb(b2.length), ...b2]]);
  const synthWasm = new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...sec(1, types), ...sec(3, funcs), ...sec(5, mems), ...sec(6, globals),
    ...sec(7, exportsSec), ...sec(8, startSec), ...sec(10, codes),
  ]);
  validateWasm('synth_orig', synthWasm);

  const pre = await preinitWasm(synthWasm, (exposedBytes) => {
    const inst = new WebAssembly.Instance(new WebAssembly.Module(exposedBytes));
    inst.exports.init();
    return { instance: inst };
  }, { noopFuncs: ['init'], dropStart: true });

  validateWasm('synth_preinit', pre.bytes);

  // Verify byte-for-byte parity between CLI `preinit` and `preinitWasmInProcess`!
  const synthPath = path.join(OUT, 'synth.wasm');
  const synthSnapPath = path.join(OUT, 'synth.snap.bin');
  const synthCliPre = path.join(OUT, 'synth.cli.preinit.wasm');
  fs.writeFileSync(synthPath, synthWasm);
  fs.writeFileSync(synthSnapPath, pre.snapshotBytes);
  runCli(['preinit', synthPath, `--snapshot=${synthSnapPath}`, '--noop=init', '--drop-start', '-o', synthCliPre, '--quiet']);
  assert(Buffer.compare(pre.bytes, fs.readFileSync(synthCliPre)) === 0, 'preinit CLI != wasmshake.wasm');

  // Instantiate preinitialized module WITHOUT calling init() — check() MUST IMMEDIATELY return 1337!
  const preInst = new WebAssembly.Instance(new WebAssembly.Module(pre.bytes));
  assert(preInst.exports.check() === 1337, 'preinit check() did not return 1337 without calling init()!');
  // Calling init() is now a no-op and check() STILL returns 1337!
  preInst.exports.init();
  assert(preInst.exports.check() === 1337, 'preinit check() failed after no-op init()!');
  console.log(`  PASS! Synthetic preinit: memPages=${pre.report.memPages}, patchedGlobals=${pre.report.patchedGlobals}, dataSegs=${pre.report.dataSegments}, check()=1337 without running init/start, CLI==wasm parity 100%!`);
}

console.log('\n=== [3/5] Live V8 Verification of --opt (Peephole + DAE + Leaf Inline) & --reorder-funcs ===');
{
  const types = vec([
    [0x60, 0x01, 0x7f, 0x01, 0x7f],       // 0: (i32)->i32
    [0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f], // 1: (i32,i32)->i32
  ]);
  const funcs = vec([[0], [1], [0]]);
  const exportsSec = vec([[...strBytes('compute'), 0x00, 0x00]]);
  const b0 = [
    0x01, 0x01, 0x7f, // 1 i32 local (idx 1)
    0x01, // nop
    0x41, 0x2a, 0x1a, // i32.const 42; drop
    0x20, 0x00, 0x22, 0x01, 0x1a, // local.get 0; local.tee 1; drop
    0x20, 0x00, 0x04, 0x40, 0x05, 0x0b, // empty if/else
    0x02, 0x40, 0x02, 0x40, 0x20, 0x00, 0x41, 0x00, 0x46, 0x0d, 0x01, 0x0b, 0x0b, // nested untargeted block with br_if 1
    0x20, 0x01, 0x41, 0x7b, 0x10, 0x01, // call f1(x, 123)
    0x10, 0x02, // call f2(res)
    0x0b,
  ];
  const b1 = [
    0x01, 0x01, 0x7f, // local 2 = arg0 * 3 + 5 (arg1 unused -> DAE!)
    0x20, 0x00, 0x41, 0x03, 0x6c, 0x41, 0x05, 0x6a, 0x21, 0x02,
    0x20, 0x02, 0x20, 0x02, 0x6a, 0x41, 0x01, 0x6a, 0x0b,
  ];
  const b2 = [0x00, 0x20, 0x00, 0x41, 0x07, 0x6a, 0x0b]; // tiny leaf: x + 7
  const codes = vec([[...uleb(b0.length), ...b0], [...uleb(b1.length), ...b1], [...uleb(b2.length), ...b2]]);
  const optOrig = new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...sec(1, types), ...sec(3, funcs), ...sec(7, exportsSec), ...sec(10, codes),
  ]);
  validateWasm('opt_orig', optOrig);

  const optRes = shakeWasmInProcess(optOrig, { opt: true, reorderFuncs: true, icf: 'safe', stripCustom: true });
  validateWasm('opt_out', optRes.bytes);

  const iOrig = new WebAssembly.Instance(new WebAssembly.Module(optOrig));
  const iOpt = new WebAssembly.Instance(new WebAssembly.Module(optRes.bytes));
  for (const x of [-10, 0, 1, 7, 42, 1000]) {
    assert(iOpt.exports.compute(x) === iOrig.exports.compute(x), `opt parity mismatch at x=${x}`);
  }
  assert(optRes.report.optPeepholeEdits >= 4, 'expected peephole edits');
  assert(optRes.report.optDaeFuncs === 1 && optRes.report.optDaeParams === 1, 'expected DAE');
  assert(optRes.report.optInlinedFuncs === 1 && optRes.report.optInlinedSites === 1, 'expected leaf inline');
  assert(optRes.bytes.length < optOrig.length, 'expected smaller optimized binary');
  console.log(`  PASS! ${optOrig.length} B -> ${optRes.bytes.length} B (peepholes=${optRes.report.optPeepholeEdits}, DAE=${optRes.report.optDaeFuncs}, inlined=${optRes.report.optInlinedFuncs}, 6/6 inputs exact!)`);
}

console.log('\n=== [4/5] Live Wizer-Style Preinit on onnxruntime-web Vision CNN (14.16 MiB -> ~166 KiB!) ===');
{
  const ortPath = path.join(ROOT, 'corpus/ml/node_modules/onnxruntime-web/dist/ort-wasm-simd-threaded.wasm');
  const exposedPath = path.join(OUT, 'ort.exposed.wasm');
  const snapPath = path.join(OUT, 'ort.snap.bin');
  const preinitPath = path.join(OUT, 'ort.preinit.wasm');
  const instPath = path.join(OUT, 'ort.preinit.inst.wasm');
  const tracePath = path.join(OUT, 'ort.preinit.trace.json');
  const v05Path = path.join(OUT, 'ort.preinit.v05.wasm');
  const cnnPath = path.join(OUT, 'cnn.onnx');
  fs.writeFileSync(cnnPath, buildVisionCnnOnnx());

  runCli(['expose-globals', ortPath, '-o', exposedPath, '--quiet']);

  // Capture frozen session snapshot + ground truth in fresh Node process
  const snapCode = `
    import fs from 'node:fs';
    import { createRequire } from 'node:module';
    import { performance } from 'node:perf_hooks';
    import { captureSnapshotFromInstance } from './packages/wasmshake-plugin/preinit.mjs';
    const require = createRequire(import.meta.url);
    let cap = null;
    const oi = WebAssembly.instantiate;
    WebAssembly.instantiate = async function(s, imp) {
      const r = await oi.call(this, s, imp);
      const i = r.instance || r;
      if (i?.exports?.__ws_mem) cap = i;
      return r;
    };
    const ort = require('./corpus/ml/node_modules/onnxruntime-web');
    ort.env.wasm.numThreads = 1;
    ort.env.wasm.proxy = false;
    ort.env.wasm.wasmBinary = fs.readFileSync(${JSON.stringify(exposedPath)});
    const t0 = performance.now();
    const session = await ort.InferenceSession.create(fs.readFileSync(${JSON.stringify(cnnPath)}), { executionProviders: ['wasm'] });
    const origStartupMs = performance.now() - t0;
    const sessionId = session.handler.sessionId;
    const snap = captureSnapshotFromInstance(cap, { wasmBytes: fs.readFileSync(${JSON.stringify(ortPath)}) });
    fs.writeFileSync(${JSON.stringify(snapPath)}, snap);
    const seeded = (n, sd) => { let x = sd >>> 0; const a = new Float32Array(n); for (let i = 0; i < n; i++) { x ^= x << 13; x ^= x >>> 17; x ^= x << 5; a[i] = ((x >>> 0) / 0xffffffff) * 2 - 1; } return a; };
    const gt = [];
    for (const sd of [101, 202, 303, 404, 505]) {
      const res = await session.run({ x: new ort.Tensor('float32', seeded(64, sd), [1, 1, 8, 8]) });
      gt.push(Buffer.from(res.probs.data.buffer).toString('base64'));
    }
    console.log(JSON.stringify({ sessionId, origStartupMs: Number(origStartupMs.toFixed(2)), gt }));
  `;
  const snapRes = JSON.parse(execFileSync(process.execPath, ['--input-type=module', '-e', snapCode], { cwd: ROOT, encoding: 'utf8' }).trim().split('\n').pop());

  runCli([
    'preinit', ortPath,
    `--snapshot=${snapPath}`,
    '--drop-start',
    `--noop=Eb,Xa,Za=1,_a=0,bb=0,cb=0,db=0,eb,fb=${snapRes.sessionId}`,
    '-o', preinitPath, '--quiet',
  ]);
  runCli(['instrument', preinitPath, '-o', instPath, '--trace-data', '--data-block=64', '--trace-blocks', '--min-block-arm=128', '--quiet']);

  const runOrtInfer = (mode, wp, tp = null) => {
    const code = `
      import fs from 'node:fs';
      import { createRequire } from 'node:module';
      import { performance } from 'node:perf_hooks';
      import { extractTraceFromInstance } from './packages/wasmshake-plugin/split-runtime.mjs';
      const require = createRequire(import.meta.url);
      let cap = null;
      const oi = WebAssembly.instantiate;
      WebAssembly.instantiate = async function(s, imp) {
        const r = await oi.call(this, s, imp);
        const i = r.instance || r;
        if (i?.exports?.__wasmshake_num_funcs) cap = i;
        return r;
      };
      const ort = require('./corpus/ml/node_modules/onnxruntime-web');
      ort.env.wasm.numThreads = 1;
      ort.env.wasm.proxy = false;
      ort.env.wasm.wasmBinary = fs.readFileSync(${JSON.stringify(wp)});
      const seeded = (n, sd) => { let x = sd >>> 0; const a = new Float32Array(n); for (let i = 0; i < n; i++) { x ^= x << 13; x ^= x >>> 17; x ^= x << 5; a[i] = ((x >>> 0) / 0xffffffff) * 2 - 1; } return a; };
      const t0 = performance.now();
      const session = await ort.InferenceSession.create(new Uint8Array(1), { executionProviders: ['wasm'] });
      const startupMs = performance.now() - t0;
      const seeds = ${JSON.stringify(mode)} === 'trace' ? [0xCAFEBABE, 0xDEADBEEF, 0x11223344] : [101, 202, 303, 404, 505];
      const outs = [];
      for (const sd of seeds) {
        const res = await session.run({ x: new ort.Tensor('float32', seeded(64, sd), [1, 1, 8, 8]) });
        outs.push(Buffer.from(res.probs.data.buffer).toString('base64'));
      }
      if (${JSON.stringify(mode)} === 'trace') {
        fs.writeFileSync(${JSON.stringify(tp)}, JSON.stringify(extractTraceFromInstance(cap)));
      }
      console.log(JSON.stringify({ startupMs: Number(startupMs.toFixed(2)), outs }));
    `;
    return JSON.parse(execFileSync(process.execPath, ['--input-type=module', '-e', code], { cwd: ROOT, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 }).trim().split('\n').pop());
  };

  runOrtInfer('trace', instPath, tracePath);
  runCli([
    'shake', preinitPath, '-o', v05Path,
    `--profile=${tracePath}`, '--on-cold=trap',
    '--gc-data-profile', '--prune-cold-blocks', '--opt', '--reorder-funcs',
    '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet',
  ]);
  const bOrig = fs.readFileSync(ortPath);
  const bV05 = fs.readFileSync(v05Path);
  validateWasm('ort_v05', bV05);
  const live = runOrtInfer('verify', v05Path);
  assert(JSON.stringify(live.outs) === JSON.stringify(snapRes.gt), 'ORT v0.5 parity mismatch on 5 unseen inputs!');
  console.log(`  PASS! ${(bOrig.length / 1024 / 1024).toFixed(2)} MiB -> ${(bV05.length / 1024).toFixed(1)} KiB (-${(100 * (bOrig.length - bV05.length) / bOrig.length).toFixed(2)}%) | br11=${(br11(bV05) / 1024).toFixed(1)} KiB | startup: ${snapRes.origStartupMs} ms -> ${live.startupMs} ms | 5/5 unseen bit-exact!`);
}

console.log('\n=== [5/5] Live Wizer-Style Preinit on libheif-js & tfjs-wasm ===');
{
  // 5a. libheif-js C-API preinit
  const origPath = path.join(ROOT, 'corpus/heic/node_modules/libheif-js/libheif-wasm/libheif.wasm');
  const exposedPath = path.join(OUT, 'heif.exposed.wasm');
  const snapPath = path.join(OUT, 'heif.snap.bin');
  const preinitPath = path.join(OUT, 'heif.preinit.wasm');
  const instPath = path.join(OUT, 'heif.preinit.inst.wasm');
  const tracePath = path.join(OUT, 'heif.preinit.trace.json');
  const v05Path = path.join(OUT, 'heif.preinit.v05.wasm');

  runCli(['expose-globals', origPath, '-o', exposedPath, '--quiet']);
  const libheif = require('../corpus/heic/node_modules/libheif-js/libheif-wasm/libheif.js');
  let cap = null;
  const wbExp = fs.readFileSync(exposedPath);
  const modExp = await libheif({
    instantiateWasm(imp, cb) {
      const wm = new WebAssembly.Module(wbExp);
      const i = new WebAssembly.Instance(wm, imp);
      cap = i; cb(i, wm); return i.exports;
    },
  });
  const errPtr = modExp._malloc(64);
  modExp._heif_init(errPtr, 0);
  modExp._free(errPtr);
  fs.writeFileSync(snapPath, captureSnapshotFromInstance(cap, { wasmBytes: fs.readFileSync(origPath) }));

  runCli(['preinit', origPath, `--snapshot=${snapPath}`, '--noop=R,aa', '-o', preinitPath, '--quiet']);
  runCli(['instrument', preinitPath, '-o', instPath, '--trace-data', '--data-block=64', '--trace-blocks', '--min-block-arm=128', '--quiet']);

  const runHeicC = (mode, wp, tp = null) => {
    const code = `
      import fs from 'node:fs';
      import { createRequire } from 'node:module';
      import { performance } from 'node:perf_hooks';
      import { extractTraceFromInstance } from './packages/wasmshake-plugin/split-runtime.mjs';
      const require = createRequire(import.meta.url);
      let cap = null;
      const libheif = require('./corpus/heic/node_modules/libheif-js/libheif-wasm/libheif.js');
      const wb = fs.readFileSync(${JSON.stringify(wp)});
      const t0 = performance.now();
      const mod = await libheif({
        instantiateWasm(imp, cb) { const wm = new WebAssembly.Module(wb); const i = new WebAssembly.Instance(wm, imp); if (i?.exports?.__wasmshake_num_funcs) cap = i; cb(i, wm); return i.exports; }
      });
      const initMs = performance.now() - t0;
      function dec(bytes) {
        const ctx = mod._heif_context_alloc();
        const bufPtr = mod._malloc(bytes.length); mod.HEAPU8.set(bytes, bufPtr);
        const ep = mod._malloc(64);
        mod._heif_context_read_from_memory(ep, ctx, bufPtr, bytes.length, 0);
        const hp = mod._malloc(4);
        mod._heif_context_get_primary_image_handle(ep, ctx, hp);
        const handle = mod.HEAPU32[hp >> 2];
        const w = mod._heif_image_handle_get_width(handle), h = mod._heif_image_handle_get_height(handle);
        const ip = mod._malloc(4);
        mod._heif_decode_image(ep, handle, ip, 1, 11, 0);
        const img = mod.HEAPU32[ip >> 2];
        const sp = mod._malloc(4);
        const pp = mod._heif_image_get_plane_readonly(img, 10, sp);
        const stride = mod.HEAPU32[sp >> 2];
        const rgba = new Uint8ClampedArray(w * h * 4);
        for (let y = 0; y < h; y++) rgba.set(mod.HEAPU8.subarray(pp + y * stride, pp + y * stride + w * 4), y * w * 4);
        mod._heif_image_release(img); mod._heif_image_handle_release(handle); mod._heif_context_free(ctx);
        mod._free(sp); mod._free(ip); mod._free(hp); mod._free(ep); mod._free(bufPtr);
        return Buffer.from(rgba.buffer).toString('base64');
      }
      if (${JSON.stringify(mode)} === 'trace') {
        for (const f of ['trace1.heic', 'trace2.heic', 'trace3.heic']) dec(fs.readFileSync('corpus/heic/fixtures/' + f));
        fs.writeFileSync(${JSON.stringify(tp)}, JSON.stringify(extractTraceFromInstance(cap)));
        console.log(JSON.stringify({ ok: true }));
      } else {
        console.log(JSON.stringify({ initMs: Number(initMs.toFixed(2)), rgba: dec(fs.readFileSync('corpus/heic/fixtures/unseen_test.heic')) }));
      }
    `;
    return JSON.parse(execFileSync(process.execPath, ['--input-type=module', '-e', code], { cwd: ROOT, encoding: 'utf8' }).trim().split('\n').pop());
  };

  const heicOrig = runHeicC('orig', origPath);
  runHeicC('trace', instPath, tracePath);
  // Preserve pre-computed libde265 .bss lookup tables (>= orig static .data end 152848) while GC-ing all cold static .rodata!
  const trObj = JSON.parse(fs.readFileSync(tracePath, 'utf8'));
  const bssStartBlk = Math.floor((152848 - trObj.data_trace.min) / trObj.data_trace.block_size);
  const tset = new Set(trObj.data_trace.touched_blocks);
  for (let b = bssStartBlk; b < trObj.data_trace.num_blocks; b++) tset.add(b);
  trObj.data_trace.touched_blocks = [...tset].sort((a, b) => a - b);
  fs.writeFileSync(tracePath, JSON.stringify(trObj));

  runCli([
    'shake', preinitPath, '-o', v05Path,
    `--profile=${tracePath}`, '--on-cold=trap',
    '--gc-data-profile', '--prune-cold-blocks', '--opt', '--reorder-funcs',
    '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet',
  ]);
  const bHeifOrig = fs.readFileSync(origPath);
  const bHeifV05 = fs.readFileSync(v05Path);
  validateWasm('heif_v05', bHeifV05);
  const heicV05 = runHeicC('v05', v05Path);
  assert(heicV05.rgba === heicOrig.rgba, 'libheif preinit RGBA parity mismatch!');
  console.log(`  PASS [libheif-js preinit]: ${(bHeifOrig.length / 1024).toFixed(1)} KiB -> ${(bHeifV05.length / 1024).toFixed(1)} KiB (-${(100 * (bHeifOrig.length - bHeifV05.length) / bHeifOrig.length).toFixed(2)}%) | br11=${(br11(bHeifV05) / 1024).toFixed(1)} KiB | startup: ${heicOrig.initMs} ms -> ${heicV05.initMs} ms | 100% exact RGBA!`);

  // 5b. tfjs-wasm preinit
  const tfOrigPath = path.join(ROOT, 'corpus/ml/node_modules/@tensorflow/tfjs-backend-wasm/dist/tfjs-backend-wasm-simd.wasm');
  const tfExpPath = path.join(OUT, 'tfjs.exposed.wasm');
  const tfSnapPath = path.join(OUT, 'tfjs.snap.bin');
  const tfPrePath = path.join(OUT, 'tfjs.preinit.wasm');
  const tfInstPath = path.join(OUT, 'tfjs.preinit.inst.wasm');
  const tfTracePath = path.join(OUT, 'tfjs.preinit.trace.json');
  const tfV05Path = path.join(OUT, 'tfjs.preinit.v05.wasm');

  runCli(['expose-globals', tfOrigPath, '-o', tfExpPath, '--quiet']);
  execFileSync(process.execPath, ['--input-type=module', '-e', `
    import fs from 'node:fs';
    import { createRequire } from 'node:module';
    import { captureSnapshotFromInstance } from './packages/wasmshake-plugin/preinit.mjs';
    const require = createRequire(import.meta.url);
    let cap = null;
    const tb = fs.readFileSync(${JSON.stringify(tfExpPath)});
    const oi = WebAssembly.instantiate;
    WebAssembly.instantiate = async function(s, imp) {
      const isT = !(s instanceof WebAssembly.Module) && s && s.byteLength > 4096;
      const r = await oi.call(this, isT ? tb : s, imp);
      const i = r.instance || r;
      if (isT && i?.exports?.__ws_mem) cap = i;
      return r;
    };
    const tf = require('./corpus/ml/node_modules/@tensorflow/tfjs-core');
    const tw = require('./corpus/ml/node_modules/@tensorflow/tfjs-backend-wasm');
    tw.setThreadsCount(1); await tf.setBackend('wasm'); await tf.ready();
    fs.writeFileSync(${JSON.stringify(tfSnapPath)}, captureSnapshotFromInstance(cap, { wasmBytes: fs.readFileSync(${JSON.stringify(tfOrigPath)}) }));
  `], { cwd: ROOT });

  runCli(['preinit', tfOrigPath, `--snapshot=${tfSnapPath}`, '--noop=__wasm_call_ctors,init,init_with_threads_count', '-o', tfPrePath, '--quiet']);
  runCli(['instrument', tfPrePath, '-o', tfInstPath, '--trace-data', '--data-block=32', '--trace-blocks', '--min-block-arm=24', '--quiet']);

  const runTf = (mode, wp, tp = null) => {
    const code = `
      import fs from 'node:fs';
      import { createRequire } from 'node:module';
      import { performance } from 'node:perf_hooks';
      import { extractTraceFromInstance } from './packages/wasmshake-plugin/split-runtime.mjs';
      import { runConv2dBlock } from './examples/real-world-ts/05-tfjs-conv2d.ts';
      const require = createRequire(import.meta.url);
      let cap = null;
      const tb = fs.readFileSync(${JSON.stringify(wp)});
      const oi = WebAssembly.instantiate;
      WebAssembly.instantiate = async function(s, imp) {
        const isT = !(s instanceof WebAssembly.Module) && s && s.byteLength > 4096;
        const r = await oi.call(this, isT ? tb : s, imp);
        const i = r.instance || r;
        if (isT && i?.exports?.__wasmshake_num_funcs) cap = i;
        return r;
      };
      const tf = require('./corpus/ml/node_modules/@tensorflow/tfjs-core');
      const tw = require('./corpus/ml/node_modules/@tensorflow/tfjs-backend-wasm');
      const t0 = performance.now();
      tw.setThreadsCount(1); await tf.setBackend('wasm'); await tf.ready();
      const initMs = performance.now() - t0;
      const seeded = (n, sd) => { let x = sd >>> 0; const a = new Float32Array(n); for (let i = 0; i < n; i++) { x ^= x << 13; x ^= x >>> 17; x ^= x << 5; a[i] = ((x >>> 0) / 0xffffffff) * 2 - 1; } return a; };
      const weights = seeded(36, 0x11223344);
      if (${JSON.stringify(mode)} === 'trace') {
        runConv2dBlock(tf, weights, [seeded(64, 0xDEAD1234), seeded(64, 0xBEEF5678)]);
        fs.writeFileSync(${JSON.stringify(tp)}, JSON.stringify(extractTraceFromInstance(cap)));
        console.log(JSON.stringify({ ok: true }));
      } else {
        const outs = runConv2dBlock(tf, weights, [101, 202, 303, 404, 505].map((sd) => seeded(64, sd)));
        console.log(JSON.stringify({ initMs: Number(initMs.toFixed(2)), outs: outs.map((a) => Buffer.from(a.buffer).toString('base64')) }));
      }
    `;
    return JSON.parse(execFileSync(process.execPath, ['--input-type=module', '-e', code], { cwd: ROOT, encoding: 'utf8' }).trim().split('\n').pop());
  };

  const tfOrigOut = runTf('orig', tfOrigPath);
  runTf('trace', tfInstPath, tfTracePath);
  runCli([
    'shake', tfPrePath, '-o', tfV05Path,
    `--profile=${tfTracePath}`, '--on-cold=trap',
    '--gc-data-profile', '--prune-cold-blocks', '--opt', '--reorder-funcs',
    '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet',
  ]);
  const bTfOrig = fs.readFileSync(tfOrigPath);
  const bTfV05 = fs.readFileSync(tfV05Path);
  validateWasm('tfjs_v05', bTfV05);
  const tfV05Out = runTf('v05', tfV05Path);
  assert(JSON.stringify(tfV05Out.outs) === JSON.stringify(tfOrigOut.outs), 'tfjs preinit parity mismatch!');
  console.log(`  PASS [tfjs-wasm preinit]:  ${(bTfOrig.length / 1024).toFixed(1)} KiB -> ${(bTfV05.length / 1024).toFixed(1)} KiB (-${(100 * (bTfOrig.length - bTfV05.length) / bTfOrig.length).toFixed(2)}%) | br11=${(br11(bTfV05) / 1024).toFixed(1)} KiB | startup: ${tfOrigOut.initMs} ms -> ${tfV05Out.initMs} ms | 5/5 unseen bit-exact!`);
}

console.log('\nALL v0.5.0 PREINIT, FINE-GRAINED DATA, --opt, --reorder-funcs, & SELF-HOSTED PARITY CHECKS PASSED 100%!');
