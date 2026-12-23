# Plan 001: Widen `verify-shake` with WSV1 proof-carrying certificates for `--icf=safe`, guarded `--devirt`, `--opt`, and `--superopt`

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 633b57f..HEAD -- src/wasm/verify_shake.odin src/wasm/verify_cert.odin src/wasm/icf.odin src/wasm/bytecode.odin src/wasm/opt.odin src/wasm/egraph.odin src/wasm/shake.odin src/wasm/edge.odin src/main.odin tests/wasmshake_test.odin scripts/mutate_verify.mjs`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition.

## Status

- **Priority**: P1
- **Effort**: L
- **Risk**: MED
- **Depends on**: none
- **Category**: security | correctness | direction
- **Planned at**: commit `633b57f`, 2026-12-23

## Why this matters

`verify-shake` is `wasmshake`'s core trust moat: it proves fail-stop equivalence ("same observable output, or trap — never silently wrong"). Today, `verify-shake` rejects `--icf=safe`, guarded `--devirt`, `--opt`, and `--superopt` by design, which forces headline `wasmshake edge --opt` builds to report `"verified": false` in `edge-manifest.json`. Adopting the Tristan–Leroy (POPL 2008) and Flatt et al. (FMCAD 2022, "Small Proofs from Congruence Closure") proof-carrying approach lets the untrusted optimizer emit compact `WSV1` certificates (either as a sidecar `.wsv1` file or an optional `wasmshake.cert` custom section stripped before shipping) while a small, audited, pure-Odin validator re-derives and checks every rewrite without trusting the optimizer.

## Current state

- `src/wasm/verify_shake.odin` — translation validator for tree-shaking; lines 23–25 explicitly reject `--opt`, `--superopt`, `--icf`, `--devirt`; lines 286–290 enforce strict function injectivity (`v.func_rev[fb]`) and lockstep instruction matching via `check_body` (lines 322–363).
- `src/wasm/icf.odin` — fixed-point Identical Code Folding (`compute_icf`, lines 40–241); `.Safe` mode never folds two distinct address-taken functions into each other (lines 204–223).
- `src/wasm/bytecode.odin` — guarded `--devirt` emission at lines 374–386 emits `i32.const slot; i32.eq; if (type $t) call $f else unreachable end`; `shake.odin` lines 1268–1345 compute `devirt[t][cs]` when `match_slots == 1`.
- `src/wasm/opt.odin` — post-shake peephole & CFG cleanup (`peephole_expr_once`, lines 148–418), DAE, and tiny leaf inlining (`opt_module`).
- `src/wasm/egraph.odin` — union-find e-graph superoptimizer (`eg_saturate`, `eval_i32_bin`, `eval_i64_bin`, `superopt_code_body`, `superopt_module`, lines 268–1221).
- `src/wasm/edge.odin` — runs `verify_shake` on shaken builds but sets `verified = false` whenever `opts.opt` is true (`edge.odin:515-520`).
- `src/main.odin` — CLI entrypoints `cmd_shake`, `cmd_verify_shake`, `cmd_edge`.
- `scripts/mutate_verify.mjs` — Code-section mutation suite testing that `verify-shake` rejects every spec-valid mutant.

Key excerpts from live files:

```odin
// src/wasm/verify_shake.odin:23-24
// Rejected by design, because the bodies or the memory image change: --opt, --superopt,
// --icf, --devirt, --prune-cold-blocks, preinit snapshots, and --gc-data-profile. The last
```

```odin
// src/wasm/verify_shake.odin:286-290
	// Not a stub: KEPT or imported, so the renaming must be injective here.
	if v.func_rev[fb] != VERIFY_UNSET && v.func_rev[fb] != fa {
		return fmt.tprintf("funcs %d and %d both became shaken func %d", v.func_rev[fb], fa, fb)
	}
	v.func_rev[fb] = fa
