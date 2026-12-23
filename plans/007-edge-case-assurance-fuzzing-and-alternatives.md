# Plan 007: Build 7-layer edge-case assurance — exhaustive small-scope enumeration, SMT rewrite proofs, spec `.wast` replay, semantic verifier mutation, multi-engine oracle matrix, and coverage-guided Odin fuzzing

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 633b57f..HEAD -- tests/exhaustive_test.odin tests/regressions/ scripts/smt_verify_rewrites.py scripts/replay_spec_wast.mjs scripts/mutate_verify.mjs scripts/fuzz_wasmshake.mjs fuzz/ .github/workflows/ci.yml .github/workflows/trust.yml .github/workflows/nightly-fuzz.yml`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition.

## Status

- **Priority**: P1
- **Effort**: L
- **Risk**: LOW
- **Depends on**: `plans/005-ci-test-matrix-and-npm-dx-polish.md` (Step 5 creates `wasmshake shrink-repro`, which Step 5 of this plan wires into auto-minimizing fuzz failures into `tests/regressions/`)
- **Category**: tests | security | correctness
- **Planned at**: commit `633b57f`, 2026-12-23

## Why this matters

Random differential fuzzing alone has structural blind spots: it almost never hits $2^{-32}$/$2^{-64}$ algebraic point-needle bugs (e.g., `rotl`/`rotr` edge shifts, `INT_MIN / -1`, LEB128 5th/10th-byte overflow masks, `base = 0xFFFFFFFF` guarded-data EA boundaries), cannot prove rewrite soundness across all inputs, and is completely blind to any leniency shared by V8 and `wasmshake`. Today `scripts/fuzz_wasmshake.mjs` uses V8 as its sole oracle with a single bundled flag combo and ignores NaN payloads; `scripts/mutate_verify.mjs` flips random bytes in Code sections only with **0% coverage of `verify_guard.odin`** and no completeness check; and CI never runs Odin `-sanitize:address`, official Wasm spec `.wast` tests, SMT proofs, or coverage-guided fuzzing. Implementing a 7-layer assurance stack (4 deterministic/formal non-fuzzing layers + 3 structure-aware/mutation/multi-engine layers) closes every major blind spot systematically.

## Current state

- `src/wasm/leb.odin` (lines 82–177) — implements `read_uleb64`, `read_sleb32` (`sign_bits := b & 0x78`), `read_sleb33` (`sign_bits := b & 0x70`), and `read_sleb64` (`b != 0x00 && b != 0x7f`); `tests/wasmshake_test.odin` only checks ~10 LEB values and zero 5th/10th-byte overflow masks.
- `scripts/fuzz_wasmshake.mjs` (1,666 lines):
  - Uses V8 (Node 24) as the sole execution & validation oracle (`runWasmOnce`, lines 1271–1284).
  - `valsEqual` (lines 1285–1291) equates all NaNs (`Number.isNaN(a) && Number.isNaN(b)`), masking NaN-sign/payload regressions.
  - Only generates `elem` flags `0,2` (never `1,3,4,5,6,7`), `data` flags `0,1` (never `2`), `limits` flags `0,1` (never `2..7`), never exercises pairwise CLI flag combos or idempotence, and copies raw un-shrunk failures to `out/fuzz_failures/`.
- `scripts/mutate_verify.mjs` (401 lines):
  - Builds 4 configs (`static`, `pgo_trap`, `pgo_blocks`, `pgo_split_blocks`, lines 287–293) — **omits `--gc-data-profile=guarded` completely**, leaving `src/wasm/verify_guard.odin` untested by mutation testing!
  - Mutates random bytes inside Code section bodies only (lines 320–345); zero targeted semantic mutants (signedness flips, NaN bits, trap reordering, tag swaps, guard boundary/bitmap tampering, non-Code sections) and zero completeness assertions across broad corpora.
- `.github/workflows/ci.yml` & `.github/workflows/trust.yml` — never run `odin test -sanitize:address`, `wasm-tools validate`, `wasmtime`, `jsc`, SMT rewrite checks, or official `WebAssembly/spec` `.wast` replay.

Key excerpts from live files:

```odin
// src/wasm/leb.odin:109-115
			if i == 4 {
				// 5th byte: bits 3..6 must all match sign bit (bit 3).
				sign_bits := b & 0x78
				if sign_bits != 0x00 && sign_bits != 0x78 {
					return 0, .LEB_Overflow
				}
			}
