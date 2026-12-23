# Plan 006: Introduce explicit stability tiers, profile-weighted C³/CDSort layout, dynamic-Huffman gzip, `local.tee` DAG extraction, and ICF local-index canonicalization

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 633b57f..HEAD -- src/main.odin README.md src/wasm/reorder.odin src/wasm/edge.odin src/wasm/egraph.odin src/wasm/icf.odin src/wasm/compact.odin src/wasm/shake.odin tests/wasmshake_test.odin`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition.

## Status

- **Priority**: P2
- **Effort**: L
- **Risk**: MED
- **Depends on**: none (if Plan 001 has landed, coordinate ICF/egraph certificate rules per Maintenance Notes)
- **Category**: perf | dx | docs
- **Planned at**: commit `633b57f`, 2026-12-23

## Why this matters

Right now `wasmshake` exposes ~20 CLI subcommands on the same shelf with no stability contract, mixes raw-byte vs compressed-byte vs streaming-warmup layout objectives in `reorder.odin`, uses fixed-Huffman DEFLATE in `edge.odin` (over-estimating Cloudflare Workers gzip budgets by ~10–18%), duplicates shared subexpressions in `egraph.odin`'s tree extraction, and misses identical functions in `icf.odin` whenever two clones only differ in local-variable numbering. Addressing these five items simultaneously protects `wasmshake`'s core trust while measurably improving served (gzip/brotli + V8 warm-up) metrics.

## Current state

- `src/main.odin` — `print_usage` (lines 10–72) lists all 20 subcommands flat with no stability tier labels, and `--report-json` emits no `"tier"` field; experimental commands (`gpu-lift`, `to-js`, `fuse`, `specialize`, `component`) run without any experimental warning/opt-in.
- `README.md` (lines 1–41) — presents WebGPU lifting alongside verified tree-shaking without a stability matrix.
- `src/wasm/reorder.odin` — `reorder_module_funcs` (lines 140–265) unconditionally packs call-count `>= 3` functions into 1-byte LEB128 slots (`< 128`), then runs unweighted DFS from exports/start, ignoring `profile_hot_defs` and conflating raw-size packing with compressed-size / streaming-warmup locality.
- `src/wasm/edge.odin` — `gzip_compress_fixed` (lines 140–239) emits `BTYPE=01` (fixed Huffman DEFLATE, lines 164–166), inflating `shakenWasmGzipBytes` vs real `gzip -9` / Cloudflare edge compression.
- `src/wasm/egraph.odin` — `eg_compute_costs` (lines 805–845) and `eg_emit_class` (lines 900–935) perform pure tree extraction: if two operands of an expression point to the same e-class (e.g. `(x * 3) ^ ((x * 3) >> 5)`), tree extraction emits `x * 3` twice instead of sharing it via `local.tee`!
- `src/wasm/icf.odin` — `compute_icf` (lines 115–145) normalizes `func_map` and `type_map` via `rewrite_code_body`, but never canonicalizes local variable indices (`local.get/set/tee` and local declaration order) in first-use order!
- `src/wasm/compact.odin` — compacts dead locals (`compact_code_body`), but does not sort live non-parameter locals by descending access frequency (so hot locals land in 1-byte LEB128 slots `0..127` / `0..15` for better LZ77/Brotli entropy).

Key excerpts from live files:

```odin
// src/wasm/reorder.odin:204-214
	// 2a. Pack top frequently-called functions into 1-byte LEB128 slots (< 128) when beneficial.
	leb1_slots := 128 - int(m.n_func_imports)
	if leb1_slots > 0 && n_defs > leb1_slots {
		Hot_Item :: struct { di: int, cnt: int }
		hot := make([dynamic]Hot_Item, 0, n_defs)
		defer delete(hot)
		for di in 0 ..< n_defs {
			if call_count[di] >= 3 {
				append(&hot, Hot_Item{di = di, cnt = call_count[di]})
			}
		}
```

```odin
// src/wasm/edge.odin:164-166
	// Single final fixed-Huffman DEFLATE block: BFINAL=1, BTYPE=01
	bw_put(&bw, 1, 1)
	bw_put(&bw, 1, 2)
```

```odin
// src/wasm/icf.odin:124-130
			saved := res.canon_func[fidx]
			res.canon_func[fidx] = SELF_SENTINEL
			remap := Index_Remap{
				func_map = res.canon_func,
				type_map = rc.canon_type,
			}
			norm, rerr := rewrite_code_body(m.codes[di], &remap)
```

## Commands you will need

| Purpose | Command | Expected on success |
|---|---|---|
| Build CLI (`-vet`) | `make build` | exit 0 |
| Odin unit tests (`-vet`) | `make test` | exit 0 |
| Proposal V8 suite | `make test-proposals` | exit 0 |
| Differential fuzzer | `node scripts/fuzz_wasmshake.mjs` | exit 0 |
| Gzip verification against Node `zlib.gunzipSync` | `node -e "const z=require('zlib'), fs=require('fs'); ..."` | exact byte round-trip |

## Scope

**In scope**:
- `src/main.odin` (group `--help` by `Stable` / `Beta` / `Experimental`, emit `"tier"` in `--report-json`, add `--layout=compressed|warmup|raw`, emit one-line stderr notice for `experimental` subcommands unless `--quiet`, add `did-you-mean` Levenshtein suggestions on `--strict-exports` unknown export error)
- `README.md` (add concise Stability Tiers table)
- `src/wasm/reorder.odin` + `src/wasm/shake.odin` (add `Layout_Mode :: enum { Compressed, Warmup, Raw }`, wire `profile_hot_defs` into pure-Odin C³/CDSort call-graph clustering, move LEB1 hot-packing to `.Raw` only)
- `src/wasm/compact.odin` (sort live non-parameter locals by descending access frequency within each value type so hot locals take the lowest indices)
- `src/wasm/edge.odin` (upgrade `gzip_compress_fixed` to RFC 1951 `BTYPE=10` Dynamic Huffman DEFLATE with canonical length-limited `<= 15`-bit codes)
- `src/wasm/egraph.odin` (add `local.tee` DAG extraction pass for shared multi-use e-classes when reusing a scratch local saves bytes)
- `src/wasm/icf.odin` (canonicalize non-parameter local indices in first-use order per value type during ICF hashing/equality comparison)
- `tests/wasmshake_test.odin` (unit tests for all five upgrades)

**Out of scope** (do NOT touch):
- `src/wasm/verify_shake.odin` — do not alter translation validation logic here.
- `packages/wasmshake-plugin/wasmshake.wasm` — do not rebuild the bundled Wasm binary in this plan.
- Full Cranelift ægraph (levelized SSA) rewrite of `egraph.odin` — deferred to a later plan; this plan adds DAG extraction cleanly on top of the existing `E_Graph`.

## Git workflow

- Branch: `advisor/006-stability-tiers-and-engine-aware-layout`
- Commit per step; message style: `cli: ...` / `reorder: ...` / `edge: ...` / `egraph: ...` / `icf: ...`
- Do NOT push or open a PR unless instructed.

## Steps

### Step 1: Explicit stability tiers in `src/main.odin` & `README.md` + `did-you-mean` for `--exports`

1. Define `Command_Tier :: enum { Stable, Beta, Experimental }` in `src/main.odin`:
   - **Stable**: `shake`, `verify-shake`, `heal`, `inspect`, `bloat`, `check`, `dts`, `attest`, `verify-attest`, `instrument`, `split`, `shrink-repro` (if present).
   - **Beta**: `preinit`, `defrag`, `edge`, `tier`, `bridge`, `expose-globals`.
   - **Experimental**: `gpu-lift`, `to-js`, `fuse`, `specialize`, `component`.
2. Update `print_usage()` to group commands cleanly under `Stable commands:`, `Beta commands:`, and `Experimental commands:`.
3. Include `"tier": "stable" | "beta" | "experimental"` in `--report-json` outputs, and print a single non-fatal stderr note (`note: '<cmd>' is experimental; output contract may change`) when running an `Experimental` command without `--quiet` (do NOT break existing scripts/CI exit codes!).
4. Add a small Levenshtein `did_you_mean(name, exports)` helper in `src/main.odin` when `--strict-exports` fails with `.Unknown_Export` (e.g., `unknown export "add_num" (did you mean "add_nums"?)`).
5. Add a compact **Stability tiers** table to `README.md`.

**Verify**: `make build && ./wasmshake --help | grep -E "Stable commands|Beta commands|Experimental commands"` → exits 0 and prints all three tier headers.

### Step 2: Profile-weighted C³/CDSort layout in `src/wasm/reorder.odin` & frequency-sorted locals in `src/wasm/compact.odin`

1. In `src/wasm/reorder.odin`, add:
   ```odin
   Layout_Mode :: enum u8 {
       Compressed = 0, // LZ77/Brotli-friendly: call-graph C³ clusters + type/size grouping, NO LEB1 hot-packing scatter
       Warmup     = 1, // Streaming-compile-first: profile-hot C³ clusters at front, pathological huge bodies pushed to tail
       Raw        = 2, // Raw-byte optimal: LEB1 hot-packing (< 128) + DFS locality (legacy behavior)
   }
   ```
   Extend `reorder_module_funcs(m: ^Module, mode := Layout_Mode.Compressed, hot_defs: []bool = nil, allocator := context.allocator)`:
   - Implement a pure-Odin **C³ (`Call-Chain Clustering`, Ottoni & Maher CGO '17 / `lld/ELF/CallGraphSort.cpp`)**:
     - Build weighted directed call graph `weight(u -> v)` (if `hot_defs` is provided, weight hot-to-hot edges `100`, hot-to-cold `1`, cold-to-cold `5`; without profile, weight by static call-site count).
     - Sort functions by descending `(is_hot, incoming_weight / max(body_size, 16))` density.
     - Greedily merge clusters `(C_pred, C_u)` along the highest-weight incoming edge when `combined_size <= 64 KiB` and density stays within `8x` of the hotter cluster.
     - In `.Warmup` mode: emit clusters containing `hot_defs` first (ordered by descending density), push pathological giant bodies (`len(body) > 32 KiB`) to the very end so streaming compilers compile startup paths first!
     - In `.Compressed` mode: order clusters by `(dominant_func_type, size_bucket)` after C³ chaining, skipping LEB1 hot-packing (which scatters callers/callees and hurts Brotli/Gzip!).
     - In `.Raw` mode: preserve existing LEB1 `< 128` packing + DFS.
   - Wire `--layout=compressed|warmup|raw` (default `compressed` when `--reorder-funcs` is passed) in `src/wasm/shake.odin` and `src/main.odin`.
2. In `src/wasm/compact.odin`:
   - Count `local.get`/`local.set`/`local.tee` hits per non-parameter local during `compact_code_body`, and assign new non-parameter local indices in descending access-frequency order (grouping identical valtypes in the local declaration header to keep the locals vector tiny while giving hot locals indices `< 128`).

**Verify**: `make build && make test && node scripts/fuzz_wasmshake.mjs` → exits 0.

### Step 3: Upgrade `edge.odin` gzip encoder to RFC 1951 Dynamic Huffman (`BTYPE=10`)

1. In `src/wasm/edge.odin`, replace `gzip_compress_fixed` with `gzip_compress_dynamic` (keep `gzip_compress_fixed` as fallback for tiny inputs `< 128 B` where the dynamic header costs more than it saves):
   - Stage 1: run the existing LZ77 matcher to produce a token buffer `(literal | (length, dist))` while tallying `lit_freq[286]` and `dist_freq[30]` (including `lit_freq[256] = 1` for EOB).
   - Stage 2: build canonical length-limited Huffman bit-lengths (`max_bits = 15` for lit/len & dist, `max_bits = 7` for code-length alphabet `0..18`) via a simple pure-Odin package-merge or Kraft-tree depth-clamping pass + RLE encoding of the code-length sequence (`16`/`17`/`18`).
   - Stage 3: emit RFC 1951 `BFINAL=1, BTYPE=10`, `HLIT`, `HDIST`, `HCLEN`, code-length alphabet in spec order `{16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15}`, encoded lit+dist code lengths, then Huffman-coded LZ77 tokens + EOB + CRC32 + ISIZE.
   - Choose `min_size(fixed, dynamic)` so output is NEVER larger than fixed Huffman!
2. Verify exact RFC 1952 decompression round-trip using Node's `zlib.gunzipSync` across small, medium, incompressible-random, and real `.wasm` buffers (`wasmshake.wasm`), asserting `dynamic_len < fixed_len` by at least 8% on `wasmshake.wasm`!

**Verify**: `make build && make test` + Node `zlib.gunzipSync` round-trip test → exits 0, byte-for-byte identical decompression and smaller compressed size.

### Step 4: Add `local.tee` DAG extraction in `src/wasm/egraph.odin`

1. In `src/wasm/egraph.odin`:
   - Before emitting a rewritten pure run, count how many times each `best_node` e-class `rc` is referenced across the extracted DAG (`use_count[rc]`).
   - Identify non-trivial shared subexpressions (`use_count[rc] >= 2`, `best_cost >= 4`, non-leaf, does NOT depend on `Stack_Slot`, and whose result type `i32` or `i64` is statically known from `n.kind`).
   - Compute exact byte savings of materializing `rc` into a newly appended typed scratch local `$tmp`:
     - Tree emission cost: `use_count * subtree_bytes`
     - DAG emission cost: `subtree_bytes + len(local.tee $tmp) + (use_count - 1) * len(local.get $tmp)` + local-decl overhead (2–3 bytes if a new local group is needed).
   - When DAG emission strictly saves bytes over BOTH tree emission AND the original span:
     - Append the scratch local(s) to the function body's locals header in `superopt_code_body`, emit `local.tee $tmp` on the first visit to `rc`, and emit `local.get $tmp` on every subsequent visit to `rc`!
   - Guard carefully: never share an e-class containing `Stack_Slot`, and never break stack-height balance across multiple roots on `stack`.

**Verify**: `make build && make test && node scripts/fuzz_wasmshake.mjs` → exits 0, 0 parity failures.

### Step 5: Add local-index canonicalization to `src/wasm/icf.odin`

1. In `src/wasm/icf.odin`:
   - Before hashing/comparing function bodies in `compute_icf`, canonicalize non-parameter local indices (`idx >= n_params`) in **first-use order**:
     - Expand the function's local declaration types (`expand_locals` from `verify_shake.odin` or a shared helper in `compact.odin`).
     - Scan instructions once; assign each encountered non-parameter local `x >= n_params` a canonical index `n_params + next_rank` in first-use order, recording its canonical valtype sequence `[type_of(canon_0), type_of(canon_1), ...]`.
     - Rewrite `local.get/set/tee` immediates in `norm` to canonical indices AND normalize the locals declaration header of `norm` to `[canon_local_types...]` (dropping unreferenced locals from the canonical key!).
   - Keep parameter indices (`0 ..< n_params`) strictly fixed (parameters are part of the ABI signature).
   - Two functions with identical types and identical logic whose locals were allocated in different orders (e.g., `(local i32 i64)` vs `(local i64 i32)`) now hash and compare equal and fold under `--icf=safe` / `--icf=all`!

**Verify**: `make build && make test && make test-proposals && node scripts/fuzz_wasmshake.mjs` → all exit 0.

## Test plan

Model unit tests after existing `test_icf_*`, `test_superopt_*`, `test_reorder_*`, and `test_edge_*` tests in `tests/wasmshake_test.odin`:
1. `test_icf_local_index_canonicalization`: two functions with identical signature `(i32, i32) -> i32`, swapped local declarations `(local i32 i64)` vs `(local i64 i32)` and swapped `local.get/set` indices → `compute_icf(..., .Safe)` folds them (`folded_funcs == 1`), and both produce identical outputs in V8.
2. `test_egraph_dag_local_tee_cse`: pure run computing `((x * 13) + 7) ^ (((x * 13) + 7) >> 3)` → `superopt_code_body` extracts via `local.tee`, strictly shrinks below both original and tree-only extraction, and validates + matches original semantics.
3. `test_edge_dynamic_huffman_gzip_smaller_and_valid`: compresses a 16 KiB repetitive Wasm-like payload and verifies header/trailer, `len(dyn) < len(fixed)`, and valid RFC 1952 stream (plus Node `zlib.gunzipSync` check in verification command).
4. `test_reorder_c3_warmup_vs_compressed`: module with hot call chain `A -> B -> C` + giant cold 40 KiB function `D`; `.Warmup` places `A, B, C` contiguously before `D`; `.Compressed` avoids LEB1 scatter; both preserve semantics and pass `verify_shake`.
5. `test_compact_frequency_sorted_locals`: function with 140 locals where local 135 is used 20 times and local 5 is used once → `compact_code_body` assigns local 135 to a 1-byte LEB128 index `< 128` and shrinks code size.

Verification: `make build && make test && make test-proposals && node scripts/fuzz_wasmshake.mjs` → all pass.

## Done criteria

- [ ] `make build` exits 0 with zero `-vet` warnings
- [ ] `make test` exits 0 with all 5 new tests passing
- [ ] `make test-proposals` and `node scripts/fuzz_wasmshake.mjs` exit 0
- [ ] `./wasmshake --help` displays `Stable`, `Beta`, and `Experimental` command groups
- [ ] `./wasmshake edge packages/wasmshake-plugin/wasmshake.wasm -o /tmp/edge_dyn_gz --exports=memory,ws_out_len --quiet` succeeds and `node -e "const z=require('zlib'), fs=require('fs'); ..."` confirms dynamic gzip round-trips cleanly
- [ ] No files outside the in-scope list are modified (`git status`)
- [ ] `plans/README.md` status row for Plan 006 updated

## STOP conditions

Stop and report back (do not improvise) if:
- Any excerpt in "Current state" does not match the live code.
- Dynamic Huffman DEFLATE fails `zlib.gunzipSync` on ANY test input (check Kraft inequality `sum(2^(max_bits - len)) == 2^max_bits` and canonical code bit-reversal; never ship invalid DEFLATE!).
- `local.tee` DAG extraction in `egraph.odin` causes ANY failure in `scripts/fuzz_wasmshake.mjs` (1,200 differential cases) — stop and inspect stack balance / local type inference.
- Adding stderr tier notices breaks a script that parses combined stdout/stderr — ensure notices go strictly to `os.stderr` and are suppressed under `--quiet` or `--report-json`.
- Any step's verification fails twice after a reasonable fix attempt.

## Maintenance notes

- **Future interactions**: If Plan 001 (WSV1) is already landed, update `WSV1_SEC_ICF` to allow local-index permutation checking (using `Local_Map` in `verify_shake.odin`) and add `Local_Tee_Share` to `Wsv1_Egraph_Rule`.
- **PR scrutiny**: Verify `icf.odin` local canonicalization ONLY permutes non-parameter locals (`idx >= n_params`) and NEVER folds two functions whose swapped locals have incompatible types. Verify `egraph.odin` updates the locals vector header consistently whenever adding a scratch local.
- **Explicitly deferred**: Anti-cliff giant-`br_table` bisection and Cranelift-style levelized ægraph refactor of `egraph.odin`.
