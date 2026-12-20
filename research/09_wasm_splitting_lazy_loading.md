# `wasmshake`: Static Tree-Shaking vs Deferred Modules

## 1. Binary-spec facts the rewriter must handle

- Header: `00 61 73 6d 01 00 00 00`. Section order: custom `0` anywhere; then type `1`, import `2`, function `3`, table `4`, memory `5`, **tag `13`**, global `6`, export `7`, start `8`, element `9`, **datacount `12`**, code `10`, data `11`. A module with passive data/bulk-memory ops requires section `12`; dropping entries without updating it invalidates the module.
- LEB: section/body sizes and vector counts are `u32` (≤5 bytes); blocktypes are **`s33`**, not `s32`: `0x40`=empty, `0x7F`=i32, `0x7E`=i64, `0x7D`=f32, `0x7C`=f64, `0x7B`=v128, `0x70`=funcref, `0x6F`=externref; non-negative values encode type indices. Sign-extend properly; reject overlong/truncated forms.
- Instruction parsing cannot be a byte scan. Immediates: `0x02/03/04` blocktype; `0x0C/0D` labelidx; `0x0E` br_table vector; `0x10` funcidx; `0x11` typeidx+tableidx; `0x1C` vec(valtype); `0x20–0x26` indices; loads/stores `0x28–0x3E` memarg (`align u32`, `offset u32`; **align bit 6 (`0x40`) flags an explicit memidx** in multi-memory); `0x3F/0x40` memidx. Prefixes `0xFC` (bulk/table ops, subopcode `u32`), `0xFD` (SIMD: `v128.const` 16 bytes, lane bytes, memarg), `0xFE` (threads), `0xFB` (GC) all need subopcode dispatch. Control nesting matters: `block/loop/if` match `end 0x0B`; functions end with `0x0B`.
- Element segment flags `0–7` (active/passive/declarative, funcidx vs expr, explicit tableidx). Data flags `0/1/2`. `ref.func 0xD2` validation requires the function be *declared* via an element segment.
- Function index space = imports then defs; removing imports or funcs requires remapping `call 0x10`, `return_call 0x12`, `ref.func`, element segments, exports, start, and global init expressions. Drop stale custom sections (`linking`, `reloc.*`, `name`, `producers`); `target_features` and `dylink.0` must not outlive their truth.

## 2. Binaryen `wasm-split`

Splits one linked module into primary and secondary. Functions chosen by profile (instrument, run workload, consume profile) or explicit lists (`--split-funcs`/`--keep-funcs`; outputs via `--primary-output`/`--secondary-output` in current Binaryen—verify your version). Moved functions become **trampolines/placeholders** in primary that route through a per-signature host import or shared-table indirection to the secondary export. Secondary imports primary’s memory, table, and moved/referenced globals; the linker must have reserved disjoint data offsets and table slots. Init ordering (`__wasm_call_ctors`, passive-data `memory.init 0xFC 8` + `data.drop 0xFC 9`) must be explicit.

Critical footgun: Wasm calls are synchronous. A browser main-thread trampoline cannot `await` fetch/compile/instantiate. Host glue must pre-compile/pre-instantiate the secondary (or use JSPI/asyncify); synchronous compilation of large modules is restricted. `i64` crossings need BigInt glue; EH tags and longjmp/`setjmp` across modules are fragile. `wasm-split` defers code; it does **not** prove unreachability.

## 3. Dynamic linking & Component Model

- `-fPIC`/`-shared` side modules use `dylink.0` custom section (name length 8), subsections: `1` MEMINFO (`memorysize`, `memoryalignment`, `tablesize`, `tablealignment`), `2` NEEDED, `3` EXPORT_INFO, `4` IMPORT_INFO. Loader imports `__memory_base`, `__table_base`, allocates memory/table, applies relocations (`__wasm_apply_data_relocs`), then runs ctors. Function pointers are table indices shifted by table base; GOT entries live in linear memory. No dead-code elimination across module boundary; symbol resolution, duplicating libc/allocator, and loader complexity.
- Component Model binary preamble: `00 61 73 6d 0d 00 01 00`; components nest core modules plus canonical `lift`/`lower` adapters and WIT-typed imports/exports. Gives typed cross-language composition and resource handles, but canonical ABI overhead, adapter/type metadata, async lifting, and immature whole-component shaking. Odin targets core wasm/WASI modules, not components; wrapping via `wasm-tools`/adapters adds a layer without eliminating cold code.

## 4. Trade-offs

| Approach | Total bytes | Compressed (gzip/br) | Cold start | Caching | Complexity |
|---|---|---|---|---|---|
| Static shake | Smallest | Best; one dictionary | Fastest | Whole module busts together | Low, sound analysis is the hard part |
| `wasm-split` | Grows: trampolines, duplicated sections, extra headers | Usually grows; lost cross-module dictionary | Extra fetch + compile + reloc + init on first cold call | Shell stable; chunks independently cacheable | Medium–high: host loader, sync traps |
| PIC dylibs | Grows: GOT, bases, relocation metadata, duplicate libc | Worse; many small streams | Relocation + dynamic symbol resolution | Libraries cacheable across apps | High runtime/linker |
| Components | Largest metadata | Worse | Adapter/lift overhead | Interfaces/implementations separable | Highest toolchain |

Initial payload is the only metric splitting reliably improves; total transfer and latency worsen unless cold code is genuinely rare and prefetched.

## 5. Concrete plan for `wasmshake`

1. **Full decode → IR → encode.** Never patch bytes in place. Recompute LEB minimally; iterate code-body/section sizes until stable; preserve custom sections only by allowlist and remap `name`.
2. **Fixed-point reachability.** Roots: configured exports (or all), `start`, memory export, and reachable WASI imports. Edges: direct calls, `ref.func` in code/elem/global exprs, exports, start. Address-taken tables: track element segments; for unknown `table.set`/`table.init`, conservatively keep every table member or all functions matching `call_indirect` typeidx. Keep declarative elem segments for surviving `ref.func`; remap table/elem indices.
3. **Data.** Flat data segments have no function attribution without a pointer/section map; keep them initially, or drop only provably unreferenced passive segments. Document this as the main size ceiling; later consume Odin-generated symbol/reloc metadata or emit summaries at compile time.
4. **Compose, don’t overbuild.** Run `wasmshake` **before** profiling/splitting: dead functions disappear and profiles are cleaner. Use explicit split lists for reproducible builds; keep entry/ctors/relocations in primary; invoke `wasm-split` only for large apps with proven cold paths, delegating glue to Emscripten/Binaryen-compatible JS. Validate every module in CI with an independent validator plus differential execution tests.
5. **When shaking wins outright:** single-entry WASI/CLI tools, small–medium browser apps, strict zero-dependency deployments, no profile infrastructure. Splitting wins only when cold code is large, latency-tolerant, and prefetchable; component/dylib linking only for genuine plugin or multi-language ecosystems.