```

```javascript
// scripts/fuzz_wasmshake.mjs:1285-1291
function valsEqual(a, b) {
  if (typeof a === 'number' && typeof b === 'number') {
    if (Number.isNaN(a) && Number.isNaN(b)) return true;
    return Object.is(a, b);
  }
  return a === b;
}
```

```javascript
// scripts/mutate_verify.mjs:287-293
    const configs = [
      { tag: 'static', flags: ['--prune-indirect-by-sig', '--trim-data-zeros', '--quiet'] },
      { tag: 'pgo_trap', flags: [`--profile=${tracePath}`, '--on-cold=trap', '--prune-indirect-by-sig', '--quiet'] },
      { tag: 'pgo_blocks', flags: [`--profile=${tracePath}`, '--on-cold=trap', '--prune-cold-blocks', '--quiet'] },
      // Split with cold arms outlined into the secondary: mutate either half, verify the pair.
      { tag: 'pgo_split_blocks', split: true, flags: [`--profile=${tracePath}`, '--on-cold=split', '--prune-cold-blocks', '--report-json'] },
    ];
```

Design principles & external tool contracts:
- **Zero new dependencies in shipped `wasmshake` binary**: SMT solvers (`z3-solver` / `bitwuzla`), `wasm-tools`, `wasmtime`, and libFuzzer live strictly in dev/CI harnesses (`scripts/`, `fuzz/`, `.github/workflows/`).
- **Graceful local fallback, strict CI enforcement**: multi-engine harnesses auto-detect installed engines locally (`--require-engines=v8,wasm-tools,wasmtime` in CI fails hard if an expected oracle is missing, while local developers without `wasmtime` get a clear warning instead of an opaque crash).
- **`miscast` soundness triage**: blame `wasmshake` iff `>= 2` oracles agree on `(valid, return, mem, trap)` and `wasmshake` disagrees; log `oracle-split` (escalated to SpecTec reference interpreter) if engines disagree on the original input.

## Commands you will need

| Purpose | Command | Expected on success |
|---|---|---|
| Build CLI (`-vet`) | `make build` | exit 0 |
| Odin unit + exhaustive tests (`-vet`) | `make test` | exit 0 |
| Odin AddressSanitizer tests | `odin test tests -sanitize:address -vet` | exit 0, 0 ASan findings |
| SMT rewrite & guard proofs | `python3 scripts/smt_verify_rewrites.py` | exit 0, all rules `UNSAT` (proved) |
| Spec `.wast` replay | `node scripts/replay_spec_wast.mjs` | exit 0, 0 regressions |
| Upgraded differential fuzzer | `node scripts/fuzz_wasmshake.mjs` | exit 0, 0 failures |
| Upgraded semantic mutation suite | `node scripts/mutate_verify.mjs` | exit 0, 0 escapes, 0 false rejects |

## Scope

**In scope**:
- `tests/exhaustive_test.odin` (create — pure-Odin exhaustive small-scope test suite: all 5 LEB128 codecs + 256 final-byte overflow masks + padded valid encodings, `elem 0..7` × `data 0..2` × `limits 0..7` × section ordering, 1-instruction sweep of every core/`0xFC`/`0xFD`/`0xFE` opcode + unassigned opcode fail-closed sweep, plus regression seed replay over `tests/regressions/*.wasm`)
- `tests/regressions/README.md` (create — documents permanent shrunk regression seed corpus)
- `scripts/smt_verify_rewrites.py` (create — Z3/Bitwuzla `QF_BV`/`QF_FPBV` mathematical verifier proving every rewrite rule in `egraph.odin`, peephole side-conditions in `opt.odin`, `data_guard.odin` unbounded `u64` EA overlap logic across all 32-bit addresses/widths, and `to-js` IEEE-754 single-rounding & `min`/`max`/`trunc` edge cases)
- `scripts/replay_spec_wast.mjs` (create — replays official `WebAssembly/spec/test/core/*.wast` valid modules through `shake` + `verify-shake` + V8/Wasmtime, and `assert_malformed` binaries through ASan `parse_module`)
- `scripts/mutate_verify.mjs` (upgrade with `--gc-data-profile=guarded` targets + all 9 semantic mutation classes **M1–M9** + dual completeness gate)
- `scripts/fuzz_wasmshake.mjs` (upgrade with multi-engine oracle matrix [`wasm-tools validate`, V8, `wasmtime`, macOS `jsc`, optional Binaryen/SpiderMonkey/SpecTec] with `miscast` triage, bitwise float/NaN comparison option, exhaustive 2–3 instruction micro-function peephole/e-graph enumerator, ~35-row pairwise CLI flag covering array, idempotence + native↔`wasmshake.wasm` parity checks, optional `wasm-smith` + `wasm-mutate` EMI Orion/Hermes mode, and auto-shrinking failures via `wasmshake shrink-repro`)
- `fuzz/fuzz_entry.odin` + `fuzz/driver.cc` + `fuzz/README.md` (create — LLVM-IR SanitizerCoverage + libFuzzer harness using `odin build fuzz/ -build-mode:llvm-ir -no-entry-point -sanitize:address` → `clang -fsanitize=fuzzer-no-link,address` for both raw-parser and `wasm-smith` pipeline fuzzing)
- `.github/workflows/ci.yml`, `.github/workflows/trust.yml`, `.github/workflows/nightly-fuzz.yml` (create `nightly-fuzz.yml`; wire exhaustive Odin tests, ASan tests, SMT proofs, `wasm-tools validate` + `wasmtime` + `jsc` oracles, spec `.wast` replay, semantic `mutate_verify.mjs`, and nightly deep `wasm-smith`/`wasm-mutate`/libFuzzer runs)

**Out of scope** (do NOT touch):
- `src/wasm/*.odin` production compiler/rewriter files — this plan builds the assurance harness only. If any harness immediately uncovers a real bug in `src/wasm/*.odin`, STOP and report the minimized reproducer rather than silently patching production code out of scope!
- `packages/wasmshake-plugin/wasmshake.wasm` — do not rebuild here.

## Git workflow

- Branch: `advisor/007-edge-case-assurance-fuzzing-and-alternatives`
- Commit per step; message style: `test: ...` / `fuzz: ...` / `ci: ...`
- Do NOT push or open a PR unless instructed.

## Steps

### Step 1: Add exhaustive small-scope Odin suite in `tests/exhaustive_test.odin` + ASan gate

Create `tests/exhaustive_test.odin` (`package tests`, auto-discovered by `odin test tests -vet`):
1. **`test_exhaustive_leb128_all_codecs_and_overflow_masks`**:
   - For `read_uleb32`, `read_uleb64`, `read_sleb32`, `read_sleb33`, `read_sleb64`:
     - Round-trip every boundary value `{0, ±1, ±2^6, ±2^7, ±2^13, ±2^14, ±2^20, ±2^21, ±2^27, ±2^28, ±2^31, ±2^32, ±2^63, max(u32), max(u64)}`.
     - Verify valid **non-minimal padded** LEB128 encodings (lengths 2..5 for 32/33-bit, 2..10 for 64-bit) decode to exact values.
     - Exhaustively test **all 256 possible final bytes (`0x00..=0xFF`)** at byte 5 (32/33-bit) and byte 10 (64-bit), asserting exact `.None` vs `.LEB_Overflow` behavior against the Wasm spec bitmasks (`0xF0`, `0x78`, `0x70`, `0xFE`, `0x00`/`0x7F`).
     - Test 6-byte/11-byte overlong sequences and every truncated prefix (`Unexpected_EOF`).
2. **`test_exhaustive_descriptor_cartesian_product`**:
   - Enumerate every `elem` flag `0..7` (plus invalid `8, 255`), every `data` flag `0..2` (plus invalid `3, 255`), every `limits` flag `0..7` (plus invalid `8, 0xFF`, `shared` without `has_max`, `min > max`), `table` `has_init` (`0x40 0x00`), and all `13 x 13` section ordering pairs + duplicate sections.
   - Verify valid modules round-trip `parse_module -> encode_module -> parse_module` cleanly and invalid ones return typed `wasm.Error` without panicking.
3. **`test_exhaustive_all_opcodes_and_unassigned_fail_closed`**:
   - Sweep every opcode supported by `step_instruction` and `walk_expr` (`0x00..0xD6`, `0xFC 0..17`, `0xFD` SIMD & Relaxed-SIMD, `0xFE` Atomics, multi-memory `align | 0x40` memargs, `try_table` catch kinds `0..3`, typed `select 0x1C` with `0x63`/`0x64`), verifying zero parse/rewrite errors.
   - Sweep every unassigned opcode byte and prefix sub-opcode to confirm `.Unsupported_Opcode` fail-closed behavior with zero panics or OOB reads.
4. **`test_regression_corpus_replay`**:
   - Scan `tests/regressions/*.wasm` (if directory exists); parse, shake (static), and verify every committed regression seed.

**Verify**: `odin test tests -vet && odin test tests -sanitize:address -vet` → exits 0 with 0 failures and 0 ASan diagnostics.

### Step 2: Build SMT rewrite & guard proof verifier in `scripts/smt_verify_rewrites.py`

Create `scripts/smt_verify_rewrites.py` (using `z3` Python bindings, with optional `bitwuzla` backend when installed):
1. **E-Graph algebraic rules (`src/wasm/egraph.odin`)**: encode every `i32` (32-bit `BitVec`) and `i64` (64-bit `BitVec`) rule in `eg_saturate` — identities, zero/self cancellations, constant reassociation, shift masking (`b & 31` / `b & 63`), `rotl`/`rotr` fusion `(x << k) | (x >>> (32 - k))` (explicitly checking `k == 0` and masked `k`!), `select(a, a, c) == a`, `eqz(eq) == ne`, etc. — and assert `solver.check(LHS != RHS) == unsat`.
2. **Peephole side-conditions (`src/wasm/opt.odin`)**: prove `local.tee $x; drop` ≡ `local.set $x`, pure producer + `drop` ≡ `nop`, `if (void) unreachable else B end` ≡ `if (void) unreachable end; B`.
3. **Guarded-data EA overlap proof (`src/wasm/data_guard.odin`)**: encode Wasm memory32 unbounded effective address `ea = ZeroExt(32, base) + ZeroExt(32, off)`, `end = ea + ZeroExt(32, width)` for all `width in {0, 1, 2, 4, 8, 16}`, symbolic `[dmin, dmax)` and `shift in {4..12}`, and the exact branch logic of `emit_guard_load_fn`. Assert `unsat` for *"byte interval `[ea, end)` intersects a pruned block `b` AND guard returns `base` instead of trapping"*.
4. **`to-js` floating-point & truncation exactness (`QF_FPBV`)**: verify `f32.convert_i64_s/u` single-rounding, `min`/`max` (`-0.0` vs `+0.0` and NaN), and `trunc_sat` boundary clamping.
5. Print a clean proof summary (`Proved N/N rewrite & guard theorems (0 counterexamples) in X.XXs`) and exit non-zero on ANY `sat` counterexample (printing the exact hex witness!).

**Verify**: `python3 scripts/smt_verify_rewrites.py` → exits 0, `0 counterexamples`.

### Step 3: Upgrade `scripts/mutate_verify.mjs` with semantic operators M1–M9, `verify_guard.odin` targets, and completeness gate

1. Add a 5th verified target config in `scripts/mutate_verify.mjs`:
   - `pgo_data_guarded`: instrument with `--trace-data --data-block=64`, touch only half of an active `.data` segment, shake with `--profile=<trace> --gc-data-profile=guarded`, and assert baseline passes `verify-shake`.
2. Implement deterministic semantic mutation generators **M1–M9** (in addition to existing random Code-section flips):
   - **M1 Signedness flips**: mutate `div_s↔div_u` (`0x6D↔0x6E`), `rem_s↔rem_u` (`0x6F↔0x70`), `shr_s↔shr_u` (`0x75↔0x76`), `lt_s↔lt_u` (`0x48↔0x49`), `load8_s↔load8_u` (`0x2C↔0x2D`), `extend_i32_s↔u` (`0xAC↔0xAD`).
   - **M2 IEEE-754 bit flips**: flip NaN payload bit or `-0.0↔+0.0` sign bit inside `f32.const`/`f64.const`.
   - **M3 Trap-ordering / side-effect swap**: move a `global.set` or `i32.store` before/after a trapping `i32.div_s`.
   - **M4 Tag-index tampering**: on a seed with 2 exception tags, swap `throw 0 ↔ throw 1` or mutate a `try_table` catch tag.
   - **M5 Guarded-data tampering (`verify_guard.odin`)**: mutate `dmin` by `+1`, `dmax` by `-1`, `width` by `-1`, clear 1 pruned bit in `$guard_word`, delete 1 call to `$guard_load` before an `i32.load`, or flip `memory.copy` src memidx.
   - **M6 Split-pair tampering (`verify_split.odin`)**: remove `global.set $__ws_loaded` in secondary start, swap a trampoline slot index, or add an unauthorized active data segment to secondary.
   - **M7 Table/Elem tampering**: insert `table.get 0` on an emptied table, swap 2 same-signature functions in `elem`, or shift active `elem` offset by `+1`.
   - **M8 Control-flow / blocktype tampering**: mutate `s33` blocktype, swap `br_table` default label, or decrement a `br` depth.
   - **M9 Non-Code section tampering**: mutate global init constant, flip global mutability, modify an unpruned active `.data` byte, change `memory` min pages, or add/remove an export.
3. Validate every generated mutant with `WebAssembly.validate` (and `wasm-tools validate` if present) and assert `wasmshake verify-shake` **rejects 100%** of them.
4. Add a **completeness gate**: assert `verify-shake` accepts 100% of unmutated baseline shakes across all 5 configs (`static`, `pgo_trap`, `pgo_blocks`, `pgo_split_blocks`, `pgo_data_guarded`).

**Verify**: `node scripts/mutate_verify.mjs` → exits 0 with `0 escapes` across random + M1–M9 semantic mutants and `100%` baseline completeness.

### Step 4: Add official Wasm spec `.wast` testsuite replay (`scripts/replay_spec_wast.mjs`)

1. Create `scripts/replay_spec_wast.mjs`:
   - Accepts `--spec-dir=<path>` (defaulting to a pinned cached checkout or `test/core` directory populated in CI via `actions/checkout` of `WebAssembly/spec` at a pinned SHA).
   - Converts `.wast` files via `wasm-tools json-from-wast` (or reads pre-converted JSON).
   - For every valid `module` directive:
     - Runs `wasmshake shake` (both static and `--opt --superopt --icf=safe --devirt --trim-data-zeros --reorder-funcs`).
     - Replays every `assert_return` (checking exact float bit patterns / canonical vs arithmetic NaN!) and `assert_trap` on the shaken binary across available engines (V8 + Wasmtime).
     - Runs `wasmshake verify-shake orig shaken_static` (completeness check).
   - For every `assert_malformed` binary: runs `wasmshake check` (built with `-sanitize:address` in `trust.yml`) and asserts zero crashes/panics/hangs/ASan errors.

**Verify**: `node scripts/replay_spec_wast.mjs --spec-dir=<spec_checkout>` → exits 0 with 0 soundness failures and 0 ASan crashes.

### Step 5: Upgrade `scripts/fuzz_wasmshake.mjs` with multi-engine oracle matrix, 2–3 instr enumerator, pairwise flag matrix, EMI/`wasm-smith`, and `shrink-repro`

1. **Multi-engine oracle matrix (`miscast` triage)**:
   - Add pluggable oracle runners for `wasm-tools validate`, V8 (Node 24), `wasmtime` CLI, macOS `jsc` (`/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc` when on Darwin), and optional `wasm-opt --fuzz-exec`, SpiderMonkey `js`, and SpecTec `wasm`.
   - Upgrade `valsEqual` to compare float bit patterns via `DataView` (`getUint32`/`getBigUint64`) for deterministic arithmetic operations, allowing only canonical-NaN relaxation where the Wasm spec explicitly permits nondeterministic NaN payloads.
   - Apply `miscast` triage: fail hard when `>= 2` engines agree and `wasmshake` disagrees; log `oracle-split` if engines disagree on the original module.
2. **Exhaustive 2–3 instruction micro-function enumerator** (`--enum-micro`):
   - Generate ~30,000 type-valid 2–3 instruction sequences over ~30 representative opcodes (packed 500/module = ~60 modules), run `--opt --superopt` on boundary inputs `{0, 1, -1, 2, 31, 32, INT_MIN, INT_MAX}`, and assert exact parity.
3. **Pairwise ($t=2$) CLI flag covering array + idempotence + native↔wasm parity**:
   - Add a ~35-row pairwise covering array over `shake` flags; assert strict idempotence `shake(shake(m)) == shake(m)` on static combos and byte-for-byte parity between `./wasmshake` and `shakeWasmInProcess` (`packages/wasmshake-plugin/wasmshake.wasm`) on a deterministic sample.
4. **Structure-aware `wasm-smith` + `wasm-mutate` EMI mode** (`--smith=N`, `--emi=N`):
   - When `wasm-tools` is available, generate valid-by-construction Wasm 2.0/3.0 modules via `wasm-tools smith` and semantics-preserving variants via `wasm-tools mutate --seed s` (testing Orion dead-code mutations + Hermes live-code opaque predicates).
5. **Auto-minimize failures with `wasmshake shrink-repro`**:
   - On any failure, automatically invoke `./wasmshake shrink-repro <fail.wasm> -o out/fuzz_failures/min_<id>.wasm --cmd="..."` (from Plan 005) so every failure produces a minimal reproducer ready to commit to `tests/regressions/`.

**Verify**: `node scripts/fuzz_wasmshake.mjs --enum-micro` → exits 0 with 0 failures.

### Step 6: Add Odin LLVM-IR SanitizerCoverage + libFuzzer harness (`fuzz/`) and wire CI + nightly workflows

1. Create `fuzz/fuzz_entry.odin` exporting C-ABI `ws_fuzz_parser(ptr: [^]u8, n: int)` (`parse_module` + `scan_code_body` + `encode_module` + `shake_module`) and `fuzz/driver.cc` (`LLVMFuzzerTestOneInput` calling `ws_fuzz_parser`), plus `fuzz/README.md` with the exact verified build commands:
   ```bash
   odin build fuzz/ -build-mode:llvm-ir -no-entry-point -o:minimal -sanitize:address -out:out/ws_fuzz.ll
   clang -c -O2 -fsanitize=fuzzer-no-link,address out/ws_fuzz.ll -o out/ws_fuzz.o
   clang++ -O2 -fsanitize=fuzzer,address fuzz/driver.cc out/ws_fuzz.o -o out/ws_fuzzer -lpthread -ldl -lm
   ```
2. Update `.github/workflows/ci.yml` and `.github/workflows/trust.yml`:
   - `ci.yml`: run `odin test tests -vet` (which now includes `tests/exhaustive_test.odin`) + `python3 scripts/smt_verify_rewrites.py` (with `pip install z3-solver`).
   - `trust.yml`: install `wasm-tools` + `wasmtime`, run `odin test tests -sanitize:address -vet`, run upgraded `node scripts/mutate_verify.mjs`, run `node scripts/replay_spec_wast.mjs` against a pinned `WebAssembly/spec` checkout, and run `node scripts/fuzz_wasmshake.mjs --enum-micro --require-engines=v8,wasm-tools,wasmtime`.
3. Create `.github/workflows/nightly-fuzz.yml` (`on: schedule: cron: '0 4 * * *'` + `workflow_dispatch`):
   - Runs 15–30 min `wasm-smith` + `wasm-mutate` EMI fuzzing across the multi-engine oracle matrix + 10 min libFuzzer SanCov run on `out/ws_fuzzer`, uploading any minimized `min_*.wasm` failures as workflow artifacts.

**Verify**:
- `odin test tests -vet && odin test tests -sanitize:address -vet` → exit 0
- `python3 scripts/smt_verify_rewrites.py` → exit 0
- `node scripts/mutate_verify.mjs` → exit 0
- `node scripts/fuzz_wasmshake.mjs --enum-micro` → exit 0

## Test plan

1. `tests/exhaustive_test.odin`: 4 comprehensive Odin `@(test)` procedures (`test_exhaustive_leb128_all_codecs_and_overflow_masks`, `test_exhaustive_descriptor_cartesian_product`, `test_exhaustive_all_opcodes_and_unassigned_fail_closed`, `test_regression_corpus_replay`).
2. `scripts/smt_verify_rewrites.py`: Z3/Bitwuzla theorem checks covering `egraph.odin`, `opt.odin`, `data_guard.odin`, and `to-js`.
3. `scripts/mutate_verify.mjs`: 150 random mutants + all 9 semantic mutant classes M1–M9 (including `verify_guard.odin` and `verify_split.odin`) + 100% baseline completeness check.
4. `scripts/replay_spec_wast.mjs`: official `WebAssembly/spec/test/core/*.wast` valid + `assert_malformed` replay.
5. `scripts/fuzz_wasmshake.mjs`: multi-engine differential parity + ~30k 2–3 instr micro-function sweep + pairwise flag matrix + idempotence + `wasm-smith`/`wasm-mutate` EMI.

Verification: `make build && odin test tests -vet && odin test tests -sanitize:address -vet && python3 scripts/smt_verify_rewrites.py && node scripts/mutate_verify.mjs && node scripts/fuzz_wasmshake.mjs --enum-micro` → all exit 0.

## Done criteria

- [ ] `odin test tests -vet` exits 0 with `tests/exhaustive_test.odin` running all 4 exhaustive tests
- [ ] `odin test tests -sanitize:address -vet` exits 0 with 0 ASan errors
- [ ] `python3 scripts/smt_verify_rewrites.py` exits 0 with 0 `sat` counterexamples
- [ ] `node scripts/mutate_verify.mjs` exits 0 with `pgo_data_guarded` + semantic classes M1–M9 and 0 escapes / 0 false rejects
- [ ] `node scripts/fuzz_wasmshake.mjs --enum-micro` exits 0
- [ ] `scripts/replay_spec_wast.mjs` passes syntax check (`node --check scripts/replay_spec_wast.mjs`) and succeeds against `WebAssembly/spec` core `.wast` fixtures
- [ ] `fuzz/fuzz_entry.odin` compiles to LLVM IR via `odin build fuzz/ -build-mode:llvm-ir -no-entry-point -sanitize:address -out:out/ws_fuzz.ll`
- [ ] All workflow YAML files in `.github/workflows/` parse cleanly
- [ ] No files outside the in-scope list are modified (`git status`)
- [ ] `plans/README.md` status row for Plan 007 updated

## STOP conditions

Stop and report back (do not improvise) if:
- Any excerpt in "Current state" does not match the live code.
- **Any new assurance layer uncovers a REAL bug in `src/wasm/*.odin`** (e.g., an SMT `sat` counterexample in `egraph.odin`/`data_guard.odin`, a `mutate_verify.mjs` escape in `verify_guard.odin`, an ASan crash, or an exhaustive LEB128/opcode failure): **STOP and report the exact minimized reproducer** — do NOT silently edit `src/wasm/*.odin` out of scope!
- `odin build -build-mode:llvm-ir` fails to link cleanly with local `clang -fsanitize=fuzzer` due to Odin runtime symbols (`__odin_entry` / `core:runtime` init): document the exact linker error and STOP rather than hacking `src/`.
- `python3` lacks `z3` locally — report the missing dev dependency (`pip install z3-solver`) rather than skipping Step 2.
- Any step's verification fails twice after a reasonable fix attempt.

## Maintenance notes

- **Future interactions**: Whenever a new rewrite rule is added to `egraph.odin` or `opt.odin` (e.g., Plan 003 entropy-gated `select` or Plan 006 `local.tee` CSE), add its corresponding theorem to `scripts/smt_verify_rewrites.py` in the same PR. Whenever Wasm 3.0 / WasmGC lands (Plan 002), extend `tests/exhaustive_test.odin`'s opcode sweep with `0xFB` and enable `--features=gc,memory64,multi-memory` in `replay_spec_wast.mjs` and `wasm-tools smith`.
- **PR scrutiny**: Verify every M1–M9 semantic mutant actually passes `WebAssembly.validate` before being handed to `verify-shake` — an invalid mutant rejected for parse errors gives false confidence!
- **Explicitly deferred**: Automated AFLGo diff-directed fuzzing on PRs and WASP concolic witness synthesis (add to `nightly-fuzz.yml` once the core SanCov + `wasm-smith` nightly pipeline is green for 2+ weeks).
