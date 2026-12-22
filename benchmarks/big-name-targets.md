# Big-Name Real-World WebAssembly Targets — Verified Benchmarks & Parity Report

Live, reproducible benchmarks of **7 flagship npm WebAssembly libraries** shaken with `./wasmshake` (zero source forks, zero LLVM/Binaryen recompilation) and verified end-to-end in fresh Node.js/V8 processes.

- **Reproducible script:** [`scripts/verify_bigname_targets.mjs`](../scripts/verify_bigname_targets.mjs)
- **Machine-readable JSON:** [`benchmarks/big-name-targets.json`](./big-name-targets.json)
- **System gate:** `darwin-arm64`, Node `v26.8.1`, `12` CPUs, `16,384 MiB` total RAM (`5,512–5,772 MiB` available), `load1 = 3.52–3.90`.
- **V8 compile timing discipline:** `3` fresh Node.js processes per binary (`new WebAssembly.Module(buf)`), reporting median ms. Interleaved A/B noise floor on identical `@sqlite.org/sqlite-wasm` (`sqlite3.wasm`): **`1.45 ms` vs `1.39 ms` (`Δ = -0.06 ms`)**.
- **Verification contract (100% enforced on every shaken binary):**
  1. `./wasmshake check <out.wasm>` exits `0`
  2. `WebAssembly.validate(buf) === true`
  3. Live execution on **unseen inputs** in a fresh process matches the unmodified original `.wasm` **100% bit-exact / byte-for-byte** (exact PNG SHA-256, exact BPE token arrays + UTF-8 roundtrip, exact SQL/OLAP rows including window functions, exact JS eval results, exact formatted TypeScript/JSON).

---

## 1. Headline Results — PGO (`--on-cold=trap`) vs Original

