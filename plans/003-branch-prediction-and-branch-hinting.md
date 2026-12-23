# Plan 003: Add Ball–Larus static branch prediction, Wasm 3.0 `metadata.code.branch_hint`, zero-profile splitting, top-K `call_indirect` PICs, and Markov chunk prefetching

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 633b57f..HEAD -- src/wasm/branch_pred.odin src/wasm/branch_hint.odin src/wasm/module.odin src/wasm/instrument.odin src/wasm/shake.odin src/wasm/split.odin src/wasm/bytecode.odin src/wasm/opt.odin src/main.odin packages/wasmshake-plugin/split-runtime.mjs packages/wasmshake-plugin/split-runtime.test.mjs packages/wasmshake-plugin/index.d.ts tests/wasmshake_test.odin`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition.

## Status

- **Priority**: P2
- **Effort**: L
- **Risk**: LOW
- **Depends on**: none (pairs well with Plan 001 for certifying top-K PICs)
- **Category**: perf | direction
- **Planned at**: commit `633b57f`, 2026-12-23

## Why this matters

Right now `wasmshake` cannot guide V8/SpiderMonkey/Wasmtime's native branch layout, requires a PGO trace before `--on-cold=split` can split anything, only devirtualizes monomorphic (`match_slots == 1`) `call_indirect` sites, and leaves `split-runtime.mjs` prefetching entirely manual despite `manifest.json` already emitting `prefetchHints`. Adding Ball–Larus/Wu–Larus static branch frequency estimation, Wasm 3.0 `metadata.code.branch_hint` read/write support (shipping in Chrome M136, Firefox, Wasmtime 46, and LLVM), confidence-gated zero-profile splitting, top-K polymorphic `call_indirect` PICs (falling back to the original `call_indirect`), and a TAGE-style Markov chunk prefetcher unlocks immediate runtime & startup speedups with zero semantic risk.

## Current state

- `src/wasm/module.odin` — custom sections are stored in `m.customs` with `after_sec: u8` (`module.odin:84-89`). Per the Wasm 3.0 Branch Hinting spec, `metadata.code.branch_hint` MUST appear immediately **before** the Code section (`SECTION_CODE = 10`) and encode per-function `(func_idx, [(byte_offset_in_body, 1, hint_byte)])` in ascending function & offset order.
- `src/wasm/instrument.odin` — Pass A (`--trace-data`), Pass B (`--trace-blocks`, `find_block_sites`, lines 875–905), and `parse_profile_data` (line 1784). Currently has no Pass C (`call_indirect` slot histogram).
- `src/wasm/shake.odin` — `devirt` (lines 1268–1350) only fires when `match_slots == 1` (guarded) or `same_func` (unchecked), emitting `if (type $t) call $f else unreachable end` in `bytecode.odin:371-388`. Custom section pass-through is at lines 1995–2024.
- `src/wasm/split.odin` — `split_module` / `split_module_multi` emit `manifest.json` with `"prefetchHints":[...]` at lines 3074–3078, but require a dynamic `--profile` trace (`Profile_Data`).
- `packages/wasmshake-plugin/split-runtime.mjs` — `instantiateMultiSplitWasmSync` / `instantiateMultiSplitWasm` (lines 246–409) expose manual `prefetchChunk(chunkName)` backed by `prefetchedModules`, but never read `manifest.chunks[i].prefetchHints` or adaptively predict the next chunk from load history.
- `src/wasm/opt.odin` — peepholes (lines 250–350) do not yet perform entropy-gated `if/else` ↔ `select` selection.

Key excerpts from live files:

```odin
// src/wasm/instrument.odin:13-20
Instrument_Options :: struct {
	trace_data:      bool,
	data_block_size: int, // default DEFAULT_DATA_BLOCK_SIZE (256)
	trace_blocks:    bool,
	min_block_func:  int, // default DEFAULT_MIN_BLOCK_FUNC (256)
	min_block_arm:   int, // default DEFAULT_MIN_BLOCK_ARM (24)
	trace_mem_hwm:   bool,
}
```

```odin
// src/wasm/split.odin:3074-3079
		ms_append_str(&mb, `],"prefetchHints":[`)
		for hn, hi in ch.prefetch_hints {
			if hi > 0 { append(&mb, ',') }
			ms_append_json_str(&mb, hn)
		}
		ms_append_str(&mb, `]}`)
