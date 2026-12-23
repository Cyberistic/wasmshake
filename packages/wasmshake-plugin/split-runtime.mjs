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
 * Check whether WebAssembly JSPI (JavaScript Promise Integration — `WebAssembly.Suspending`
 * and `WebAssembly.promising`) is supported in the current runtime.
 *
 * @param {typeof WebAssembly} [wasmApi]
 * @returns {boolean}
 */
export function isJspiSupported(wasmApi = typeof WebAssembly !== 'undefined' ? WebAssembly : undefined) {
  return (
    wasmApi !== undefined &&
    wasmApi !== null &&
    typeof wasmApi.Suspending === 'function' &&
    typeof wasmApi.promising === 'function'
  );
}

function isSplitModuleWithApi(mod, wasmApi = WebAssembly) {
  const importsFn = wasmApi?.Module?.imports ?? WebAssembly.Module.imports;
  return importsFn(mod).some(
    (imp) => imp.module === '__ws_split' && imp.name === 'load' && imp.kind === 'function',
  );
}

function isResponseLike(value) {
  if (!value || typeof value !== 'object') return false;
  if (typeof Response !== 'undefined' && value instanceof Response) return true;
  return typeof value.arrayBuffer === 'function';
}

function isBufferSource(value) {
  return value instanceof ArrayBuffer || ArrayBuffer.isView(value);
}

async function compileWasmSourceAsync(source, { fetchImpl = globalThis.fetch, wasmApi = WebAssembly } = {}) {
  const resolved = await source;
  if (resolved instanceof wasmApi.Module) return resolved;
  if (typeof WebAssembly !== 'undefined' && resolved instanceof WebAssembly.Module) return resolved;

  let target = resolved;
  if (typeof target === 'string' || target instanceof URL) {
    if (typeof fetchImpl !== 'function') {
      throw new Error('wasmshake split: fetch is unavailable to load URL source; pass Response, BufferSource, WebAssembly.Module, or options.fetchImpl');
    }
    target = await fetchImpl(target);
  }

  if (isResponseLike(target)) {
    if (target.ok === false) {
      throw new Error(`wasmshake split: failed to fetch Wasm module (HTTP ${target.status ?? 'error'})`);
    }
    if (typeof wasmApi.compileStreaming === 'function') {
      if (typeof target.clone === 'function') {
        const fallbackClone = target.clone();
        try {
          return await wasmApi.compileStreaming(target);
        } catch {
          return await wasmApi.compile(await fallbackClone.arrayBuffer());
        }
      }
      try {
        return await wasmApi.compileStreaming(target);
      } catch (err) {
        if (!target.bodyUsed) {
          return await wasmApi.compile(await target.arrayBuffer());
        }
        throw err;
      }
    }
    return await wasmApi.compile(await target.arrayBuffer());
  }

  if (isBufferSource(target)) {
    return await wasmApi.compile(target);
  }

  throw new TypeError('wasmshake split: unsupported Wasm source (expected WebAssembly.Module, BufferSource, Response, or URL)');
}

async function instantiateWasmSourceAsync(source, imports, { fetchImpl = globalThis.fetch, wasmApi = WebAssembly } = {}) {
  const resolved = await source;
  if (
    resolved instanceof wasmApi.Module ||
    (typeof WebAssembly !== 'undefined' && resolved instanceof WebAssembly.Module)
  ) {
    const instance = await wasmApi.instantiate(resolved, imports);
    return { module: resolved, instance, usedStreaming: false };
  }

  let target = resolved;
  if (typeof target === 'string' || target instanceof URL) {
    if (typeof fetchImpl !== 'function') {
      throw new Error('wasmshake split: fetch is unavailable to load URL source; pass Response, BufferSource, WebAssembly.Module, or options.fetchImpl');
    }
    target = await fetchImpl(target);
  }

  if (isResponseLike(target)) {
    if (target.ok === false) {
      throw new Error(`wasmshake split: failed to fetch secondary Wasm module (HTTP ${target.status ?? 'error'})`);
    }
    if (typeof wasmApi.instantiateStreaming === 'function') {
      if (typeof target.clone === 'function') {
        const fallbackClone = target.clone();
        try {
          const res = await wasmApi.instantiateStreaming(target, imports);
          return { module: res.module, instance: res.instance, usedStreaming: true };
        } catch {
          const bytes = await fallbackClone.arrayBuffer();
          const res = await wasmApi.instantiate(bytes, imports);
          return { module: res.module, instance: res.instance, usedStreaming: false };
        }
      }
      try {
        const res = await wasmApi.instantiateStreaming(target, imports);
        return { module: res.module, instance: res.instance, usedStreaming: true };
      } catch (err) {
        if (!target.bodyUsed) {
          const bytes = await target.arrayBuffer();
          const res = await wasmApi.instantiate(bytes, imports);
          return { module: res.module, instance: res.instance, usedStreaming: false };
        }
        throw err;
      }
    }
    const bytes = await target.arrayBuffer();
    const res = await wasmApi.instantiate(bytes, imports);
    return { module: res.module, instance: res.instance, usedStreaming: false };
  }

  if (isBufferSource(target)) {
    const res = await wasmApi.instantiate(target, imports);
    return { module: res.module, instance: res.instance, usedStreaming: false };
  }

  throw new TypeError('wasmshake split: unsupported secondary Wasm source (expected WebAssembly.Module, BufferSource, Response, or URL)');
}

