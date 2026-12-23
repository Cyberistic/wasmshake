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

  if (typeof exp.__wasmshake_mem_hwm === 'function') {
    trace.mem_hwm = {
      max_addr: Number(exp.__wasmshake_mem_hwm()) >>> 0,
      mem_pages: typeof exp.__wasmshake_mem_pages === 'function' ? Number(exp.__wasmshake_mem_pages()) : 0,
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
 * Instantiate a split pair from precompiled modules only: no code path compiles Wasm, so it is safe
 * where runtime compilation is forbidden (Cloudflare Workers, which import .wasm as CompiledWasm).
 * The secondary is instantiated synchronously on the first call into cold code.
 *
 * @param {WebAssembly.Module} primaryModule
 * @param {WebAssembly.Module} secondaryModule
 * @param {WebAssembly.Imports} [baseImports]
 * @param {{ onColdLoad?: (stack: string | undefined) => void }} [options]
 */
export function instantiateSplitModulesSync(primaryModule, secondaryModule, baseImports = {}, options = {}) {
  let primaryInstance = null;
  let loaded = false;
  const load = () => {
    if (loaded) return;
    if (!primaryInstance) {
      throw new Error('wasmshake split: cold code ran before the primary finished instantiating (include start-function callees in the trace)');
    }
    options.onColdLoad?.(new Error('wasmshake cold load').stack);
    new WebAssembly.Instance(secondaryModule, { ...baseImports, __ws_prim: primaryInstance.exports });
    loaded = true;
  };
  primaryInstance = new WebAssembly.Instance(
    primaryModule,
    isSplitPrimaryModule(primaryModule) ? { ...baseImports, __ws_split: { load } } : baseImports,
  );
  return { instance: primaryInstance };
}

/**
 * Synchronously instantiate a WasmShake split primary module with on-demand lazy loading
 * of its secondary module on the first call to any cold function.
 *
 * @param {BufferSource | WebAssembly.Module} primarySource
 * @param {() => BufferSource | WebAssembly.Module} loadSecondarySource
 * @param {WebAssembly.Imports} [baseImports]
 */
export function instantiateSplitWasmSync(primarySource, loadSecondarySource, baseImports = {}, options = {}) {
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
    // The stack passes through the primary's trampoline: `wasmshake heal --secondary` maps it to
    // the cold function that was needed, so the next build can keep it in the primary.
    options.onColdLoad?.(new Error('wasmshake cold load').stack);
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
export async function instantiateSplitWasm(primarySource, loadSecondarySource, baseImports = {}, options = {}) {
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
    // The stack passes through the primary's trampoline: `wasmshake heal --secondary` maps it to
    // the cold function that was needed, so the next build can keep it in the primary.
    options.onColdLoad?.(new Error('wasmshake cold load').stack);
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

/**
 * Synchronously instantiate a WasmShake multi-chunk split primary module (`--clusters` / `--cluster-traces`).
 * Hitting any cold function in `chunk_A` synchronously loads ONLY `chunk_A` (and `chunk_shared` if called)
 * WITHOUT ever loading unrelated chunks (`chunk_B`, `chunk_rest`, etc.)!
 *
 * @param {BufferSource | WebAssembly.Module} primarySource
 * @param {import('./index.d.ts').MultiSplitManifest} manifest
 * @param {(chunk: import('./index.d.ts').MultiSplitChunkMeta) => BufferSource | WebAssembly.Module} loadChunkBytes
 * @param {WebAssembly.Imports} [baseImports]
 */
export function instantiateMultiSplitWasmSync(primarySource, manifest, loadChunkBytes, baseImports = {}) {
  const primaryModule = primarySource instanceof WebAssembly.Module
    ? primarySource
    : new WebAssembly.Module(primarySource);

  const chunksById = new Map();
  const chunksByName = new Map();
  for (const ch of manifest.chunks || []) {
    chunksById.set(ch.id, ch);
    chunksByName.set(ch.name, ch);
  }

  let primaryInstance = null;
  const loadedIds = new Set();
  const loadedNames = [];
  const chunkInstances = new Map();
  const prefetchedModules = new Map();
  let totalCompileMs = 0;

  const loadChunkById = (chunkId) => {
    const id = Number(chunkId);
    if (loadedIds.has(id)) return;
    if (!primaryInstance) {
      throw new Error(`wasmshake multi-split: chunk ${id} load triggered before primary instantiation completed`);
    }
    const meta = chunksById.get(id);
    if (!meta) {
      throw new Error(`wasmshake multi-split: unknown chunk id ${id}`);
    }
    const t0 = performance.now();
    let mod = prefetchedModules.get(meta.name);
    if (!mod) {
      const raw = loadChunkBytes(meta);
      mod = raw instanceof WebAssembly.Module ? raw : new WebAssembly.Module(raw);
    }
    const chunkImports = { ...baseImports, __ws_prim: primaryInstance.exports };
    const inst = new WebAssembly.Instance(mod, chunkImports);
    totalCompileMs += performance.now() - t0;
    loadedIds.add(id);
    loadedNames.push(meta.name);
    chunkInstances.set(meta.name, inst);
  };

  const primImports = isSplitPrimaryModule(primaryModule)
    ? { ...baseImports, __ws_split: { load: loadChunkById } }
    : baseImports;

  primaryInstance = new WebAssembly.Instance(primaryModule, primImports);

  const prefetchChunk = async (chunkName) => {
    const meta = chunksByName.get(chunkName);
    if (!meta || loadedIds.has(meta.id) || prefetchedModules.has(meta.name)) return;
    const raw = await Promise.resolve(loadChunkBytes(meta));
    const mod = raw instanceof WebAssembly.Module ? raw : await WebAssembly.compile(raw);
    prefetchedModules.set(meta.name, mod);
  };

  return {
    module: primaryModule,
    instance: primaryInstance,
    exports: primaryInstance.exports,
    loadedChunks() {
      return [...loadedNames];
    },
    prefetchChunk,
    getStats() {
      return {
        loadedChunks: [...loadedNames],
        loadCount: loadedNames.length,
        totalCompileMs,
        prefetchedChunks: [...prefetchedModules.keys()],
      };
    },
  };
}

/**
 * Asynchronously instantiate a WasmShake multi-chunk split primary module with synchronous on-demand
 * chunk loading on cold calls and optional `prefetchChunk(name)` pre-compilation.
 *
 * @param {BufferSource | WebAssembly.Module} primarySource
 * @param {import('./index.d.ts').MultiSplitManifest} manifest
 * @param {(chunk: import('./index.d.ts').MultiSplitChunkMeta) => BufferSource | WebAssembly.Module} loadChunkBytes
 * @param {WebAssembly.Imports} [baseImports]
 */
export async function instantiateMultiSplitWasm(primarySource, manifest, loadChunkBytes, baseImports = {}) {
  const primaryModule = primarySource instanceof WebAssembly.Module
    ? primarySource
    : await WebAssembly.compile(primarySource);

  const chunksById = new Map();
  const chunksByName = new Map();
  for (const ch of manifest.chunks || []) {
    chunksById.set(ch.id, ch);
    chunksByName.set(ch.name, ch);
  }

  let primaryInstance = null;
  const loadedIds = new Set();
  const loadedNames = [];
  const chunkInstances = new Map();
  const prefetchedModules = new Map();
  let totalCompileMs = 0;

  const loadChunkById = (chunkId) => {
    const id = Number(chunkId);
    if (loadedIds.has(id)) return;
    if (!primaryInstance) {
      throw new Error(`wasmshake multi-split: chunk ${id} load triggered before primary instantiation completed`);
    }
    const meta = chunksById.get(id);
    if (!meta) {
      throw new Error(`wasmshake multi-split: unknown chunk id ${id}`);
    }
    const t0 = performance.now();
    let mod = prefetchedModules.get(meta.name);
    if (!mod) {
      const raw = loadChunkBytes(meta);
      mod = raw instanceof WebAssembly.Module ? raw : new WebAssembly.Module(raw);
    }
    const chunkImports = { ...baseImports, __ws_prim: primaryInstance.exports };
    const inst = new WebAssembly.Instance(mod, chunkImports);
    totalCompileMs += performance.now() - t0;
    loadedIds.add(id);
    loadedNames.push(meta.name);
    chunkInstances.set(meta.name, inst);
  };

  const primImports = isSplitPrimaryModule(primaryModule)
    ? { ...baseImports, __ws_split: { load: loadChunkById } }
    : baseImports;

  primaryInstance = await WebAssembly.instantiate(primaryModule, primImports);

  const prefetchChunk = async (chunkName) => {
    const meta = chunksByName.get(chunkName);
    if (!meta || loadedIds.has(meta.id) || prefetchedModules.has(meta.name)) return;
    const raw = await Promise.resolve(loadChunkBytes(meta));
    const mod = raw instanceof WebAssembly.Module ? raw : await WebAssembly.compile(raw);
    prefetchedModules.set(meta.name, mod);
  };

  return {
    module: primaryModule,
    instance: primaryInstance,
    exports: primaryInstance.exports,
    loadedChunks() {
      return [...loadedNames];
    },
    prefetchChunk,
    getStats() {
      return {
        loadedChunks: [...loadedNames],
        loadCount: loadedNames.length,
        totalCompileMs,
        prefetchedChunks: [...prefetchedModules.keys()],
      };
    },
  };
}
