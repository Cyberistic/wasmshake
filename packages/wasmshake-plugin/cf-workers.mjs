// Drop-In Cloudflare Workers Zero-`WebAssembly.Module()` Trampoline Runtime & Emscripten Auto-Patcher
// Exported as `wasmshake-plugin/cf-workers` (WasmShake v0.10.0).
//
// Solves the `dot-do/pglite` Cloudflare Workers blocker ("WebAssembly.Module(): Wasm code generation
// disallowed by embedder") with ZERO C/C++ source forks:
//   - `createCfTrampolineRuntime(manifest)` binds pre-compiled Wasm trampoline slots (`__ws_cb.invoke_<sig>`)
//     so `addFunction(fn, sig)` / `removeFunction(slot)` work with ZERO runtime Wasm codegen.
//   - `patchEmscriptenForWorkers(jsSource)` rewrites unmodified Emscripten JS glue (`addFunction`,
//     `removeFunction`, `convertJsFunctionToWasm`, `WebAssembly.instantiate(bytes, imports)`) to
//     delegate to `Module.__wsAddFunction` / `Module.__wsRemoveFunction` and static `Module.wasmModule`.

/**
 * Normalize either a full `edge-manifest.json` object, a `trampolines` sub-object,
 * or a direct `{ [sig]: { baseSlot, count } }` map into a canonical `{ [sig]: { baseSlot, count } }` map.
 */
function normalizeSigMap(manifest) {
  if (!manifest || typeof manifest !== 'object') {
    throw new TypeError('createCfTrampolineRuntime requires a trampoline manifest object');
  }
  const inner = manifest.trampolines && typeof manifest.trampolines === 'object'
    ? manifest.trampolines
    : manifest;
  const sigs = inner.sigs && typeof inner.sigs === 'object' ? inner.sigs : inner;
  const out = Object.create(null);
  for (const [sig, range] of Object.entries(sigs)) {
    if (
      range &&
      typeof range === 'object' &&
      typeof range.baseSlot === 'number' &&
      typeof range.count === 'number' &&
      Number.isInteger(range.baseSlot) &&
      Number.isInteger(range.count) &&
      range.count > 0
    ) {
      out[sig] = { baseSlot: range.baseSlot, count: range.count };
    }
  }
  if (Object.keys(out).length === 0) {
    throw new Error('Trampoline manifest contains no valid signature slot ranges');
  }
  return out;
}

/**
 * Create a Cloudflare Workers callback trampoline runtime bound to a `wasmshake --cf-trampolines`
 * / `wasmshake edge` trampoline manifest.
 *
 * ZERO `WebAssembly.Module()` / `WebAssembly.compile()` / `eval` / `new Function` calls!
 */
export function createCfTrampolineRuntime(manifest) {
  const sigMap = normalizeSigMap(manifest);
  const slotFns = new Map();
  const slotSig = new Map();
  const freeBySig = new Map();
  const wsCb = Object.create(null);

  for (const [sig, { baseSlot, count }] of Object.entries(sigMap)) {
    // Push in descending order so pop() hands out baseSlot, baseSlot+1, ...
    const free = [];
    for (let i = count - 1; i >= 0; i--) {
      free.push(baseSlot + i);
    }
    freeBySig.set(sig, free);

    wsCb[`invoke_${sig}`] = function wsCbInvoke(slot, ...args) {
      const fn = slotFns.get(slot);
      if (fn === undefined) {
        throw new Error(`WasmShake CF trampoline slot ${slot} (sig '${sig}') is not registered`);
      }
      return fn(...args);
    };
  }

  function addFunction(fn, sig) {
    if (typeof fn !== 'function') {
      throw new TypeError('addFunction(fn, sig): fn must be a function');
    }
    if (typeof sig !== 'string' || sig.length === 0) {
      throw new TypeError('addFunction(fn, sig): sig must be a non-empty Emscripten signature string');
    }
    const free = freeBySig.get(sig);
    if (!free) {
      throw new Error(
        `WasmShake CF trampoline pool has no signature '${sig}'. Re-run with --cf-trampolines=${sig}:4,...`,
      );
    }
    if (free.length === 0) {
      throw new Error(
        `WasmShake CF trampoline pool exhausted for signature '${sig}' (all ${sigMap[sig].count} slots active). Re-run with a larger count.`,
      );
    }
    const slot = free.pop();
    slotFns.set(slot, fn);
    slotSig.set(slot, sig);
    return slot;
  }

  function removeFunction(slot) {
    const sig = slotSig.get(slot);
    if (sig === undefined) return;
    slotFns.delete(slot);
    slotSig.delete(slot);
    const free = freeBySig.get(sig);
    if (free) free.push(slot);
  }

  function activeSlots() {
    return [...slotFns.keys()].sort((a, b) => a - b);
  }

  return {
    imports: { __ws_cb: wsCb },
    addFunction,
    removeFunction,
    activeSlots,
  };
}

