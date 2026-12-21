#!/usr/bin/env node
// WasmShake v0.5.0 Real-World 8-Target TypeScript Showcase & Live Parity Runner
//
// 1. Type-checks all 8 TypeScript scripts in `examples/real-world-ts/` with `tsc --noEmit`.
// 2. Shakes all 8 real-world WebAssembly libraries across Orig -> v0.3.0 -> v0.4.0 -> v0.5.0
//    (Wizer-style preinit, --data-block=32/64, --opt, --reorder-funcs, --gc-data-profile, --prune-cold-blocks).
// 3. Imports & executes the actual `.ts` scripts on UNSEEN inputs against original & shaken binaries,
//    asserting 100% live output parity + `wasmshake check` + `WebAssembly.validate`.
// 4. Prints a unified Orig -> v0.3.0 -> v0.4.0 -> v0.5.0 table (raw + Brotli-11 + startup latency!).

import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

import { buildVisionCnnOnnx } from '../../scripts/make_onnx_models.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '../..');
const BIN = path.join(ROOT, 'wasmshake');
const OUT = path.join(ROOT, 'out/real_world_ts');
fs.mkdirSync(OUT, { recursive: true });

function fmt(b) {
  return b >= 1024 * 1024 ? `${(b / (1024 * 1024)).toFixed(2)} MB` : `${(b / 1024).toFixed(1)} KB`;
}
function pct(orig, now) {
  return `-${((100 * (orig - now)) / orig).toFixed(2)}%`;
}
function br11(buf) {
  const q = buf.length > 10 * 1024 * 1024 ? 9 : 11;
  return zlib.brotliCompressSync(buf, { params: { [zlib.constants.BROTLI_PARAM_QUALITY]: q } }).length;
}
function runCli(args) {
  return execFileSync(BIN, args, { cwd: ROOT, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 }).trim();
}
function validateWasm(label, p) {
  runCli(['check', p]);
  const buf = fs.readFileSync(p);
  if (!WebAssembly.validate(buf)) {
    throw new Error(`WebAssembly.validate FAILED for ${label} (${p})`);
  }
  return buf;
}
function runNodeJson(code) {
  const out = execFileSync(process.execPath, ['--input-type=module', '-e', code], {
    cwd: ROOT,
    encoding: 'utf8',
    maxBuffer: 64 * 1024 * 1024,
  });
  const lines = out.trim().split('\n');
  return JSON.parse(lines[lines.length - 1]);
}
function assertEq(label, got, exp) {
  if (JSON.stringify(got) !== JSON.stringify(exp)) {
    throw new Error(`LIVE PARITY MISMATCH [${label}]`);
  }
}

// Step 0: Type-check all 8 TypeScript scripts with `tsc --noEmit`!
const tscBin = path.join(ROOT, 'examples/ts-e2e/node_modules/.bin/tsc');
console.log('=== [0/8] TypeScript Strict Type-Check (`tsc --noEmit`) ===');
execFileSync(tscBin, ['-p', path.join(__dirname, 'tsconfig.json')], { cwd: ROOT, stdio: 'inherit' });
console.log('  PASS: All 8 TypeScript showcase scripts type-checked with 0 errors!');

const rows = [];

