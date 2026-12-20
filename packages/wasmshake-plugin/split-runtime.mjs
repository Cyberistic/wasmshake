// Runtime helpers for WasmShake v0.3 profile-guided tracing & lazy module splitting.
// Zero dependencies — works in Node.js and browsers.

function extractBitmaskIndices(count, getMaskFn) {
  const numWords = Math.ceil(count / 64);
  const hit = [];
  for (let w = 0; w < numWords; w++) {
    const mask = BigInt.asUintN(64, BigInt(getMaskFn(w)));
    if (mask === 0n) continue;
    const base = w * 64;
    for (let b = 0; b < 64 && base + b < count; b++) {
      if ((mask & (1n << BigInt(b))) !== 0n) {
        hit.push(base + b);
      }
    }
  }
  return hit;
}

/**
 * Extract executed defined-function indices (plus optional v0.4 `data_trace` and `block_trace`)
 * from an instance of a Wasm module instrumented with `wasmshake instrument`.
 *
 * @param {WebAssembly.Instance} instance
 */
export function extractTraceFromInstance(instance) {
  const exp = instance && instance.exports;
  if (!exp || typeof exp.__wasmshake_num_funcs !== 'function' || typeof exp.__wasmshake_get_mask !== 'function') {
    throw new Error('wasmshake: instance does not export __wasmshake_num_funcs / __wasmshake_get_mask (was it built with `wasmshake instrument`?)');
  }
  const numFuncs = Number(exp.__wasmshake_num_funcs());
  const executed = extractBitmaskIndices(numFuncs, (w) => exp.__wasmshake_get_mask(w));
  const trace = { definedFuncs: numFuncs, executed_funcs: executed };

  if (typeof exp.__wasmshake_data_num_blocks === 'function' && typeof exp.__wasmshake_get_data_mask === 'function') {
    const numBlocks = Number(exp.__wasmshake_data_num_blocks());
    const minAddr = Number(exp.__wasmshake_data_min()) >>> 0;
    const maxAddr = Number(exp.__wasmshake_data_max()) >>> 0;
    const blockSize = Number(exp.__wasmshake_data_block_size()) >>> 0;
    const touched = extractBitmaskIndices(numBlocks, (w) => exp.__wasmshake_get_data_mask(w));
    trace.data_trace = {
      min: minAddr,
      max: maxAddr,
      block_size: blockSize,
      num_blocks: numBlocks,
      touched_blocks: touched,
    };
  }

  if (typeof exp.__wasmshake_num_blocks === 'function' && typeof exp.__wasmshake_get_block_mask === 'function') {
    const numSites = Number(exp.__wasmshake_num_blocks());
    const minFunc = Number(exp.__wasmshake_block_min_func());
    const minArm = Number(exp.__wasmshake_block_min_arm());
    const executedSites = extractBitmaskIndices(numSites, (w) => exp.__wasmshake_get_block_mask(w));
    trace.block_trace = {
      min_func: minFunc,
      min_arm: minArm,
      num_sites: numSites,
      executed_sites: executedSites,
    };
  }

  return trace;
}

/**
 * Reset all hit-counter bitmask globals on an instrumented Wasm instance back to 0.
 *
 * @param {WebAssembly.Instance} instance
 */
export function resetTraceOnInstance(instance) {
  const exp = instance && instance.exports;
  if (exp && typeof exp.__wasmshake_reset === 'function') {
    exp.__wasmshake_reset();
  }
}

/**
 * Check whether a compiled WebAssembly.Module is a WasmShake lazy-split primary module.
 *
 * @param {WebAssembly.Module} mod
 * @returns {boolean}
 */
export function isSplitPrimaryModule(mod) {
  return WebAssembly.Module.imports(mod).some(
    (imp) => imp.module === '__ws_split' && imp.name === 'load' && imp.kind === 'function'
  );
}

/**
 * Synchronously instantiate a WasmShake split primary module with on-demand lazy loading
 * of its secondary module on the first call to any cold function.
 *
 * @param {BufferSource | WebAssembly.Module} primarySource
 * @param {() => BufferSource | WebAssembly.Module} loadSecondarySource
 * @param {WebAssembly.Imports} [baseImports]
 */
export function instantiateSplitWasmSync(primarySource, loadSecondarySource, baseImports = {}) {
  const primaryModule = primarySource instanceof WebAssembly.Module
    ? primarySource
    : new WebAssembly.Module(primarySource);

  let primaryInstance = null;
  let secondaryInstance = null;
  let secondaryLoaded = false;
  let loadCount = 0;
  let secondaryCompileMs = 0;

  const loadSecondary = () => {
    if (secondaryLoaded) return;
    if (!primaryInstance) {
      throw new Error('wasmshake split: secondary load triggered before primary instantiation completed (include start-function callees in trace)');
    }
    const t0 = performance.now();
    const secRaw = loadSecondarySource();
    const secMod = secRaw instanceof WebAssembly.Module ? secRaw : new WebAssembly.Module(secRaw);
    const secImports = { ...baseImports, __ws_prim: primaryInstance.exports };
    secondaryInstance = new WebAssembly.Instance(secMod, secImports);
    secondaryCompileMs = performance.now() - t0;
    secondaryLoaded = true;
    loadCount += 1;
  };

  const primImports = isSplitPrimaryModule(primaryModule)
    ? { ...baseImports, __ws_split: { load: loadSecondary } }
    : baseImports;

  primaryInstance = new WebAssembly.Instance(primaryModule, primImports);

  return {
    module: primaryModule,
    instance: primaryInstance,
    getStats() {
      return {
        secondaryLoaded,
        loadCount,
        secondaryCompileMs,
        hasSecondaryInstance: secondaryInstance !== null,
      };
    },
  };
}

/**
 * Asynchronously instantiate a WasmShake split primary module with synchronous on-demand
 * lazy loading of its secondary module on the first cold call (zero async viralness).
 *
 * @param {BufferSource | WebAssembly.Module} primarySource
 * @param {() => BufferSource | WebAssembly.Module} loadSecondarySource
 * @param {WebAssembly.Imports} [baseImports]
 */
export async function instantiateSplitWasm(primarySource, loadSecondarySource, baseImports = {}) {
  const primaryModule = primarySource instanceof WebAssembly.Module
    ? primarySource
    : await WebAssembly.compile(primarySource);

  let primaryInstance = null;
  let secondaryInstance = null;
  let secondaryLoaded = false;
  let loadCount = 0;
  let secondaryCompileMs = 0;

  const loadSecondary = () => {
    if (secondaryLoaded) return;
    if (!primaryInstance) {
      throw new Error('wasmshake split: secondary load triggered before primary instantiation completed (include start-function callees in trace)');
    }
    const t0 = performance.now();
    const secRaw = loadSecondarySource();
    const secMod = secRaw instanceof WebAssembly.Module ? secRaw : new WebAssembly.Module(secRaw);
    const secImports = { ...baseImports, __ws_prim: primaryInstance.exports };
    secondaryInstance = new WebAssembly.Instance(secMod, secImports);
    secondaryCompileMs = performance.now() - t0;
    secondaryLoaded = true;
    loadCount += 1;
  };

  const primImports = isSplitPrimaryModule(primaryModule)
    ? { ...baseImports, __ws_split: { load: loadSecondary } }
    : baseImports;

  primaryInstance = await WebAssembly.instantiate(primaryModule, primImports);

  return {
    module: primaryModule,
    instance: primaryInstance,
    getStats() {
      return {
        secondaryLoaded,
        loadCount,
        secondaryCompileMs,
        hasSecondaryInstance: secondaryInstance !== null,
      };
    },
  };
}
