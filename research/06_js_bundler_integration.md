# Static JS/TS Import Tracing → Wasm Export Set & Cache

## 1. Hook strategy

**Rollup/Vite/Rolldown (Rollup-compatible API):**
- `resolveId(source, importer, opts)` — resolve wasm assets/wrappers and TS aliases (`this.resolve`); preserve query (`?init`, `?url`).
- `load(id)` — return wrapper/glue source; in **dev** return original wasm bytes or URL; in **prod** do not eagerly shake here unless roots are already known.
- `transform(code, id, opts)` — parse every JS/TS module; record static imports, re-exports, wrapper calls, and asset references. This runs **before tree-shaking**, so unused code may still be present.
- `moduleParsed(info)` / `buildEnd()` — build module graph; entry modules from `info.isEntry`, dynamic imports, workers, SSR/client environments.
- `renderStart(outputOptions)` — graph is complete and output entries are known: compute roots, invoke the Odin shaker, and `this.emitFile({ type: "asset", name, source: shakenBytes })` so Rollup assigns the content hash and rewrites references correctly.
- `augmentChunkHash(chunk)` — mix in shaker version, wasm input hash, and canonical root set so JS chunk hashes invalidate when the Wasm output changes.
- `generateBundle(opts, bundle, isWrite)` — verification only: confirm emitted wasm assets exist, are referenced, and contain required roots. Avoid late source mutation; hashed filenames/references may already be fixed.

**Rolldown:** use the same Rollup-compatible hooks, but verify `renderStart`, `emitFile`, and asset-hash ordering against the pinned Rolldown version.

**esbuild:** `build.onResolve` / `build.onLoad` / `build.onEnd` + `metafile: true`. There is no Rollup module graph or `renderStart`. Practical design: two-pass build — pass 1 with `write: false`, metafile and wrapper tracing to derive roots; pass 2 returns shaken wasm via `onLoad` (`loader: "file"`/binary) or writes the asset. `metafile.inputs[].imports` gives module-level edges and kinds (`import-statement`, `dynamic-import`, `require-call`) but not reliably binding-level usage; parse AST for that.

## 2. Mapping and extraction

Use three layers:

1. **Static leaf table:** wrapper symbol → Wasm export name(s), generated from Odin export metadata/linker export list or maintained as a checked-in manifest validated against the actual Wasm Export section. Never hand-maintain a second copy of names.
2. **Per-module binding graph (AST):** resolve `import { a as b }`, default, namespace, `export { x as y }`, `export * from`, re-export chains, destructuring, and side-effect imports. Track **which wrapper exports are called or referenced**, including callbacks and property reads like `api.run(...)`.
3. **Rollup `moduleInfo`:** use for module edges, entry detection, and traversal (`importedIds`, `dynamicallyImportedIds`, `importers`, `isEntry`). Do **not** treat “module imported” as “all exports used”; binding precision comes from AST/tracing. Final chunk code can validate reachability after tree-shaking, but is minified and may have removed import syntax; prefer pre-shake tracing plus conservative fail-open.

Algorithm: find reachable modules from all real entries (HTML scripts, library entries, workers, SSR entries, tests excluded from prod) → collect used wrapper exports → map to Wasm export names → close roots under explicit root policy → canonicalize → shake → verify.

## 3. Content-addressable cache

Key exactly:

```text
sha256(
  "wasmshake/v1\0" ||
  u32le(flags) ||
  u32le(wasm_len) || wasm_bytes ||
  u32le(root_count) ||
  each root sorted bytewise: u32le(len) || utf8(name)
)
```

Include shaker version/format, strip/minify/debug/name-section policy, target features, root-policy revision, and all implicit roots. Hash the **final canonical closure**, not just directly observed exports or source-JS hash. Same Wasm + same root set + same flags must hit; changing any flag must miss. Store metadata (`wasm_sha256`, root list, tool version, output size) beside the blob; write temp file + atomic rename; treat corrupt/missing metadata as a miss.

**Dev:** passthrough original Wasm, no shaking. Serve `application/wasm`, disable immutable caching (`no-store`), keep the `name` custom section for DevTools; avoid plugin interference with Vite dependency optimization/prebundling.   
**Prod:** compute roots at `renderStart`, shake, emit as an asset, let the bundler hash it. If the bundler cannot emit there (esbuild), use the two-pass flow.

## 4. Footguns and roots

- **Dynamic access:** `exports[name]`, `exports[\`fn_${x}\`]`, alias tables, `eval`/`new Function`, string-based wrappers. Static analysis cannot prove the name set: fail open to **all exports** or fail the build with a diagnostic. Never silently drop.
- **`export *` / barrels / dynamic `import()`:** `export *` exports every non-default binding; resolve through the binding graph or conservatively include all statically possible names. Variable specifiers require fail-open and should be reported.
- **Module-level graph ≠ binding-level usage:** importing a barrel or calling one method must not pull every wrapper in the barrel.
- **Implicit ABI roots:** always include manifest/config roots: `memory` (JS constructs views), `default_context_ptr`, `tq_input_ptr`, `tq_alloc_input`, plus any allocator/free/context/reset exports, `_initialize` for reactor modules, `_start` for commands, exported tables (`__indirect_function_table`), and linker/runtime exports. Any export looked up by string in runtime glue is a root; missing one produces a runtime `undefined`/link failure, not a build error.
- **Separate Wasm modules:** key and root computation per module/instance; never union export names across unrelated modules. Workers/iframes/SSR are separate entry graphs.
- **Timing traps:** tracing only `generateBundle` misses imports already tree-shaken; tracing only `transform` over-approximates dead branches. Conditional imports, env replacement, and multiple outputs/entries need per-output root sets and cache keys. `?url` imports reference an asset, not wrapper symbols — trace the JS that actually instantiates and calls it.
- **Wasm binary correctness:** Export section is **id 7**; entries are `name` (UTF-8, u32 LEB length), `kind` byte (`0x00` func, `0x01` table, `0x02` memory, `0x03` global, `0x04` tag), and `u32` index. Rebuild section payload length as canonical u32 LEB. If only pruning exports, function indices stay valid. If pruning functions, remap the entire function index space (imports first), including `call 0x10`, `return_call 0x12`, `ref.func 0xd2`, `start` section **8**, export indices, and element segments **9** (which also declare table/ref.func targets). `call_indirect 0x11` references a type index, not a function index. Never byte-scan for indices: immediates contain arbitrary bytes. Decode instructions properly; block/loop/if (`0x02/0x03/0x04`) use **s33 blocktype**, `i32.const 0x41` uses signed LEB, and section sizes/indices use u32 LEB. Keep functions referenced by element segments/declarative refs; update or strip `name` (custom id 0) function maps; preserve unknown custom sections such as `target_features`/`dylink.0` unless understood.