/**
 * Patch unmodified Emscripten JS glue for Cloudflare Workers (`workerd`) compatibility:
 *   1. Rewrites `addFunction` / `removeFunction` to delegate to `Module.__wsAddFunction` / `Module.__wsRemoveFunction`.
 *   2. Neutralizes `convertJsFunctionToWasm` (eliminating runtime `new WebAssembly.Module(...)` synthesis).
 *   3. Rewrites `WebAssembly.instantiate(binary, imports)` to accept pre-compiled `Module.wasmModule`.
 *   4. Guards `WebAssembly.instantiateStreaming` so static `Module.wasmModule` is preferred in Workers.
 */
export function patchEmscriptenForWorkers(jsSource) {
  if (typeof jsSource !== 'string') {
    throw new TypeError('patchEmscriptenForWorkers(jsSource) expects a string');
  }

  let out = jsSource;

  // 1. Inject delegation at the top of `addFunction(func, sig)` (classic function or arrow/var form).
  out = out.replace(
    /\bfunction\s+addFunction\s*\(\s*([A-Za-z_$][\w$]*)\s*,\s*([A-Za-z_$][\w$]*)\s*\)\s*\{/g,
    'function addFunction($1,$2){if(typeof Module!=="undefined"&&Module.__wsAddFunction)return Module.__wsAddFunction($1,$2);',
  );
  out = out.replace(
    /\b(var|let|const)\s+addFunction\s*=\s*\(\s*([A-Za-z_$][\w$]*)\s*,\s*([A-Za-z_$][\w$]*)\s*\)\s*=>\s*\{/g,
    '$1 addFunction=($2,$3)=>{if(typeof Module!=="undefined"&&Module.__wsAddFunction)return Module.__wsAddFunction($2,$3);',
  );

  // 2. Inject delegation at the top of `removeFunction(index)`.
  out = out.replace(
    /\bfunction\s+removeFunction\s*\(\s*([A-Za-z_$][\w$]*)\s*\)\s*\{/g,
    'function removeFunction($1){if(typeof Module!=="undefined"&&Module.__wsRemoveFunction)return Module.__wsRemoveFunction($1);',
  );
  out = out.replace(
    /\b(var|let|const)\s+removeFunction\s*=\s*\(\s*([A-Za-z_$][\w$]*)\s*\)\s*=>\s*\{/g,
    '$1 removeFunction=($2)=>{if(typeof Module!=="undefined"&&Module.__wsRemoveFunction)return Module.__wsRemoveFunction($2);',
  );

  // 3. Guard `convertJsFunctionToWasm(func, sig)` so it never calls `new WebAssembly.Module(...)` at runtime.
  out = out.replace(
    /\bfunction\s+convertJsFunctionToWasm\s*\(\s*([A-Za-z_$][\w$]*)\s*,\s*([A-Za-z_$][\w$]*)\s*\)\s*\{/g,
    'function convertJsFunctionToWasm($1,$2){if(typeof Module!=="undefined"&&Module.__wsAddFunction){var __wsIdx=Module.__wsAddFunction($1,$2);return typeof wasmTable!=="undefined"&&wasmTable?wasmTable.get(__wsIdx):__wsIdx;}',
  );
  out = out.replace(
    /\bnew\s+WebAssembly\.Module\s*\(/g,
    '((function(){throw new Error("Dynamic WebAssembly.Module() disabled by wasmshake cf-workers patch; wire Module.__wsAddFunction")})())(',
  );

  // 4. Rewrite `WebAssembly.instantiate(binary, imports)` -> use pre-compiled `Module.wasmModule` when provided,
  //    preserving the `{ instance, module }` return contract of `WebAssembly.instantiate(BufferSource, imports)`
  //    that Emscripten's `receiveInstantiationResult` expects!
  out = out.replace(
    /\bWebAssembly\.instantiate\s*\(\s*([^,()]+?)\s*,\s*([^)]+?)\s*\)/g,
    '((typeof Module!=="undefined"&&Module.wasmModule)?WebAssembly.instantiate(Module.wasmModule,$2).then(function(__i){return{instance:__i,module:Module.wasmModule};}):WebAssembly.instantiate($1,$2))',
  );

  // 5. Disable `WebAssembly.instantiateStreaming` when `Module.wasmModule` is present so workerd uses static module.
  out = out.replace(
    /\btypeof\s+WebAssembly\.instantiateStreaming\s*===?\s*["']function["']/g,
    '(typeof Module==="undefined"||!Module.wasmModule)&&typeof WebAssembly.instantiateStreaming==="function"',
  );

  // 6. In Cloudflare Workers (`workerd`), `import.meta.url` is `undefined`, causing
  //    Emscripten's `new URL("foo.wasm", import.meta.url)` to throw `TypeError: Invalid URL`.
  out = out.replace(/\bimport\.meta\.url\b/g, '"https://localhost/"');

  return out;
}
