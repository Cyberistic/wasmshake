# Plan 005: Fix skipped CI tests, add characterization tests & `wasmshake shrink-repro`, unify version constants, decouple `image-tanstack` tsconfig, and add `AGENTS.md` + `make verify`

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 633b57f..HEAD -- src/wasm/version.odin src/wasm/attest.odin src/wasm/edge.odin src/wasm/tier.odin src/wasm/shrink.odin src/main.odin tests/wasmshake_test.odin Makefile AGENTS.md packages/image-tanstack/tsconfig.json packages/image-tanstack/package.json packages/wasmshake-plugin/plugin.test.mjs packages/image-tanstack/image-tanstack.test.mjs packages/image-effect/image-effect.test.mjs .github/workflows/ci.yml`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition.

## Status

- **Priority**: P1
- **Effort**: M
- **Risk**: LOW
- **Depends on**: none (Plan 007 depends on `wasmshake shrink-repro` created in Step 5 of this plan)
- **Category**: tests | dx | tech-debt | docs
- **Planned at**: commit `633b57f`, 2026-12-23

## Why this matters

Several critical CI and developer-experience gaps undermine confidence and contributor velocity: two Odin tests (`test_idempotence_on_tq_compiler` and `test_reloc_gc_on_tqc_relocs`) silently early-return in CI because they read untracked external paths; `cmd_heal`, `wasmshake-plugin`, and the `image-*` packages lack fast, self-contained unit/characterization tests; `WASMSHAKE_VERSION` is drifted across four files (`0.8.0`, `0.9.0`, `0.10.0`, `0.10.3`); `packages/image-tanstack/tsconfig.json` hardcodes `../../examples/masonry-start/node_modules/...`; there is no `AGENTS.md` or single `make verify` entrypoint; and users hitting a bug on a 30 MiB `.wasm` have no `wasmshake shrink-repro` reducer to produce a tiny reproducer.

## Current state

- `tests/wasmshake_test.odin`:
  - `test_idempotence_on_tq_compiler` (lines 404–409) reads `../tinyquery/frontends/wasm/tq-compiler.wasm` and silently `return`s when missing (always skipped in GitHub Actions CI!).
  - `test_reloc_gc_on_tqc_relocs` (lines 730–735) reads `corpus/odin_relocs/tqc_relocs.wasm` and silently `return`s when missing.
- Version drift across codebase:
  - `src/wasm/tier.odin:243`: `"version": "0.8.0"`
  - `src/wasm/attest.odin:16`: `WASMSHAKE_VERSION :: "0.9.0"`
  - `src/wasm/edge.odin:310,493`: `v0.10.0` / `"version": "0.10.0"`
  - `packages/wasmshake-plugin/package.json:3`: `"version": "0.10.3"`
- `packages/image-tanstack/tsconfig.json` (lines 16–21) hardcodes `typeRoots` and `paths` into `../../examples/masonry-start/node_modules/...`, breaking standalone `tsc --noEmit` inside `packages/image-tanstack/`!
- `src/main.odin`: `cmd_heal` (lines 280–450) handles trap-stack parsing, stub attribution, and `--secondary` split-pair healing, with no dedicated CLI characterization test in `tests/` or `scripts/`.
- `Makefile` (lines 1–32): defines `build`, `build-wasm`, `test`, `test-proposals`, `test-ts`, `test-v02`, `clean`, but no single `verify` target that builds, tests, checks JS packages, and validates version parity.
- No `AGENTS.md` exists at repo root.
- No `wasmshake shrink-repro` command exists yet.

Key excerpts from live files:

```odin
// tests/wasmshake_test.odin:404-408
@(test)
test_idempotence_on_tq_compiler :: proc(t: ^testing.T) {
	path := "../tinyquery/frontends/wasm/tq-compiler.wasm"
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil { return }
```

```odin
// tests/wasmshake_test.odin:730-734
@(test)
test_reloc_gc_on_tqc_relocs :: proc(t: ^testing.T) {
	path := "corpus/odin_relocs/tqc_relocs.wasm"
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil { return }
```

```json
// packages/image-tanstack/tsconfig.json:16-21
    "typeRoots": ["../../examples/masonry-start/node_modules/@types"],
    "paths": {
      "react": ["../../examples/masonry-start/node_modules/@types/react/index.d.ts"],
      "react/jsx-runtime": ["../../examples/masonry-start/node_modules/@types/react/jsx-runtime.d.ts"],
      "@tanstack/react-query": ["../../examples/masonry-start/node_modules/@tanstack/react-query"]
    }
```

## Commands you will need

| Purpose | Command | Expected on success |
|---|---|---|
| Build CLI (`-vet`) | `make build` | exit 0 |
| Odin unit tests (`-vet`) | `make test` | exit 0 |
| Proposal V8 suite | `make test-proposals` | exit 0 |
| New `make verify` gate | `make verify` | exit 0 |
| Standalone image-tanstack typecheck | `(cd packages/image-tanstack && npm ci && npm run check-types)` | exit 0 |

## Scope

**In scope**:
- `src/wasm/version.odin` (create — single source of truth `WASMSHAKE_VERSION :: "0.10.3"`)
- `src/wasm/attest.odin`, `src/wasm/edge.odin`, `src/wasm/tier.odin` (reference `WASMSHAKE_VERSION` from `version.odin`)
- `src/wasm/shrink.odin` (create — native AST/section-level `ddmin` reproducer minimizer for `.wasm` binaries)
- `src/main.odin` (add `--version` flag + `wasmshake shrink-repro <in.wasm> --cmd="<command with {wasm}>" -o <min.wasm>`)
- `tests/wasmshake_test.odin` (add self-contained synthetic idempotence, reloc GC, `shrink-repro`, and `cmd_heal` characterization tests)
- `packages/image-tanstack/tsconfig.json` + `packages/image-tanstack/package.json` (remove `../../examples/masonry-start/...` paths, add proper `devDependencies` + `"check-types": "tsc --noEmit"`)
- `packages/wasmshake-plugin/plugin.test.mjs` (create — fast `node:test` characterization suite covering `ast-extract`, `vite`, `esbuild`, `index` in-process parity, `cmd_heal` CLI end-to-end)
- `packages/image-tanstack/image-tanstack.test.mjs` (create — fast `node:test` characterization tests if not already created by another commit; check first!)
- `packages/image-effect/image-effect.test.mjs` (create — fast `node:test` characterization tests if not already present; check first!)
- `Makefile` (add `verify` target)
- `AGENTS.md` (create — concise contributor/AI agent guide documenting build, test, `-vet`, arena/allocator rules, trust boundaries, and package layout)
- `.github/workflows/ci.yml` (add `node --test` step for package characterization tests + version parity check)

**Out of scope** (do NOT touch):
- `packages/wasmshake-plugin/wasmshake.wasm` — do not rebuild the bundled Wasm binary in this plan.
- `packages/image-tanstack/src/*` and `packages/image-effect/src/*` — keep runtime implementation changes separate from packaging/test characterization.
- `scripts/fuzz_wasmshake.mjs` and `scripts/mutate_verify.mjs` — covered in Plan 007.

## Git workflow

- Branch: `advisor/005-ci-test-matrix-and-npm-dx-polish`
- Commit per step; message style: `dx: ...` / `test: ...` / `shrink-repro: ...`
- Do NOT push or open a PR unless instructed.

## Steps

### Step 1: Unify `WASMSHAKE_VERSION` across Odin and npm packages

1. Create `src/wasm/version.odin`:
   ```odin
   package wasm

   // Single source of truth for CLI, attest, edge, and tier version stamps.
   // Keep in sync with packages/wasmshake-plugin/package.json (checked by `make verify`).
   WASMSHAKE_VERSION :: "0.10.3"
   ```
2. Remove the local `WASMSHAKE_VERSION :: "0.9.0"` from `src/wasm/attest.odin:16`.
3. Replace hardcoded `"0.8.0"` in `src/wasm/tier.odin:243` and `"0.10.0"` in `src/wasm/edge.odin:310,493` with `WASMSHAKE_VERSION`.
4. Add `--version` / `-V` handling in `src/main.odin` printing `wasmshake <WASMSHAKE_VERSION>`.

**Verify**: `make build && ./wasmshake --version` → prints `wasmshake 0.10.3` and matches `node -p "require('./packages/wasmshake-plugin/package.json').version"`.

### Step 2: Fix skipped CI idempotence & reloc tests and add `cmd_heal` characterization tests

1. In `tests/wasmshake_test.odin`:
   - Keep `test_idempotence_on_tq_compiler` and `test_reloc_gc_on_tqc_relocs` as optional corpus checks (logging `testing.log(t, "skipped: external fixture not present")` so skips are visible), AND add two **100% self-contained synthetic tests** that ALWAYS run in CI:
     - `test_idempotence_synthetic_full_pipeline`: constructs a multi-function module with active/passive data, zero runs `>= 16B`, tables, globals, ICF duplicates, single-slot devirt, and `--opt` peepholes; asserts `shake(shake(m)) == shake(m)` byte-for-byte across both basic shake AND `--prune-indirect-by-sig --trim-data-zeros --icf=safe --devirt --opt --superopt --strip-custom`.
     - `test_reloc_gc_synthetic_data_and_table`: constructs a synthetic relocatable module with `linking` + `reloc.CODE` + `reloc.DATA` custom sections, 2 live + 4 dead data symbols, and asserts `rep.reloc_dead_data_syms == 4`, `rep.reloc_zeroed_data_bytes > 0`, and `WebAssembly.validate`-clean output.
   - Add `test_heal_characterization_trap_and_split`: builds a synthetic module, instruments + traces hot-only path, shakes with `--on-cold=trap` and `--on-cold=split`, synthesizes V8 trap/cold-load stack strings pointing at real shaken byte offsets, invokes `verify_shake` probes + `heal_candidates` + `stub_table_candidates`, and verifies the exact cold original function is recovered and added to the trace.

**Verify**: `make test` → exits 0 with all 3 new tests passing without skipping.

### Step 3: Decouple `packages/image-tanstack/tsconfig.json` and add JS characterization tests

1. Update `packages/image-tanstack/tsconfig.json`: remove the hardcoded `typeRoots` and `paths` pointing at `../../examples/masonry-start/node_modules/...`.
2. Update `packages/image-tanstack/package.json`: add `"scripts": { "check-types": "tsc --noEmit" }` and `"devDependencies": { "@tanstack/react-query": "^5.60.0", "@types/react": "^19.2.0", "react": "^19.2.4", "typescript": "^5.8.0" }` (matching `packages/image-effect/package.json`).
3. Create `packages/wasmshake-plugin/plugin.test.mjs` using `node:test` + `node:assert/strict` testing:
   - `extractWasmExportsFromAst` (direct calls, class facades, dynamic `exports[k]` fail-open).
   - `shakeWasmInProcess` vs native `./wasmshake` byte-for-byte parity on `packages/wasmshake-plugin/wasmshake.wasm`.
   - `wasmshakeVitePlugin` and `wasmshakeEsbuildPlugin` report/output contracts on a temp dir fixture.
   - End-to-end CLI `wasmshake heal` invocation on a synthetic trapped module confirming the healed trace JSON adds the missing function index and re-shaking eliminates the trap!
4. Add lightweight `node:test` characterization suites in `packages/image-tanstack/image-tanstack.test.mjs` and `packages/image-effect/image-effect.test.mjs` (if no `.test.mjs` files already exist in those directories; inspect first and extend rather than duplicate).

**Verify**: `node --test packages/wasmshake-plugin/plugin.test.mjs` → exits 0.

### Step 4: Add `AGENTS.md` and `make verify`

1. Create root `AGENTS.md` (concise, ~80–120 lines) documenting:
   - Repo layout (`src/`, `src/wasm/`, `src/wasm_api/`, `packages/`, `scripts/`, `tests/`, `plans/`).
   - Required commands (`make build`, `make test`, `make verify`, `make test-proposals`, `node scripts/fuzz_wasmshake.mjs`, `node scripts/mutate_verify.mjs`).
   - Odin coding conventions (`-vet` strict, zero external deps, explicit `allocator := context.allocator`, `*_destroy` pairing, zero-RTTI helpers for `js_wasm32` size).
   - Soundness invariants (zero table-index shifts, `verify-shake` fail-stop TCB rules, `data_guard.odin` `u64` EA is spec-correct, WasmGC `rec` groups).
   - Generated files policy (`packages/wasmshake-plugin/wasmshake.wasm` rebuilt via `make build-wasm`).
2. Add `verify` target to `Makefile`:
   ```makefile
   verify: build test test-proposals
   	@node -e "const fs=require('fs'), pkg=JSON.parse(fs.readFileSync('packages/wasmshake-plugin/package.json','utf8')).version, odin=fs.readFileSync('src/wasm/version.odin','utf8').match(/WASMSHAKE_VERSION\s*::\s*\"([^\"]+)\"/)?.[1]; if(pkg!==odin){console.error('Version mismatch:',pkg,'!=',odin);process.exit(1);} console.log('Version OK:',pkg);"
   	node --test packages/wasmshake-plugin/plugin.test.mjs
   	node scripts/mutate_verify.mjs --mutants=40
   ```
3. Update `.github/workflows/ci.yml` to run the `node --test packages/wasmshake-plugin/plugin.test.mjs` and version-parity check on every push/PR.

**Verify**: `make verify` → exits 0.

### Step 5: Implement native `wasmshake shrink-repro` reducer in `src/wasm/shrink.odin` & `src/main.odin`

1. Create `src/wasm/shrink.odin` implementing a pure-Odin delta-debugging (`ddmin`) Wasm module minimizer:
   - Takes `orig_bytes: []u8` and a predicate `interesting: proc(candidate: []u8, user_data: rawptr) -> bool`.
   - Applies structure-preserving reduction passes in descending impact order until fixed point:
     1. **Drop custom sections** (names, producers, debug).
     2. **Binary-search (`ddmin`) drop exports** (removing half at a time, then quarters, down to 1).
     3. **Stub defined function bodies** to 3-byte `0x00 0x00 0x0B` (`unreachable`) via `ddmin` chunks, then run `shake_module` to GC newly-dead functions/types/globals/data!
     4. **Zero & trim active data segments** via `ddmin` byte-range halving + `--trim-data-zeros`.
     5. **Drop unused elem/table slots** via `ddmin`.
     6. **Intra-body instruction `ddmin`**: replace non-control instruction spans inside surviving bodies with `nop` / `unreachable` (checked by `interesting`, which naturally rejects invalid Wasm!).
   - Guarantees every accepted reduction satisfies `interesting(candidate) == true` and strictly decreases byte size.
2. Wire `cmd_shrink_repro` in `src/main.odin`:
   - Usage: `wasmshake shrink-repro <in.wasm> -o <min.wasm> --cmd="<shell command with {wasm}>" [--max-iters=200] [--quiet]`
   - Writes each candidate to a private temp file, substitutes `{wasm}` in `--cmd`, runs the command (exit code 0 = interesting!), or delegates first to `wasm-tools shrink` if `--use-wasm-tools` is passed and `wasm-tools` is on `$PATH`.
   - Prints `orig_bytes -> min_bytes (saved X%, N tests run)` and writes `<min.wasm>`.

**Verify**: `make build && make test` (including `test_shrink_repro_reduces_module` reducing a 20-function synthetic module down to 1 function matching a target predicate) → exits 0.

## Test plan

1. Odin unit tests in `tests/wasmshake_test.odin`:
   - `test_version_constant_non_empty`
   - `test_idempotence_synthetic_full_pipeline`
   - `test_reloc_gc_synthetic_data_and_table`
   - `test_heal_characterization_trap_and_split`
   - `test_shrink_repro_reduces_module`: builds a 16-function module where only function #11 contains a marker constant `0x1337`; predicate returns true iff `0x1337` is present in a valid parseable module; asserts `shrink_module` reduces byte size by `> 70%` and retains `<= 2` functions.
2. JS characterization tests in `packages/wasmshake-plugin/plugin.test.mjs` (plus `packages/image-tanstack/` and `packages/image-effect/`).

Verification: `make verify` → exits 0, all new Odin and JS tests pass.

## Done criteria

- [ ] `make verify` exits 0
- [ ] `./wasmshake --version` prints `wasmshake 0.10.3` matching `packages/wasmshake-plugin/package.json`
- [ ] `grep -rn "masonry-start" packages/image-tanstack/tsconfig.json` returns 0 matches
- [ ] `test -f AGENTS.md` exits 0
- [ ] `./wasmshake shrink-repro --help` or invalid-args usage prints `shrink-repro` CLI usage cleanly
- [ ] `grep -rn '"0.8.0"\|"0.9.0"\|"0.10.0"' src/wasm/tier.odin src/wasm/attest.odin src/wasm/edge.odin` returns 0 matches
- [ ] No files outside the in-scope list are modified (`git status`)
- [ ] `plans/README.md` status row for Plan 005 updated

## STOP conditions

Stop and report back (do not improvise) if:
- Any excerpt in "Current state" does not match the live code.
- `packages/wasmshake-plugin/package.json` version has been bumped past `0.10.3` since commit `633b57f` — use the live `package.json` version as the single truth in `src/wasm/version.odin`.
- `os/os2` or `libc` process spawning in Odin differs on the installed Odin compiler version for `cmd_shrink_repro` — check how `src/main.odin` invokes subprocesses (or `core:os/os2.process_exec`) before writing `cmd_shrink_repro`, and STOP if no portable Odin exec proc compiles cleanly under `-vet`.
- Any step's verification fails twice after a reasonable fix attempt.

## Maintenance notes

- **Future interactions**: Plan 007 wires `wasmshake shrink-repro` directly into the multi-engine differential fuzzer to auto-minimize every discovered failure into `tests/regressions/`.
- **PR scrutiny**: Ensure `cmd_shrink_repro` creates temp files in a unique temp directory (never predictable `/tmp/shrink.wasm`) and cleans them up in `defer`.
- **Explicitly deferred**: Automating npm publish version bumping via changesets (simple single-file version parity check in `make verify` is sufficient right now).