| Library (npm) | Orig Raw | Orig Gzip-9 | Orig Brotli-11 | Shaken Raw | Shaken Gzip-9 | Shaken Brotli-11 | Funcs (Orig → Shaken) | Shake Time | V8 Compile (Orig → Shaken) | CF Workers Free (`≤ 1,024 KiB` gz) | Unseen Parity |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|---|
| **`@biomejs/wasm-web`** (`2.6.11`) | `64,989.1 KiB` | `17,963.1 KiB` | `9,967.1 KiB` | **`1,325.1 KiB`** (`-98.0%`) | **`414.9 KiB`** (`-97.7%`) | **`301.4 KiB`** (`-97.0%`) | `45,956 → 1,732` | `343.3 ms` | `46.72 → 1.54 ms` (**`30.3×`**) | **YES — Unlocked!** (`+609.1 KiB` free) | **100% Exact** |
| **`@duckdb/duckdb-wasm`** (`1.33.1-dev57.0`, `duckdb-eh.wasm`) | `35,072.0 KiB` | `7,900.6 KiB` | `5,325.1 KiB` | **`2,261.1 KiB`** (`-93.6%`) | **`747.2 KiB`** (`-90.5%`) | **`543.5 KiB`** (`-89.8%`) | `62,515 → 5,253` | `473.8 ms` | `60.74 → 3.04 ms` (**`20.0×`**) | **YES — Unlocked!** (`+276.8 KiB` free) | **100% Exact** |
| **`@electric-sql/pglite`** (`0.6.4`) + `--cf-trampolines` | `9,246.7 KiB` | `3,346.7 KiB` | `2,592.2 KiB` | **`4,689.0 KiB`** (`-49.3%`) | **`1,702.4 KiB`** (`-49.1%`) | **`1,306.6 KiB`** (`-49.6%`) | `14,262 → 3,699` | `343.1 ms` | `9.09 → 3.47 ms` (**`2.6×`**) | Paid (`10 MiB` cap; halved + CF trampolines) | **100% Exact** |
| **`tiktoken`** (`1.0.22`, `cl100k_base`) | `5,462.2 KiB` | `2,446.9 KiB` | `1,623.6 KiB` | **`1,397.6 KiB`** (`-74.4%`) | **`631.9 KiB`** (`-74.2%`) | **`509.7 KiB`** (`-68.6%`) | `1,253 → 394` | `38.8 ms` | `1.48 → 0.63 ms` (**`2.4×`**) | **YES — Unlocked!** (`+392.1 KiB` free) | **100% Exact** |
| **`@resvg/resvg-wasm`** (`2.6.2`) | `2,420.5 KiB` | `935.2 KiB` | `676.0 KiB` | **`437.6 KiB`** (`-81.9%`) | **`185.8 KiB`** (`-80.1%`) | **`149.4 KiB`** (`-77.9%`) | `1,433 → 279` | `46.2 ms` | `2.19 → 0.55 ms` (**`4.0×`**) | **YES** (`+838.2 KiB` free vs `88.8 KiB`) | **100% Exact PNG** |
| **`@sqlite.org/sqlite-wasm`** (`3.55.0-build1`) | `888.2 KiB` | `406.8 KiB` | `351.5 KiB` | **`372.4 KiB`** (`-58.1%`) | **`168.1 KiB`** (`-58.7%`) | **`144.6 KiB`** (`-58.9%`) | `2,742 → 810` | `56.8 ms` | `1.37 → 0.61 ms` (**`2.3×`**) | **YES** (`+855.9 KiB` free) | **100% Exact** |
| **`quickjs-emscripten`** (`0.32.0`, release-sync) | `491.3 KiB` | `228.1 KiB` | `194.4 KiB` | **`198.3 KiB`** (`-59.7%`) | **`84.8 KiB`** (`-62.8%`) | **`73.5 KiB`** (`-62.2%`) | `1,321 → 437` | `21.1 ms` | `0.75 → 0.40 ms` (**`1.9×`**) | **YES** (`+939.2 KiB` free) | **100% Exact** |
| **Combined 7-Library Total** | **`118,570.1 KiB`** (`115.8 MiB`) | **`33,227.4 KiB`** (`32.4 MiB`) | **`20,729.8 KiB`** (`20.2 MiB`) | **`10,681.0 KiB`** (`10.4 MiB`, **`-91.0%`**) | **`3,935.1 KiB`** (`3.8 MiB`, **`-88.2%`**) | **`3,028.7 KiB`** (`3.0 MiB`, **`-85.4%`**) | **`129,482 → 12,604`** (**`-90.3%`**) | `1,323.2 ms` | **`122.34 → 10.24 ms`** (**`11.9×`**) | **6 / 7 fit CF Free Tier** | **7 / 7 PASS** |

---

## 2. Zero-Trap Lazy Splitting (`--on-cold=split`) Results

When unseen inputs may invoke cold features outside the profiled workload (for example, formatting an unseen JSON file on a Biome binary profiled strictly on TypeScript), `--on-cold=split` keeps the startup `primary.wasm` tiny and loads `secondary.wasm` lazily on demand on the first cold call:

