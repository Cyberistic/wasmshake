// Automatic Binary Bisector (`wasmshake bisect`) — WasmShake v0.9.0
//
// Runs O(k * ceil(log2 N)) binary search / delta-debugging over the pruned cold set
// (functions, block arms, or `.data` blocks) against a user check script (exit 0 = pass,
// non-zero = divergence/trap) to pinpoint the exact minimal culprit IDs and output a
// ready-to-use `--keep-funcs=...` flag and patched `trace.json`.

import { spawnSync } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath } from 'node:url';
import { shakeWasmInProcess } from './index.mjs';

function findNativeBin(explicitBin) {
  if (explicitBin) return explicitBin;
  const local = fileURLToPath(new URL('../../wasmshake', import.meta.url));
  if (existsSync(local)) return local;
  return null;
}

function cloneTrace(trace) {
  return JSON.parse(JSON.stringify(trace));
}

function getColdPool(trace, mode) {
  if (mode === 'funcs') {
    const total = Number(trace.definedFuncs ?? trace.num_funcs ?? 0);
    const hot = new Set(trace.executed_funcs || trace.hot_funcs || []);
    const cold = [];
    for (let i = 0; i < total; i++) {
      if (!hot.has(i)) cold.push(i);
    }
    return cold;
  }
  if (mode === 'data') {
    if (!trace.data_trace) {
      throw new Error('bisect --mode=data requires `data_trace` in profile JSON');
    }
    const total = Number(trace.data_trace.num_blocks ?? 0);
    const hot = new Set(trace.data_trace.touched_blocks || []);
    const cold = [];
    for (let i = 0; i < total; i++) {
      if (!hot.has(i)) cold.push(i);
    }
    return cold;
  }
  if (mode === 'blocks') {
    if (!trace.block_trace) {
      throw new Error('bisect --mode=blocks requires `block_trace` in profile JSON');
    }
    const total = Number(trace.block_trace.num_sites ?? 0);
    const hot = new Set(trace.block_trace.executed_sites || []);
    const cold = [];
    for (let i = 0; i < total; i++) {
      if (!hot.has(i)) cold.push(i);
    }
    return cold;
  }
  throw new Error(`Invalid bisect mode '${mode}' (expected funcs|blocks|data)`);
}

function applyRestoredIds(baseTrace, mode, restoredIds) {
  const t = cloneTrace(baseTrace);
  if (mode === 'funcs') {
    const s = new Set(t.executed_funcs || t.hot_funcs || []);
    for (const id of restoredIds) s.add(id);
    t.executed_funcs = [...s].sort((a, b) => a - b);
    delete t.hot_funcs;
  } else if (mode === 'data') {
    const s = new Set(t.data_trace.touched_blocks || []);
    for (const id of restoredIds) s.add(id);
    t.data_trace.touched_blocks = [...s].sort((a, b) => a - b);
  } else if (mode === 'blocks') {
    const s = new Set(t.block_trace.executed_sites || []);
    for (const id of restoredIds) s.add(id);
    t.block_trace.executed_sites = [...s].sort((a, b) => a - b);
  }
  return t;
}

function parseExtraFlagsToOptions(extraFlags) {
  const parsed = {};
  for (const flag of extraFlags) {
    if (flag === '--prune-indirect-by-sig') parsed.pruneIndirectBySig = true;
    else if (flag === '--closed-tables') parsed.closedTables = true;
    else if (flag === '--trim-data-zeros') parsed.trimDataZeros = true;
    else if (flag === '--gc-relocs' || flag === '--gc-data-relocs') parsed.gcDataRelocs = true;
    else if (flag === '--icf' || flag === '--icf=safe') parsed.icf = 'safe';
    else if (flag === '--icf=all') parsed.icf = 'all';
    else if (flag === '--devirt') parsed.devirt = true;
    else if (flag === '--devirt-unchecked') parsed.devirtUnchecked = true;
    else if (flag === '--trap-stub') parsed.trapStub = true;
    else if (flag === '--strip-custom') parsed.stripCustom = true;
    else if (flag === '--keep-imports') parsed.keepImports = true;
    else if (flag === '--strict-exports') parsed.strictExports = true;
    else if (flag === '--gc-data-profile') parsed.gcDataProfile = true;
    else if (flag === '--prune-cold-blocks') parsed.pruneColdBlocks = true;
    else if (flag === '--opt') parsed.opt = true;
    else if (flag === '--superopt') parsed.superopt = true;
    else if (flag === '--inline-imports') parsed.inlineImports = true;
    else if (flag === '--cf-trampolines' || flag.startsWith('--cf-trampolines=')) parsed.cfTrampolines = true;
    else if (flag === '--reorder-funcs') parsed.reorderFuncs = true;
    else if (flag.startsWith('--exports=')) {
      parsed.exportsList = flag.slice(10).split(',').map((s) => s.trim()).filter(Boolean);
    }
  }
  return parsed;
}

