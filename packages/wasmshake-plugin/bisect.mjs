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

/**
 * Run automatic O(log N) binary bisection over pruned cold items.
 *
 * @param {{
 *   wasm: string,
 *   profile: string,
 *   test: string,
 *   mode?: 'funcs' | 'blocks' | 'data',
 *   out?: string,
 *   bin?: string,
 *   extraFlags?: string[],
 *   timeoutMs?: number,
 *   verbose?: boolean,
 * }} opts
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
  const nativeBin = findNativeBin(opts.bin);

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

    const useDataGc = mode === 'data' || Boolean(trialTrace.data_trace);
    const useBlockPrune = mode === 'blocks' || Boolean(trialTrace.block_trace);

    if (nativeBin) {
      const args = [
        'shake',
        wasmPath,
        '-o',
        outWasm,
        `--profile=${traceFile}`,
        '--on-cold=trap',
        '--prune-indirect-by-sig',
        '--trim-data-zeros',
        '--quiet',
        ...extraFlags,
      ];
      if (useDataGc && !extraFlags.includes('--gc-data-profile')) args.push('--gc-data-profile');
      if (useBlockPrune && !extraFlags.includes('--prune-cold-blocks')) args.push('--prune-cold-blocks');
      const sp = spawnSync(nativeBin, args, { encoding: 'utf8', timeout: timeoutMs });
      if (sp.status !== 0) {
        throw new Error(`wasmshake shake failed during bisect step ${steps}: ${sp.stderr || sp.stdout}`);
      }
    } else {
      const res = shakeWasmInProcess(wasmBytes, {
        profile: trialTrace,
        pruneIndirectBySig: true,
        trimDataZeros: true,
        gcDataProfile: useDataGc,
        pruneColdBlocks: useBlockPrune,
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
