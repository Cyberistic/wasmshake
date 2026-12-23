#!/usr/bin/env node
// Standalone parity verification matching CI's self-hosted `wasmshake.wasm` vs native
// `./wasmshake` checks, plus WASMSHAKE_VERSION parity against package.json.
//
// Usage: node scripts/verify_plugin_parity.mjs

import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  bridgeInProcess,
  defragInProcess,
  exposeGlobalsInProcess,
  extractTraceFromInstance,
  extractWasmExportsFromAst,
  generateDtsInProcess,
  instantiateSplitWasmSync,
  instrumentWasmInProcess,
  shakeWasmInProcess,
  splitWasmInProcess,
  toJsInProcess,
} from '../packages/wasmshake-plugin/index.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const BIN = path.join(ROOT, 'wasmshake');
const SELF_WASM = path.join(ROOT, 'packages/wasmshake-plugin/wasmshake.wasm');

assert.ok(fs.existsSync(BIN), `Native CLI missing at ${BIN}; run \`make build\` first`);
assert.ok(fs.existsSync(SELF_WASM), `Self-hosted binary missing at ${SELF_WASM}`);

// 1. Version parity: src/wasm/version.odin === packages/wasmshake-plugin/package.json
const pkgVersion = JSON.parse(
  fs.readFileSync(path.join(ROOT, 'packages/wasmshake-plugin/package.json'), 'utf8'),
).version;
const odinVersionSrc = fs.readFileSync(path.join(ROOT, 'src/wasm/version.odin'), 'utf8');
const odinMatch = odinVersionSrc.match(/WASMSHAKE_VERSION\s*::\s*"([^"]+)"/);
assert.ok(odinMatch, 'WASMSHAKE_VERSION constant not found in src/wasm/version.odin');
assert.equal(odinMatch[1], pkgVersion, `Version mismatch: version.odin=${odinMatch[1]} vs package.json=${pkgVersion}`);