/**
 * Run automatic O(log N) binary bisection over pruned cold items.
 *
 * @param {import('./bisect.d.mts').BisectOptions} opts
 */
export function runBisect(opts) {
  const t0 = performance.now();
  const mode = opts.mode || 'funcs';
  if (!['funcs', 'blocks', 'data'].includes(mode)) {
    throw new Error(`Invalid --mode=${mode}; expected funcs, blocks, or data`);
  }

  const wasmPath = resolve(opts.wasm);
  const profilePath = resolve(opts.profile);
  const testPath = resolve(opts.test);
  const timeoutMs = opts.timeoutMs ?? 15000;
  const extraFlags = opts.extraFlags || [];
  const parsedExtra = parseExtraFlagsToOptions(extraFlags);
  const nativeBin = opts.bin === null ? null : findNativeBin(opts.bin);

  const shakeOpts = {
    exportsList: opts.exportsList ?? parsedExtra.exportsList ?? [],
    pruneIndirectBySig: opts.pruneIndirectBySig ?? parsedExtra.pruneIndirectBySig ?? true,
    closedTables: opts.closedTables ?? parsedExtra.closedTables ?? false,
    trimDataZeros: opts.trimDataZeros ?? parsedExtra.trimDataZeros ?? true,
    gcDataRelocs: opts.gcDataRelocs ?? parsedExtra.gcDataRelocs ?? false,
    icf: opts.icf ?? parsedExtra.icf ?? false,
    devirt: opts.devirt ?? parsedExtra.devirt ?? false,
    devirtUnchecked: opts.devirtUnchecked ?? parsedExtra.devirtUnchecked ?? false,
    trapStub: opts.trapStub ?? parsedExtra.trapStub ?? false,
    stripCustom: opts.stripCustom ?? parsedExtra.stripCustom ?? false,
    keepImports: opts.keepImports ?? parsedExtra.keepImports ?? false,
    strictExports: opts.strictExports ?? parsedExtra.strictExports ?? false,
    gcDataProfile: opts.gcDataProfile ?? parsedExtra.gcDataProfile,
    pruneColdBlocks: opts.pruneColdBlocks ?? parsedExtra.pruneColdBlocks,
    opt: opts.opt ?? parsedExtra.opt ?? false,
    superopt: opts.superopt ?? parsedExtra.superopt ?? false,
    inlineImports: opts.inlineImports ?? parsedExtra.inlineImports ?? false,
    cfTrampolines: opts.cfTrampolines ?? parsedExtra.cfTrampolines ?? false,
    reorderFuncs: opts.reorderFuncs ?? parsedExtra.reorderFuncs ?? false,
  };

  const wasmBytes = readFileSync(wasmPath);
  const baseTrace = JSON.parse(readFileSync(profilePath, 'utf8'));
  const coldPool = getColdPool(baseTrace, mode);

  const tmpDir = mkdtempSync(join(tmpdir(), 'wasmshake-bisect-'));
  let steps = 0;

  const evaluate = (restoredIds) => {
    steps += 1;
    const trialTrace = applyRestoredIds(baseTrace, mode, restoredIds);
    const traceFile = join(tmpDir, 'trial_trace.json');
    const outWasm = join(tmpDir, 'trial.wasm');
    writeFileSync(traceFile, JSON.stringify(trialTrace), 'utf8');

    const useDataGc = shakeOpts.gcDataProfile ?? (mode === 'data' || Boolean(trialTrace.data_trace));
    const useBlockPrune = shakeOpts.pruneColdBlocks ?? (mode === 'blocks' || Boolean(trialTrace.block_trace));

    if (nativeBin) {
      const args = [
        'shake',
        wasmPath,
        '-o',
        outWasm,
        `--profile=${traceFile}`,
        '--on-cold=trap',
        '--quiet',
      ];
      const pushUnique = (flag) => {
        if (!args.includes(flag)) args.push(flag);
      };
      if (shakeOpts.exportsList && shakeOpts.exportsList.length > 0) {
        pushUnique(`--exports=${[...new Set(shakeOpts.exportsList)].sort().join(',')}`);
      }
      if (shakeOpts.pruneIndirectBySig) pushUnique('--prune-indirect-by-sig');
      if (shakeOpts.closedTables) pushUnique('--closed-tables');
      if (shakeOpts.trimDataZeros) pushUnique('--trim-data-zeros');
      if (shakeOpts.gcDataRelocs) pushUnique('--gc-data-relocs');
      if (shakeOpts.icf === 'all') pushUnique('--icf=all');
      else if (shakeOpts.icf === true || shakeOpts.icf === 'safe') pushUnique('--icf=safe');
      if (shakeOpts.devirt) pushUnique('--devirt');
      if (shakeOpts.devirtUnchecked) pushUnique('--devirt-unchecked');
      if (shakeOpts.trapStub) pushUnique('--trap-stub');
      if (shakeOpts.stripCustom) pushUnique('--strip-custom');
      if (shakeOpts.keepImports) pushUnique('--keep-imports');
      if (shakeOpts.strictExports) pushUnique('--strict-exports');
      if (useDataGc) pushUnique('--gc-data-profile');
      if (useBlockPrune) pushUnique('--prune-cold-blocks');
      if (shakeOpts.opt) pushUnique('--opt');
      if (shakeOpts.superopt) pushUnique('--superopt');
      if (shakeOpts.inlineImports) pushUnique('--inline-imports');
      if (shakeOpts.cfTrampolines) {
        pushUnique(typeof shakeOpts.cfTrampolines === 'string' ? `--cf-trampolines=${shakeOpts.cfTrampolines}` : '--cf-trampolines');
      }
      if (shakeOpts.reorderFuncs) pushUnique('--reorder-funcs');
      for (const f of extraFlags) pushUnique(f);
      const sp = spawnSync(nativeBin, args, { encoding: 'utf8', timeout: timeoutMs });
      if (sp.status !== 0) {
        throw new Error(`wasmshake shake failed during bisect step ${steps}: ${sp.stderr || sp.stdout}`);
      }
    } else {
      const res = shakeWasmInProcess(wasmBytes, {
        ...shakeOpts,
        profile: trialTrace,
        gcDataProfile: useDataGc,
        pruneColdBlocks: useBlockPrune,
        cfTrampolines: Boolean(shakeOpts.cfTrampolines),
      });
      writeFileSync(outWasm, res.bytes);
    }

    const run = spawnSync(process.execPath, [testPath, outWasm], {
      env: { ...process.env, WASMSHAKE_WASM_PATH: outWasm },
      encoding: 'utf8',
      timeout: timeoutMs,
    });
    const passed = run.status === 0;
    if (opts.verbose) {
      console.error(`[bisect step ${steps}] restored=${restoredIds.length} -> ${passed ? 'PASS' : 'FAIL'}`);
    }
    return passed;
  };

  try {
    // Sanity 1: Current profile should fail.
    if (evaluate([])) {
      return {
        mode,
        culprits: [],
        steps,
        coldPoolSize: coldPool.length,
        keepFuncsFlag: '',
        patchedTrace: baseTrace,
        verifiedPass: true,
        alreadyPassing: true,
        elapsedMs: Number((performance.now() - t0).toFixed(2)),
      };
    }

    if (coldPool.length === 0) {
      throw new Error(`No cold ${mode} items available to bisect, yet baseline test failed`);
    }

    // Sanity 2: Restoring entire cold pool must pass.
    if (!evaluate(coldPool)) {
      throw new Error(
        `Test still fails even when all ${coldPool.length} cold ${mode} items are restored — failure is not isolated to pruned ${mode}`
      );
    }

    // O(k * ceil(log2 N)) exact minimal culprit finder.
    const culprits = [];
    const culpritSet = new Set();

    while (true) {
      const remaining = coldPool.filter((id) => !culpritSet.has(id));
      if (remaining.length === 0) break;

      let lo = 0;
      let hi = remaining.length - 1;
      const prefix = [];

      while (lo < hi) {
        const mid = (lo + hi) >> 1;
        const leftHalf = remaining.slice(lo, mid + 1);
        const trial = [...culprits, ...prefix, ...leftHalf];
        if (evaluate(trial)) {
          // A required culprit is inside remaining[lo..mid]; discard right half!
          hi = mid;
        } else {
          // Left half alone wasn't enough; keep it in prefix and narrow into right half.
          for (const id of leftHalf) prefix.push(id);
          lo = mid + 1;
        }
      }

      const found = remaining[lo];
      culprits.push(found);
      culpritSet.add(found);

      // Verify if culprits alone now restore 100% passing parity!
      if (evaluate(culprits)) {
        break;
      }
    }

    culprits.sort((a, b) => a - b);
    const patchedTrace = applyRestoredIds(baseTrace, mode, culprits);
    if (opts.out) {
      writeFileSync(resolve(opts.out), JSON.stringify(patchedTrace, null, 2), 'utf8');
    }

    return {
      mode,
      culprits,
      steps,
      coldPoolSize: coldPool.length,
      keepFuncsFlag: mode === 'funcs' ? `--keep-funcs=${culprits.join(',')}` : '',
      patchedTrace,
      outPath: opts.out ? resolve(opts.out) : null,
      verifiedPass: true,
      alreadyPassing: false,
      elapsedMs: Number((performance.now() - t0).toFixed(2)),
    };
  } finally {
    rmSync(tmpDir, { recursive: true, force: true });
  }
}