```

```odin
// src/wasm/bytecode.odin:374-386
							// Guarded 100% trap-preserving devirtualization via multi-value `if (type $t)`:
							// stack before: [args..., idx]
							// i32.const slot; i32.eq; if (type $t) call $f else unreachable end
							write_byte(out, 0x41) // i32.const
							write_sleb32(out, i32(dt.slot))
							write_byte(out, 0x46) // i32.eq
							write_byte(out, 0x04) // if
							write_sleb33(out, i64(map_idx(remap.type_map, tidx)))
							write_byte(out, call_op)
							write_uleb32(out, dt.func_idx)
							write_byte(out, 0x05) // else
							write_byte(out, 0x00) // unreachable
							write_byte(out, 0x0B) // end
```

```odin
// src/wasm/edge.odin:515-520
	ed_str(&b, `  "verified": `); ed_str(&b, "true" if rep.verified else "false"); ed_str(&b, ",\n")
	if rep.verified {
		ed_str(&b, `  "verifiedScope": "shake step: input (after preinit) -> shaken, before the memory-min shrink and trampoline pool",` + "\n")
	} else {
		ed_str(&b, `  "verifiedScope": "none: --opt rewrites are not modelled by verify-shake",` + "\n")
	}
```

Repo conventions:
- Pure Odin, zero external dependencies, compiled with `-vet` (`make build` and `make test`).
- Explicit `allocator := context.allocator` on procedures returning heap slices; paired `*_destroy` procs.
- Arena + temp allocator pattern in `verify_shake` (`src/wasm/verify_shake.odin:82-87`) so memory stays flat on large binaries.
- Zero-RTTI: avoid `core:slice.sort_by` with runtime reflection where avoidable (see `src/wasm/reorder.odin:6-32` for `sort_by_less`), because `src/wasm_api` also compiles to `js_wasm32`.
- Security/soundness rule: **NEVER** certify `--icf=all` or `--devirt-unchecked` under fail-stop `verify-shake` (both can change observable equality or remove traps).

## Commands you will need

| Purpose | Command | Expected on success |
|---|---|---|
| Build CLI (`-vet`) | `make build` | exit 0, produces `./wasmshake` |
| Odin unit tests (`-vet`) | `make test` | exit 0, all tests pass |
| Proposal & devirt live V8 suite | `make test-proposals` | exit 0 |
| Differential fuzzer | `node scripts/fuzz_wasmshake.mjs` | exit 0, 0 failures |
| Verifier mutation suite | `node scripts/mutate_verify.mjs` | exit 0, 0 false accepts |

## Scope

**In scope** (the only files you should modify or create):
- `src/wasm/verify_cert.odin` (create — WSV1 certificate binary codec + trusted rule checkers for ICF, guarded devirt, peephole rules, and e-graph proof DAGs)
- `src/wasm/verify_shake.odin` (wire optional `cert: ^Wsv1_Cert` into `Verifier`, `check_func`, `check_body`)
- `src/wasm/icf.odin` (record `(rep_orig_fidx, member_orig_fidx)` pairs in `Icf_Result` when `mode == .Safe`)
- `src/wasm/bytecode.odin` (record guarded devirt rewrite sites when certificate emission is active)
- `src/wasm/opt.odin` (emit closed `Peephole_Rule_Id` certificate records for each applied peephole edit)
- `src/wasm/egraph.odin` (record union-find proof edges `(lhs_node, rhs_node, rule_id)` and extract minimal proof DAG per rewritten run)
- `src/wasm/shake.odin` (add `cert_out: ^[]u8` option on `Shake_Options` / `shake_module_with_cert` to serialize WSV1 certificate)
- `src/wasm/edge.odin` (pass certificate from `shake` into `verify_shake` so `wasmshake edge --opt` sets `verified = true` when all passes are certified)
- `src/main.odin` (add `--cert-out=<file.wsv1>` on `shake` and `--cert=<file.wsv1>` on `verify-shake`)
- `tests/wasmshake_test.odin` (unit tests for WSV1 encoding/decoding, positive proofs, and forged/invalid certificate rejection)
- `scripts/mutate_verify.mjs` (add certified `--icf=safe --devirt --opt --superopt` targets to the mutation rejection suite)

**Out of scope** (do NOT touch):
- `src/wasm/data_guard.odin` and `src/wasm/verify_guard.odin` — guarded data verification is separate; do not alter `u64` EA arithmetic.
- `src/wasm/opt.odin` DAE and leaf-inlining passes — certify only the peephole & CFG cleanup rules in this plan; if DAE or inlining fired on a function, do NOT emit a peephole cert for it (fail closed or add a `--certifiable-opt` guard that restricts `--opt` to certified peepholes when `--cert-out` is requested).
- Certifying `--icf=all` or `--devirt-unchecked` — unsound under fail-stop; `verify-shake` MUST keep rejecting them.
- `packages/wasmshake-plugin/wasmshake.wasm` — do not rebuild the bundled Wasm binary in this plan.

## Git workflow

- Branch: `advisor/001-wsv1-proof-carrying-verification`
- Commit per step; message style matches `git log` (imperative prefix, e.g. `verify-shake: add WSV1 certificate format and ICF/devirt checkers`)
- Do NOT push or open a PR unless instructed.

## Steps

### Step 1: Define the `WSV1` binary certificate format and codec in `src/wasm/verify_cert.odin`

Create `src/wasm/verify_cert.odin` with a strict, bounds-checked, zero-dependency binary format:
- Magic: `WSV1` (`[4]u8{'W','S','V','1'}`), version `u16 = 1`, flags `u16`.
- Tagged sections (each `tag: u8`, `len: uleb32`, `payload`):
  1. `WSV1_SEC_ICF = 0x01`: count + `(rep_orig_fidx: uleb32, member_orig_fidx: uleb32)` pairs.
  2. `WSV1_SEC_DEVIRT = 0x02`: count + `(orig_fidx: uleb32, orig_inst_off: uleb32, table_idx: uleb32, type_idx: uleb32, slot: uleb32, target_orig_fidx: uleb32)`.
  3. `WSV1_SEC_PEEPHOLE = 0x03`: count + `(orig_fidx: uleb32, orig_inst_off: uleb32, orig_span_len: uleb32, shaken_span_len: uleb32, rule_id: u8)`.
     Closed enum `Wsv1_Peephole_Rule`:
     - `Strip_Nop = 1`
     - `Tee_Drop_To_Set = 2`
     - `Pure_Producer_Drop = 3`
     - `Strip_Empty_Else = 4`
     - `Empty_If_To_Drop = 5`
     - `Flatten_If_Unr_Else = 6`
     - `Remove_Untargeted_Void_Block = 7`
  4. `WSV1_SEC_SUPEROPT = 0x04`: count + per-run records `(orig_fidx: uleb32, orig_inst_off: uleb32, orig_span_len: uleb32, shaken_span_len: uleb32, n_steps: uleb32, steps: []Wsv1_Egraph_Step)` where each step is `(rule_id: u8, node_lhs: uleb32, node_rhs: uleb32)` over a local expression DAG parsed from the original span.
- Clamp every decoded vector count against remaining reader bytes (`min(int(cnt), reader_remaining(&r))`) so crafted certificates cannot OOM.
- Implement `wsv1_encode`, `wsv1_decode`, and `wsv1_cert_destroy`.

**Verify**: `make build && make test` → exits 0 with zero `-vet` warnings.

### Step 2: Certify and verify `--icf=safe`

1. In `src/wasm/icf.odin`, record `icf_pairs: [dynamic][2]u32` (`{rep_fidx, member_fidx}`) on `Icf_Result` when `mode == .Safe`, and free it in `icf_result_destroy`.
2. In `src/wasm/verify_shake.odin`, extend `verify_shake` with an optional `cert: ^Wsv1_Cert = nil` parameter (default `nil` preserves all existing callers).
3. In `check_func` (`src/wasm/verify_shake.odin:286-290`), when `v.func_rev[fb] != VERIFY_UNSET && v.func_rev[fb] != fa`:
   - If `v.cert == nil`, return the existing injectivity error immediately.
   - If `v.cert != nil`, check that `(v.func_rev[fb], fa)` or `(fa, v.func_rev[fb])` is declared in `v.cert.icf_pairs`, verify BOTH functions are NOT simultaneously address-taken in `v.a` (re-derived independently by `verify_shake` from `v.a`'s elem segments, `ref.func` instructions, and exports — never trusting `icf.odin`!), and re-verify `check_body` on `(fa, fb)` under the SAME renaming `R` (with self-call equivalence `fa -> fb` allowed).
   - Explicitly reject if both `fa` and `v.func_rev[fb]` are address-taken (guarantees `--icf=all` is always rejected even with a forged cert).

**Verify**: `make build && make test` → exits 0; a new unit test verifies `--icf=safe` passes `verify_shake` with cert, fails without cert, and `--icf=all` fails even with a forged cert.

### Step 3: Certify and verify guarded `--devirt`

1. In `src/wasm/shake.odin` (`lines 1268-1350`) and `src/wasm/bytecode.odin` (`lines 364-396`), record each guarded devirt rewrite site `(orig_fidx, orig_inst_off, tbl, tidx, slot, orig_target_fidx)` when `cert` emission is active (ONLY when `!dt.unchecked`).
2. In `src/wasm/verify_cert.odin`, implement `verify_devirt_site(v, site, ia, opa, rb)`:
   - Confirm `opa` is `0x11` (`call_indirect`) or `0x13` (`return_call_indirect`) with `(tidx, tbl)` matching `site`.
   - Independently check from `v.a` that table `tbl` is closed (`!v.escaped[tbl]`, not imported/exported unless `v.host_table_calls`, and has no `table.init` targeting it), compute `table_image(v.a, tbl)`, and verify that `site.slot` is the **unique** slot in `tbl` matching canonical signature `tidx` and holding `site.target_orig_fidx`.
   - Parse exact canonical guarded sequence from `rb`:
     `i32.const <slot>; i32.eq; if (type <mapped tidx>) (call|return_call) <mapped target> else unreachable end` (plus trailing `unreachable` for `return_call_indirect` if present).
   - Pair `(site.type_idx, mapped_tidx)` and `(site.target_orig_fidx, mapped_target)` through `R`.
3. Wire `verify_devirt_site` into `check_body` in `src/wasm/verify_shake.odin` right before the mismatch error path.

**Verify**: `make build && make test` → exits 0; unit test confirms guarded `--devirt` verifies with cert, while `--devirt-unchecked` (`drop; call`) and wrong-slot/multi-slot forged certs are rejected.

### Step 4: Certify and verify `--opt` peephole rules

1. In `src/wasm/opt.odin`, add an optional `cert_out: ^[dynamic]Wsv1_Peephole_Entry = nil` parameter to `opt_peephole_body` / `opt_module` (plus `certifiable_only: bool = false` so when emitting a certificate, DAE and leaf inlining are skipped unless/until certified, ensuring 100% of emitted edits are cert-backed).
2. Record each applied peephole rule (`Strip_Nop`, `Tee_Drop_To_Set`, `Pure_Producer_Drop`, `Strip_Empty_Else`, `Empty_If_To_Drop`, `Flatten_If_Unr_Else`, `Remove_Untargeted_Void_Block`) with its `(orig_off, orig_len, new_len, rule_id)`.
3. In `src/wasm/verify_cert.odin`, implement `verify_peephole_span(v, lm, entry, orig_span, shaken_span)`:
   - Independently validate the exact syntactic preconditions of `entry.rule_id` on `orig_span` (e.g., for `Pure_Producer_Drop`, verify instruction 0 is in `{0x41,0x42,0x43,0x44,0x20,0x23,0xD0,0xD2,0xFD 0x0C}` and instruction 1 is `0x1A drop` and `shaken_span` is empty; for `Remove_Untargeted_Void_Block`, verify blocktype `-64`, zero branches targeting that block depth, no `unreachable`, and depth-adjusted body equality through `same_inst`).
   - Never trust `opt.odin` — if any precondition fails, reject.

**Verify**: `make build && make test` → exits 0; unit tests cover all 7 peephole rules plus forged-rule rejection (e.g., claiming `Pure_Producer_Drop` on `i32.div_s; drop` MUST reject).

### Step 5: Certify and verify `--superopt` via FMCAD '22 proof DAG replay

1. In `src/wasm/egraph.odin`:
   - Assign a closed enum `Wsv1_Egraph_Rule :: enum u8` to every algebraic rewrite rule in `eg_saturate` (`Const_Fold_I32`, `Const_Fold_I64`, `Add_Zero`, `Sub_Self`, `Mul_Pow2_Shl`, `And_Zero`, `Or_Self`, `Xor_Self`, `Rotl_Combine`, `Rotr_Combine`, `Commute`, `Assoc`, `Select_Same`, etc.).
   - Maintain a proof forest alongside `E_Graph.parent`: each `eg_union(a, b, rule_id, lhs_node, rhs_node)` records a directed justification edge.
   - When a run is rewritten, extract the shortest path (BFS over proof edges) from the original root expression's node to the extracted expression's node and emit a `Wsv1_Superopt_Entry` containing only the reachable proof DAG steps.
2. In `src/wasm/verify_cert.odin`, implement `verify_superopt_span(v, lm, entry, orig_span, shaken_span)`:
   - Re-parse `orig_span` and `shaken_span` independently using the trusted pure-op table (rejecting any non-pure/trapping opcode, local writes, or `>1` `Stack_Slot`).
   - Replay each `Wsv1_Egraph_Step` by verifying that `(lhs, rhs)` is a valid instance of `step.rule_id` using an audited rule checker + `eval_i32_bin`/`eval_i64_bin` (constant folding checked by direct evaluation, algebraic identities checked structurally with alpha-equality of subtrees and `Local_Get`/`Global_Get` paired via `lm`/`v.remap`).
   - Confirm the final step's RHS matches the re-parsed `shaken_span` root and `Stack_Slot` ordering constraints hold (`slot_uses == 0` with leading `0x1A drop`, or `slot_uses == 1 && slot_was_first`).

**Verify**: `make build && make test` → exits 0; unit test verifies `--superopt` rewrite passes with proof DAG and rejects a tampered rule step or substituted constant.

### Step 6: Wire CLI flags, `edge.odin`, and `scripts/mutate_verify.mjs`

1. In `src/main.odin`:
   - `wasmshake shake`: accept `--cert-out=<path.wsv1>`, pass certificate buffer into `shake_module`, write `<path.wsv1>` on success.
   - `wasmshake verify-shake`: accept `--cert=<path.wsv1>`, decode `Wsv1_Cert`, pass `&cert` to `verify_shake`, and print certified counts (`icf`, `devirt`, `peepholes`, `superopt`) in the OK summary.
2. In `src/wasm/edge.odin`:
   - When `opts.opt` is true, generate an in-memory `Wsv1_Cert` during the `shake` step (using `certifiable_only` for `--opt` peepholes + `--icf=safe` + `--superopt`), pass it to `verify_shake`, and set `rep.verified = true` with `"verifiedScope": "shake + WSV1 certified (--icf=safe, guarded --devirt, --opt peepholes, --superopt)"`.
3. In `scripts/mutate_verify.mjs`:
   - Add a target shaken with `--icf=safe --devirt --opt --superopt --cert-out=<tmp.wsv1>` and assert `verify-shake --cert=<tmp.wsv1>` accepts the unmutated binary and rejects EVERY spec-valid Code-section mutant.

**Verify**:
- `make build && make test && make test-proposals` → exit 0
- `node scripts/fuzz_wasmshake.mjs` → exit 0, 0 failures
- `node scripts/mutate_verify.mjs` → exit 0, 0 false accepts

## Test plan

Model unit tests after existing `test_verify_shake_*` tests in `tests/wasmshake_test.odin`:
1. `test_wsv1_codec_roundtrip_and_oom_guard`: valid encode/decode round-trip + crafted `0xFFFFFFFF` section count returns error without OOM.
2. `test_wsv1_icf_safe_verified_and_all_rejected`: module with 2 identical internal funcs + 2 identical table-slot funcs; `--icf=safe` passes with cert, fails without cert; `--icf=all` fails even when cert lists the table-slot pair.
3. `test_wsv1_devirt_guarded_verified_and_unchecked_rejected`: closed single-slot table passes with guarded `--devirt` + cert; fails with `--devirt-unchecked`; fails if cert lies about slot index or table has 2 slots of same sig.
4. `test_wsv1_opt_peepholes_verified_and_forged_rejected`: all 7 peephole rules verify; forging `Pure_Producer_Drop` over trapping `i32.div_s; drop` is rejected; forging `Remove_Untargeted_Void_Block` on a targeted block is rejected.
5. `test_wsv1_superopt_proof_dag_verified_and_tampered_rejected`: `(x + 0) * 8` → `x << 3` and `rotl` bit-hack verify with proof DAG; altering any constant or rule ID in the DAG is rejected.
6. `test_edge_opt_now_verified`: `edge_module` with `opts.opt = true` sets `rep.verified == true` and passes `WebAssembly.validate`.

Verification: `make build && make test && node scripts/mutate_verify.mjs` → all pass, including 6 new Odin unit tests and certified mutant rejection.

## Done criteria

- [ ] `make build` exits 0 with zero `-vet` warnings
- [ ] `make test` exits 0; all 6 new `test_wsv1_*` / `test_edge_opt_now_verified` tests pass
- [ ] `make test-proposals` exits 0
- [ ] `node scripts/fuzz_wasmshake.mjs` exits 0
- [ ] `node scripts/mutate_verify.mjs` exits 0 (including certified `--icf=safe --devirt --opt --superopt` target with 0 false accepts)
- [ ] `./wasmshake edge packages/wasmshake-plugin/wasmshake.wasm -o /tmp/edge_cert_test --exports=memory,ws_out_len --opt --quiet && grep '"verified": true' /tmp/edge_cert_test/edge-manifest.json` exits 0
- [ ] No files outside the in-scope list are modified (`git status`)
- [ ] `plans/README.md` status row for Plan 001 updated

## STOP conditions

Stop and report back (do not improvise) if:
- Any excerpt in "Current state" does not match the live file (e.g., `verify_shake.odin` or `edge.odin` refactored incompatibly).
- Adding proof-edge recording in `egraph.odin` causes `eg_saturate` to regress existing `superopt` tests or exceed `MAX_ENODES_PER_RUN` on `scripts/fuzz_wasmshake.mjs`.
- `mutate_verify.mjs` reports even 1 false accept on a certified target (soundness bug in a rule checker — do not weaken the test).
- Any step's verification fails twice after a reasonable fix attempt.
- Certifying `--opt` requires modifying `opt.odin` DAE or inlining beyond skipping them under `certifiable_only`.

## Maintenance notes

- **Future interactions**: When Plan 006 adds local-index canonicalization to `icf.odin`, extend `WSV1_SEC_ICF` with the optional local permutation map and check it via `Local_Map` in `check_body`. When Plan 006 adds `local.tee` DAG extraction to `egraph.odin`, add `Local_Tee_Share` to the `Wsv1_Egraph_Rule` enum.
- **PR scrutiny**: Audit `src/wasm/verify_cert.odin` line by line — it is part of the Trusted Computing Base (TCB). Every rule checker must verify preconditions from the raw original & shaken bytes, never from fields asserted by the optimizer.
- **Explicitly deferred**: Certifying DAE and tiny leaf inlining in `opt.odin` (requires a relational stack/effect abstract interpreter per Benton POPL 2004; tracked as a follow-up once WSV1 core ships).