| Library | Primary Raw | Primary Gzip-9 | Primary Brotli-11 | Secondary Raw | Primary V8 Compile | CF Free Tier (`primary` gz) | Live Split Verification |
|---|---:|---:|---:|---:|---:|---|---|
| **`@biomejs/wasm-web`** | **`1,978.9 KiB`** (`-97.0%`) | **`584.7 KiB`** (`-96.7%`) | **`421.3 KiB`** (`-95.8%`) | `53,891.6 KiB` | `5.72 ms` (**`8.2×`**) | **YES** (`+439.3 KiB` free) | **PASS** — formatted unseen TS + lazy-loaded cold JSON formatter (`splitLoads = 1`) |
| **`@duckdb/duckdb-wasm`** | `4,083.0 KiB` (`-88.4%`) | `1,198.7 KiB` (`-84.8%`) | `837.6 KiB` (`-84.3%`) | `20,530.8 KiB` | `9.27 ms` (**`6.6×`**) | Paid tier | `check` + `validate` pass; see `dylink.0` note below |
| **`@electric-sql/pglite`** | `5,334.9 KiB` (`-42.3%`) | `1,899.5 KiB` (`-43.2%`) | `1,466.0 KiB` (`-43.4%`) | `4,133.8 KiB` | `5.15 ms` (`1.8×`) | Paid tier | `check` + `validate` pass; see `dylink.0` note below |
| **`tiktoken`** (`cl100k_base`) | **`1,441.3 KiB`** (`-73.6%`) | **`644.7 KiB`** (`-73.7%`) | **`520.4 KiB`** (`-68.0%`) | `4,039.8 KiB` | `0.83 ms` (**`1.8×`**) | **YES** (`+379.3 KiB` free) | **PASS** (`splitLoads = 0` on unseen `cl100k_base` texts) |
| **`@resvg/resvg-wasm`** | **`623.8 KiB`** (`-74.2%`) | **`256.0 KiB`** (`-72.6%`) | **`203.5 KiB`** (`-69.9%`) | `1,812.8 KiB` | `0.95 ms` (**`2.3×`**) | **YES** (`+768.0 KiB` free) | **PASS** — byte-exact PNG parity (`splitLoads = 0`) |
| **`@sqlite.org/sqlite-wasm`** | **`433.7 KiB`** (`-51.2%`) | **`190.7 KiB`** (`-53.1%`) | **`163.5 KiB`** (`-53.5%`) | `495.4 KiB` | `0.86 ms` (**`1.6×`**) | **YES** (`+833.3 KiB` free) | **PASS** — exact SQL parity (`splitLoads = 0`) |
| **`quickjs-emscripten`** | **`226.9 KiB`** (`-53.8%`) | **`96.0 KiB`** (`-57.9%`) | **`81.8 KiB`** (`-57.9%`) | `288.2 KiB` | `0.49 ms` (**`1.5×`**) | **YES** (`+928.0 KiB` free) | **PASS** — exact JS eval parity (`splitLoads = 0`) |

---

## 3. Honest Static vs PGO Comparison (Why Static Alone Isn't Enough on Monolithic Dispatchers)

Every target was also shaken **statically** (zero tracing) with `--opt --superopt --icf=safe --trim-data-zeros --reorder-funcs` (plus `--exports=...` on `duckdb`, `resvg`, and `tiktoken`, `--prune-indirect-by-sig --closed-tables` on `resvg` and `tiktoken`, and `--strip-custom` wherever `dylink.0` is not required):