// ============================================================================
// 01. TinyQuery — `01-tinyquery-transpile.ts`
// ============================================================================
console.log('\n=== [1/8] 01-tinyquery-transpile.ts (TinyQuery SQL Transpiler) ===');
{
  const tqFull = '/Users/cyberistic/Documents/tinyquery/frontends/wasm/tq.wasm';
  const tqJs = '/Users/cyberistic/Documents/tinyquery/frontends/wasm/tq.js';
  const tqV03 = path.join(OUT, '01-tq.v03.wasm');
  const tqV04 = path.join(OUT, '01-tq.v04.wasm');
  const tqV05 = path.join(OUT, '01-tq.v05.wasm');
  const tqInst4 = path.join(OUT, '01-tq.inst4.wasm');
  const tqInst5 = path.join(OUT, '01-tq.inst5.wasm');
  const tqTrace4 = path.join(OUT, '01-tq.trace4.json');
  const tqTrace5 = path.join(OUT, '01-tq.trace5.json');

  const exps = 'memory,tq_ping,tq_input_ptr,tq_alloc_input,tq_transpile';
  runCli(['shake', tqFull, '-o', tqV03, `--exports=${exps}`, '--prune-indirect-by-sig', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  const bOrig = fs.readFileSync(tqFull);
  const bV03 = validateWasm('01-tq.v03', tqV03);

  runCli(['instrument', tqFull, '-o', tqInst4, '--trace-data', '--data-block=64', '--trace-blocks', '--min-block-arm=128', '--quiet']);
  runCli(['instrument', tqFull, '-o', tqInst5, '--trace-data', '--data-block=32', '--trace-blocks', '--min-block-arm=128', '--quiet']);
  const runTq = (mode, wp, tp = null) => runNodeJson(`
    import fs from 'node:fs';
    import { performance } from 'node:perf_hooks';
    import { loadTinyQuerySync } from ${JSON.stringify(tqJs)};
    import { extractTraceFromInstance } from './packages/wasmshake-plugin/split-runtime.mjs';
    import { runTinyQueryDemo, transpileQueries } from './examples/real-world-ts/01-tinyquery-transpile.ts';
    let cap = null;
    const OrigI = WebAssembly.Instance;
    WebAssembly.Instance = new Proxy(OrigI, { construct(T, a) { const i = new T(...a); if (i?.exports?.__wasmshake_num_funcs) cap = i; return i; } });
    const t0 = performance.now();
    const tq = loadTinyQuerySync(fs.readFileSync(${JSON.stringify(wp)}));
    const startupMs = performance.now() - t0;
    if (${JSON.stringify(mode)} === 'trace') {
      transpileQueries(tq, 'SELECT name, age FROM users WHERE age > 30 AND ok = false ORDER BY name LIMIT 5');
      transpileQueries(tq, 'SELECT role, COUNT(*) AS cnt FROM staff GROUP BY role');
      fs.writeFileSync(${JSON.stringify(tp)}, JSON.stringify(extractTraceFromInstance(cap)));
      console.log(JSON.stringify({ ok: true }));
    } else {
      console.log(JSON.stringify({ startupMs: Number(startupMs.toFixed(2)), out: runTinyQueryDemo(tq) }));
    }
  `);

  const origRes = runTq('orig', tqFull);
  runTq('trace', tqInst4, tqTrace4);
  runTq('trace', tqInst5, tqTrace5);
  runCli(['shake', tqFull, '-o', tqV04, `--exports=${exps}`, `--profile=${tqTrace4}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--prune-indirect-by-sig', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', tqFull, '-o', tqV05, `--exports=${exps}`, `--profile=${tqTrace5}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--opt', '--reorder-funcs', '--prune-indirect-by-sig', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  const bV04 = validateWasm('01-tq.v04', tqV04);
  const bV05 = validateWasm('01-tq.v05', tqV05);
  const v05Res = runTq('v05', tqV05);
  assertEq('01-tinyquery v0.3', runTq('v03', tqV03).out, origRes.out);
  assertEq('01-tinyquery v0.4', runTq('v04', tqV04).out, origRes.out);
  assertEq('01-tinyquery v0.5', v05Res.out, origRes.out);

  console.log(`  PASS! ${fmt(bOrig.length)} -> v0.3 ${fmt(bV03.length)} -> v0.4 ${fmt(bV04.length)} -> v0.5 ${fmt(bV05.length)} (${pct(bOrig.length, bV05.length)}, br11 ${fmt(br11(bV05))}) | init: ${origRes.startupMs} -> ${v05Res.startupMs} ms`);
  rows.push({ script: '01-tinyquery-transpile.ts', target: 'TinyQuery (Odin)', orig: bOrig.length, v03: bV03.length, v04: bV04.length, v05: bV05.length, v05Br: br11(bV05), startup: `${origRes.startupMs}->${v05Res.startupMs}ms` });
}

// ============================================================================
// 02. Photon-Node — `02-photon-resize-gray.ts`
// ============================================================================
console.log('\n=== [2/8] 02-photon-resize-gray.ts (@silvia-odwyer/photon-node) ===');
{
  const origPath = path.join(ROOT, 'corpus/real-world/node_modules/@silvia-odwyer/photon-node/photon_rs_bg.wasm');
  const inst4 = path.join(OUT, '02-photon.inst4.wasm');
  const inst5 = path.join(OUT, '02-photon.inst5.wasm');
  const tr4 = path.join(OUT, '02-photon.tr4.json');
  const tr5 = path.join(OUT, '02-photon.tr5.json');
  const v03Path = path.join(OUT, '02-photon.v03.wasm');
  const v04Path = path.join(OUT, '02-photon.v04.wasm');
  const v05Path = path.join(OUT, '02-photon.v05.wasm');

  runCli(['instrument', origPath, '-o', inst4, '--trace-data', '--data-block=64', '--trace-blocks', '--min-block-arm=128', '--quiet']);
  runCli(['instrument', origPath, '-o', inst5, '--trace-data', '--data-block=32', '--trace-blocks', '--min-block-arm=128', '--quiet']);
  const runPhoton = (mode, wp, tp = null) => runNodeJson(`
    import fs from 'node:fs';
    import path from 'node:path';
    import { createRequire } from 'node:module';
    import { performance } from 'node:perf_hooks';
    import { extractTraceFromInstance } from './packages/wasmshake-plugin/split-runtime.mjs';
    import { resizeAndGrayscale } from './examples/real-world-ts/02-photon-resize-gray.ts';
    const require = createRequire(import.meta.url);
    let cap = null;
    const OrigI = WebAssembly.Instance;
    WebAssembly.Instance = new Proxy(OrigI, { construct(T, a) { const i = new T(...a); if (i?.exports?.__wasmshake_num_funcs) cap = i; return i; } });
    const dir = path.resolve('corpus/real-world/node_modules/@silvia-odwyer/photon-node');
    const jsPath = path.join(dir, 'photon_rs.js');
    const wb = fs.readFileSync(${JSON.stringify(wp)});
    const mod = { exports: {} };
    const creq = (id) => id === 'fs' ? { ...fs, readFileSync(p, ...r) { return String(p).endsWith('photon_rs_bg.wasm') ? wb : fs.readFileSync(p, ...r); } } : require(id);
    const t0 = performance.now();
    new Function('require', 'module', 'exports', '__filename', '__dirname', fs.readFileSync(jsPath, 'utf8'))(creq, mod, mod.exports, jsPath, dir);
    const startupMs = performance.now() - t0;
    const mk = (w, h, sd) => {
      const a = new Uint8Array(w * h * 4);
      for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
        const i = (y * w + x) * 4;
        a[i] = (x * 7 + sd) & 255; a[i+1] = (y * 11 + sd * 3) & 255; a[i+2] = ((x ^ y) * 13 + sd) & 255; a[i+3] = 255;
      }
      return a;
    };
    if (${JSON.stringify(mode)} === 'trace') {
      resizeAndGrayscale(mod.exports, mk(32, 32, 1), 32, 32, 16, 16);
      resizeAndGrayscale(mod.exports, mk(48, 32, 2), 48, 32, 24, 16);
      fs.writeFileSync(${JSON.stringify(tp)}, JSON.stringify(extractTraceFromInstance(cap)));
      console.log(JSON.stringify({ ok: true }));
    } else {
      const outs = [77, 88, 99].map((sd) => Buffer.from(resizeAndGrayscale(mod.exports, mk(32, 32, sd), 32, 32, 16, 16)).toString('base64'));
      console.log(JSON.stringify({ startupMs: Number(startupMs.toFixed(2)), outs }));
    }
  `);

  const origRes = runPhoton('orig', origPath);
  runPhoton('trace', inst4, tr4);
  runPhoton('trace', inst5, tr5);
  runCli(['shake', origPath, '-o', v03Path, `--profile=${tr4}`, '--on-cold=trap', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', origPath, '-o', v04Path, `--profile=${tr4}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', origPath, '-o', v05Path, `--profile=${tr5}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--opt', '--reorder-funcs', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  const bOrig = fs.readFileSync(origPath);
  const bV03 = validateWasm('02-photon.v03', v03Path);
  const bV04 = validateWasm('02-photon.v04', v04Path);
  const bV05 = validateWasm('02-photon.v05', v05Path);
  const v05Res = runPhoton('v05', v05Path);
  assertEq('02-photon v0.5', v05Res.outs, origRes.outs);

  console.log(`  PASS! ${fmt(bOrig.length)} -> v0.3 ${fmt(bV03.length)} -> v0.4 ${fmt(bV04.length)} -> v0.5 ${fmt(bV05.length)} (${pct(bOrig.length, bV05.length)}, br11 ${fmt(br11(bV05))}) | init: ${origRes.startupMs} -> ${v05Res.startupMs} ms`);
  rows.push({ script: '02-photon-resize-gray.ts', target: 'photon-node (Rust)', orig: bOrig.length, v03: bV03.length, v04: bV04.length, v05: bV05.length, v05Br: br11(bV05), startup: `${origRes.startupMs}->${v05Res.startupMs}ms` });
}

// ============================================================================
// 03. libheif-js — `03-heic-decode.ts` (Real HEIC -> RGBA!)
// ============================================================================
console.log('\n=== [3/8] 03-heic-decode.ts (libheif-js HEIC -> RGBA) ===');
{
  const origPath = path.join(ROOT, 'corpus/heic/node_modules/libheif-js/libheif-wasm/libheif.wasm');
  const inst4 = path.join(OUT, '03-heic.inst4.wasm');
  const inst5 = path.join(OUT, '03-heic.inst5.wasm');
  const tr4 = path.join(OUT, '03-heic.tr4.json');
  const tr5 = path.join(OUT, '03-heic.tr5.json');
  const v03Path = path.join(OUT, '03-heic.v03.wasm');
  const v04Path = path.join(OUT, '03-heic.v04.wasm');
  const v05Path = path.join(OUT, '03-heic.v05.wasm');

  runCli(['instrument', origPath, '-o', inst4, '--trace-data', '--data-block=64', '--trace-blocks', '--min-block-arm=128', '--quiet']);
  runCli(['instrument', origPath, '-o', inst5, '--trace-data', '--data-block=32', '--trace-blocks', '--min-block-arm=128', '--quiet']);
  const runHeic = (mode, wp, tp = null) => runNodeJson(`
    import fs from 'node:fs';
    import { createRequire } from 'node:module';
    import { performance } from 'node:perf_hooks';
    import { extractTraceFromInstance } from './packages/wasmshake-plugin/split-runtime.mjs';
    import { decodeHeicToRgba } from './examples/real-world-ts/03-heic-decode.ts';
    const require = createRequire(import.meta.url);
    let cap = null;
    const libheif = require('./corpus/heic/node_modules/libheif-js/libheif-wasm/libheif.js');
    const wb = fs.readFileSync(${JSON.stringify(wp)});
    const t0 = performance.now();
    const mod = await libheif({
      instantiateWasm(imp, cb) {
        const wm = new WebAssembly.Module(wb);
        const i = new WebAssembly.Instance(wm, imp);
        if (i?.exports?.__wasmshake_num_funcs) cap = i;
        cb(i, wm);
        return i.exports;
      }
    });
    const startupMs = performance.now() - t0;
    if (${JSON.stringify(mode)} === 'trace') {
      for (const f of ['trace1.heic', 'trace2.heic', 'trace3.heic']) {
        await decodeHeicToRgba(mod, fs.readFileSync('corpus/heic/fixtures/' + f));
      }
      fs.writeFileSync(${JSON.stringify(tp)}, JSON.stringify(extractTraceFromInstance(cap)));
      console.log(JSON.stringify({ ok: true }));
    } else {
      const dec = await decodeHeicToRgba(mod, fs.readFileSync('corpus/heic/fixtures/unseen_test.heic'));
      console.log(JSON.stringify({ startupMs: Number(startupMs.toFixed(2)), w: dec.width, h: dec.height, rgba: Buffer.from(dec.rgba.buffer).toString('base64') }));
    }
  `);

  const origRes = runHeic('orig', origPath);
  runHeic('trace', inst4, tr4);
  runHeic('trace', inst5, tr5);
  runCli(['shake', origPath, '-o', v03Path, `--profile=${tr4}`, '--on-cold=trap', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', origPath, '-o', v04Path, `--profile=${tr4}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', origPath, '-o', v05Path, `--profile=${tr5}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--opt', '--reorder-funcs', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  const bOrig = fs.readFileSync(origPath);
  const bV03 = validateWasm('03-heic.v03', v03Path);
  const bV04 = validateWasm('03-heic.v04', v04Path);
  const bV05 = validateWasm('03-heic.v05', v05Path);
  const v05Res = runHeic('v05', v05Path);
  assertEq('03-heic v0.5 unseen_test.heic', v05Res.rgba, origRes.rgba);

  console.log(`  PASS! ${fmt(bOrig.length)} -> v0.3 ${fmt(bV03.length)} -> v0.4 ${fmt(bV04.length)} -> v0.5 ${fmt(bV05.length)} (${pct(bOrig.length, bV05.length)}, br11 ${fmt(br11(bV05))}) | init: ${origRes.startupMs} -> ${v05Res.startupMs} ms`);
  rows.push({ script: '03-heic-decode.ts', target: 'libheif-js (C++ HEIC)', orig: bOrig.length, v03: bV03.length, v04: bV04.length, v05: bV05.length, v05Br: br11(bV05), startup: `${origRes.startupMs}->${v05Res.startupMs}ms` });
}

// ============================================================================
// 04. onnxruntime-web — `04-onnx-cnn-infer.ts` (v0.5 Wizer-style Preinit!)
// ============================================================================
console.log('\n=== [4/8] 04-onnx-cnn-infer.ts (onnxruntime-web Vision CNN + v0.5 Preinit!) ===');
{
  const origPath = path.join(ROOT, 'corpus/ml/node_modules/onnxruntime-web/dist/ort-wasm-simd-threaded.wasm');
  const cnnPath = path.join(OUT, 'vision_cnn.onnx');
  fs.writeFileSync(cnnPath, buildVisionCnnOnnx());
  const inst4 = path.join(OUT, '04-ort.inst4.wasm');
  const tr4 = path.join(OUT, '04-ort.tr4.json');
  const v03Path = path.join(OUT, '04-ort.v03.wasm');
  const v04Path = path.join(OUT, '04-ort.v04.wasm');
  const expPath = path.join(OUT, '04-ort.exposed.wasm');
  const snapPath = path.join(OUT, '04-ort.snap.bin');
  const prePath = path.join(OUT, '04-ort.preinit.wasm');
  const inst5 = path.join(OUT, '04-ort.preinit.inst.wasm');
  const tr5 = path.join(OUT, '04-ort.preinit.tr.json');
  const v05Path = path.join(OUT, '04-ort.v05.wasm');

  // v0.3 + v0.4 baseline (unmodified runtime session creation)
  runCli(['instrument', origPath, '-o', inst4, '--trace-data', '--data-block=64', '--trace-blocks', '--min-block-arm=128', '--quiet']);
  const runOrt = (mode, wp, tp = null, dummyModel = false) => runNodeJson(`
    import fs from 'node:fs';
    import { createRequire } from 'node:module';
    import { performance } from 'node:perf_hooks';
    import { extractTraceFromInstance } from './packages/wasmshake-plugin/split-runtime.mjs';
    import { runVisionCnnInference } from './examples/real-world-ts/04-onnx-cnn-infer.ts';
    const require = createRequire(import.meta.url);
    let cap = null;
    const oi = WebAssembly.instantiate;
    WebAssembly.instantiate = async function(s, imp) {
      const r = await oi.call(this, s, imp);
      const i = r.instance || r;
      if (i?.exports?.__wasmshake_num_funcs) cap = i;
      return r;
    };
    const seeded = (n, sd) => { let x = sd >>> 0; const a = new Float32Array(n); for (let i = 0; i < n; i++) { x ^= x << 13; x ^= x >>> 17; x ^= x << 5; a[i] = ((x >>> 0) / 0xffffffff) * 2 - 1; } return a; };
    const ort = require('./corpus/ml/node_modules/onnxruntime-web');
    const wb = fs.readFileSync(${JSON.stringify(wp)});
    const model = ${JSON.stringify(dummyModel)} ? new Uint8Array(1) : fs.readFileSync(${JSON.stringify(cnnPath)});
    if (${JSON.stringify(mode)} === 'trace') {
      await runVisionCnnInference(ort, wb, model, [seeded(64, 0xCAFEBABE), seeded(64, 0xDEADBEEF), seeded(64, 0x11223344)]);
      fs.writeFileSync(${JSON.stringify(tp)}, JSON.stringify(extractTraceFromInstance(cap)));
      console.log(JSON.stringify({ ok: true }));
    } else {
      const t0 = performance.now();
      const outs = await runVisionCnnInference(ort, wb, model, [101, 202, 303, 404, 505].map((sd) => seeded(64, sd)));
      const startupMs = performance.now() - t0;
      console.log(JSON.stringify({ startupMs: Number(startupMs.toFixed(2)), outs: outs.map((a) => Buffer.from(a.buffer).toString('base64')) }));
    }
  `);

  const origRes = runOrt('orig', origPath);
  runOrt('trace', inst4, tr4);
  runCli(['shake', origPath, '-o', v03Path, `--profile=${tr4}`, '--on-cold=trap', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', origPath, '-o', v04Path, `--profile=${tr4}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);

  // v0.5 Wizer-style preinit: bake OrtInit + frozen Vision CNN OrtCreateSession into the .wasm!
  runCli(['expose-globals', origPath, '-o', expPath, '--quiet']);
  const snapInfo = runNodeJson(`
    import fs from 'node:fs';
    import { createRequire } from 'node:module';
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
    ort.env.wasm.numThreads = 1; ort.env.wasm.proxy = false;
    ort.env.wasm.wasmBinary = fs.readFileSync(${JSON.stringify(expPath)});
    const session = await ort.InferenceSession.create(fs.readFileSync(${JSON.stringify(cnnPath)}), { executionProviders: ['wasm'] });
    fs.writeFileSync(${JSON.stringify(snapPath)}, captureSnapshotFromInstance(cap, { wasmBytes: fs.readFileSync(${JSON.stringify(origPath)}) }));
    console.log(JSON.stringify({ sessionId: session.handler.sessionId }));
  `);
  runCli(['preinit', origPath, `--snapshot=${snapPath}`, '--drop-start', `--noop=Eb,Xa,Za=1,_a=0,bb=0,cb=0,db=0,eb,fb=${snapInfo.sessionId}`, '-o', prePath, '--quiet']);
  runCli(['instrument', prePath, '-o', inst5, '--trace-data', '--data-block=64', '--trace-blocks', '--min-block-arm=128', '--quiet']);
  runOrt('trace', inst5, tr5, true);
  runCli(['shake', prePath, '-o', v05Path, `--profile=${tr5}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--opt', '--reorder-funcs', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);

  const bOrig = fs.readFileSync(origPath);
  const bV03 = validateWasm('04-ort.v03', v03Path);
  const bV04 = validateWasm('04-ort.v04', v04Path);
  const bV05 = validateWasm('04-ort.v05', v05Path);
  const v05Res = runOrt('v05', v05Path, null, true);
  assertEq('04-ort v0.4 5 unseen CNN inputs', runOrt('v04', v04Path).outs, origRes.outs);
  assertEq('04-ort v0.5 preinit 5 unseen CNN inputs', v05Res.outs, origRes.outs);

  console.log(`  PASS! ${fmt(bOrig.length)} -> v0.3 ${fmt(bV03.length)} -> v0.4 ${fmt(bV04.length)} -> v0.5 ${fmt(bV05.length)} (${pct(bOrig.length, bV05.length)}, br11 ${fmt(br11(bV05))}) | startup+5inf: ${origRes.startupMs} -> ${v05Res.startupMs} ms`);
  rows.push({ script: '04-onnx-cnn-infer.ts', target: 'onnxruntime-web (Preinit)', orig: bOrig.length, v03: bV03.length, v04: bV04.length, v05: bV05.length, v05Br: br11(bV05), startup: `${origRes.startupMs}->${v05Res.startupMs}ms` });
}

// ============================================================================
// 05. @tensorflow/tfjs-backend-wasm — `05-tfjs-conv2d.ts` (v0.5 Preinit!)
// ============================================================================
console.log('\n=== [5/8] 05-tfjs-conv2d.ts (@tensorflow/tfjs-backend-wasm + v0.5 Preinit!) ===');
{
  const origPath = path.join(ROOT, 'corpus/ml/node_modules/@tensorflow/tfjs-backend-wasm/dist/tfjs-backend-wasm-simd.wasm');
  const inst4 = path.join(OUT, '05-tfjs.inst4.wasm');
  const tr4 = path.join(OUT, '05-tfjs.tr4.json');
  const v03Path = path.join(OUT, '05-tfjs.v03.wasm');
  const v04Path = path.join(OUT, '05-tfjs.v04.wasm');
  const expPath = path.join(OUT, '05-tfjs.exposed.wasm');
  const snapPath = path.join(OUT, '05-tfjs.snap.bin');
  const prePath = path.join(OUT, '05-tfjs.preinit.wasm');
  const inst5 = path.join(OUT, '05-tfjs.preinit.inst.wasm');
  const tr5 = path.join(OUT, '05-tfjs.preinit.tr.json');
  const v05Path = path.join(OUT, '05-tfjs.v05.wasm');

  runCli(['instrument', origPath, '-o', inst4, '--trace-data', '--data-block=64', '--trace-blocks', '--min-block-arm=24', '--quiet']);
  const runTf = (mode, wp, tp = null) => runNodeJson(`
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
    tw.setThreadsCount(1);
    await tf.setBackend('wasm');
    await tf.ready();
    const startupMs = performance.now() - t0;
    const seeded = (n, sd) => { let x = sd >>> 0; const a = new Float32Array(n); for (let i = 0; i < n; i++) { x ^= x << 13; x ^= x >>> 17; x ^= x << 5; a[i] = ((x >>> 0) / 0xffffffff) * 2 - 1; } return a; };
    const weights = seeded(36, 0x11223344);
    if (${JSON.stringify(mode)} === 'trace') {
      runConv2dBlock(tf, weights, [seeded(64, 0xDEAD1234), seeded(64, 0xBEEF5678)]);
      fs.writeFileSync(${JSON.stringify(tp)}, JSON.stringify(extractTraceFromInstance(cap)));
      console.log(JSON.stringify({ ok: true }));
    } else {
      const outs = runConv2dBlock(tf, weights, [101, 202, 303, 404, 505].map((sd) => seeded(64, sd)));
      console.log(JSON.stringify({ startupMs: Number(startupMs.toFixed(2)), outs: outs.map((a) => Buffer.from(a.buffer).toString('base64')) }));
    }
  `);

  const origRes = runTf('orig', origPath);
  runTf('trace', inst4, tr4);
  runCli(['shake', origPath, '-o', v03Path, `--profile=${tr4}`, '--on-cold=trap', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', origPath, '-o', v04Path, `--profile=${tr4}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);

  // v0.5 Wizer-style preinit!
  runCli(['expose-globals', origPath, '-o', expPath, '--quiet']);
  runNodeJson(`
    import fs from 'node:fs';
    import { createRequire } from 'node:module';
    import { captureSnapshotFromInstance } from './packages/wasmshake-plugin/preinit.mjs';
    const require = createRequire(import.meta.url);
    let cap = null;
    const tb = fs.readFileSync(${JSON.stringify(expPath)});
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
    fs.writeFileSync(${JSON.stringify(snapPath)}, captureSnapshotFromInstance(cap, { wasmBytes: fs.readFileSync(${JSON.stringify(origPath)}) }));
    console.log(JSON.stringify({ ok: true }));
  `);
  runCli(['preinit', origPath, `--snapshot=${snapPath}`, '--noop=__wasm_call_ctors,init,init_with_threads_count', '-o', prePath, '--quiet']);
  runCli(['instrument', prePath, '-o', inst5, '--trace-data', '--data-block=32', '--trace-blocks', '--min-block-arm=24', '--quiet']);
  runTf('trace', inst5, tr5);
  runCli(['shake', prePath, '-o', v05Path, `--profile=${tr5}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--opt', '--reorder-funcs', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);

  const bOrig = fs.readFileSync(origPath);
  const bV03 = validateWasm('05-tfjs.v03', v03Path);
  const bV04 = validateWasm('05-tfjs.v04', v04Path);
  const bV05 = validateWasm('05-tfjs.v05', v05Path);
  const v05Res = runTf('v05', v05Path);
  assertEq('05-tfjs v0.5 preinit 5 unseen inputs', v05Res.outs, origRes.outs);

  console.log(`  PASS! ${fmt(bOrig.length)} -> v0.3 ${fmt(bV03.length)} -> v0.4 ${fmt(bV04.length)} -> v0.5 ${fmt(bV05.length)} (${pct(bOrig.length, bV05.length)}, br11 ${fmt(br11(bV05))}) | init: ${origRes.startupMs} -> ${v05Res.startupMs} ms`);
  rows.push({ script: '05-tfjs-conv2d.ts', target: 'tfjs-wasm (Preinit)', orig: bOrig.length, v03: bV03.length, v04: bV04.length, v05: bV05.length, v05Br: br11(bV05), startup: `${origRes.startupMs}->${v05Res.startupMs}ms` });
}

// ============================================================================
// 06. @imagemagick/magick-wasm — `06-magick-resize.ts`
// ============================================================================
console.log('\n=== [6/8] 06-magick-resize.ts (@imagemagick/magick-wasm) ===');
{
  const origPath = path.join(ROOT, 'corpus/real-world/node_modules/@imagemagick/magick-wasm/dist/x86/magick.wasm');
  const inst4 = path.join(OUT, '06-magick.inst4.wasm');
  const inst5 = path.join(OUT, '06-magick.inst5.wasm');
  const tr4 = path.join(OUT, '06-magick.tr4.json');
  const tr5 = path.join(OUT, '06-magick.tr5.json');
  const v03Path = path.join(OUT, '06-magick.v03.wasm');
  const v04Path = path.join(OUT, '06-magick.v04.wasm');
  const v05Path = path.join(OUT, '06-magick.v05.wasm');

  runCli(['instrument', origPath, '-o', inst4, '--trace-data', '--data-block=64', '--trace-blocks', '--min-block-arm=128', '--quiet']);
  runCli(['instrument', origPath, '-o', inst5, '--trace-data', '--data-block=32', '--trace-blocks', '--min-block-arm=128', '--quiet']);
  const runMg = (mode, wp, tp = null) => runNodeJson(`
    import fs from 'node:fs';
    import { performance } from 'node:perf_hooks';
    import { extractTraceFromInstance } from './packages/wasmshake-plugin/split-runtime.mjs';
    import { magickResizeGray } from './examples/real-world-ts/06-magick-resize.ts';
    let cap = null;
    const oi = WebAssembly.instantiate;
    WebAssembly.instantiate = async function(s, imp) {
      const r = await oi.call(this, s, imp);
      const i = r.instance || r;
      if (i?.exports?.__wasmshake_num_funcs) cap = i;
      return r;
    };
    const mg = await import('./corpus/real-world/node_modules/@imagemagick/magick-wasm/dist/index.js');
    const wb = fs.readFileSync(${JSON.stringify(wp)});
    const mk = (w, h, sd) => {
      const a = new Uint8Array(w * h * 4);
      for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
        const i = (y * w + x) * 4;
        a[i] = (x * 7 + sd) & 255; a[i+1] = (y * 11 + sd * 3) & 255; a[i+2] = ((x ^ y) * 13 + sd) & 255; a[i+3] = 255;
      }
      return a;
    };
    if (${JSON.stringify(mode)} === 'trace') {
      await magickResizeGray(mg, wb, mk(32, 32, 1), 32, 32, 16, 16);
      for (const [w, h, tw, th, sd] of [[48, 32, 24, 16, 2], [24, 40, 12, 20, 3]]) {
        const s = new mg.MagickReadSettings(); s.width = w; s.height = h; s.format = mg.MagickFormat.Rgba;
        mg.ImageMagick.read(mk(w, h, sd), s, (img) => { img.resize(tw, th); img.grayscale(); img.write(mg.MagickFormat.Rgba, () => {}); });
      }
      fs.writeFileSync(${JSON.stringify(tp)}, JSON.stringify(extractTraceFromInstance(cap)));
      console.log(JSON.stringify({ ok: true }));
    } else {
      const t0 = performance.now();
      const first = await magickResizeGray(mg, wb, mk(32, 32, 77), 32, 32, 16, 16);
      const startupMs = performance.now() - t0;
      const outs = [Buffer.from(first).toString('base64')];
      for (const sd of [88, 99]) {
        const s = new mg.MagickReadSettings(); s.width = 32; s.height = 32; s.format = mg.MagickFormat.Rgba;
        mg.ImageMagick.read(mk(32, 32, sd), s, (img) => { img.resize(16, 16); img.grayscale(); img.write(mg.MagickFormat.Rgba, (d) => outs.push(Buffer.from(d).toString('base64'))); });
      }
      console.log(JSON.stringify({ startupMs: Number(startupMs.toFixed(2)), outs }));
    }
  `);

  const origRes = runMg('orig', origPath);
  runMg('trace', inst4, tr4);
  runMg('trace', inst5, tr5);
  runCli(['shake', origPath, '-o', v03Path, `--profile=${tr4}`, '--on-cold=trap', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', origPath, '-o', v04Path, `--profile=${tr4}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', origPath, '-o', v05Path, `--profile=${tr5}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--opt', '--reorder-funcs', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  const bOrig = fs.readFileSync(origPath);
  const bV03 = validateWasm('06-magick.v03', v03Path);
  const bV04 = validateWasm('06-magick.v04', v04Path);
  const bV05 = validateWasm('06-magick.v05', v05Path);
  const v05Res = runMg('v05', v05Path);
  assertEq('06-magick v0.5 3 unseen images', v05Res.outs, origRes.outs);

  console.log(`  PASS! ${fmt(bOrig.length)} -> v0.3 ${fmt(bV03.length)} -> v0.4 ${fmt(bV04.length)} -> v0.5 ${fmt(bV05.length)} (${pct(bOrig.length, bV05.length)}, br11 ${fmt(br11(bV05))}) | init: ${origRes.startupMs} -> ${v05Res.startupMs} ms`);
  rows.push({ script: '06-magick-resize.ts', target: 'magick-wasm (C++)', orig: bOrig.length, v03: bV03.length, v04: bV04.length, v05: bV05.length, v05Br: br11(bV05), startup: `${origRes.startupMs}->${v05Res.startupMs}ms` });
}

// ============================================================================
// 07. @swc/wasm-web — `07-swc-strip-types.ts`
// ============================================================================
console.log('\n=== [7/8] 07-swc-strip-types.ts (@swc/wasm-web TS -> JS) ===');
{
  const origPath = path.join(ROOT, 'corpus/npm/node_modules/@swc/wasm-web/wasm_bg.wasm');
  const inst4 = path.join(OUT, '07-swc.inst4.wasm');
  const inst5 = path.join(OUT, '07-swc.inst5.wasm');
  const tr4 = path.join(OUT, '07-swc.tr4.json');
  const tr5 = path.join(OUT, '07-swc.tr5.json');
  const v03Path = path.join(OUT, '07-swc.v03.wasm');
  const v04Path = path.join(OUT, '07-swc.v04.wasm');
  const v05Path = path.join(OUT, '07-swc.v05.wasm');

  runCli(['instrument', origPath, '-o', inst4, '--trace-data', '--data-block=64', '--trace-blocks', '--min-block-arm=512', '--quiet']);
  runCli(['instrument', origPath, '-o', inst5, '--trace-data', '--data-block=32', '--trace-blocks', '--min-block-arm=512', '--quiet']);
  const runSwc = (mode, wp, tp = null) => runNodeJson(`
    import fs from 'node:fs';
    import { performance } from 'node:perf_hooks';
    import { extractTraceFromInstance } from './packages/wasmshake-plugin/split-runtime.mjs';
    import { stripTypesBatch } from './examples/real-world-ts/07-swc-strip-types.ts';
    let cap = null;
    const OrigI = WebAssembly.Instance;
    WebAssembly.Instance = new Proxy(OrigI, { construct(T, a) { const i = new T(...a); if (i?.exports?.__wasmshake_num_funcs) cap = i; return i; } });
    const swc = await import('./corpus/npm/node_modules/@swc/wasm-web/wasm.js');
    const wb = fs.readFileSync(${JSON.stringify(wp)});
    if (${JSON.stringify(mode)} === 'trace') {
      const training = fs.readFileSync('packages/wasmshake-plugin/index.d.ts', 'utf8') + '\\n' + [
        'export interface Profile { id: number; name: string; tags: readonly string[] }',
        'export function renderProfile(p: Profile): string { return "hello " + p.name + " #" + p.id; }',
        'export const product = (vals: readonly number[]): number => vals.reduce((acc: number, x: number) => acc * x, 0);',
        'export class Container<T> { constructor(public value: T) {} apply<U>(fn: (x: T) => U): Container<U> { return new Container(fn(this.value)); } }',
      ].join('\\n');
      stripTypesBatch(swc, wb, [training]);
      fs.writeFileSync(${JSON.stringify(tp)}, JSON.stringify(extractTraceFromInstance(cap)));
      console.log(JSON.stringify({ ok: true }));
    } else {
      const unseen = [
        'export interface User { id: number; name: string } export function greet(u: User): string { return "hi " + u.name; }',
        'export const sum = (xs: readonly number[]): number => xs.reduce((a: number, b: number) => a + b, 0);',
        'export class Box<T> { constructor(public value: T) {} map<U>(f: (x: T) => U): Box<U> { return new Box(f(this.value)); } }',
      ];
      const t0 = performance.now();
      const outs = stripTypesBatch(swc, wb, unseen);
      const startupMs = performance.now() - t0;
      console.log(JSON.stringify({ startupMs: Number(startupMs.toFixed(2)), outs }));
    }
  `);

  const origRes = runSwc('orig', origPath);
  runSwc('trace', inst4, tr4);
  runSwc('trace', inst5, tr5);
  runCli(['shake', origPath, '-o', v03Path, `--profile=${tr4}`, '--on-cold=trap', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', origPath, '-o', v04Path, `--profile=${tr4}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', origPath, '-o', v05Path, `--profile=${tr5}`, '--on-cold=trap', '--gc-data-profile', '--prune-cold-blocks', '--opt', '--reorder-funcs', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  const bOrig = fs.readFileSync(origPath);
  const bV03 = validateWasm('07-swc.v03', v03Path);
  const bV04 = validateWasm('07-swc.v04', v04Path);
  const bV05 = validateWasm('07-swc.v05', v05Path);
  const v05Res = runSwc('v05', v05Path);
  assertEq('07-swc v0.5 3 unseen TS programs', v05Res.outs, origRes.outs);

  console.log(`  PASS! ${fmt(bOrig.length)} -> v0.3 ${fmt(bV03.length)} -> v0.4 ${fmt(bV04.length)} -> v0.5 ${fmt(bV05.length)} (${pct(bOrig.length, bV05.length)}, br11 ${fmt(br11(bV05))}) | init: ${origRes.startupMs} -> ${v05Res.startupMs} ms`);
  rows.push({ script: '07-swc-strip-types.ts', target: '@swc/wasm-web (Rust)', orig: bOrig.length, v03: bV03.length, v04: bV04.length, v05: bV05.length, v05Br: br11(bV05), startup: `${origRes.startupMs}->${v05Res.startupMs}ms` });
}

// ============================================================================
// 08. 120-Language Highlighter — `08-highlighter-2langs.ts`
// ============================================================================
console.log('\n=== [8/8] 08-highlighter-2langs.ts (120-Language Highlighter -> 2 Langs) ===');
{
  const stdPath = path.join(ROOT, 'corpus/real-world/multi-lang-highlighter/highlighter_std.wasm');
  const relPath = path.join(ROOT, 'corpus/real-world/multi-lang-highlighter/highlighter_relocs.wasm');
  const v03Path = path.join(OUT, '08-hl.std.wasm');
  const v04Path = path.join(OUT, '08-hl.relocs.wasm');
  const v05Path = path.join(OUT, '08-hl.v05.wasm');
  const exps = 'memory,hl_in_ptr,hl_out_ptr,hl_buf_cap,highlight_typescript,highlight_sql';

  runCli(['shake', stdPath, '-o', v03Path, `--exports=${exps}`, '--prune-indirect-by-sig', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', relPath, '-o', v04Path, `--exports=${exps}`, '--gc-relocs', '--prune-indirect-by-sig', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);
  runCli(['shake', relPath, '-o', v05Path, `--exports=${exps}`, '--gc-relocs', '--opt', '--reorder-funcs', '--prune-indirect-by-sig', '--icf=safe', '--trim-data-zeros', '--strip-custom', '--quiet']);

  const bOrig = fs.readFileSync(stdPath);
  const bV03 = validateWasm('08-hl.std', v03Path);
  const bV04 = validateWasm('08-hl.relocs', v04Path);
  const bV05 = validateWasm('08-hl.v05', v05Path);

  const runHl = (wp) => runNodeJson(`
    import fs from 'node:fs';
    import { performance } from 'node:perf_hooks';
    import * as hl from './corpus/real-world/multi-lang-highlighter/highlighter.ts';
    import { highlightDocsSnippets } from './examples/real-world-ts/08-highlighter-2langs.ts';
    const t0 = performance.now();
    const res = highlightDocsSnippets(
      hl,
      fs.readFileSync(${JSON.stringify(wp)}),
      'export async function fetchUser(id: number): Promise<string> { return String(id); }',
      'SELECT u.name, COUNT(o.id) FROM users u LEFT JOIN orders o ON o.user_id = u.id GROUP BY u.name;',
    );
    const startupMs = performance.now() - t0;
    console.log(JSON.stringify({ startupMs: Number(startupMs.toFixed(2)), out: res }));
  `);

  const origRes = runHl(stdPath);
  const v05Res = runHl(v05Path);
  assertEq('08-hl std', runHl(v03Path).out, origRes.out);
  assertEq('08-hl relocs', runHl(v04Path).out, origRes.out);
  assertEq('08-hl v0.5', v05Res.out, origRes.out);

  console.log(`  PASS! ${fmt(bOrig.length)} -> std ${fmt(bV03.length)} -> v0.4 ${fmt(bV04.length)} -> v0.5 ${fmt(bV05.length)} (${pct(bOrig.length, bV05.length)}, br11 ${fmt(br11(bV05))}) | init: ${origRes.startupMs} -> ${v05Res.startupMs} ms`);
  rows.push({ script: '08-highlighter-2langs.ts', target: '120-lang HL (Odin)', orig: bOrig.length, v03: bV03.length, v04: bV04.length, v05: bV05.length, v05Br: br11(bV05), startup: `${origRes.startupMs}->${v05Res.startupMs}ms` });
}

// ============================================================================
// Unified Comparison Table: Orig -> v0.3.0 -> v0.4.0 -> v0.5.0
// ============================================================================
console.log('\n===================================================================================================================================');
console.log('  WasmShake v0.5.0 — 8 Real-World TypeScript Showcases (100% Live Output Parity on Unseen Inputs)');
console.log('===================================================================================================================================');
console.log(
  'Script'.padEnd(27) +
  'Target'.padEnd(26) +
  'Original'.padStart(10) +
  'v0.3.0'.padStart(10) +
  'v0.4.0'.padStart(10) +
  'v0.5.0'.padStart(10) +
  'Reduction'.padStart(10) +
  'v0.5 br'.padStart(10) +
  'Startup'.padStart(18),
);
console.log('-'.repeat(131));
for (const r of rows) {
  console.log(
    r.script.padEnd(27) +
    r.target.padEnd(26) +
    fmt(r.orig).padStart(10) +
    fmt(r.v03).padStart(10) +
    fmt(r.v04).padStart(10) +
    fmt(r.v05).padStart(10) +
    pct(r.orig, r.v05).padStart(10) +
    fmt(r.v05Br).padStart(10) +
    r.startup.padStart(18),
  );
}
console.log('===================================================================================================================================');
console.log('ALL 8 TYPESCRIPT SHOWCASES TYPE-CHECKED, SHAKEN, VALIDATED, & LIVE-PARITY VERIFIED 100%!');