function wrapPromisingExports(rawExports, wasmApi) {
  const wrapped = Object.create(null);
  for (const [key, val] of Object.entries(rawExports)) {
    wrapped[key] = typeof val === 'function' ? wasmApi.promising(val) : val;
  }
  return wrapped;
}

function delayMs(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

/**
 * Instantiate a WasmShake lazy-split primary module using WebAssembly JSPI
 * (`WebAssembly.Suspending` + `WebAssembly.promising`) so cold trampolines suspend Wasm,
 * asynchronously fetch + `WebAssembly.instantiateStreaming` (with ArrayBuffer & retry fallback)
 * the secondary module, and resume with zero changes to `split.odin` bytecode!
 *
 * When JSPI is unavailable (or `options.forceSync` is true), cleanly falls back to synchronous
 * instantiation if sync bytes/module are available (via `options.syncSecondarySource` or a
 * synchronous `loadSecondaryAsync`), or throws a descriptive error.
 *
 * @param {WebAssembly.Module | BufferSource | Response | string | URL} primarySource
 * @param {() => Promise<WebAssembly.Module | BufferSource | Response | string | URL> | WebAssembly.Module | BufferSource | Response | string | URL} loadSecondaryAsync
 * @param {WebAssembly.Imports} [userImports]
 * @param {{
 *   onColdLoad?: (stack: string | undefined) => void,
 *   forceSync?: boolean,
 *   requireJspi?: boolean,
 *   syncSecondarySource?: BufferSource | WebAssembly.Module | (() => BufferSource | WebAssembly.Module),
 *   retries?: number,
 *   retryDelayMs?: number,
 *   fetchImpl?: typeof fetch,
 *   wasmApi?: typeof WebAssembly
 * }} [options]
 */
export async function instantiateSplitWasmJSPI(
  primarySource,
  loadSecondaryAsync,
  userImports = {},
  options = {},
) {
  const wasmApi = options.wasmApi ?? WebAssembly;
  const fetchImpl = options.fetchImpl ?? globalThis.fetch;
  const jspiAvailable = isJspiSupported(wasmApi);
  const useJspi = jspiAvailable && !options.forceSync;

  if (!useJspi && options.requireJspi) {
    throw new Error(
      'wasmshake split (JSPI): WebAssembly.Suspending and WebAssembly.promising are required when options.requireJspi is true, but JSPI is not supported in this runtime',
    );
  }

  const primaryModule = await compileWasmSourceAsync(primarySource, { fetchImpl, wasmApi });
  const isSplit = isSplitModuleWithApi(primaryModule, wasmApi);

  const hasSyncFallback = options.syncSecondarySource !== undefined;
  const loaderIsAsyncFn =
    typeof loadSecondaryAsync === 'function' && loadSecondaryAsync.constructor?.name === 'AsyncFunction';

  if (!useJspi && isSplit && !hasSyncFallback && loaderIsAsyncFn) {
    throw new Error(
      'wasmshake split (JSPI): WebAssembly JSPI (WebAssembly.Suspending / WebAssembly.promising) is unavailable in this runtime and no synchronous secondary bytes were supplied; provide options.syncSecondarySource or a synchronous loader for fallback',
    );
  }

  let primaryInstance = null;
  let secondaryInstance = null;
  let secondaryLoaded = false;
  let loadCount = 0;
  let retryCount = 0;
  let secondaryCompileMs = 0;
  let usedStreaming = false;
  let inFlightLoad = null;

  const retries = Math.max(0, Number.isFinite(options.retries) ? Math.floor(options.retries) : 0);
  const retryDelayMs = Math.max(0, Number.isFinite(options.retryDelayMs) ? options.retryDelayMs : 25);

  if (useJspi) {
    const loadSecondarySuspended = new wasmApi.Suspending(async () => {
      if (secondaryLoaded) return;
      if (inFlightLoad) return await inFlightLoad;
      options.onColdLoad?.(new Error('wasmshake cold load').stack);
      if (!primaryInstance) {
        throw new Error('wasmshake split (JSPI): secondary load triggered before primary instantiation completed (include start-function callees in trace)');
      }

      inFlightLoad = (async () => {
        const t0 = performance.now();
        let lastErr = null;
        for (let attempt = 0; attempt <= retries; attempt++) {
          try {
            const raw = await loadSecondaryAsync();
            const secImports = { ...userImports, __ws_prim: primaryInstance.exports };
            const res = await instantiateWasmSourceAsync(raw, secImports, { fetchImpl, wasmApi });
            secondaryInstance = res.instance;
            usedStreaming = res.usedStreaming;
            secondaryCompileMs = performance.now() - t0;
            secondaryLoaded = true;
            loadCount += 1;
            return;
          } catch (err) {
            lastErr = err;
            if (attempt < retries) {
              retryCount += 1;
              if (retryDelayMs > 0) await delayMs(retryDelayMs * (attempt + 1));
            }
          }
        }
        throw lastErr;
      })();

      try {
        await inFlightLoad;
      } finally {
        inFlightLoad = null;
      }
    });

    const primImports = isSplit
      ? { ...userImports, __ws_split: { load: loadSecondarySuspended } }
      : userImports;

    primaryInstance = await wasmApi.instantiate(primaryModule, primImports);
    const exports = wrapPromisingExports(primaryInstance.exports, wasmApi);

    return {
      module: primaryModule,
      instance: primaryInstance,
      exports,
      mode: 'jspi',
      getStats() {
        return {
          mode: 'jspi',
          secondaryLoaded,
          loadCount,
          retryCount,
          usedStreaming,
          secondaryCompileMs,
          hasSecondaryInstance: secondaryInstance !== null,
        };
      },
    };
  }

  // Synchronous fallback path when JSPI is unavailable (or options.forceSync is set).
  const loadSecondarySyncFallback = () => {
    if (secondaryLoaded) return;
    options.onColdLoad?.(new Error('wasmshake cold load').stack);
    if (!primaryInstance) {
      throw new Error('wasmshake split (sync fallback): secondary load triggered before primary instantiation completed (include start-function callees in trace)');
    }
    const t0 = performance.now();
    const raw = hasSyncFallback
      ? (typeof options.syncSecondarySource === 'function' ? options.syncSecondarySource() : options.syncSecondarySource)
      : loadSecondaryAsync();

    if (
      raw === null ||
      raw === undefined ||
      typeof raw.then === 'function' ||
      typeof raw === 'string' ||
      raw instanceof URL ||
      isResponseLike(raw)
    ) {
      throw new Error(
        'wasmshake split (JSPI): WebAssembly JSPI is unavailable and secondary loader did not return synchronous BufferSource or WebAssembly.Module bytes; supply options.syncSecondarySource for sync fallback',
      );
    }

    const secMod = raw instanceof wasmApi.Module ? raw : new wasmApi.Module(raw);
    const secImports = { ...userImports, __ws_prim: primaryInstance.exports };
    secondaryInstance = new wasmApi.Instance(secMod, secImports);
    secondaryCompileMs = performance.now() - t0;
    secondaryLoaded = true;
    loadCount += 1;
  };

  const primImports = isSplit
    ? { ...userImports, __ws_split: { load: loadSecondarySyncFallback } }
    : userImports;

  primaryInstance = await wasmApi.instantiate(primaryModule, primImports);

  return {
    module: primaryModule,
    instance: primaryInstance,
    exports: primaryInstance.exports,
    mode: 'sync',
    getStats() {
      return {
        mode: 'sync',
        secondaryLoaded,
        loadCount,
        retryCount,
        usedStreaming: false,
        secondaryCompileMs,
        hasSecondaryInstance: secondaryInstance !== null,
      };
    },
  };
}

async function resolveEsmWasmModule(moduleOrUrl, { importModule = null, wasmApi = WebAssembly } = {}) {
  let target = await moduleOrUrl;
  if (typeof target === 'string' || target instanceof URL) {
    const spec = String(target);
    const modNs = importModule ? await importModule(spec) : await import(spec);
    target = modNs && typeof modNs === 'object' && 'default' in modNs ? modNs.default : modNs;
  } else if (target && typeof target === 'object' && 'default' in target) {
    target = target.default;
  }
  if (
    target instanceof wasmApi.Module ||
    (typeof WebAssembly !== 'undefined' && target instanceof WebAssembly.Module)
  ) {
    return target;
  }
  throw new TypeError(
    'wasmshake split (ESM): expected a precompiled WebAssembly.Module or ESM module URL exporting a default WebAssembly.Module (e.g. via `unwasm({ esmImport: true })`); runtime compilation from raw bytes is intentionally disabled in ESM mode',
  );
}

/**
 * Instantiate a split Wasm pair via the `unjs/unwasm` `esmImport` pattern
 * (`await import(url).then(r => r.default || r)` or precompiled `WebAssembly.Module`),
 * NEVER calling `new WebAssembly.Module()` or `WebAssembly.compile()`.
 * Works across Cloudflare Workers, Vercel Edge, Fastly, Deno, Bun, and Node.
 *
 * @param {WebAssembly.Module | { default: WebAssembly.Module } | string | URL | Promise<any>} primaryModuleOrUrl
 * @param {WebAssembly.Module | { default: WebAssembly.Module } | string | URL | (() => any)} loadSecondaryModuleOrUrl
 * @param {WebAssembly.Imports} [userImports]
 * @param {{
 *   onColdLoad?: (stack: string | undefined) => void,
 *   importModule?: (specifier: string) => Promise<any>,
 *   useJspi?: boolean,
 *   preloadSecondary?: boolean,
 *   wasmApi?: typeof WebAssembly
 * }} [options]
 */
export async function instantiateSplitWasmESM(
  primaryModuleOrUrl,
  loadSecondaryModuleOrUrl,
  userImports = {},
  options = {},
) {
  const wasmApi = options.wasmApi ?? WebAssembly;
  const importModule = options.importModule ?? null;
  const primaryModule = await resolveEsmWasmModule(primaryModuleOrUrl, { importModule, wasmApi });
  const isSplit = isSplitModuleWithApi(primaryModule, wasmApi);

  const secondaryIsFn = typeof loadSecondaryModuleOrUrl === 'function';
  const secondaryIsAsyncFn = secondaryIsFn && loadSecondaryModuleOrUrl.constructor?.name === 'AsyncFunction';
  const canUseJspi = options.useJspi !== false && isJspiSupported(wasmApi);
  const useJspiForSecondary =
    isSplit &&
    canUseJspi &&
    (options.useJspi === true || secondaryIsAsyncFn || (!options.preloadSecondary && (typeof loadSecondaryModuleOrUrl === 'string' || loadSecondaryModuleOrUrl instanceof URL)));

  let primaryInstance = null;
  let secondaryInstance = null;
  let secondaryLoaded = false;
  let loadCount = 0;
  let secondaryInstantiateMs = 0;
  let inFlightLoad = null;

  if (useJspiForSecondary) {
    const loadSecondarySuspended = new wasmApi.Suspending(async () => {
      if (secondaryLoaded) return;
      if (inFlightLoad) return await inFlightLoad;
      options.onColdLoad?.(new Error('wasmshake cold load').stack);
      if (!primaryInstance) {
        throw new Error('wasmshake split (ESM/JSPI): secondary load triggered before primary instantiation completed');
      }
      inFlightLoad = (async () => {
        const t0 = performance.now();
        const raw = secondaryIsFn ? await loadSecondaryModuleOrUrl() : loadSecondaryModuleOrUrl;
        const secMod = await resolveEsmWasmModule(raw, { importModule, wasmApi });
        const secImports = { ...userImports, __ws_prim: primaryInstance.exports };
        secondaryInstance = await wasmApi.instantiate(secMod, secImports);
        secondaryInstantiateMs = performance.now() - t0;
        secondaryLoaded = true;
        loadCount += 1;
      })();
      try {
        await inFlightLoad;
      } finally {
        inFlightLoad = null;
      }
    });

    const primImports = { ...userImports, __ws_split: { load: loadSecondarySuspended } };
    primaryInstance = await wasmApi.instantiate(primaryModule, primImports);
    const exports = wrapPromisingExports(primaryInstance.exports, wasmApi);

    return {
      module: primaryModule,
      instance: primaryInstance,
      exports,
      mode: 'esm-jspi',
      getStats() {
        return {
          mode: 'esm-jspi',
          secondaryLoaded,
          loadCount,
          secondaryInstantiateMs,
          hasSecondaryInstance: secondaryInstance !== null,
        };
      },
    };
  }

  // Non-JSPI ESM mode (Cloudflare Workers / workerd / Fastly / Vercel Edge / sync precompiled modules):
  // If secondary is a URL/module or preloadSecondary is enabled, resolve the CompiledWasm module via ESM import
  // up front and lazily instantiate it synchronously on the first cold call (zero `new WebAssembly.Module()`!).
  let preloadedSecondaryModule = null;
  if (isSplit) {
    if (!secondaryIsFn) {
      preloadedSecondaryModule = await resolveEsmWasmModule(loadSecondaryModuleOrUrl, { importModule, wasmApi });
    } else if (options.preloadSecondary || secondaryIsAsyncFn) {
      preloadedSecondaryModule = await resolveEsmWasmModule(loadSecondaryModuleOrUrl(), { importModule, wasmApi });
    }
  }

  const loadSecondaryEsmSync = () => {
    if (secondaryLoaded) return;
    options.onColdLoad?.(new Error('wasmshake cold load').stack);
    if (!primaryInstance) {
      throw new Error('wasmshake split (ESM): secondary load triggered before primary instantiation completed');
    }
    const t0 = performance.now();
    let secMod = preloadedSecondaryModule;
    if (!secMod) {
      let raw = loadSecondaryModuleOrUrl();
      if (raw && typeof raw === 'object' && 'default' in raw) raw = raw.default;
      if (
        !(raw instanceof wasmApi.Module) &&
        !(typeof WebAssembly !== 'undefined' && raw instanceof WebAssembly.Module)
      ) {
        throw new Error(
          'wasmshake split (ESM): synchronous secondary loader must return a precompiled WebAssembly.Module when JSPI is not active (or pass options.preloadSecondary: true)',
        );
      }
      secMod = raw;
    }
    const secImports = { ...userImports, __ws_prim: primaryInstance.exports };
    secondaryInstance = new wasmApi.Instance(secMod, secImports);
    secondaryInstantiateMs = performance.now() - t0;
    secondaryLoaded = true;
    loadCount += 1;
  };

  const primImports = isSplit
    ? { ...userImports, __ws_split: { load: loadSecondaryEsmSync } }
    : userImports;

  primaryInstance = await wasmApi.instantiate(primaryModule, primImports);

  return {
    module: primaryModule,
    instance: primaryInstance,
    exports: primaryInstance.exports,
    mode: 'esm-sync',
    getStats() {
      return {
        mode: 'esm-sync',
        secondaryLoaded,
        loadCount,
        secondaryInstantiateMs,
        hasSecondaryInstance: secondaryInstance !== null,
      };
    },
  };
}

/**
 * TAGE-inspired geometric-history-length Markov chunk prefetcher (`order 1, 2, 3`).
 * Maps chunk transition histories to successor frequency counts, predicts from the
 * deepest hitting table meeting `minConfidence`, and falls back to static `prefetchHints`
 * when online tables are cold. Bounded by `maxInFlight` concurrency and optional idle scheduling.
 *
 * @param {Record<string, string[]> | Map<string, string[]> | null | undefined} staticPrefetchHints
 * @param {(chunkName: string) => Promise<void> | void} prefetchFn
 * @param {{
 *   orders?: number[],
 *   minConfidence?: number,
 *   minHits?: number,
 *   maxInFlight?: number,
 *   topK?: number,
 *   idle?: boolean,
 *   autoPrefetch?: boolean,
 *   shouldPrefetch?: (chunkName: string) => boolean,
 *   storage?: { getItem: (key: string) => string | null, setItem: (key: string, val: string) => void },
 *   storageKey?: string
 * }} [options]
 */
export function createMarkovPrefetcher(staticPrefetchHints, prefetchFn, options = {}) {
  const rawOrders = Array.isArray(options.orders) && options.orders.length > 0 ? options.orders : [1, 2, 3];
  const orders = [...new Set(rawOrders.map((n) => Math.max(1, Math.floor(n))))].sort((a, b) => a - b);
  const ordersDesc = [...orders].reverse();
  const maxOrder = orders[orders.length - 1];
  const minConfidence = options.minConfidence ?? 0.5;
  const minHits = Math.max(1, options.minHits ?? 1);
  const maxInFlight = Math.max(1, options.maxInFlight ?? 1);
  const topK = Math.max(1, options.topK ?? 1);
  const idle = Boolean(options.idle);
  const autoPrefetch = options.autoPrefetch !== false;
  const shouldPrefetch = typeof options.shouldPrefetch === 'function' ? options.shouldPrefetch : () => true;
  const storage = options.storage ?? null;
  const storageKey = options.storageKey ?? 'wasmshake:markov-prefetch:v1';

  const staticHints = new Map();
  if (staticPrefetchHints instanceof Map) {
    for (const [k, v] of staticPrefetchHints.entries()) {
      if (Array.isArray(v)) staticHints.set(k, [...v]);
    }
  } else if (staticPrefetchHints && typeof staticPrefetchHints === 'object') {
    for (const [k, v] of Object.entries(staticPrefetchHints)) {
      if (Array.isArray(v)) staticHints.set(k, [...v]);
    }
  }

  /** @type {Map<number, Map<string, Map<string, number>>>} */
  const tables = new Map();
  for (const ord of orders) {
    tables.set(ord, new Map());
  }

  const history = [];
  const inFlight = new Set();
  const hitsByOrder = Object.fromEntries(orders.map((o) => [o, 0]));
  let staticFallbacks = 0;
  let dispatches = 0;

  function loadFromStorage() {
    if (!storage || typeof storage.getItem !== 'function') return;
    try {
      const raw = storage.getItem(storageKey);
      if (!raw) return;
      importState(JSON.parse(raw));
    } catch {
      // Ignore corrupt persisted state.
    }
  }

  function saveToStorage() {
    if (!storage || typeof storage.setItem !== 'function') return;
    try {
      storage.setItem(storageKey, JSON.stringify(exportState()));
    } catch {
      // Ignore storage quota errors.
    }
  }

  function exportState() {
    const serializedTables = {};
    for (const ord of orders) {
      const t = tables.get(ord);
      const entries = {};
      for (const [histKey, succMap] of t.entries()) {
        entries[histKey] = Object.fromEntries(succMap.entries());
      }
      serializedTables[ord] = entries;
    }
    return { orders, tables: serializedTables };
  }

  function importState(snapshot) {
    if (!snapshot || typeof snapshot !== 'object' || !snapshot.tables) return;
    for (const ord of orders) {
      const src = snapshot.tables[ord];
      if (!src || typeof src !== 'object') continue;
      const t = tables.get(ord);
      for (const [histKey, succObj] of Object.entries(src)) {
        if (!succObj || typeof succObj !== 'object') continue;
        let succMap = t.get(histKey);
        if (!succMap) {
          succMap = new Map();
          t.set(histKey, succMap);
        }
        for (const [succ, count] of Object.entries(succObj)) {
          if (typeof count === 'number' && count > 0) {
            succMap.set(succ, (succMap.get(succ) || 0) + count);
          }
        }
      }
    }
  }

  loadFromStorage();

  function predict(predictOpts = {}) {
    const exclude = predictOpts.exclude ? new Set(predictOpts.exclude) : null;
    const limit = predictOpts.limit ?? topK;
    const current = history.length > 0 ? history[history.length - 1] : null;

    // TAGE deepest-hitting geometric history lookup.
    for (const ord of ordersDesc) {
      if (history.length < ord) continue;
      const key = history.slice(-ord).join('\0');
      const succMap = tables.get(ord).get(key);
      if (!succMap || succMap.size === 0) continue;

      let total = 0;
      const entries = [];
      for (const [succ, count] of succMap.entries()) {
        if (exclude && exclude.has(succ)) continue;
        total += count;
        entries.push([succ, count]);
      }
      if (total < minHits || entries.length === 0) continue;

      entries.sort((a, b) => (b[1] - a[1]) || (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0));
      const topConfidence = entries[0][1] / total;
      if (topConfidence >= minConfidence) {
        return entries.slice(0, limit).map(([chunk, count]) => ({
          chunk,
          order: ord,
          count,
          total,
          confidence: count / total,
          source: 'markov',
        }));
      }
    }

    // Fallback to static `manifest.prefetchHints` when all online tables are cold or low-confidence.
    if (current !== null) {
      const hints = staticHints.get(current);
      if (hints && hints.length > 0) {
        const filtered = exclude ? hints.filter((h) => !exclude.has(h)) : hints;
        return filtered.slice(0, limit).map((chunk, idx) => ({
          chunk,
          order: 0,
          count: 0,
          total: 0,
          confidence: 1 / (idx + 1),
          source: 'static',
        }));
      }
    }

    return [];
  }

  function dispatchPrefetch(chunkName) {
    if (typeof prefetchFn !== 'function') return false;
    if (inFlight.size >= maxInFlight) return false;
    if (inFlight.has(chunkName)) return false;
    if (!shouldPrefetch(chunkName)) return false;

    inFlight.add(chunkName);
    dispatches += 1;

    const run = () => {
      let res;
      try {
        res = prefetchFn(chunkName);
      } catch {
        inFlight.delete(chunkName);
        return;
      }
      Promise.resolve(res)
        .catch(() => {})
        .finally(() => {
          inFlight.delete(chunkName);
        });
    };

    if (idle) {
      if (typeof globalThis.requestIdleCallback === 'function') {
        globalThis.requestIdleCallback(() => run());
      } else {
        setTimeout(run, 0);
      }
    } else {
      run();
    }
    return true;
  }

  function record(chunkName) {
    // 1. Update every geometric history table with the observed transition history -> chunkName.
    for (const ord of orders) {
      if (history.length < ord) continue;
      const key = history.slice(-ord).join('\0');
      const table = tables.get(ord);
      let succMap = table.get(key);
      if (!succMap) {
        succMap = new Map();
        table.set(key, succMap);
      }
      succMap.set(chunkName, (succMap.get(chunkName) || 0) + 1);
    }

    // 2. Append to rolling history window.
    history.push(chunkName);
    if (history.length > maxOrder) {
      history.splice(0, history.length - maxOrder);
    }

    saveToStorage();

    // 3. Predict next chunk(s) and trigger bounded prefetch.
    const predictions = predict({ limit: topK });
    if (predictions.length > 0) {
      const top = predictions[0];
      if (top.source === 'markov') {
        hitsByOrder[top.order] = (hitsByOrder[top.order] || 0) + 1;
      } else {
        staticFallbacks += 1;
      }
      if (autoPrefetch) {
        for (const p of predictions) {
          if (inFlight.size >= maxInFlight) break;
          if (p.chunk === chunkName) continue;
          dispatchPrefetch(p.chunk);
        }
      }
    }

    return predictions;
  }

  function reset() {
    history.length = 0;
    for (const ord of orders) {
      tables.get(ord).clear();
      hitsByOrder[ord] = 0;
    }
    staticFallbacks = 0;
    dispatches = 0;
  }

  return {
    record,
    onChunkLoaded: record,
    predict,
    dispatchPrefetch,
    getInFlightCount() {
      return inFlight.size;
    },
    getInFlight() {
      return [...inFlight];
    },
    getHistory() {
      return [...history];
    },
    exportState,
    importState,
    reset,
    getStats() {
      const tableSizes = {};
      for (const ord of orders) tableSizes[ord] = tables.get(ord).size;
      return {
        orders: [...orders],
        history: [...history],
        inFlightCount: inFlight.size,
        inFlight: [...inFlight],
        maxInFlight,
        dispatches,
        hitsByOrder: { ...hitsByOrder },
        staticFallbacks,
        tableSizes,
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
 * @param {{ prefetcher?: boolean | Record<string, any> }} [options]
 */
export function instantiateMultiSplitWasmSync(primarySource, manifest, loadChunkBytes, baseImports = {}, options = {}) {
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
  const loadedNamesSet = new Set();
  const chunkInstances = new Map();
  const prefetchedModules = new Map();
  let totalCompileMs = 0;

  const prefetchChunk = async (chunkName) => {
    const meta = chunksByName.get(chunkName);
    if (!meta || loadedIds.has(meta.id) || prefetchedModules.has(meta.name)) return;
    const raw = await Promise.resolve(loadChunkBytes(meta));
    const mod = raw instanceof WebAssembly.Module ? raw : await WebAssembly.compile(raw);
    prefetchedModules.set(meta.name, mod);
  };

  let markovPrefetcher = null;
  if (options && options.prefetcher) {
    if (typeof options.prefetcher === 'object' && typeof options.prefetcher.record === 'function') {
      markovPrefetcher = options.prefetcher;
    } else {
      const prefOpts = typeof options.prefetcher === 'object' ? options.prefetcher : {};
      markovPrefetcher = createMarkovPrefetcher(manifest.prefetchHints, prefetchChunk, {
        ...prefOpts,
        shouldPrefetch: (name) =>
          !loadedNamesSet.has(name) &&
          !prefetchedModules.has(name) &&
          (typeof prefOpts.shouldPrefetch === 'function' ? prefOpts.shouldPrefetch(name) : true),
      });
    }
  }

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
    loadedNamesSet.add(meta.name);
    chunkInstances.set(meta.name, inst);
    markovPrefetcher?.record(meta.name);
  };

  const primImports = isSplitPrimaryModule(primaryModule)
    ? { ...baseImports, __ws_split: { load: loadChunkById } }
    : baseImports;

  primaryInstance = new WebAssembly.Instance(primaryModule, primImports);

  return {
    module: primaryModule,
    instance: primaryInstance,
    exports: primaryInstance.exports,
    loadedChunks() {
      return [...loadedNames];
    },
    prefetchChunk,
    prefetcher: markovPrefetcher,
    getStats() {
      return {
        loadedChunks: [...loadedNames],
        loadCount: loadedNames.length,
        totalCompileMs,
        prefetchedChunks: [...prefetchedModules.keys()],
        ...(markovPrefetcher ? { prefetcher: markovPrefetcher.getStats() } : {}),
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
 * @param {{ prefetcher?: boolean | Record<string, any> }} [options]
 */
export async function instantiateMultiSplitWasm(primarySource, manifest, loadChunkBytes, baseImports = {}, options = {}) {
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
  const loadedNamesSet = new Set();
  const chunkInstances = new Map();
  const prefetchedModules = new Map();
  let totalCompileMs = 0;

  const prefetchChunk = async (chunkName) => {
    const meta = chunksByName.get(chunkName);
    if (!meta || loadedIds.has(meta.id) || prefetchedModules.has(meta.name)) return;
    const raw = await Promise.resolve(loadChunkBytes(meta));
    const mod = raw instanceof WebAssembly.Module ? raw : await WebAssembly.compile(raw);
    prefetchedModules.set(meta.name, mod);
  };

  let markovPrefetcher = null;
  if (options && options.prefetcher) {
    if (typeof options.prefetcher === 'object' && typeof options.prefetcher.record === 'function') {
      markovPrefetcher = options.prefetcher;
    } else {
      const prefOpts = typeof options.prefetcher === 'object' ? options.prefetcher : {};
      markovPrefetcher = createMarkovPrefetcher(manifest.prefetchHints, prefetchChunk, {
        ...prefOpts,
        shouldPrefetch: (name) =>
          !loadedNamesSet.has(name) &&
          !prefetchedModules.has(name) &&
          (typeof prefOpts.shouldPrefetch === 'function' ? prefOpts.shouldPrefetch(name) : true),
      });
    }
  }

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
    loadedNamesSet.add(meta.name);
    chunkInstances.set(meta.name, inst);
    markovPrefetcher?.record(meta.name);
  };

  const primImports = isSplitPrimaryModule(primaryModule)
    ? { ...baseImports, __ws_split: { load: loadChunkById } }
    : baseImports;

  primaryInstance = await WebAssembly.instantiate(primaryModule, primImports);

  return {
    module: primaryModule,
    instance: primaryInstance,
    exports: primaryInstance.exports,
    loadedChunks() {
      return [...loadedNames];
    },
    prefetchChunk,
    prefetcher: markovPrefetcher,
    getStats() {
      return {
        loadedChunks: [...loadedNames],
        loadCount: loadedNames.length,
        totalCompileMs,
        prefetchedChunks: [...prefetchedModules.keys()],
        ...(markovPrefetcher ? { prefetcher: markovPrefetcher.getStats() } : {}),
      };
    },
  };
}