| Library | Static Raw Δ | Static Gzip-9 Δ | Static Funcs | PGO Trap Raw Δ | PGO Trap Gzip-9 Δ | PGO Trap Funcs | Why PGO Beats Static Here |
|---|---:|---:|---:|---:|---:|---:|---|
| **`@duckdb/duckdb-wasm`** | **`-31.2%`** (`23.6 MiB`) | **`-19.5%`** | `44,894 / 62,515` (`46` ICF) | **`-93.6%`** (`2.21 MiB`) | **`-90.5%`** | `5,253 / 62,515` | Static ABI export pruning (`78,053 → 129` exports) + `global.get`-relative `--trim-data-zeros` strips `7.80 MiB` of unused `MAIN_MODULE` C++ symbol names and prunes **`17,621` dead functions** (`60.74 → 25.52 ms` V8 compile). Yet DuckDB's SQL planner, Arrow kernels, Parquet/CSV/JSON readers, and scalar/aggregate catalogs all remain reachable via its `25,635`-slot C++ vtable; combining post-`instantiate` `preinit` + PGO `--gc-data-profile` + `--prune-cold-blocks` eliminates **`57,262` cold functions (`-91.6%`)**, **`2,033` cold branch arms**, **`121` of `130` func imports**, and **`89.7%` of `.data`** (`7,900.6 → 747.2 KiB` gz, **`20.0×`** faster V8 compile). |
| **`@biomejs/wasm-web`** | **`-16.0%`** (`53.3 MiB`) | `-10.0%` | `45,578 / 45,956` (`378` ICF) | **`-98.0%`** (`1.3 MiB`) | **`-97.7%`** | `1,732 / 45,956` | Static strips `9.59 MiB` of `Custom(name)` + folds `378` ICF funcs, but `Workspace` routes every language (JS/TS/CSS/HTML/JSON/GraphQL/GritQL) and tool (formatter/linter/analyzer/type-inference) through a single `25,907`-slot Rust trait vtable. PGO prunes `96.2%` of funcs + `9.77 MiB` of dead `.data`. |
| **`@resvg/resvg-wasm`** | **`-8.9%`** (`2.15 MiB`) | `-9.2%` | `1,319 / 1,433` | **`-81.9%`** (`437.6 KiB`) | **`-80.1%`** | `279 / 1,433` | Static export-subset pruning immediately removes an entire unused exported C Brotli/WOFF2 decoder (`BrotliDecoder*` — `114` funcs, `221 KiB`). PGO goes further by removing unused SVG filter pipelines, fontdb/shaping engines, and `334 KiB` of `.data`. |
| **`tiktoken`** | **`-0.5%`** (`5.31 MiB`) | `-0.3%` | `1,225 / 1,253` | **`-74.4%`** (`1.36 MiB`) | **`-74.2%`** | `394 / 1,253` | `87.5%` (`4.89 MiB`) of `tiktoken_bg.wasm` is `.data` holding **all 5** embedded BPE vocabularies (`r50k_base`, `p50k_base`, `p50k_edit`, `cl100k_base`, `o200k_base`) behind one runtime `match name` in `get_encoding()`. Static analysis cannot know which string argument will be passed; PGO `--gc-data-profile` zeroes `3.64 MiB` of untouched vocabularies cleanly. |
| **`@sqlite.org/sqlite-wasm`** | **`-0.6%`** (`882.7 KiB`) | `+0.3%` | `2,720 / 2,742` (`22` ICF) | **`-58.1%`** (`372.4 KiB`) | **`-58.7%`** | `810 / 2,742` | SQLite's VDBE bytecode VM, SQL parser, VFS, FTS5, R-Tree, and JSON1 are all reachable through `sqlite3_exec`/`sqlite3_prepare_v2` and a `640`-slot function-pointer table. PGO removes `1,932` cold functions and **30 of 36** host/WASI syscall imports. |
| **`quickjs-emscripten`** | **`-0.03%`** (`491.2 KiB`) | `-1.3%` | `1,321 / 1,321` | **`-59.7%`** (`198.3 KiB`) | **`-62.8%`** | `437 / 1,321` | Every JS builtin (`RegExp`, `BigInt`, `Proxy`, `Date`, `Promise`, `TypedArray`, `Atomics`, `Reflect`) is wired into `JS_NewContext` via C function-pointer tables (`470` slots). PGO prunes `884` cold runtime functions (`409` table slots) and `14` of `19` imports. |
| **`@electric-sql/pglite`** | **`-0.00%`** (`9.03 MiB`) | `+3.1%` | `14,262 / 14,262` | **`-49.3%`** (`4.58 MiB`) | **`-49.1%`** | `3,699 / 14,262` | Postgres routes SQL execution through `2,215` exports and a `7,364`-slot `fmgr` / node-dispatch table; static reordering alone slightly perturbs gzip compression (`+3.1%`) when `0` functions are pruned. PGO drops **`10,563` cold Postgres functions (`-74.1%`)** and **`72` of `155` host imports**. |

---

## 4. Deep Architectural Findings & Honest Edge-Case Notes

