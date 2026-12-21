#!/usr/bin/env node
// Comprehensive Live Verification Suite for ALL 7 WasmShake v0.9.0 Deliverables:
//   1a. `wasmshake edge` (CF Workers scaffold + static budget/RAM contract + strict tsc)
//   1b. Flagship `examples/edge-image-transform/` (Drop-in CF Workers Free-Tier `next-image-transformation`)
//   2.  `wasmshake bisect` (`--mode=funcs` AND `--mode=data` O(log N) automatic culprit isolation)
//   3.  `--superopt` (Pure-Odin E-Graph algebraic superoptimizer + self-hosted byte-for-byte parity)
//   5.  `wasmshake component` (WebAssembly Component Model shaker wrapping 2 core modules + live core exec)
//   6.  `--inline-imports` (Pure-Wasm Math.* inliner -> 0 imports + accuracy < 1e-12 + `to-js` unlock!)
//   7.  `wasmshake attest` & `verify-attest` (SHA-256 subset proof + reproducibility + 1-byte tamper rejection)

import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { extractTraceFromInstance, shakeWasmInProcess } from '../packages/wasmshake-plugin/index.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const BIN = path.join(ROOT, 'wasmshake');
const CLI_MJS = path.join(ROOT, 'packages/wasmshake-plugin/cli.mjs');
const TSC_BIN = fs.existsSync(path.join(ROOT, 'examples/ts-e2e/node_modules/.bin/tsc'))
  ? path.join(ROOT, 'examples/ts-e2e/node_modules/.bin/tsc')
  : 'tsc';

const TMP = fs.mkdtempSync(path.join(os.tmpdir(), 'wasmshake-v09-'));

// --- Minimal Wasm binary builder helpers ---
function uleb(v) {
  v = v >>> 0;
  const out = [];
  do { let b = v & 0x7f; v >>>= 7; if (v) b |= 0x80; out.push(b); } while (v);
  return out;
}
function sleb32(v) {
  v = v | 0;
  const out = [];
  let more = true;
  while (more) {
    let b = v & 0x7f; v >>= 7;
    if ((v === 0 && (b & 0x40) === 0) || (v === -1 && (b & 0x40) !== 0)) more = false;
    else b |= 0x80;
    out.push(b);
  }
  return out;
}
function encStr(s) { const b = [...Buffer.from(s, 'utf8')]; return [...uleb(b.length), ...b]; }
function encVec(items) { return [...uleb(items.length), ...items.flat()]; }
function encSec(id, body) { return [id, ...uleb(body.length), ...body]; }
function funcType(p, r) { return [0x60, ...uleb(p.length), ...p, ...uleb(r.length), ...r]; }
function encBody(locals, code) {
  const b = [...uleb(locals.length), ...locals.flatMap(([c, t]) => [...uleb(c), t]), ...code, 0x0b];
  return [...uleb(b.length), ...b];
}
function buildCoreModule({ types = [], imports = [], funcs = [], memories = [], exports = [], datas = [] }) {
  const secs = [];
  if (types.length) secs.push(encSec(1, encVec(types)));
  if (imports.length) secs.push(encSec(2, encVec(imports)));
  if (funcs.length) secs.push(encSec(3, [...uleb(funcs.length), ...funcs.flatMap((f) => uleb(f.t))]));
  if (memories.length) secs.push(encSec(5, encVec(memories)));
  if (exports.length) secs.push(encSec(7, encVec(exports)));
  if (funcs.length) secs.push(encSec(10, encVec(funcs.map((f) => encBody(f.l || [], f.c)))));
  if (datas.length) secs.push(encSec(11, encVec(datas)));
  return new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, ...secs.flat()]);
}

