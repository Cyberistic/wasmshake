#!/usr/bin/env node
// End-to-end characterization tests for:
//   1. `wasmshake check` (positive valid modules + negative malformed/invalid-opcode inputs)
//   2. `wasmshake heal` on:
//      a) direct-call traps (default transitive closure, --dry-run, --exact)
//      b) indirect-table traps (call_indirect trap stub attribution)
//      c) pruned-block traps (--trace-blocks + --prune-cold-blocks)
//
// Usage: node scripts/verify_heal_and_check.mjs

import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { extractTraceFromInstance } from '../packages/wasmshake-plugin/split-runtime.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const BIN = path.join(ROOT, 'wasmshake');
const SELF_WASM = path.join(ROOT, 'packages/wasmshake-plugin/wasmshake.wasm');

assert.ok(fs.existsSync(BIN), `CLI binary missing at ${BIN}; run \`make build\` first`);

// --- Minimal Wasm binary builder helpers ---
function uleb(v) {
  v = v >>> 0;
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
  v = v | 0;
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

function buildWasm(sections) {
  const out = [0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00];
  for (const s of sections) out.push(...s);
  return Buffer.from(out);
}

function runCli(args) {
  return spawnSync(BIN, args, { encoding: 'utf8' });
}

function captureTrapStack(fn) {
  try {
    fn();
  } catch (err) {
    assert.ok(err instanceof WebAssembly.RuntimeError, `Expected WebAssembly.RuntimeError, got ${err}`);
    assert.ok(
      typeof err.stack === 'string' && /wasm-function\[\d+\]:0x[0-9a-fA-F]+/.test(err.stack),
      `Expected V8 wasm-function stack frame, got:\n${err.stack}`,
    );
    return err.stack;
  }
  assert.fail('Expected function call to trap with WebAssembly.RuntimeError');
}

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'wasmshake-heal-check-'));