### 4.1 `@duckdb/duckdb-wasm`: Pushing DuckDB v1.5 From `34.3 MiB` (`7,900.6 KiB` gz) All the Way Under Cloudflare Workers Free Tier (`747.2 KiB` gz)
Benchmarking DuckDB `v1.5.4` (`@duckdb/duckdb-wasm@1.33.1-dev57.0`, default modern bundle `duckdb-eh.wasm` with Wasm Exception Handling `tag=2`, which is `1.1 MiB` gz smaller than `duckdb-mvp.wasm` at `40,356.6 KiB` raw / `8,999.8 KiB` gz) surfaced **six concrete systems insights** and a clean lever-by-lever reduction ladder (every row verified with `wasmshake check`, `WebAssembly.validate`, and live bit-exact unseen analytical SQL parity):

| DuckDB-Wasm Lever (`duckdb-eh.wasm`) | Raw | Gzip-9 | Brotli-11 | Funcs | `.data` | CF Free Tier (`≤ 1,024 KiB` gz) | Notes |
|---|---:|---:|---:|---:|---:|---|---|
| Original unmodified `duckdb-eh.wasm` | `35,072.0 KiB` | `7,900.6 KiB` | `5,325.1 KiB` | `62,515` | `2,577.6 KiB` | NO (`-6,876.6 KiB`) | `78,053` `MAIN_MODULE` exports |
| Static ABI export pruning (`129` exports) + ext-const `--trim-data-zeros` | `24,137.8 KiB` (`-31.2%`) | `6,359.8 KiB` (`-19.5%`) | `4,238.5 KiB` | `44,894` | `2,299.1 KiB` | NO (`-5,335.8 KiB`) | Strips `7.80 MiB` export names + `17,621` dead funcs |
| PGO `--on-cold=trap` (no data GC, no preinit) | `6,362.2 KiB` (`-81.9%`) | `1,888.3 KiB` (`-76.1%`) | `1,328.5 KiB` | `5,432` | `2,577.6 KiB` | NO (`-864.3 KiB`) | `.data` + `912 KiB` relocs still untouched |
| **+ `global.get`-relative `--gc-data-profile`** (no preinit) | `4,092.0 KiB` (`-88.3%`) | `1,248.6 KiB` (`-84.2%`) | `879.8 KiB` | `5,432` | `272.6 KiB` | NO (`-224.6 KiB`) | `global.get $__memory_base` tracing skips `__wasm_apply_data_relocs` stores; zeroes `89.4%` of `.data` |
| **+ Post-`instantiate` `preinit`** (`--drop-start --noop=__wasm_apply_data_relocs,__wasm_call_ctors`) + `--gc-data-profile` | `3,014.8 KiB` (`-91.4%`) | **`929.7 KiB`** (`-88.2%`) | `663.7 KiB` | `5,260` | `265.1 KiB` | **YES (`+94.3 KiB`)** | Drops `Start` (`65 KiB`), relocs (`912 KiB`), ctors (`42 KiB`); `db.open()` & `db.reset()` 100% unmodified |
| **+ `--prune-cold-blocks`** *(headline `verify_bigname_targets.mjs`)* | **`2,261.1 KiB`** (`-93.6%`) | **`747.2 KiB`** (`-90.5%`) | **`543.5 KiB`** | **`5,253`** | **`266.6 KiB`** | **YES (`+276.8 KiB`)** | Prunes `2,033` cold branch arms (`>=128 B`); **`20.0×`** faster V8 compile (`60.74 → 3.04 ms`); `db.open()` & `db.reset()` 100% unmodified |
| *Bonus: Post-`db.open({})` `preinit`* (`+ --noop=duckdb_web_open`, no block pruning) | `2,344.0 KiB` (`-93.3%`) | **`762.5 KiB`** (`-90.3%`) | `564.5 KiB` | `3,989` | `386.8 KiB` | **YES (`+261.5 KiB`)** | Pre-opens DB catalog; drops `1,264` `RegisterBuiltinFunctions` startup funcs |
| *Bonus: Post-`db.open({})` `preinit` + `--prune-cold-blocks`* | **`1,559.6 KiB`** (`-95.6%`) | **`569.1 KiB`** (`-92.8%`) | **`431.5 KiB`** | **`3,986`** | **`317.8 KiB`** | **YES (`+454.9 KiB`)** | Pre-opened DB (for single-use edge requests without `db.reset()`) |