```

```javascript
// packages/wasmshake-plugin/split-runtime.mjs:299-305
  const prefetchChunk = async (chunkName) => {
    const meta = chunksByName.get(chunkName);
    if (!meta || loadedIds.has(meta.id) || prefetchedModules.has(meta.name)) return;
    const raw = await Promise.resolve(loadChunkBytes(meta));
    const mod = raw instanceof WebAssembly.Module ? raw : await WebAssembly.compile(raw);
    prefetchedModules.set(meta.name, mod);
  };
```

Specification & soundness constraints:
1. **`metadata.code.branch_hint` binary encoding** (WebAssembly Branch Hinting proposal, part of Wasm 3.0):
   - Custom section name: `"metadata.code.branch_hint"`, emitted **immediately before** `SECTION_CODE` (in `encode_module`, write it right before section 10; drop stale copies if body offsets changed without regeneration!).
   - Payload: `vec(func_branch_hints)` where each entry is `(func_idx: uleb32, vec(branch_hint))` and each `branch_hint` is `(instr_offset: uleb32, len_1: uleb32 (= 1), hint: u8 (0 = unlikely, 1 = likely))`.
   - `instr_offset` is measured from the **start of the function body** (including the locals vector prefix, matching `code_spans` body slice offset) and MUST point directly to a `0x04` (`if`) or `0x0D` (`br_if`) opcode!
   - Branch hints are **pure metadata**: invalid or mis-offset hints are ignored by engines or fail validation in strict tools, and branch hints MUST NEVER be used to prune code into `unreachable` (only to emit hints, order layout, or outline cold arms in `.Split` mode).
2. **Top-K `call_indirect` PICs**: Every PIC chain MUST end with the exact original `call_indirect (type $t) (table $tbl)` fallback (preserving 100% identical runtime behavior even if dynamic slot distribution shifts!).

## Commands you will need

| Purpose | Command | Expected on success |
|---|---|---|
| Build CLI (`-vet`) | `make build` | exit 0 |
| Odin unit tests (`-vet`) | `make test` | exit 0 |
| Proposal V8 suite | `make test-proposals` | exit 0 |
| Differential fuzzer | `node scripts/fuzz_wasmshake.mjs` | exit 0 |
| Multi-split & plugin smoke | `node --test packages/wasmshake-plugin/*.test.mjs` | exit 0 (after adding runtime test) |

## Scope

**In scope**:
- `src/wasm/branch_pred.odin` (create — Ball–Larus/Wu–Larus static CFG branch probability + Jacobsen confidence estimator over Wasm structured control flow)
- `src/wasm/branch_hint.odin` (create — Wasm 3.0 `metadata.code.branch_hint` parser, validator, offset-remapper, and emitter)
- `src/wasm/module.odin` (ensure `encode_module` places `metadata.code.branch_hint` immediately before `SECTION_CODE`)
- `src/wasm/instrument.odin` (add Pass C `--trace-indirect`: per-site top-K `call_indirect` slot histogram globals + JS/JSON serialization)
- `src/wasm/bytecode.odin` (support emitting top-K guarded PIC chain on `call_indirect` falling back to original `call_indirect`)
- `src/wasm/shake.odin` (add `--emit-branch-hints`, consume existing `metadata.code.branch_hint` for outlining/layout, wire top-K PICs from Pass C profile)
- `src/wasm/split.odin` (add confidence-gated zero-profile splitting `--split-static` using `branch_pred.odin` `HI >= 0.85` cold arms/functions)
- `src/wasm/opt.odin` (add entropy-gated pure `if/else` → `select` rule: fire only when `taken_p in [0.40, 0.60]`, skip skewed branches)
- `src/main.odin` (wire `--emit-branch-hints`, `--trace-indirect`, `--pic-k=N`, `--split-static` CLI flags)
- `packages/wasmshake-plugin/split-runtime.mjs` + `packages/wasmshake-plugin/index.d.ts` (add TAGE-style geometric-history Markov chunk prefetcher with `autoPrefetch` option)
- `packages/wasmshake-plugin/split-runtime.test.mjs` (create — `node:test` tests for Markov chunk prefetcher)
- `tests/wasmshake_test.odin` (unit tests for static prediction, branch hints, zero-profile split, and top-K PICs)

**Out of scope** (do NOT touch):
- `src/wasm/verify_shake.odin` — `metadata.code.branch_hint` is a custom section and already 100% `verify-shake`-clean; do not modify `verify_shake.odin` in this plan.
- `src/wasm/reorder.odin` — C³/CDSort layout belongs to Plan 006.
- `packages/wasmshake-plugin/vite.mjs` — bundler integration belongs to Plan 004.

## Git workflow

- Branch: `advisor/003-branch-prediction-and-branch-hinting`
- Commit per step; message style: `branch-hint: ...` / `split: ...`
- Do NOT push or open a PR unless instructed.

## Steps

### Step 1: Implement Ball–Larus / Wu–Larus static CFG frequency & confidence estimator in `src/wasm/branch_pred.odin`

1. Implement `predict_body_branches(m: ^Module, def_idx: int, incoming_hints: []Branch_Hint = nil) -> []Branch_Prediction`:
   ```odin
   Branch_Prediction :: struct {
       body_offset: int, // byte offset from start of function body (incl. locals)
       op:          u8,  // 0x04 (if) or 0x0D (br_if)
       taken_prob:  f32, // [0.0, 1.0] probability branch/then-arm is taken
       confidence:  f32, // [0.0, 1.0] Jacobsen confidence score
   }
   ```
2. Apply classic Ball–Larus ('93) / Wu–Larus ('94) structured Wasm heuristics combined via Dempster–Shafer rule:
   - **Trap/Abort/Throw heuristic (taken_p = 0.02, conf = 0.95)**: arm terminates in `unreachable` (`0x00`), `throw` (`0x08`), `throw_ref` (`0x0A`), or calls an import/function whose name matches `panic|abort|trap|oom|fail|assert|unreachable|__assert_fail`.
   - **Loop back-edge heuristic (taken_p = 0.88, conf = 0.80)**: `br_if` targeting an enclosing `loop` (`0x03`) vs exiting an enclosing `block` (`0x02`) wrapping a `loop` (`0.12`, conf `0.75`).
   - **Null / zero guard heuristic (taken_p = 0.15, conf = 0.65)**: `if`/`br_if` immediately preceded by `i32.eqz` (`0x45`) or `ref.is_null` (`0xD1`) guarding an early `return` (`0x0F`) or error code (`i32.const <0`).
   - **Error-code comparison heuristic (taken_p = 0.10, conf = 0.70)**: `i32.lt_s` against `0` (`< 0`) leading to early `return`.
   - **Incoming `metadata.code.branch_hint` override**: if the input module already had a hint at `body_offset`, fold it in with `conf = 0.85`.
   - **PGO `--trace-blocks` override**: if a block trace marks one arm hot and the sibling arm cold, set `taken_prob = 0.99`/`0.01`, `conf = 0.98`.

**Verify**: `make build && make test` → exits 0.

### Step 2: Implement Wasm 3.0 `metadata.code.branch_hint` reader & writer in `src/wasm/branch_hint.odin`

1. Implement `parse_branch_hints(payload: []u8, m: ^Module) -> (Branch_Hint_Map, Error)` validating ascending `func_idx`, ascending `instr_offset`, `len == 1`, `hint in {0, 1}`, and that `m.codes[def_idx][instr_offset]` is `0x04` or `0x0D`.
2. Implement `encode_branch_hints(hints: []Func_Branch_Hints) -> []u8` producing the canonical `"metadata.code.branch_hint"` custom section payload (`raw_full` starting with name `"metadata.code.branch_hint"`).
3. Update `encode_module` in `src/wasm/module.odin` so any custom section with `name == "metadata.code.branch_hint"` is emitted immediately **before** `SECTION_CODE` (not after `SECTION_DATA`).
4. In `src/wasm/shake.odin`, add `emit_branch_hints: bool` on `Shake_Options` (CLI `--emit-branch-hints`). After final code bodies are produced (post-compaction/opt/reorder!), run `predict_body_branches` (blending PGO `--trace-blocks` + static heuristics + preserved input hints), emit hints for every branch with `confidence >= 0.75 && (taken_prob >= 0.85 || taken_prob <= 0.15)`, and attach the custom section (even when `--strip-custom` strips debug sections, if `--emit-branch-hints` is explicitly requested!). Drop any stale input `metadata.code.branch_hint` if not regenerated.

**Verify**: `make build && make test` → exits 0; Node 24 `WebAssembly.validate` accepts emitted `metadata.code.branch_hint` binary AND `wasmshake verify-shake` accepts it cleanly!

### Step 3: Add confidence-gated zero-profile splitting (`--split-static`) in `src/wasm/split.odin`

1. Add `static_split: bool` and `static_conf_threshold: f32` (default `0.85`) to `Split_Options` / CLI `wasmshake split <in.wasm> --split-static --split-dir=<dir>` (no `--profile` required!).
2. Classify functions & cold arms using `branch_pred.odin`:
   - Reachable only through `HI`-confidence (`confidence >= 0.85 && taken_prob <= 0.10`) cold branches (panic/error/formatting/rare cold arms) → mark cold for **`.Split` mode ONLY** (never `.Trap` mode without an explicit profile!).
   - `MED` (`0.55 <= conf < 0.85`) and `LOW` (`conf < 0.55`) stay in primary.
3. Reuse `split_module` / `split_module_multi` to emit `primary.wasm` + `secondary.wasm` (or chunks) with zero changes to the runtime contract.

**Verify**: `make build && make test` → exits 0; unit test splits a synthetic module containing a hot path + panic/cold formatting helper without any trace file and verifies both hot and cold calls return exact original results.

### Step 4: Add Pass C (`--trace-indirect`) + Top-K polymorphic `call_indirect` PICs

1. In `src/wasm/instrument.odin`:
   - Add `trace_indirect: bool` to `Instrument_Options`.
   - For each `call_indirect` site `s` (indexed deterministically `0 ..< N_sites`), allocate `K = 4` pairs of mutable `i32` globals `(slot_k, count_k)` (a tiny Space-Saving/Misra-Gries top-4 sketch per site, bounded memory!) and inject a small helper call `$__ws_rec_icall(site, slot) -> slot` right before `call_indirect`.
   - Export `__wasmshake_num_icall_sites`, `__wasmshake_get_icall_slot(site, k)`, `__wasmshake_get_icall_count(site, k)` and parse optional `"indirect_trace"` in `parse_profile_data`.
2. In `src/wasm/bytecode.odin` and `src/wasm/shake.odin`:
   - Add `pic_k: int` (`--pic-k=N`, default `0` = off, recommended `2`, max `4`) on `Shake_Options`.
   - For a `call_indirect (type $t) (table $tbl)` site whose Pass C profile has top-`K` slots `(s_0, f_0), ..., (s_{m-1}, f_{m-1})` covering `>= 80%` of calls (and verified static table slots with matching signature), emit frequency-ordered guarded direct calls using a scratch `i32` local `$idx`:
     ```wat
     local.tee $idx
     i32.const s_0
     i32.eq
     if (type $t)
       call $f_0
     else
       local.get $idx
       i32.const s_1
       i32.eq
       if (type $t)
         call $f_1
       else
         local.get $idx
         call_indirect (type $t) (table $tbl)
       end
     end
     ```
   - Note: preserves 100% exact semantics for ALL slots (including unseen slots, out-of-bounds traps, null traps, and signature-mismatch traps!).
3. In `src/wasm/opt.odin`: add entropy-gated `if/else` → `select` rewrite for pure 1-instruction arms ONLY when `branch_pred.odin` reports `taken_prob in [0.40, 0.60]` (skipping predictable skewed branches).

**Verify**: `make build && make test && make test-proposals` → exits 0.

### Step 5: Implement TAGE-style geometric-history Markov chunk prefetcher in `packages/wasmshake-plugin/split-runtime.mjs`

1. In `packages/wasmshake-plugin/split-runtime.mjs`:
   - Add an internal `createMarkovPrefetcher(manifest, prefetchChunk)` maintaining transition frequency maps for geometric history lengths `L = 1, 2, 3` (chunk-id sequences → `Map<nextChunkName, count>`).
   - On each `loadChunkById(chunkId)`:
     - Update tables `L=1, 2, 3` with the transition `(recentHistory.slice(-L) -> meta.name)`.
     - Query the deepest hitting table (`L=3`, then `L=2`, then `L=1`); if top candidate exceeds confidence threshold (`count / total >= 0.5`), call `void prefetchChunk(predicted)` asynchronously in the background.
     - On cold start (no history hit), fall back to `meta.prefetchHints` from `manifest.json`!
   - Enable via `options.autoPrefetch = true` (default `true` when `manifest.chunks` has `prefetchHints` or `> 1` chunk; opt-out `autoPrefetch: false`).
   - Update `packages/wasmshake-plugin/index.d.ts` with `MultiSplitOptions` (`autoPrefetch?: boolean`).
2. Create `packages/wasmshake-plugin/split-runtime.test.mjs` using `node:test` + `node:assert/strict`.

**Verify**: `node --test packages/wasmshake-plugin/split-runtime.test.mjs` → all tests pass.

## Test plan

1. Odin unit tests in `tests/wasmshake_test.odin`:
   - `test_branch_pred_ball_larus_heuristics`: verifies loop back-edge (`>0.8`), trap/unreachable arm (`<0.05`, conf `>=0.9`), null-check early-return (`<0.2`).
   - `test_branch_hint_section_encode_decode_position`: verifies `metadata.code.branch_hint` is placed immediately before `SECTION_CODE`, decodes back identically, and every offset lands on `0x04` or `0x0D`.
   - `test_split_static_confidence_gated`: splits a module without a profile trace, verifies `HI`-confidence error helper moves to secondary while `LOW`-confidence branch stays in primary.
   - `test_call_indirect_top_k_pic_semantics`: module with 5-slot polymorphic table; Pass C trace hits slots 1 and 3; `--pic-k=2` emits 2-arm PIC with `call_indirect` fallback; all 5 slots + OOB trap match original identically.
   - `test_opt_entropy_gated_select`: verifies 50/50 branch converts to `select`, while trap-skewed branch stays `if/else`.
2. JS tests in `packages/wasmshake-plugin/split-runtime.test.mjs`:
   - Cold-start falls back to static `manifest.chunks[i].prefetchHints`.
   - Repeated sequence `A -> B -> C` learns `L=2` `(A,B) -> C` transition and triggers `prefetchChunk('C')` automatically when `B` loads after `A`, without prefetching `C` when `B` loads after `D`.
   - `autoPrefetch: false` disables background prefetching completely.

Verification: `make build && make test && make test-proposals && node --test packages/wasmshake-plugin/split-runtime.test.mjs` → all pass.

## Done criteria

- [ ] `make build` exits 0 with zero `-vet` warnings
- [ ] `make test` exits 0 with all 5 new branch-prediction / hint / PIC / static-split tests passing
- [ ] `make test-proposals` exits 0 (including live V8 validation of `metadata.code.branch_hint` and top-K PIC execution parity)
- [ ] `node --test packages/wasmshake-plugin/split-runtime.test.mjs` exits 0
- [ ] `node scripts/fuzz_wasmshake.mjs` exits 0
- [ ] No files outside the in-scope list are modified (`git status`)
- [ ] `plans/README.md` status row for Plan 003 updated

## STOP conditions

Stop and report back (do not improvise) if:
- Any excerpt in "Current state" does not match the live code.
- Node 24 V8 rejects the `metadata.code.branch_hint` custom section encoding — inspect the Wasm 3.0 Branch Hinting binary spec (exact `instr_offset` origin: body-start vs expr-start) and verify with `WebAssembly.validate` before proceeding.
- Top-K PIC emission overflows the stack or breaks multi-value `call_indirect` parameter forwarding (remember: `local.tee $idx` works on the table index on top of stack, BEFORE `if (type $t)` consumes the arguments underneath!).
- Any step's verification fails twice after a reasonable fix attempt.

## Maintenance notes

- **Future interactions**: Plan 006 (`reorder.odin`) can consume `branch_pred.odin` hotness estimates when no PGO profile is supplied. Plan 001 (`verify_cert.odin`) can add a `WSV1` certificate rule for top-K PICs (`call_indirect` guarded by `local.tee` + fallback `call_indirect`) so PIC builds also pass `verify-shake`.
- **PR scrutiny**: Verify `metadata.code.branch_hint` is ALWAYS stripped or regenerated whenever any pass (`opt`, `superopt`, `compact`, `reorder`, `data_guard`) modifies function body offsets — stale offsets corrupt hints.
- **Explicitly deferred**: Persisting Markov chunk transition priors into `localStorage`/IndexedDB across browser sessions.