try {
  // =========================================================================
  // PART 1: `wasmshake check` positive & negative characterization tests
  // =========================================================================
  {
    // Positive 1: Minimal empty valid module
    const minValid = buildWasm([]);
    const minPath = path.join(tmpDir, 'min_valid.wasm');
    fs.writeFileSync(minPath, minValid);
    const r1 = runCli(['check', minPath]);
    assert.equal(r1.status, 0, `check failed on minimal valid module: ${r1.stderr}`);
    assert.match(r1.stdout, /^OK /, `Expected OK output, got: ${r1.stdout}`);

    // Positive 2: Multi-section valid module (type, func, table, mem, global, export, elem, code, data)
    const complexValid = buildWasm([
      section(1, vec([[0x60, 0x00, 0x01, 0x7f]])), // type 0: () -> i32
      section(3, vec([[0x00]])),                   // func 0: type 0
      section(4, vec([[0x70, 0x00, 0x01]])),       // table 0: funcref min 1
      section(5, vec([[0x00, 0x01]])),             // memory 0: min 1
      section(6, vec([[0x7f, 0x00, 0x41, 0x07, 0x0b]])), // global 0: immutable i32 = 7
      section(7, vec([[...strBytes('get'), 0x00, 0x00]])),
      section(9, vec([[0x00, 0x41, 0x00, 0x0b, 0x01, 0x00]])),
      section(10, vec([encodeBody([], [0x23, 0x00])])),
      section(11, vec([[0x00, 0x41, 0x00, 0x0b, 0x04, 0x61, 0x62, 0x63, 0x64]])),
    ]);
    assert.ok(WebAssembly.validate(complexValid));
    const complexPath = path.join(tmpDir, 'complex_valid.wasm');
    fs.writeFileSync(complexPath, complexValid);
    const r2 = runCli(['check', complexPath]);
    assert.equal(r2.status, 0, `check failed on complex valid module: ${r2.stderr}`);
    assert.match(r2.stdout, /^OK .*1 funcs, 1 exports, 1 elems, 1 datas/);

    // Positive 3: Tracked self-hosted wasmshake.wasm
    if (fs.existsSync(SELF_WASM)) {
      const r3 = runCli(['check', SELF_WASM]);
      assert.equal(r3.status, 0, `check failed on wasmshake.wasm: ${r3.stderr}`);
      assert.match(r3.stdout, /^OK /);
    }

    // Negative 1: Bad magic header
    const badMagicPath = path.join(tmpDir, 'bad_magic.wasm');
    fs.writeFileSync(badMagicPath, Buffer.from([0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00]));
    const n1 = runCli(['check', badMagicPath]);
    assert.equal(n1.status, 1, 'Expected exit 1 on bad magic');
    assert.match(n1.stderr, /FAIL.*Invalid_Magic/);

    // Negative 2: Truncated header
    const truncPath = path.join(tmpDir, 'trunc.wasm');
    fs.writeFileSync(truncPath, Buffer.from([0x00, 0x61, 0x73]));
    const n2 = runCli(['check', truncPath]);
    assert.equal(n2.status, 1, 'Expected exit 1 on truncated header');
    assert.match(n2.stderr, /FAIL.*Unexpected_EOF/);

    // Negative 3: Out-of-order sections (Function before Type)
    const badOrderPath = path.join(tmpDir, 'bad_order.wasm');
    fs.writeFileSync(badOrderPath, Buffer.from([
      0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
      3, 1, 0,
      1, 1, 0,
    ]));
    const n3 = runCli(['check', badOrderPath]);
    assert.equal(n3.status, 1, 'Expected exit 1 on out-of-order sections');
    assert.match(n3.stderr, /FAIL.*Invalid_Section_Order/);

    // Negative 4: Function/Code count mismatch
    const mismatchPath = path.join(tmpDir, 'mismatch.wasm');
    fs.writeFileSync(mismatchPath, buildWasm([
      section(1, vec([[0x60, 0x00, 0x00]])),
      section(3, vec([[0x00]])),
      section(10, vec([])),
    ]));
    const n4 = runCli(['check', mismatchPath]);
    assert.equal(n4.status, 1, 'Expected exit 1 on func/code count mismatch');
    assert.match(n4.stderr, /FAIL.*Func_Code_Count_Mismatch/);

    // Negative 5: Invalid bytecode opcode inside defined function body
    const badOpPath = path.join(tmpDir, 'bad_op.wasm');
    fs.writeFileSync(badOpPath, buildWasm([
      section(1, vec([[0x60, 0x00, 0x00]])),
      section(3, vec([[0x00]])),
      section(10, vec([encodeBody([], [0xf0])])), // 0xf0 is an illegal opcode
    ]));
    const n5 = runCli(['check', badOpPath]);
    assert.equal(n5.status, 1, 'Expected exit 1 on illegal opcode');
    assert.match(n5.stderr, /FAIL.*bytecode error.*Unsupported_Opcode/);

    // Negative 6: Missing file
    const n6 = runCli(['check', path.join(tmpDir, 'does_not_exist.wasm')]);
    assert.equal(n6.status, 1, 'Expected exit 1 on missing file');
    assert.match(n6.stderr, /error:/);

    // Negative 7: Missing CLI arg
    const n7 = runCli(['check']);
    assert.equal(n7.status, 2, 'Expected exit 2 on missing argument');

    console.log('  [PASS] wasmshake check (3 positive + 7 negative cases)');
  }

  // =========================================================================
  // PART 2A: `wasmshake heal` on direct-call trap (+ --dry-run & --exact)
  // =========================================================================
  {
    // f0: hot_leaf() -> 10
    // f1: cold_leaf() -> 32
    // f2: cold_mid() -> cold_leaf() + 10 = 42
    // f3: entry(flag) -> flag == 0 ? hot_leaf() : cold_mid()
    const origBytes = buildWasm([
      section(1, vec([
        [0x60, 0x00, 0x01, 0x7f],       // type 0: () -> i32
        [0x60, 0x01, 0x7f, 0x01, 0x7f], // type 1: (i32) -> i32
      ])),
      section(3, vec([[0x00], [0x00], [0x00], [0x01]])),
      section(7, vec([[...strBytes('entry'), 0x00, 0x03]])),
      section(10, vec([
        encodeBody([], [0x41, ...sleb(10)]),                                 // f0
        encodeBody([], [0x41, ...sleb(32)]),                                 // f1
        encodeBody([], [0x10, 0x01, 0x41, ...sleb(10), 0x6a]),               // f2: call f1 + 10
        encodeBody([], [
          0x20, 0x00, 0x04, 0x7f,       // if (result i32) flag != 0
            0x10, 0x02,                 //   call cold_mid (f2)
          0x05,                         // else
            0x10, 0x00,                 //   call hot_leaf (f0)
          0x0b,
        ]),
      ])),
    ]);
    assert.ok(WebAssembly.validate(origBytes));
    const origInst = new WebAssembly.Instance(new WebAssembly.Module(origBytes));
    assert.equal(origInst.exports.entry(0), 10);
    assert.equal(origInst.exports.entry(1), 42);

    const origPath = path.join(tmpDir, 'direct_orig.wasm');
    const instPath = path.join(tmpDir, 'direct_inst.wasm');
    const tracePath = path.join(tmpDir, 'direct_trace.json');
    const shakenPath = path.join(tmpDir, 'direct_shaken.wasm');
    const trapLogPath = path.join(tmpDir, 'direct_trap.log');
    const exactTracePath = path.join(tmpDir, 'direct_healed_exact.json');
    const healedTracePath = path.join(tmpDir, 'direct_healed.json');
    const healedWasmPath = path.join(tmpDir, 'direct_healed.wasm');

    fs.writeFileSync(origPath, origBytes);
    execFileSync(BIN, ['instrument', origPath, '-o', instPath, '--quiet']);

    // Trace hot path ONLY (entry(0))
    const trInst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(instPath)));
    assert.equal(trInst.exports.entry(0), 10);
    const trace = extractTraceFromInstance(trInst);
    assert.deepEqual(trace.executed_funcs.sort((a, b) => a - b), [0, 3]);
    const traceJsonOrig = JSON.stringify(trace);
    fs.writeFileSync(tracePath, traceJsonOrig);

    // Shake with --on-cold=trap
    execFileSync(BIN, ['shake', origPath, '-o', shakenPath, `--profile=${tracePath}`, '--on-cold=trap', '--quiet']);
    const shakenInst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(shakenPath)));
    assert.equal(shakenInst.exports.entry(0), 10);

    // Trigger direct-call cold trap on entry(1) and capture real V8 stack
    const stack = captureTrapStack(() => shakenInst.exports.entry(1));
    fs.writeFileSync(trapLogPath, stack);

    // Test --dry-run does not modify trace
    execFileSync(BIN, ['heal', origPath, shakenPath, `--trace=${tracePath}`, `--logs=${trapLogPath}`, '--dry-run']);
    assert.equal(fs.readFileSync(tracePath, 'utf8'), traceJsonOrig, '--dry-run modified trace file');

    // Test --exact adds direct target (f2) ONLY, not transitive callee (f1)
    execFileSync(BIN, ['heal', origPath, shakenPath, `--trace=${tracePath}`, `--logs=${trapLogPath}`, '--exact', '-o', exactTracePath]);
    const exactTrace = JSON.parse(fs.readFileSync(exactTracePath, 'utf8'));
    assert.ok(exactTrace.executed_funcs.includes(2), '--exact should include cold_mid (2)');
    assert.ok(!exactTrace.executed_funcs.includes(1), '--exact should NOT include transitive cold_leaf (1)');

    // Test default heal adds transitive closure (both f2 and f1)
    execFileSync(BIN, ['heal', origPath, shakenPath, `--trace=${tracePath}`, `--logs=${trapLogPath}`, '-o', healedTracePath]);
    const healedTrace = JSON.parse(fs.readFileSync(healedTracePath, 'utf8'));
    assert.ok(healedTrace.executed_funcs.includes(2), 'heal should include cold_mid (2)');
    assert.ok(healedTrace.executed_funcs.includes(1), 'heal should include transitive cold_leaf (1)');

    // Re-shake with healed trace and verify BOTH hot & previously-cold paths work!
    execFileSync(BIN, ['shake', origPath, '-o', healedWasmPath, `--profile=${healedTracePath}`, '--on-cold=trap', '--quiet']);
    const healedInst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(healedWasmPath)));
    assert.equal(healedInst.exports.entry(0), 10);
    assert.equal(healedInst.exports.entry(1), 42);

    console.log('  [PASS] wasmshake heal direct-call trap (+ --dry-run, --exact, transitive closure)');
  }

  // =========================================================================
  // PART 2B: `wasmshake heal` on indirect-table trap (call_indirect)
  // =========================================================================
  {
    // f0: hot_cb() -> 111
    // f1: cold_cb() -> 222
    // f2: dispatch(slot) -> call_indirect (type 0) (table 0)
    // table 0: funcref min 2, active elem [f0, f1]
    const origBytes = buildWasm([
      section(1, vec([
        [0x60, 0x00, 0x01, 0x7f],       // type 0: () -> i32
        [0x60, 0x01, 0x7f, 0x01, 0x7f], // type 1: (i32) -> i32
      ])),
      section(3, vec([[0x00], [0x00], [0x01]])),
      section(4, vec([[0x70, 0x00, 0x02]])),
      section(7, vec([[...strBytes('dispatch'), 0x00, 0x02]])),
      section(9, vec([[0x00, 0x41, 0x00, 0x0b, 0x02, 0x00, 0x01]])),
      section(10, vec([
        encodeBody([], [0x41, ...sleb(111)]),       // f0
        encodeBody([], [0x41, ...sleb(222)]),       // f1
        encodeBody([], [0x20, 0x00, 0x11, 0x00, 0x00]), // f2: local.get 0; call_indirect type 0 table 0
      ])),
    ]);
    assert.ok(WebAssembly.validate(origBytes));
    const origInst = new WebAssembly.Instance(new WebAssembly.Module(origBytes));
    assert.equal(origInst.exports.dispatch(0), 111);
    assert.equal(origInst.exports.dispatch(1), 222);

    const origPath = path.join(tmpDir, 'ind_orig.wasm');
    const instPath = path.join(tmpDir, 'ind_inst.wasm');
    const tracePath = path.join(tmpDir, 'ind_trace.json');
    const shakenPath = path.join(tmpDir, 'ind_shaken.wasm');
    const trapLogPath = path.join(tmpDir, 'ind_trap.log');
    const healedTracePath = path.join(tmpDir, 'ind_healed.json');
    const healedWasmPath = path.join(tmpDir, 'ind_healed.wasm');

    fs.writeFileSync(origPath, origBytes);
    execFileSync(BIN, ['instrument', origPath, '-o', instPath, '--quiet']);

    // Trace dispatch(0) ONLY
    const trInst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(instPath)));
    assert.equal(trInst.exports.dispatch(0), 111);
    const trace = extractTraceFromInstance(trInst);
    assert.deepEqual(trace.executed_funcs.sort((a, b) => a - b), [0, 2]);
    fs.writeFileSync(tracePath, JSON.stringify(trace));

    // Shake with --on-cold=trap
    execFileSync(BIN, ['shake', origPath, '-o', shakenPath, `--profile=${tracePath}`, '--on-cold=trap', '--quiet']);
    const shakenInst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(shakenPath)));
    assert.equal(shakenInst.exports.dispatch(0), 111);

    // Trigger indirect-table trap on dispatch(1)
    const stack = captureTrapStack(() => shakenInst.exports.dispatch(1));
    fs.writeFileSync(trapLogPath, stack);

    // Heal & re-shake
    execFileSync(BIN, ['heal', origPath, shakenPath, `--trace=${tracePath}`, `--logs=${trapLogPath}`, '-o', healedTracePath]);
    const healedTrace = JSON.parse(fs.readFileSync(healedTracePath, 'utf8'));
    assert.ok(healedTrace.executed_funcs.includes(1), 'heal should recover cold_cb (1) from indirect trap stub');

    execFileSync(BIN, ['shake', origPath, '-o', healedWasmPath, `--profile=${healedTracePath}`, '--on-cold=trap', '--quiet']);
    const healedInst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(healedWasmPath)));
    assert.equal(healedInst.exports.dispatch(0), 111);
    assert.equal(healedInst.exports.dispatch(1), 222);

    console.log('  [PASS] wasmshake heal indirect-table trap');
  }

  // =========================================================================
  // PART 2C: `wasmshake heal` on pruned-block trap (--trace-blocks + --prune-cold-blocks)
  // =========================================================================
  {
    // f0: cold_arm_callee(x) -> x * 3 + 7
    // f1: branchy(flag, x) -> large if/else with arms >= 16 bytes so block tracing instruments both arms
    const coldArmInstrs = [
      0x20, 0x01,                   // local.get x
      0x10, 0x00,                   // call cold_arm_callee (f0)
      0x41, ...sleb(11), 0x6a,      // + 11
      0x41, ...sleb(2), 0x6c,       // * 2
      0x41, ...sleb(5), 0x6b,       // - 5
      0x41, ...sleb(1), 0x6a,       // + 1
    ];
    const hotArmInstrs = [
      0x20, 0x01,                   // local.get x
      0x41, ...sleb(5), 0x6a,       // + 5
      0x41, ...sleb(3), 0x6c,       // * 3
      0x41, ...sleb(4), 0x6b,       // - 4
      0x41, ...sleb(2), 0x6a,       // + 2
    ];
    const origBytes = buildWasm([
      section(1, vec([
        [0x60, 0x01, 0x7f, 0x01, 0x7f],       // type 0: (i32) -> i32
        [0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f], // type 1: (i32, i32) -> i32
      ])),
      section(3, vec([[0x00], [0x01]])),
      section(7, vec([[...strBytes('branchy'), 0x00, 0x01]])),
      section(10, vec([
        encodeBody([], [0x20, 0x00, 0x41, ...sleb(3), 0x6c, 0x41, ...sleb(7), 0x6a]),
        encodeBody([], [
          0x20, 0x00, 0x04, 0x7f,
            ...coldArmInstrs,
          0x05,
            ...hotArmInstrs,
          0x0b,
        ]),
      ])),
    ]);
    assert.ok(WebAssembly.validate(origBytes));
    const origInst = new WebAssembly.Instance(new WebAssembly.Module(origBytes));
    const expHot = origInst.exports.branchy(0, 10);
    const expCold = origInst.exports.branchy(1, 10);
    assert.equal(expHot, ((10 + 5) * 3 - 4 + 2));
    assert.equal(expCold, (((10 * 3 + 7) + 11) * 2 - 5 + 1));

    const origPath = path.join(tmpDir, 'blk_orig.wasm');
    const instPath = path.join(tmpDir, 'blk_inst.wasm');
    const tracePath = path.join(tmpDir, 'blk_trace.json');
    const shakenPath = path.join(tmpDir, 'blk_shaken.wasm');
    const trapLogPath = path.join(tmpDir, 'blk_trap.log');
    const healedTracePath = path.join(tmpDir, 'blk_healed.json');
    const healedWasmPath = path.join(tmpDir, 'blk_healed.wasm');

    fs.writeFileSync(origPath, origBytes);
    execFileSync(BIN, [
      'instrument', origPath, '-o', instPath,
      '--trace-blocks', '--min-block-func=16', '--min-block-arm=8', '--quiet',
    ]);

    // Trace hot arm ONLY (flag = 0)
    const trInst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(instPath)));
    assert.equal(trInst.exports.branchy(0, 10), expHot);
    const trace = extractTraceFromInstance(trInst);
    assert.ok(trace.block_trace && trace.block_trace.num_sites >= 2, `Expected >=2 block sites, got ${JSON.stringify(trace.block_trace)}`);
    assert.equal(trace.block_trace.executed_sites.length, 1, 'Expected only 1 hot block arm traced');
    fs.writeFileSync(tracePath, JSON.stringify(trace));

    // Shake with --on-cold=trap --prune-cold-blocks
    execFileSync(BIN, [
      'shake', origPath, '-o', shakenPath,
      `--profile=${tracePath}`, '--on-cold=trap', '--prune-cold-blocks', '--quiet',
    ]);
    const shakenInst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(shakenPath)));
    assert.equal(shakenInst.exports.branchy(0, 10), expHot);

    // Trigger pruned-block trap on cold arm (flag = 1)
    const stack = captureTrapStack(() => shakenInst.exports.branchy(1, 10));
    fs.writeFileSync(trapLogPath, stack);

    // Heal & verify both block site AND cold callee f0 are added
    execFileSync(BIN, ['heal', origPath, shakenPath, `--trace=${tracePath}`, `--logs=${trapLogPath}`, '-o', healedTracePath]);
    const healedTrace = JSON.parse(fs.readFileSync(healedTracePath, 'utf8'));
    assert.ok(healedTrace.block_trace.executed_sites.length >= 2, 'heal should add pruned cold block site');
    assert.ok(healedTrace.executed_funcs.includes(0), 'heal should also add cold_arm_callee (0) called inside pruned arm');

    // Re-shake with healed trace and verify BOTH arms return exact original results!
    execFileSync(BIN, [
      'shake', origPath, '-o', healedWasmPath,
      `--profile=${healedTracePath}`, '--on-cold=trap', '--prune-cold-blocks', '--quiet',
    ]);
    const healedInst = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(healedWasmPath)));
    assert.equal(healedInst.exports.branchy(0, 10), expHot);
    assert.equal(healedInst.exports.branchy(1, 10), expCold);

    console.log('  [PASS] wasmshake heal pruned-block trap (--trace-blocks + --prune-cold-blocks)');
  }

  console.log('OK verify_heal_and_check: all check + heal characterization tests passed');
} finally {
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