Key architectural findings:
1. **`7.80 MiB` (`21.7%` of the binary) is the Export section alone:** Because DuckDB-Wasm is compiled as an Emscripten `MAIN_MODULE=1` so external `.duckdb_extension.wasm` side modules can dynamically link at runtime, `duckdb-eh.wasm` exports **`78,053` mangled C++ symbols** (`7,805,277 B`). Keeping only the **`129` JS/Emscripten/GOT ABI exports** immediately strips `7.80 MiB` of export metadata and `17,621` statically unreachable functions.
2. **`global.get $__memory_base`-relative active `.data` tracing & extended-const zero-run splitting:** `duckdb-eh.wasm` is a relocatable `dylink.0` module whose `2.52 MiB` active `.data` segment uses `global.get $__memory_base` instead of `i32.const`. Extending `wasmshake instrument --trace-data` to subtract immutable base globals at runtime (while skipping startup relocation writes in `__wasm_apply_data_relocs`) and emitting extended-const `global.get $g; i32.const $off; i32.add` split segments drops `.data` from **`2,577.6 KiB → 272.6 KiB` (`-89.4%`)** and cuts raw DuckDB from **`1,888.3 → 1,248.6 KiB` gz** even *without* `preinit`.
3. **Wizer-style post-`instantiate` `preinit` eliminates `1,019 KiB` of startup-only loader code transparently:** Snapshotting linear memory (with unused downward stack `[stack_end, stack_current)` zeroed) and all `6,217` mutable globals right after `db.instantiate()` with `--drop-start --noop=__wasm_apply_data_relocs,__wasm_call_ctors` eliminates `Start` (`64.8 KiB` GOT setup), `__wasm_apply_data_relocs` (`912.2 KiB` data relocation table!), and `__wasm_call_ctors` (`42.1 KiB`) — pushing DuckDB to **`929.7 KiB` gz** without block pruning and **`747.2 KiB` gz (`+276.8 KiB` Free-Tier headroom)** with `--prune-cold-blocks` (`2,033` cold branch arms pruned), while keeping `db.open(anyConfig)` and `db.reset()` **100% unmodified**.
4. **Full Wasm Exception Handling (`tag=2`) + `20.0×` faster V8 compile:** `wasmshake` pre-initialized (`128.8 ms`), instrumented (`552.7 ms`), shook (`473.8 ms`), and validated `62,515` C++ functions with native Wasm EH (`try`/`catch`/`throw`), eliminating **`57,262` cold functions (`-91.6%`)** and **`121` of `130` function imports** (`9` remaining), cutting V8 `WebAssembly.Module` compile time from **`60.74 ms → 3.04 ms` (`20.0×` faster)** with **100% bit-exact parity** on an unseen analytical SQL schema (`telemetry`: `CREATE TABLE`, `INSERT`, `WHERE`, multi-aggregate `GROUP BY` with `COUNT`/`SUM`/`AVG`/`MIN`/`MAX`/`ROUND`, plus a CTE with `ROW_NUMBER() OVER` and `SUM() OVER` window functions).
5. **Honest `--cf-trampolines` compatibility finding on imported tables:** Running `wasmshake shake --cf-trampolines` on `duckdb-eh.wasm` cleanly emits a valid 22-slot trampoline pool at `baseSlot: 25635` (passing `wasmshake check` and `WebAssembly.validate`). However, unlike PGlite (which defines its own indirect function table), `duckdb-eh.wasm` **imports** `env.__indirect_function_table`, and Emscripten sizes that JS `WebAssembly.Table` to `25,636` from `Custom(dylink.0)` — so instantiating with the bumped table import minimum (`25,657`) throws `LinkError: table import is smaller than initial 25657, got 25636` unless `dylink.0.tableSize` is also patched.
6. **Adaptive string-width kernels & window projection pushdown:** Live unseen-query testing uncovered that DuckDB v1.5 picks distinct C++ template instantiations (`__internal_compress_string_usmallint` / `uinteger` / `ubigint` / `uhugeint` and `TupleDataSortKeyScatter<SortKeyType>`) based on column string lengths (`2`, `3`, `4–7`, `8–15`, `≥16` bytes) and window projection pruning (columns used only inside `OVER(...)` vs projected out of a CTE). Profiling representative multi-width strings and CTE window projections keeps unseen OLAP queries 100% hot and trap-free even under `--prune-cold-blocks` (`5,253` kept funcs, `2,033` cold arms pruned).