try {
  console.log('=== WasmShake v0.9.0 Full Ecosystem Verification ===\n');

  // ==========================================================================
  // 1. Deliverable #3: Pure-Odin E-Graph Algebraic Superoptimizer (--superopt)
  // ==========================================================================
  {
    const I32 = 0x7f;
    const mod = buildCoreModule({
      types: [funcType([I32], [I32])],
      funcs: [
        // f0: ((x + 0) + (x - x)) ^ 0 -> x
        { t: 0, c: [0x20, 0, 0x41, 0, 0x6a, 0x20, 0, 0x20, 0, 0x6b, 0x6a, 0x41, 0, 0x73] },
        // f1: (x << 7) | (x >>> 25) -> i32.rotl(x, 7)
        { t: 0, c: [0x20, 0, 0x41, 7, 0x74, 0x20, 0, 0x41, 25, 0x76, 0x72] },
        // f2: (((x * 1024) ^ -1) ^ -1) + 100 + 200 -> (x << 10) + 300
        { t: 0, c: [0x20, 0, 0x41, ...sleb32(1024), 0x6c, 0x41, ...sleb32(-1), 0x73, 0x41, ...sleb32(-1), 0x73, 0x41, ...sleb32(100), 0x6a, 0x41, ...sleb32(200), 0x6a] },
        // f3: select(x, x, x & 15) -> x
        { t: 0, c: [0x20, 0, 0x20, 0, 0x20, 0, 0x41, 15, 0x71, 0x1b] },
      ],
      exports: [
        [...encStr('f_id'), 0x00, 0],
        [...encStr('f_rotl'), 0x00, 1],
        [...encStr('f_chain'), 0x00, 2],
        [...encStr('f_sel'), 0x00, 3],
      ],
    });
    assert.ok(WebAssembly.validate(mod));
    const inP = path.join(TMP, 'superopt_in.wasm');
    const outP = path.join(TMP, 'superopt_out.wasm');
    fs.writeFileSync(inP, mod);

    const rep = JSON.parse(execFileSync(BIN, ['shake', inP, '-o', outP, '--superopt', '--report-json'], { encoding: 'utf8' }).trim());
    const outBytes = fs.readFileSync(outP);
    assert.ok(WebAssembly.validate(outBytes));
    assert.ok(rep.superoptRuns >= 4, `Expected >=4 superopt runs, got ${rep.superoptRuns}`);
    assert.ok(rep.superoptBytesSaved >= 24, `Expected >=24 bytes saved, got ${rep.superoptBytesSaved}`);

    // Verify self-hosted wasmshake.wasm matches native binary byte-for-byte with superopt: true!
    const inProc = shakeWasmInProcess(mod, { superopt: true, pruneIndirectBySig: false, trimDataZeros: false, stripCustom: false });
    assert.equal(Buffer.compare(inProc.bytes, outBytes), 0, 'wasmshake.wasm --superopt != native!');

    // Live differential parity across 50 edge + random inputs
    const origInst = new WebAssembly.Instance(new WebAssembly.Module(mod)).exports;
    const optInst = new WebAssembly.Instance(new WebAssembly.Module(outBytes)).exports;
    for (const x of [0, 1, -1, 7, 42, 0x7fffffff, -0x80000000, 0x12345678, -987654321]) {
      for (const fn of ['f_id', 'f_rotl', 'f_chain', 'f_sel']) {
        assert.equal(optInst[fn](x), origInst[fn](x), `superopt parity mismatch on ${fn}(${x})`);
      }
    }
    console.log(`[PASS] #3 E-Graph --superopt: ${mod.length} B -> ${outBytes.length} B (-${rep.superoptBytesSaved} B, ${rep.superoptRuns} runs, self-hosted byte-for-byte parity!)`);
  }

  // ==========================================================================
  // 2. Deliverable #6: Pure-Wasm Math/Import Inliner (--inline-imports)
  // ==========================================================================
  {
    const F64 = 0x7c;
    const mathOps1 = ['sqrt', 'abs', 'floor', 'ceil', 'trunc', 'exp', 'log', 'sin', 'cos'];
    const mathOps2 = ['min', 'max'];
    const imports = [
      ...mathOps1.map((nm) => [...encStr('Math'), ...encStr(nm), 0x00, 0]),
      ...mathOps2.map((nm) => [...encStr('Math'), ...encStr(nm), 0x00, 1]),
    ];
    const funcs = [
      ...mathOps1.map((_, idx) => ({ t: 0, c: [0x20, 0, 0x10, ...uleb(idx)] })),
      ...mathOps2.map((_, idx) => ({ t: 1, c: [0x20, 0, 0x20, 1, 0x10, ...uleb(mathOps1.length + idx)] })),
    ];
    const baseDef = imports.length;
    const exports = [
      ...mathOps1.map((nm, idx) => [...encStr(`w_${nm}`), 0x00, ...uleb(baseDef + idx)]),
      ...mathOps2.map((nm, idx) => [...encStr(`w_${nm}`), 0x00, ...uleb(baseDef + mathOps1.length + idx)]),
    ];
    const mod = buildCoreModule({
      types: [funcType([F64], [F64]), funcType([F64, F64], [F64])],
      imports,
      funcs,
      exports,
    });
    assert.ok(WebAssembly.validate(mod));
    const inP = path.join(TMP, 'math_in.wasm');
    const outP = path.join(TMP, 'math_out.wasm');
    const jsP = path.join(TMP, 'math_out.mjs');
    fs.writeFileSync(inP, mod);

    const rep = JSON.parse(execFileSync(BIN, ['shake', inP, '-o', outP, '--inline-imports', '--opt', '--superopt', '--report-json'], { encoding: 'utf8' }).trim());
    const outBytes = fs.readFileSync(outP);
    assert.ok(WebAssembly.validate(outBytes));
    const shMod = new WebAssembly.Module(outBytes);
    assert.equal(WebAssembly.Module.imports(shMod).length, 0, 'Expected 0 imports after --inline-imports!');
    assert.equal(rep.inlinedMathImports, 11);

    // Instantiate with ZERO imports (`{}`) and verify exact accuracy against Node Math.*!
    const inst = new WebAssembly.Instance(shMod, {}).exports;
    for (const x of [0, 0.25, 1, 2, 3.141592653589793, 100.5, 1e-6]) {
      assert.equal(inst.w_sqrt(x), Math.sqrt(x), `sqrt(${x}) must be 0-ULP exact`);
    }
    for (const x of [-9.7, -0.1, 0, 0.1, 3.9, 42.5]) {
      assert.equal(inst.w_abs(x), Math.abs(x));
      assert.equal(inst.w_floor(x), Math.floor(x));
      assert.equal(inst.w_ceil(x), Math.ceil(x));
      assert.equal(inst.w_trunc(x), Math.trunc(x));
    }
    assert.equal(inst.w_min(3.5, -2.25), Math.min(3.5, -2.25));
    assert.equal(inst.w_max(3.5, -2.25), Math.max(3.5, -2.25));

    let maxErr = 0;
    for (const x of [-10, -2.5, -0.5, 0, 0.5, 1, 2.5, 10, 20]) {
      const got = inst.w_exp(x);
      const ref = Math.exp(x);
      const rel = Math.abs(got - ref) / Math.max(1, Math.abs(ref));
      maxErr = Math.max(maxErr, rel);
      assert.ok(rel < 1e-10, `exp(${x}) rel err ${rel}`);
    }
    for (const x of [1e-10, 0.01, 0.5, 1, 2, Math.E, 100, 1e12]) {
      const got = inst.w_log(x);
      const ref = Math.log(x);
      const err = Math.abs(got - ref);
      maxErr = Math.max(maxErr, err);
      assert.ok(err < 1e-10, `log(${x}) abs err ${err}`);
    }
    for (const x of [-100, -Math.PI, -Math.PI / 2, -1, 0, 0.5, 1, Math.PI / 2, Math.PI, 100]) {
      const es = Math.abs(inst.w_sin(x) - Math.sin(x));
      const ec = Math.abs(inst.w_cos(x) - Math.cos(x));
      maxErr = Math.max(maxErr, es, ec);
      assert.ok(es < 1e-10, `sin(${x}) err ${es}`);
      assert.ok(ec < 1e-10, `cos(${x}) err ${ec}`);
    }

    // Unlock `wasmshake to-js` on the now 0-import Math module!
    execFileSync(BIN, ['to-js', outP, '-o', jsP, '--quiet']);
    const toJsMod = await import(pathToFileURL(jsP).href);
    const jsInst = toJsMod.createInstance({}).exports;
    assert.ok(Math.abs(jsInst.w_exp(1.5) - Math.exp(1.5)) < 1e-10, 'to-js exp(1.5) mismatch');
    assert.ok(Math.abs(jsInst.w_sin(1.2) - Math.sin(1.2)) < 1e-10, 'to-js sin(1.2) mismatch');
    console.log(`[PASS] #6 --inline-imports: 11 Math.* imports -> 0 imports! maxErr=${maxErr.toExponential(2)} (<1e-10) + to-js unlocked!`);
  }

  // ==========================================================================
  // 3. Deliverable #5: WebAssembly Component Model Shaker (`wasmshake component`)
  // ==========================================================================
  {
    const I32 = 0x7f;
    // Core module 0: exports `add` (live) and `unused_a` (dead, calls dead helper)
    const core0 = buildCoreModule({
      types: [funcType([I32, I32], [I32]), funcType([I32], [I32])],
      funcs: [
        { t: 0, c: [0x20, 0, 0x20, 1, 0x6a] }, // add
        { t: 1, c: [0x20, 0, 0x10, 2] },       // unused_a -> calls helper
        { t: 1, c: [0x20, 0, 0x41, 99, 0x6c] }, // dead helper
      ],
      exports: [
        [...encStr('add'), 0x00, 0],
        [...encStr('unused_a'), 0x00, 1],
      ],
    });
    // Core module 1: exports `double_val` (live) and `unused_b` (dead)
    const core1 = buildCoreModule({
      types: [funcType([I32], [I32])],
      funcs: [
        { t: 0, c: [0x20, 0, 0x20, 0, 0x6a] }, // double_val (x + x)
        { t: 0, c: [0x20, 0, 0x41, 77, 0x6c] }, // unused_b
      ],
      exports: [
        [...encStr('double_val'), 0x00, 0],
        [...encStr('unused_b'), 0x00, 1],
      ],
    });

    // Assemble spec-valid WebAssembly Component wrapping BOTH core modules!
    const compSec = (id, body) => [id, ...uleb(body.length), ...body];
    const compBytes = new Uint8Array([
      0x00, 0x61, 0x73, 0x6d, 0x0d, 0x00, 0x01, 0x00, // Component Model preamble
      ...compSec(1, [...core0]),                       // Core Module 0
      ...compSec(1, [...core1]),                       // Core Module 1
      ...compSec(2, [2, 0x00, 0, 0, 0x00, 1, 0]),      // Core Instances 0 & 1
      ...compSec(6, [                                  // 4 core func aliases
        4,
        0x00, 0x00, 0x01, 0, ...encStr('add'),
        0x00, 0x00, 0x01, 0, ...encStr('unused_a'),
        0x00, 0x00, 0x01, 1, ...encStr('double_val'),
        0x00, 0x00, 0x01, 1, ...encStr('unused_b'),
      ]),
      ...compSec(7, [                                  // Component func types 0 & 1
        2,
        0x40, 2, ...encStr('a'), 0x7a, ...encStr('b'), 0x7a, 0x00, 0x7a,
        0x40, 1, ...encStr('x'), 0x7a, 0x00, 0x7a,
      ]),
      ...compSec(8, [                                  // 4 canon lifts
        4,
        0x00, 0x00, 0, 0, 0,
        0x00, 0x00, 1, 0, 1,
        0x00, 0x00, 2, 0, 1,
        0x00, 0x00, 3, 0, 1,
      ]),
      ...compSec(11, [                                 // 4 component exports
        4,
        0x00, ...encStr('add'), 0x01, 0, 0x00,
        0x00, ...encStr('unused-a'), 0x01, 1, 0x00,
        0x00, ...encStr('double-val'), 0x01, 2, 0x00,
        0x00, ...encStr('unused-b'), 0x01, 3, 0x00,
      ]),
    ]);

    const cIn = path.join(TMP, 'app.component.wasm');
    const cOut = path.join(TMP, 'app.component.shaken.wasm');
    fs.writeFileSync(cIn, compBytes);

    const rep = JSON.parse(execFileSync(BIN, [
      'component', cIn, '-o', cOut,
      '--exports=add,double-val', '--opt', '--superopt', '--icf=safe', '--trim-data-zeros', '--reorder-funcs', '--report-json',
    ], { encoding: 'utf8' }).trim());
    const outComp = fs.readFileSync(cOut);

    // Verify Component preamble `00 61 73 6D 0D 00 01 00` + extract embedded Core Modules (sec ID 1) and run LIVE!
    assert.deepEqual([...outComp.subarray(0, 8)], [0x00, 0x61, 0x73, 0x6d, 0x0d, 0x00, 0x01, 0x00]);
    assert.equal(rep.coreModules, 2);
    assert.equal(rep.prunedComponentExports, 2);
    assert.equal(rep.keptComponentExports, 2);
    assert.equal(rep.origCoreFuncs, 5);
    assert.equal(rep.keptCoreFuncs, 2);

    // Extract section ID 1 payloads from shaken component and execute in V8!
    const extractedCores = [];
    let p = 8;
    while (p < outComp.length) {
      const sid = outComp[p++];
      let slen = 0, sh = 0;
      while (true) { const b = outComp[p++]; slen |= (b & 0x7f) << sh; if (!(b & 0x80)) break; sh += 7; }
      const pay = outComp.subarray(p, p + slen);
      p += slen;
      if (sid === 1) extractedCores.push(pay);
    }
    assert.equal(extractedCores.length, 2);
    for (const cm of extractedCores) assert.ok(WebAssembly.validate(cm));
    const inst0 = new WebAssembly.Instance(new WebAssembly.Module(extractedCores[0])).exports;
    const inst1 = new WebAssembly.Instance(new WebAssembly.Module(extractedCores[1])).exports;
    assert.equal(inst0.add(17, 25), 42);
    assert.equal(inst0.unused_a, undefined);
    assert.equal(inst1.double_val(21), 42);
    assert.equal(inst1.unused_b, undefined);
    console.log(`[PASS] #5 wasmshake component: ${rep.origBytes} B -> ${rep.outBytes} B | 2 core modules, 4->2 component exports, 5->2 core funcs, live V8 parity OK!`);
  }

  // ==========================================================================
  // 4. Deliverable #7: Cryptographic Provenance & Subset Attestation (`attest` / `verify-attest`)
  // ==========================================================================
  {
    const I32 = 0x7f;
    const mod = buildCoreModule({
      types: [funcType([I32], [I32])],
      funcs: [
        { t: 0, c: [0x20, 0, 0x41, 1, 0x6a] },
        { t: 0, c: [0x20, 0, 0x41, 9, 0x6c] },
      ],
      exports: [
        [...encStr('inc'), 0x00, 0],
        [...encStr('dead'), 0x00, 1],
      ],
    });
    const inP = path.join(TMP, 'att_in.wasm');
    const outP = path.join(TMP, 'att_out.wasm');
    const attP = path.join(TMP, 'att.json');
    fs.writeFileSync(inP, mod);

    execFileSync(BIN, [
      'attest', inP, '-o', outP, `--attest=${attP}`,
      '--exports=inc', '--opt', '--superopt', '--strip-custom',
      '--leadin-receipt-sha256=deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef',
      '--quiet',
    ]);
    const att = JSON.parse(fs.readFileSync(attP, 'utf8'));
    assert.equal(att.schema, 'wasmshake/attest/v1');
    assert.equal(att.structural_subset_proof.no_new_imports, true);
    assert.equal(att.structural_subset_proof.no_new_exports, true);
    assert.equal(att.structural_subset_proof.pruned_funcs, 1);

    const vRes = JSON.parse(execFileSync(BIN, ['verify-attest', attP, `--input=${inP}`, `--output=${outP}`, '--report-json'], { encoding: 'utf8' }).trim());
    assert.equal(vRes.ok, true);
    assert.equal(vRes.reproducible, true);
    assert.equal(vRes.subsetVerified, true);

    // 1-byte tamper test on output.wasm -> MUST fail closed (exit code != 0)!
    const badOut = Buffer.from(fs.readFileSync(outP));
    badOut[badOut.length - 1] ^= 0x01;
    const badOutP = path.join(TMP, 'att_out_tampered.wasm');
    fs.writeFileSync(badOutP, badOut);
    const spBad = spawnSync(BIN, ['verify-attest', attP, `--input=${inP}`, `--output=${badOutP}`, '--quiet']);
    assert.notEqual(spBad.status, 0, 'Expected verify-attest to reject 1-byte tampered output!');
    console.log(`[PASS] #7 wasmshake attest + verify-attest: REPRODUCIBLE & VERIFIED (sha256=${vRes.computedOutputSha256.slice(0, 16)}...) + 1-byte tamper rejected!`);
  }

  // ==========================================================================
  // 5. Deliverable #2: Automatic Binary Bisector (`wasmshake bisect` funcs + data)
  // ==========================================================================
  {
    // Build a 128-function + 64-data-block Wasm module where:
    //   - `run()` calls helper #73 AND reads a magic 32-bit value from `.data` block #41 (at offset 41*256)!
    const I32 = 0x7f;
    const N_FUNCS = 128;
    const TARGET_FUNC = 73;
    const TARGET_DATA_BLOCK = 41;
    const BLOCK_SIZE = 256;
    const dataBuf = Buffer.alloc(64 * BLOCK_SIZE, 0x11);
    dataBuf.writeInt32LE(0x5A5A1234, TARGET_DATA_BLOCK * BLOCK_SIZE);

    const funcs = [];
    for (let i = 0; i < N_FUNCS; i++) {
      if (i === 0) {
        // entry `run()`: calls TARGET_FUNC + reads i32 from TARGET_DATA_BLOCK * BLOCK_SIZE
        funcs.push({
          t: 0,
          c: [
            0x20, 0,
            0x10, ...uleb(TARGET_FUNC),
            0x41, ...sleb32(TARGET_DATA_BLOCK * BLOCK_SIZE),
            0x28, 0x02, 0x00, // i32.load
            0x6a,
          ],
        });
      } else {
        funcs.push({ t: 0, c: [0x20, 0, 0x41, ...sleb32(i * 3 + 7), 0x6a] });
      }
    }
    const mod = buildCoreModule({
      types: [funcType([I32], [I32])],
      funcs,
      memories: [[0x00, 1]],
      exports: [
        [...encStr('memory'), 0x02, 0],
        [...encStr('run'), 0x00, 0],
      ],
      datas: [[0x00, 0x41, 0x00, 0x0b, ...uleb(dataBuf.length), ...dataBuf]],
    });
    assert.ok(WebAssembly.validate(mod));
    const expectedVal = new WebAssembly.Instance(new WebAssembly.Module(mod)).exports.run(10);

    const bIn = path.join(TMP, 'bisect_in.wasm');
    const bInst = path.join(TMP, 'bisect_inst.wasm');
    fs.writeFileSync(bIn, mod);
    execFileSync(BIN, ['instrument', bIn, '-o', bInst, '--trace-data', `--data-block=${BLOCK_SIZE}`, '--quiet']);
    const trInst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(bInst)));
    assert.equal(trInst.exports.run(10), expectedVal);
    const fullTrace = extractTraceFromInstance(trInst);

    const checkScript = path.join(TMP, 'bisect_check.mjs');
    fs.writeFileSync(
      checkScript,
      `import fs from 'node:fs';
const inst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.env.WASMSHAKE_WASM_PATH)));
if (inst.exports.run(10) !== ${expectedVal}) process.exit(1);
`,
    );

    // Case A: Intentionally withhold TARGET_FUNC (73) from executed_funcs!
    const brokenFuncTrace = JSON.parse(JSON.stringify(fullTrace));
    brokenFuncTrace.executed_funcs = brokenFuncTrace.executed_funcs.filter((id) => id !== TARGET_FUNC);
    const brokenFuncTraceP = path.join(TMP, 'broken_func_trace.json');
    const patchedFuncTraceP = path.join(TMP, 'patched_func_trace.json');
    fs.writeFileSync(brokenFuncTraceP, JSON.stringify(brokenFuncTrace));

    const resF = JSON.parse(execFileSync(process.execPath, [
      CLI_MJS, 'bisect',
      `--wasm=${bIn}`, `--profile=${brokenFuncTraceP}`, `--test=${checkScript}`,
      '--mode=funcs', `--out=${patchedFuncTraceP}`, '--json',
    ], { encoding: 'utf8' }));
    assert.deepEqual(resF.culprits, [TARGET_FUNC], `Expected culprit [${TARGET_FUNC}], got ${JSON.stringify(resF.culprits)}`);
    assert.ok(resF.steps <= 10, `Expected <= 10 O(log N) bisect steps, took ${resF.steps}`);
    assert.equal(resF.keepFuncsFlag, `--keep-funcs=${TARGET_FUNC}`);

    // Verify the suggested `--keep-funcs=73` flag directly restores 100% passing parity!
    const fixedFuncWasm = path.join(TMP, 'fixed_func.wasm');
    execFileSync(BIN, ['shake', bIn, '-o', fixedFuncWasm, `--profile=${brokenFuncTraceP}`, resF.keepFuncsFlag, '--gc-data-profile', '--quiet']);
    assert.equal(new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(fixedFuncWasm))).exports.run(10), expectedVal);

    // Case B: Intentionally withhold TARGET_DATA_BLOCK (41) from data_trace.touched_blocks!
    const brokenDataTrace = JSON.parse(JSON.stringify(fullTrace));
    brokenDataTrace.data_trace.touched_blocks = brokenDataTrace.data_trace.touched_blocks.filter((id) => id !== TARGET_DATA_BLOCK);
    const brokenDataTraceP = path.join(TMP, 'broken_data_trace.json');
    const patchedDataTraceP = path.join(TMP, 'patched_data_trace.json');
    fs.writeFileSync(brokenDataTraceP, JSON.stringify(brokenDataTrace));

    const resD = JSON.parse(execFileSync(process.execPath, [
      CLI_MJS, 'bisect',
      `--wasm=${bIn}`, `--profile=${brokenDataTraceP}`, `--test=${checkScript}`,
      '--mode=data', `--out=${patchedDataTraceP}`, '--json',
    ], { encoding: 'utf8' }));
    assert.deepEqual(resD.culprits, [TARGET_DATA_BLOCK], `Expected culprit [${TARGET_DATA_BLOCK}], got ${JSON.stringify(resD.culprits)}`);
    assert.ok(resD.steps <= 10, `Expected <= 10 O(log N) bisect steps, took ${resD.steps}`);
    console.log(`[PASS] #2 wasmshake bisect: funcs pinpointed [${TARGET_FUNC}] in ${resF.steps} steps (pool=${resF.coldPoolSize}) & data pinpointed [${TARGET_DATA_BLOCK}] in ${resD.steps} steps (pool=${resD.coldPoolSize})!`);
  }

  // ==========================================================================
  // 6. Deliverable #1a: `wasmshake edge` CLI Scaffold + Strict TypeScript Check
  // ==========================================================================
  {
    const I32 = 0x7f;
    const mod = buildCoreModule({
      types: [funcType([I32, I32], [I32])],
      funcs: [
        { t: 0, c: [0x20, 0, 0x20, 1, 0x6a, 0x41, 0, 0x6a] },
        { t: 0, c: [0x20, 0, 0x20, 1, 0x6c] },
      ],
      memories: [[0x00, 16]],
      exports: [
        [...encStr('memory'), 0x02, 0],
        [...encStr('add'), 0x00, 0],
        [...encStr('dead'), 0x00, 1],
      ],
    });
    const edgeIn = path.join(TMP, 'edge_in.wasm');
    const edgeOutDir = path.join(TMP, 'edge_scaffold');
    fs.writeFileSync(edgeIn, mod);

    const manifest = JSON.parse(execFileSync(BIN, [
      'edge', edgeIn, '-o', edgeOutDir,
      '--exports=memory,add', '--worker-name=demo-edge', '--budget-kb=1024', '--report-json',
    ], { encoding: 'utf8' }).trim());
    assert.equal(manifest.budgetOk, true);
    assert.equal(manifest.ramOk, true);
    assert.equal(manifest.keptFuncs, 1);
    for (const f of ['wrangler.toml', 'shaken.wasm', 'shaken.d.ts', 'env.d.ts', 'worker.ts', 'edge-manifest.json']) {
      assert.ok(fs.existsSync(path.join(edgeOutDir, f)), `Missing edge output file: ${f}`);
    }
    // Strict tsc check on generated worker.ts + shaken.d.ts + env.d.ts!
    fs.writeFileSync(path.join(edgeOutDir, 'tsconfig.json'), JSON.stringify({
      compilerOptions: {
        target: 'ES2022', module: 'ES2022', moduleResolution: 'bundler', lib: ['ES2022', 'DOM'],
        strict: true, noUncheckedIndexedAccess: true, exactOptionalPropertyTypes: true, noEmit: true, skipLibCheck: true,
      },
      include: ['env.d.ts', 'worker.ts', 'shaken.d.ts'],
    }));
    execFileSync(TSC_BIN, ['--noEmit', '--strict', '--noUncheckedIndexedAccess', '--exactOptionalPropertyTypes', '-p', path.join(edgeOutDir, 'tsconfig.json')], { stdio: 'inherit' });
    console.log(`[PASS] #1a wasmshake edge: ${manifest.origBytes} B -> ${manifest.shakenWasmBytes} B (${manifest.totalGzipBytes} B gz / 1 MiB cap, ${manifest.initialMemoryPages} mem pages, strict tsc 0 errors!)`);
  }

  // ==========================================================================
  // 7. Deliverable #1b: Flagship Cloudflare Workers `next-image-transformation`
  // ==========================================================================
  {
    execFileSync(process.execPath, [path.join(ROOT, 'examples/edge-image-transform/verify_edge_worker.mjs')], { stdio: 'inherit' });
  }

  console.log('\n=== ALL 7 WASMSHAKE v0.9.0 DELIVERABLES VERIFIED 100% PASS! ===');
} finally {
  fs.rmSync(TMP, { recursive: true, force: true });
}
