# Plan 004: Add JSPI async lazy splitting, post-`unjs/unwasm` auto-discovery, `@wasmshake/nitro`, universal `esmImport` loader, and bidirectional JS↔Wasm fixed-point DCE

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 633b57f..HEAD -- packages/wasmshake-plugin/split-runtime.mjs packages/wasmshake-plugin/vite.mjs packages/wasmshake-plugin/ast-extract.mjs packages/wasmshake-plugin/index.mjs packages/wasmshake-plugin/content-mapper.mjs packages/wasmshake-plugin/index.d.ts packages/wasmshake-plugin/split-runtime.d.mts packages/wasmshake-plugin/package.json packages/wasmshake-plugin/jspi-and-dce.test.mjs packages/nitro/ src/wasm/js_extract.odin src/main.odin tests/wasmshake_test.odin`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition.

## Status

- **Priority**: P1
- **Effort**: L
- **Risk**: MED
- **Depends on**: none
- **Category**: dx | perf | direction
- **Planned at**: commit `633b57f`, 2026-12-23

## Why this matters

Today `wasmshake`'s runtime splitting blocks the main thread on first cold call (`new WebAssembly.Module()` inside synchronous `__ws_split.load`), `vite.mjs` requires a manual `wasmPath` and mutates `item.code` inside `generateBundle` after chunk hashes are computed, there is no zero-config integration for Nitro/Nuxt/Vinxi/TanStack Start (`unjs/unwasm`), JS↔Wasm import stub stripping runs only a single pass instead of a fixed-point loop, and `src/wasm/js_extract.odin` still ships hardcoded `TINYQUERY_WRAPPER_RULES`. Shipping WebAssembly JSPI async-on-demand splitting (Phase 4 standard, Chrome 137 / Firefox 153 / Node 24), post-`unwasm` auto-asset swapping, `@wasmshake/nitro`, a universal `esmImport` loader across Cloudflare/Vercel/Fastly/Deno/Bun/Node, and bidirectional JS↔Wasm fixed-point DCE makes `wasmshake` drop-in across the modern JS ecosystem.

## Current state

- `packages/wasmshake-plugin/split-runtime.mjs` — `instantiateSplitWasm` (lines 194–245) and `instantiateMultiSplitWasm` (lines 334–409) instantiate `secondary.wasm` synchronously inside `loadSecondary` / `loadChunkById`, blocking the main thread on compilation and requiring pre-fetched `BufferSource` bytes.
- `packages/wasmshake-plugin/vite.mjs` — `wasmshakeVitePlugin` (lines 19–139): returns early if `!wasmPath` (line 50), never discovers `.wasm` assets already emitted into `bundle` by `unjs/unwasm`, mutates `item.code` inside `generateBundle` (lines 93–101) *after* Rollup/Vite chunk hashes are finalized, and emits a fixed `assetName`.
- `packages/wasmshake-plugin/index.mjs` — `stripDeadWasmImportStubs` (lines 748–815) strips matching `{ [mod]: { [name]: fn } }` properties once without re-running JS DCE or iterating to a fixed point.
- `packages/wasmshake-plugin/ast-extract.mjs` — `extractWasmExportsFromAst` (lines 158–1197) parses ES modules via Acorn / Rollup's `this.parse`, but does not recognize TC39 Source Phase Imports (`import source mod from './x.wasm'`) or emit/consume Binaryen `wasm-metadce` JSON graphs.
- `packages/wasmshake-plugin/content-mapper.mjs` — `wasmVirtualModule` (lines 21–38) emits named exports for `import { fn } from './x.wasm'`, not yet handling `import source` default `WebAssembly.Module` typing.
- `src/wasm/js_extract.odin` — contains hardcoded `TINYQUERY_WRAPPER_RULES` (lines 30–55) used by CLI `--from-js`.

Key excerpts from live files:

```javascript
// packages/wasmshake-plugin/vite.mjs:49-53
    generateBundle(_outputOptions, bundle) {
      if (isServe || !wasmPath) return;

      const origWasmBytes = readFileSync(wasmPath);
      const knownExports = new Set(getWasmModuleExports(origWasmBytes));
```

```javascript
// packages/wasmshake-plugin/vite.mjs:93-107
      let strippedStubs = 0;
      if (stripDeadImportStubs && result.prunedImports.length > 0) {
        for (const item of Object.values(bundle)) {
          if (item.type !== 'chunk') continue;
          const s = stripDeadWasmImportStubs(item.code, result.prunedImports, parseFn);
          item.code = s.code;
          strippedStubs += s.strippedCount;
        }
      }

      this.emitFile({
        type: 'asset',
        fileName: assetName,
        source: result.bytes,
      });
```

```odin
// src/wasm/js_extract.odin:29-33
@(rodata)
TINYQUERY_WRAPPER_RULES := [?]Wrapper_Rule{
	{"ping",               {"tq_ping"}},
	{"features",           {"tq_features"}},
	{"transpile",          {"tq_transpile", "tq_input_ptr", "tq_alloc_input"}},
```

Architectural & compatibility constraints:
- **Zero changes to `split.odin` bytecode for JSPI**: `new WebAssembly.Suspending(async (chunkId) => ...)` wraps the existing `__ws_split.load` import directly, and `WebAssembly.promising(fn)` wraps exported functions on the JS boundary. Keep synchronous `instantiateSplitWasmSync` / sync fallback intact for runtimes without JSPI (`typeof WebAssembly.Suspending !== 'function'`, e.g., Safari / Cloudflare `workerd`).
- **Composition order with `unjs/unwasm`**: `unwasm` runs at `transform` (`order: 'pre'`) and emits `.wasm` assets (`esmImport: true`) into the Rollup/Rolldown bundle; `wasmshake` runs post-DCE in `generateBundle` (swapping asset `.source` in place without breaking `unwasm`'s `renderChunk` import specifiers!).

## Commands you will need

| Purpose | Command | Expected on success |
|---|---|---|
| Build CLI (`-vet`) | `make build` | exit 0 |
| Odin unit tests (`-vet`) | `make test` | exit 0 |
| Plugin dependency install | `(cd packages/wasmshake-plugin && npm ci)` | exit 0 |
| JS unit tests | `node --test packages/wasmshake-plugin/*.test.mjs packages/nitro/*.test.mjs` | exit 0 |
| Existing v0.9 ecosystem suite | `node scripts/verify_v09_ecosystem.mjs` | exit 0 |

## Scope

**In scope**:
- `packages/wasmshake-plugin/split-runtime.mjs` + `packages/wasmshake-plugin/split-runtime.d.mts` (add `supportsJspi()`, `instantiateSplitWasmAsync` / `instantiateMultiSplitWasmAsync` using `WebAssembly.Suspending` + `WebAssembly.promising` + `WebAssembly.instantiateStreaming` with sync fallback, plus universal `loadWasmUniversal` supporting `esmImport` across CF/Vercel/Fastly/Deno/Bun/Node)
- `packages/wasmshake-plugin/vite.mjs` (support auto-discovering `.wasm` bundle assets emitted by `unjs/unwasm` when `wasmPath` is omitted, swapping bytes in-place; use `augmentChunkHash` / `renderChunk` for deterministic cache-busted hashes when mutating JS chunks; wire fixed-point DCE loop)
- `packages/wasmshake-plugin/ast-extract.mjs` + `packages/wasmshake-plugin/index.mjs` (add bidirectional JS↔Wasm fixed-point DCE with `wasm-metadce`-compatible JSON graph emit/apply, plus TC39 `import source` recognition)
- `packages/wasmshake-plugin/content-mapper.mjs` (support `import source` default `WebAssembly.Module` declaration alongside named exports)
- `packages/wasmshake-plugin/index.d.ts` + `packages/wasmshake-plugin/package.json` (export new helpers and types cleanly)
- `packages/nitro/package.json`, `packages/nitro/index.mjs`, `packages/nitro/index.d.ts`, `packages/nitro/README.md`, `packages/nitro/nitro.test.mjs` (create — `@wasmshake/nitro` 1-line Nitro module chaining after `unwasm`)
- `packages/wasmshake-plugin/jspi-and-dce.test.mjs` (create — `node:test` tests for JSPI splitting, `esmImport`, post-`unwasm` auto-discovery, fixed-point DCE, and `import source`)
- `src/wasm/js_extract.odin` + `src/main.odin` + `tests/wasmshake_test.odin` (delete hardcoded `TINYQUERY_WRAPPER_RULES`; support generic `--wrapper-map=<json>` instead, add unit test for explicit `wrapper_rules`, and warn/point CLI `--from-js` users to `wasmshake` JS AST extractor for full scope-aware extraction)

**Out of scope** (do NOT touch):
- `src/wasm/split.odin` — JSPI works with existing synchronous `__ws_split.load` trampolines without altering emitted Wasm bytecode.
- `packages/wasmshake-plugin/wasmshake.wasm` — do not rebuild the bundled Wasm binary in this plan.
- `packages/image-tanstack/` and `packages/image-effect/` — covered in Plan 005.

## Git workflow

- Branch: `advisor/004-jspi-splitting-and-unwasm-nitro`
- Commit per step; message style: `plugin: ...` / `nitro: ...`
- Do NOT push or open a PR unless instructed.

## Steps

### Step 1: Add WebAssembly JSPI async-on-demand lazy splitting & universal `esmImport` loader in `packages/wasmshake-plugin/split-runtime.mjs`

1. Export `supportsJspi()`:
   ```javascript
   export function supportsJspi() {
     return (
       typeof WebAssembly !== 'undefined' &&
       typeof WebAssembly.Suspending === 'function' &&
       typeof WebAssembly.promising === 'function'
     );
   }
   ```
2. Export `loadWasmModuleUniversal(source, { esmImportPath, fetchImpl } = {})`:
   - Accepts `WebAssembly.Module`, `BufferSource`, `Response` (uses `WebAssembly.compileStreaming`), `URL`/string (tries `await import(esmImportPath).then((m) => m.default || m)` when `esmImportPath` is provided for Cloudflare Workers / Vercel Edge / Fastly / Deno / Bun, else `fetch` + `compileStreaming` with `compile(arrayBuffer)` fallback).
   - Add pure-JS `parseWasmInterface(bytes)` fallback (reading magic + Type + Import + Export sections in ~60 LOC) when `WebAssembly.Module.exports` is unavailable.
3. Export `instantiateSplitWasmJspi(primarySource, loadSecondaryAsync, baseImports = {}, options = {})` and `instantiateMultiSplitWasmJspi(primarySource, manifest, loadChunkAsync, baseImports = {}, options = {})`:
   - When `supportsJspi()` is true:
     - Wrap `async (chunkId) => { ... const mod = await loadWasmModuleUniversal(await loadChunkAsync(meta)); new WebAssembly.Instance(mod, ...); }` inside `new WebAssembly.Suspending(loadAsync)`.
     - Instantiate `primaryModule` with `{ ...baseImports, __ws_split: { load: suspendingLoad } }`.
     - Wrap every function export of `primaryInstance.exports` in `WebAssembly.promising(fn)` (leaving non-function exports like `memory`/`table`/`global` untouched), returning `{ module, instance, exports: promisingExports, mode: 'jspi', getStats }`.
   - When `supportsJspi()` is false (or `options.forceSync === true`): transparently fall back to sync instantiation (if `loadChunkAsync` returns a `BufferSource`/`WebAssembly.Module` synchronously) or throw a clear actionable error explaining JSPI is unavailable and how to pass a pre-fetched/sync loader.
4. Update `packages/wasmshake-plugin/split-runtime.d.mts` with complete TypeScript definitions for all new exports.

**Verify**: `node --test packages/wasmshake-plugin/jspi-and-dce.test.mjs` (with JSPI test exercising `wasmshake.wasm` split pair under Node 24) → passes both JSPI async path (verifying `await exports.ws_report_len()` suspends, awaits async `setTimeout`/fetch loader, and resumes!) and sync fallback path.

### Step 2: Upgrade `packages/wasmshake-plugin/vite.mjs` for post-`unwasm` auto-asset discovery & hash-safe chunk lifecycle

1. Allow `wasmPath` to be omitted in `wasmshakeVitePlugin(options = {})`:
   - When `wasmPath` is omitted, scan `Object.values(bundle)` in `generateBundle` for emitted `.wasm` assets (`item.type === 'asset' && item.fileName.endsWith('.wasm')`, filtered by optional `include` / `exclude` regex or glob predicate — matching assets emitted by `unjs/unwasm({ esmImport: true })`).
   - For each discovered `.wasm` asset, run `extractWasmExportsFromAst` across all surviving JS chunks, shake the asset's `Uint8Array` bytes in-process (`shakeWasmInProcess` or cached by SHA-256), and swap `item.source = result.bytes` in-place while preserving its Rollup asset reference!
2. Fix chunk hash staleness when mutating JS chunks (`stripDeadImportStubs`):
   - Compute a content hash of the effective shake options + input wasm SHA-256 in `buildStart` and feed it into `augmentChunkHash(chunkInfo)` so Rollup/Vite chunk hashes invalidate whenever Wasm shake options or `.wasm` bytes change.
   - When emitting a new shaken asset (explicit `wasmPath` mode), emit via `this.emitFile({ type: 'asset', name: assetName, source: result.bytes })` (letting Vite/Rollup content-hash the filename unless `exactFileName: true` is set) or preserve `fileName: assetName` when explicitly requested for backwards compatibility.

**Verify**: `node --test packages/wasmshake-plugin/jspi-and-dce.test.mjs` (simulating a Rollup/Vite bundle containing an `unwasm`-emitted `.wasm` asset) → passes and shrinks the asset in place.

### Step 3: Ship `@wasmshake/nitro` in `packages/nitro/`

Create the lightweight, zero-dependency Nitro module package under `packages/nitro/`:
- `packages/nitro/package.json`: `"name": "@wasmshake/nitro"`, `"type": "module"`, `"exports": { ".": { "import": "./index.mjs", "types": "./index.d.ts" } }`, `"peerDependencies": { "nitropack": ">=2.9.0", "wasmshake": ">=0.10.0" }`.
- `packages/nitro/index.mjs`:
  ```javascript
  import { wasmshakeVitePlugin } from 'wasmshake/vite';

  export function wasmshakeNitroModule(options = {}) {
    return {
      name: '@wasmshake/nitro',
      setup(nitro) {
        nitro.hooks.hook('rollup:before', (_nitro, rollupConfig) => {
          rollupConfig.plugins = rollupConfig.plugins || [];
          rollupConfig.plugins.push(wasmshakeVitePlugin({
            pruneIndirectBySig: true,
            trimDataZeros: true,
            stripDeadImportStubs: true,
            ...options,
          }));
        });
      },
    };
  }
  export default wasmshakeNitroModule;
  ```
- `packages/nitro/index.d.ts` and `packages/nitro/README.md` showing 1-line usage in `nitro.config.ts` / `nuxt.config.ts` / TanStack Start.
- `packages/nitro/nitro.test.mjs`: tests `setup(mockNitro)` registers the plugin onto `rollupConfig.plugins` after existing `unwasm` plugins and invokes `generateBundle` cleanly.

**Verify**: `node --test packages/nitro/nitro.test.mjs` → exits 0.

### Step 4: Implement bidirectional JS↔Wasm fixed-point DCE (`wasm-metadce` graph protocol) + TC39 `import source`

1. In `packages/wasmshake-plugin/ast-extract.mjs`:
   - Recognize TC39 Source Phase Imports (`import source mod from './x.wasm'` — Acorn plugin or AST pre-pass handling `ImportDeclaration` with `phase === 'source'` or fallback tokenization when Acorn lacks stage-3 phase syntax) so `mod` is tracked as a `WebAssembly.Module` binding flowing into `WebAssembly.instantiate(mod, imports)`.
   - Export `emitMetaDceGraph(code, wasmBytes, options)` producing the standard Binaryen `wasm-metadce` JSON graph (`[{ name, reaches, import?, export? }]`) mapping JS symbols ↔ Wasm imports/exports.
2. In `packages/wasmshake-plugin/index.mjs`:
   - Export `shakeFixedPoint(jsChunks, wasmBytes, shakeOpts, { maxIterations = 6, parse } = {})`:
     - Loop up to `maxIterations`:
       1. Extract live Wasm exports from current `jsChunks` via `extractWasmExportsFromAst`.
       2. Shake `wasmBytes` with those exports → obtain `shakenBytes` + `prunedImports`.
       3. Strip dead JS import stubs from `jsChunks` via `stripDeadWasmImportStubs` AND transitively drop unreferenced top-level pure helper functions that were ONLY referenced by those stripped stubs (closing the JS↔Wasm cycle!).
       4. Break when `prunedImports.length === 0` or stripped count is 0 (fixed point reached).
     - Wire `fixedPoint: true` option into `vite.mjs`.
3. In `packages/wasmshake-plugin/content-mapper.mjs`:
   - Append `declare const _default: WebAssembly.Module;\nexport default _default;\n` (when no Wasm export is literally named `default`) so `import source mod from './app.wasm'` type-checks cleanly in TS 7.1+.

**Verify**: `node --test packages/wasmshake-plugin/jspi-and-dce.test.mjs` → tests a 2-round JS↔Wasm cycle (`JS helper A` → calls Wasm export `dead_exp` → Wasm `dead_exp` imports JS `dead_imp` → `dead_imp` calls Wasm export `cycle_exp`) and confirms `shakeFixedPoint` eliminates BOTH `dead_exp` AND `cycle_exp` + `dead_imp` in 2 iterations!

### Step 5: Remove hardcoded `TINYQUERY_WRAPPER_RULES` from `src/wasm/js_extract.odin`

1. In `src/wasm/js_extract.odin`:
   - Delete `TINYQUERY_WRAPPER_RULES` completely.
   - Replace it with an optional `wrapper_rules: []Wrapper_Rule = nil` parameter on `extract_exports_from_js` (plus a tiny JSON loader `parse_wrapper_rules_json` for `{"methodName": ["wasm_exp_1", ...]}`).
2. In `src/main.odin`:
   - Add `--wrapper-map=<rules.json>` alongside `--from-js=<file>` and print a clear note when `--from-js` is used that the `wasmshake` npm package provides full lexical-scope Acorn AST extraction.
3. Update any existing Odin test in `tests/wasmshake_test.odin` that referenced `TINYQUERY_WRAPPER_RULES` (grep first; if any test asserts TinyQuery wrapper rules, pass an explicit `Wrapper_Rule` slice in the test!).

**Verify**: `make build && make test && grep -rn "TINYQUERY_WRAPPER_RULES" src/` → build & tests exit 0, grep returns 0 matches.

## Test plan

1. `packages/wasmshake-plugin/jspi-and-dce.test.mjs`:
   - `supportsJspi()` + `instantiateSplitWasmJspi` on a real split of `packages/wasmshake-plugin/wasmshake.wasm` with an `async () => { await delay(10); return secBytes; }` loader: hot call does NOT load secondary (`loadCount === 0`), cold `await exports.ws_report_len()` suspends, loads secondary asynchronously (`loadCount === 1`), and returns `0`.
   - `forceSync: true` fallback works identically when sync loader is given.
   - `loadWasmModuleUniversal` handles `WebAssembly.Module`, `Uint8Array`, and mocked `esmImportPath`.
   - `wasmshakeVitePlugin()` without `wasmPath` discovers an `unwasm`-style `.wasm` asset in `bundle` and swaps its bytes in-place.
   - `shakeFixedPoint` resolves a 2-hop JS↔Wasm mutual dead cycle in `<= 3` iterations and converges cleanly.
   - `extractWasmExportsFromAst` tracks `import source mod from './x.wasm'` and `content-mapper.mjs` emits valid `default: WebAssembly.Module`.
2. `packages/nitro/nitro.test.mjs`:
   - `wasmshakeNitroModule()` hooks `rollup:before` and appends the `wasmshake-plugin` Rollup plugin.

Verification: `make build && make test && node --test packages/wasmshake-plugin/jspi-and-dce.test.mjs packages/nitro/nitro.test.mjs && node scripts/verify_v09_ecosystem.mjs` → all pass.

## Done criteria

- [ ] `make build && make test` exits 0 with zero `-vet` warnings
- [ ] `grep -rn "TINYQUERY_WRAPPER_RULES" src/` returns 0 matches
- [ ] `node --test packages/wasmshake-plugin/jspi-and-dce.test.mjs packages/nitro/nitro.test.mjs` exits 0
- [ ] `node scripts/verify_v09_ecosystem.mjs` exits 0
- [ ] `packages/nitro/package.json` passes `(cd packages/nitro && npm pack --dry-run)` with exit 0
- [ ] No files outside the in-scope list are modified (`git status`)
- [ ] `plans/README.md` status row for Plan 004 updated

## STOP conditions

Stop and report back (do not improvise) if:
- Any excerpt in "Current state" does not match the live code.
- Local Node.js version does not support `WebAssembly.Suspending` (check `node -e "console.log(typeof WebAssembly.Suspending)"` — if `undefined`, guard the live JSPI test with `skip` only if Node `< 24` and report the runtime version rather than faking a pass!).
- Deleting `TINYQUERY_WRAPPER_RULES` breaks an out-of-scope script in `scripts/verify_tinyquery.mjs` — check `grep -rn "from-js" scripts/` first and report if `verify_tinyquery.mjs` needs `--wrapper-map`.
- Any step's verification fails twice after a reasonable fix attempt.

## Maintenance notes

- **Future interactions**: Once `unjs/unwasm` adds an upstream `transformWasm` hook, `packages/nitro/index.mjs` can optionally pass a hook directly for inline-base64 mode as well as `esmImport` mode.
- **PR scrutiny**: Verify `instantiateSplitWasmJspi` does NOT wrap non-function exports (like `memory` or `WebAssembly.Global`) in `WebAssembly.promising`, and verify `shakeFixedPoint` strictly fails open (never drops an export when dynamic `exports[k]` access is detected).
- **Explicitly deferred**: `unplugin` wrapper for Rspack 2 / webpack 5 (clean follow-up once `vite.mjs` auto-discovery stabilizes).