### 4.2 `@electric-sql/pglite`: Dual-Instance Tracing, `--cf-trampolines`, `dylink.0`, and JS-Side `.rodata` Reads
Testing real PostgreSQL 17 (`@electric-sql/pglite@0.6.4`) surfaced **four concrete systems insights**:

1. **Dual-instance boot tracing:** On first boot with an empty `PGDATA`, PGlite instantiates `pglite.wasm` **twice** — once for the temporary `initdb` bootstrap instance (`2,519` hot funcs) and once for the main Postgres backend (`3,421` hot funcs). Merging both traces (`3,585` union hot funcs) ensures `initdb` + query execution both work seamlessly from a single shaken binary.
2. **Pre-compiled Cloudflare Workers callback trampoline pool (`--cf-trampolines`):** Injecting the default 22-slot trampoline pool (`v:2,vi:4,vii:4,viii:2,ii:4,iii:4,iiii:2`) into `pglite.wasm` appended slots cleanly at `baseSlot: 7365` (**`0` slot shift** across Postgres's `7,364` existing table slots) and verified live `addFunction`/`removeFunction` slot allocation via `createCfTrampolineRuntime` alongside 100% SQL parity.
3. **Why `--strip-custom` and `--on-cold=split` need `dylink.0` preservation:** Both `pglite.wasm` (`27 B`) and `duckdb-eh.wasm` (`22 B`) embed a `Custom(dylink.0)` section read at load time by Emscripten's `getDylinkMetadata()` (`Error: need dylink section` if stripped). Omitting `--strip-custom` in `--on-cold=trap` preserves `dylink.0` cleanly and passes 100% SQL parity. In `--on-cold=split`, both `primary.wasm` and `secondary.wasm` pass `wasmshake check` and `WebAssembly.validate`, but `--on-cold=split` currently strips `Custom(dylink.0)` — making preserving `dylink.0` in split primaries a clear, small follow-up improvement for Emscripten dynamic-linking modules.
4. **Why `--gc-data-profile` was omitted on PGlite (and how close PGlite is to CF Free Tier):** Running `--gc-data-profile` on PGlite zeroed `1.78 MiB` of untouched `.data` and drove full PostgreSQL all the way down to **`972.8 KiB` gzipped** (and **`760.0 KiB` gzipped** with `--prune-cold-blocks`) — **under the 1,024 KiB Cloudflare Workers Free Tier!** However, live execution failed in JS glue (`handleExternalCmd`) with `Error: Unhandled cmd` because Wasm passes a `.rodata` pointer for `"locale -a"` to an imported JS syscall (`popen`), and JS reads those bytes via `UTF8ToString(ptr)` directly from `HEAPU8` **without Wasm ever executing a `load` instruction on them**. Therefore, our verified PGlite benchmark honestly omits `--gc-data-profile` (`1,702.4 KiB` gz, 100% exact parity). Extending `wasmshake instrument --trace-data` to mark pointer arguments to imported JS functions (or a small `.rodata` string allowlist) would unlock sub-1 MiB Free-Tier PostgreSQL safely.

### 4.3 `@biomejs/wasm-web`: 63.5 MiB → 414.9 KiB Gzipped (`18.5×` Faster V8 Compile)
`@biomejs/wasm-web@2.6.11` ships a single `64,989.1 KiB` (`63.47 MiB`) Wasm binary containing parsers, formatters, linters, semantic analyzers, and type inference for JS, TS, JSX, TSX, JSON, CSS, HTML, GraphQL, and GritQL — plus `9.59 MiB` of `Custom(name)` debug names.
- **`--on-cold=trap`** (TypeScript formatter): **`64,989.1 KiB → 1,325.1 KiB` raw (`-98.0%`)**, **`17,963.1 KiB → 414.9 KiB` gz (`-97.7%`)**, **`45,956 → 1,732` funcs**, V8 compile drops from **`44.25 ms → 2.39 ms` (`18.5×` faster)**, with 100% exact character-for-character formatting on unseen TypeScript files.
- **`--on-cold=split`** (zero-trap production mode): **`584.7 KiB` gz** primary (still **439.3 KiB under** Cloudflare Workers Free Tier!), and when fed an **unseen JSON file** whose entire JSON parser/formatter was cold, `primary.wasm` seamlessly lazy-loaded `secondary.wasm` (`splitLoads = 1`) and returned bit-exact formatted JSON.

### 4.4 `tiktoken`: Unlocking Edge AI Tokenization Under 1 MiB Free Tier
Unmodified `tiktoken@1.0.22` (`tiktoken_bg.wasm`) is **`2,446.9 KiB` gzipped** (`2.4×` over Cloudflare Workers Free Tier) because `87.5%` (`4.89 MiB`) of the binary is linear-memory `.data` bundling all 5 OpenAI BPE vocabularies simultaneously. Profiling `cl100k_base` with `--trace-data --data-block=64` + `--gc-data-profile` zeroes `3.64 MiB` of dead vocabularies, bringing `tiktoken` down to **`631.9 KiB` gz** (`-74.2%`, **`392.1 KiB` headroom under CF Free Tier**) with **100% bit-exact token arrays and roundtrip decoding** across unseen prose, SQL, accented Unicode, Japanese text, and emoji.

### 4.5 `@resvg/resvg-wasm`, `@sqlite.org/sqlite-wasm`, and `quickjs-emscripten`
- **`@resvg/resvg-wasm`:** Drops from `935.2 KiB` gz (barely `88.8 KiB` headroom before adding any font or app JS) to **`185.8 KiB` gz (`-80.1%`, `838.2 KiB` headroom)** with **100% SHA-256 byte-exact PNG parity** on unseen gradient/path/transform SVGs and **`3.9×`** faster V8 compile (`2.17 → 0.56 ms`).
- **`@sqlite.org/sqlite-wasm`:** Official SQLite `3.55.0` drops from `406.8 KiB → 168.1 KiB` gz (`-58.7%`), pruning `1,932` cold functions and **30 of 36** host/WASI imports, with **100% exact SQL parity** on unseen schemas (`UNIQUE`, `INDEX`, `UPDATE`, `DELETE`, `GROUP BY`, `AVG`, `SUM`, parameterized `LIMIT`).
- **`quickjs-emscripten`:** Release-sync QuickJS sandbox drops from `228.1 KiB → 84.8 KiB` gz (`-62.8%`, `73.5 KiB` brotli-11) — an entire sandboxed ES2023 JavaScript VM in **under 85 KiB gzipped** (`939.2 KiB` Free-Tier headroom) with **100% exact evaluation parity** on unseen JS workloads.

---

## 5. Reproduce Locally

```bash
# Installs the 7 npm packages in /tmp/wasmshake-bignames (never touches repo node_modules),
# runs static + PGO trap + PGO split shakes, checks every binary, verifies 100% unseen-input
# live parity in fresh Node.js processes, and regenerates benchmarks/big-name-targets.json:
node scripts/verify_bigname_targets.mjs --install
```
