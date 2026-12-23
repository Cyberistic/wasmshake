# WasmShake Contributor & AI-Agent Guide

Zero-dependency WebAssembly binary tree-shaker, optimizer, verifier, and edge bundler written in Odin (with a self-hosted `js_wasm32` build shipped in `packages/wasmshake-plugin/`).

## Quick Commands

| Task | Command |
|---|---|
| Build native CLI (`-vet`) | `make build` |
| Run Odin unit tests (`-vet`, leak-checked) | `make test` |
| Run live V8 proposal & devirt suite | `make test-proposals` |
| Run full unified verification gate | `make verify` |
| Rebuild self-hosted `wasmshake.wasm` | `make build-wasm` |
| Heal & check CLI characterization tests | `node scripts/verify_heal_and_check.mjs` |
| Self-hosted vs native parity check | `node scripts/verify_plugin_parity.mjs` |
| Differential fuzzer (1,200+ cases) | `node scripts/fuzz_wasmshake.mjs` |
| Verifier mutation test | `node scripts/mutate_verify.mjs` |
| Minimize a failing `.wasm` reproducer | `./wasmshake shrink-repro <in.wasm> -o <min.wasm> --cmd="<cmd with {wasm}>"` |

## Architecture Map

- `src/main.odin` — CLI entrypoint, flag parsing, and subcommand dispatch.
- `src/cmd_shrink.odin` — `wasmshake shrink-repro` CLI runner (private temp dir, shell predicate execution, optional `--wasm-tools` delegation).
- `src/wasm/` — Pure-Odin Wasm binary core (must compile cleanly for both native and `js_wasm32`, no `core:os` imports):
  - `version.odin` — Single source of truth for `WASMSHAKE_VERSION` (must match `packages/wasmshake-plugin/package.json`).
  - `leb.odin`, `module.odin`, `bytecode.odin` — Bounds-checked LEB128 reader/writer, canonical section parser/encoder, and exhaustive immediate-aware instruction scanner/rewriter.
  - `shake.odin`, `compact.odin`, `icf.odin`, `opt.odin`, `egraph.odin`, `reorder.odin`, `inline_imports.odin`, `reloc_gc.odin`, `defrag.odin` — Static + profile-guided tree-shaking, ICF, peephole/DAE/inlining, E-Graph superoptimization, and reloc GC.
  - `instrument.odin`, `split.odin`, `outline.odin`, `data_guard.odin` — Packed `i64` bitmask instrumentation, lazy splitting, cold-arm outlining, and fail-stop linear-memory data guards.
  - `verify_shake.odin`, `verify_guard.odin`, `verify_split.odin`, `attest.odin` — Independent fail-stop verifier TCB (`verify-shake`), trap-to-source `heal` mapper, and SHA-256 provenance attestation.
  - `shrink_repro.odin` — Structure-preserving AST/section `ddmin` test-case minimizer.
  - `dts.odin`, `js_emit.odin`, `bridge.odin`, `gpu_lift.odin`, `tier.odin`, `edge.odin`, `component.odin`, `fuse.odin`, `specialize.odin`, `preinit.odin`, `trampolines.odin` — Codegen, tiering, Workers bundling, and module composition.
- `src/wasm_api/` — `js_wasm32` C-ABI entrypoint exported into `packages/wasmshake-plugin/wasmshake.wasm`.
- `packages/wasmshake-plugin/` — npm package (`wasmshake`) bundling `wasmshake.wasm`, Vite/Rollup/Rolldown/esbuild plugins, AST export extractor, and split runtime.
- `packages/image-tanstack/`, `packages/image-effect/` — Downstream image-transform packages.
- `tests/` — Odin unit tests (`wasmshake_test.odin`, `shrink_repro_test.odin`).
- `scripts/` — Live V8 verification, differential fuzzing, verifier mutation testing, and parity suites.
- `plans/` — Self-contained numbered implementation plans and status index (`plans/README.md`).

## Odin Coding Conventions

- **Strict `-vet`**: All builds and tests run with `-vet` (no unused imports, locals, or shadowed declarations).
- **Zero external dependencies**: Core `src/` and `src/wasm/` depend only on Odin `base:` and `core:`.
- **Explicit allocators & zero leaks**: Accept `allocator := context.allocator` on allocating procs; pair every owning struct with `*_destroy`; `odin test` runs with Odin's tracking allocator and must report zero leaks and zero bad frees.
- **`js_wasm32` compatibility**: Keep `src/wasm/` free of OS/filesystem/process APIs so `make build-wasm` stays small and dependency-free. Put CLI process/file orchestration in `src/` (`package main`).
- **Generated artifact**: Only rebuild `packages/wasmshake-plugin/wasmshake.wasm` via `make build-wasm` when Wasm API or core behavior changes require it; verify parity with `node scripts/verify_plugin_parity.mjs`.

## Soundness & Safety Invariants

1. **Zero table-index shifts**: `call_indirect` table pruning must never shift surviving slot indices; empty slots via sparse active `elem` segments or replace with trap stubs.
2. **Fail-stop TCB (`verify-shake`)**: `verify_shake.odin` is the independent checker proving a shaken module is a fail-stop refinement of the original (identical result or trap). Every spec-valid mutation of shaken code must be rejected (tested by `scripts/mutate_verify.mjs`).
3. **Spec-correct linear-memory EA**: `data_guard.odin` computes effective addresses in `u64` (`u64(u32(base)) + u64(memarg.offset)`) to prevent 32-bit wrap-around bypasses on memory guards.
4. **WasmGC `rec` groups**: Preserve `0x4E` recursive type groups intact; never split or reorder types inside a `rec` group.
5. **Version single source of truth**: Update `WASMSHAKE_VERSION` in `src/wasm/version.odin` together with `packages/wasmshake-plugin/package.json`.
6. **Never commit secrets**: Use `.env.example` for documentation; keep `.env` untracked.

## `plans/` Workflow

1. Run the plan's **Drift check** (`git diff --stat <planned_at>..HEAD -- <in-scope files>`) before editing.
2. Stay strictly within the plan's **Scope** and execute steps sequentially, running each step's **Verify** command before advancing.
3. Respect **STOP conditions** — if live code diverges from expectations or a gate fails repeatedly, stop and report rather than improvising.
4. Update `plans/README.md` status only when finishing a standalone plan (unless a coordinator owns the index).