// 2. AST export extraction characterization
const astRes = extractWasmExportsFromAst(
  'import * as w from "./m.wasm"; class C { constructor(){w.init();} used(){w.used();} dead(){w.dead();} } export function go(){const c=new C(); c.used();}',
);
assert.deepEqual(astRes.exports, ['init', 'used'], `Unexpected AST exports: ${JSON.stringify(astRes)}`);

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wasmshake-parity-'));
try {
  const selfBin = fs.readFileSync(SELF_WASM);

  // 3. In-process shake vs native CLI byte-for-byte parity
  const sh = shakeWasmInProcess(selfBin, {
    exportsList: ['memory', 'ws_out_len'],
    pruneIndirectBySig: true,
    trimDataZeros: true,
    icf: 'safe',
    opt: true,
    superopt: true,
    reorderFuncs: true,
    stripCustom: true,
  });
  assert.ok(WebAssembly.validate(sh.bytes), 'shakeWasmInProcess output failed WebAssembly.validate');
  assert.ok(sh.report.keptFuncs <= 2, `Expected <=2 kept funcs, got ${sh.report.keptFuncs}`);
  assert.ok(
    sh.bytes.length - sh.report.keptDataBytes < 4096,
    `Unexpected non-data size: ${sh.bytes.length - sh.report.keptDataBytes}`,
  );

  const natOut = path.join(tmpDir, 'nat.wasm');
  execFileSync(BIN, [
    'shake', SELF_WASM, '-o', natOut,
    '--exports=memory,ws_out_len',
    '--prune-indirect-by-sig',
    '--trim-data-zeros',
    '--icf=safe',
    '--opt',
    '--superopt',
    '--reorder-funcs',
    '--strip-custom',
  ]);
  const natBytes = fs.readFileSync(natOut);
  assert.equal(Buffer.compare(Buffer.from(sh.bytes), natBytes), 0, 'wasmshake.wasm shake != native CLI!');

  // Live execution sanity on shaken self-hosted binary
  const inst = new WebAssembly.Instance(new WebAssembly.Module(sh.bytes));
  assert.equal(inst.exports.ws_out_len(), 0, 'Expected ws_out_len() === 0');

  // 4. dts parity
  const dtsWasm = generateDtsInProcess(sh.bytes);
  const dtsCli = execFileSync(BIN, ['dts', natOut], { encoding: 'utf8' });
  assert.equal(dtsWasm, dtsCli, 'generateDtsInProcess != native dts!');

  // 5. expose-globals parity
  const expRes = exposeGlobalsInProcess(selfBin);
  const expOut = path.join(tmpDir, 'exp.wasm');
  execFileSync(BIN, ['expose-globals', SELF_WASM, '-o', expOut, '--quiet']);
  assert.ok(WebAssembly.validate(expRes.bytes), 'exposeGlobalsInProcess failed WebAssembly.validate');
  assert.equal(Buffer.compare(Buffer.from(expRes.bytes), fs.readFileSync(expOut)), 0, 'expose-globals mismatch!');

  // 6. instrument + profile trace + lazy split end-to-end on wasmshake.wasm
  const ins = instrumentWasmInProcess(selfBin);
  assert.ok(WebAssembly.validate(ins.bytes), 'instrumentWasmInProcess failed WebAssembly.validate');
  const trInst = new WebAssembly.Instance(new WebAssembly.Module(ins.bytes), { odin_env: { write: () => {} } });
  trInst.exports.ws_out_len();
  const trace = extractTraceFromInstance(trInst);
  const sp = splitWasmInProcess(selfBin, trace, { stripCustom: true, trimDataZeros: true });
  assert.ok(WebAssembly.validate(sp.primaryBytes), 'split primary failed WebAssembly.validate');
  assert.ok(WebAssembly.validate(sp.secondaryBytes), 'split secondary failed WebAssembly.validate');
  const splitRun = instantiateSplitWasmSync(sp.primaryBytes, () => sp.secondaryBytes, { odin_env: { write: () => {} } });
  assert.equal(splitRun.instance.exports.ws_out_len(), 0);
  assert.equal(splitRun.getStats().loadCount, 0, 'Hot call unexpectedly loaded secondary');
  assert.equal(splitRun.instance.exports.ws_report_len(), 0);
  assert.equal(splitRun.getStats().loadCount, 1, 'Cold call did not lazy-load secondary');

  // 7. fuse multi-memory check
  const fusedOut = path.join(tmpDir, 'fused.wasm');
  execFileSync(BIN, ['fuse', natOut, natOut, '--prefixes=a_,b_', '-o', fusedOut, '--quiet']);
  assert.ok(WebAssembly.validate(fs.readFileSync(fusedOut)), 'fuse output failed WebAssembly.validate');

  // 8. defrag + to-js + bridge in-process checks
  const dfRes = defragInProcess(sh.bytes, { shrinkMemoryMin: 'auto' });
  assert.ok(WebAssembly.validate(dfRes.bytes), 'defragInProcess failed WebAssembly.validate');
  const tjRes = toJsInProcess(sh.bytes);
  assert.ok(tjRes.js.includes('export function createInstance'), 'toJsInProcess missing createInstance');
  assert.ok(tjRes.dts.includes('SyncMemory'), 'toJsInProcess missing SyncMemory dts');
  const brRes = bridgeInProcess(sh.bytes, { wasmPath: './sh.wasm' });
  assert.ok(brRes.mjs.includes('export function wrapInstance'), 'bridgeInProcess missing wrapInstance');
  assert.ok(brRes.dts.includes('WasmBridge'), 'bridgeInProcess missing WasmBridge dts');

  console.log(
    `OK verify_plugin_parity: version=${pkgVersion} | shake ${sh.report.origBytes} -> ${sh.bytes.length} B | split primary ${sp.primaryBytes.length} B`,
  );
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
