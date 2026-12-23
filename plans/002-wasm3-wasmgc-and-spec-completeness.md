# Plan 002: Add Wasm 3.0 / WasmGC `RecGroup`-safe parsing, Multi-Memory, Memory64 offsets, and typed funcref support

> **Executor instructions**: Follow this plan step by step. Run every
> verification command and confirm the expected result before moving to the
> next step. If anything in the "STOP conditions" section occurs, stop and
> report — do not improvise. When done, update the status row for this plan
> in `plans/README.md` — unless a reviewer dispatched you and told you they
> maintain the index.
>
> **Drift check (run first)**: `git diff --stat 633b57f..HEAD -- src/wasm/module.odin src/wasm/bytecode.odin src/wasm/shake.odin src/wasm/verify_shake.odin src/wasm/compact.odin src/wasm/dts.odin tests/wasmshake_test.odin scripts/verify_proposals_live.mjs`
> If any in-scope file changed since this plan was written, compare the
> "Current state" excerpts against the live code before proceeding; on a
> mismatch, treat it as a STOP condition.

## Status

- **Priority**: P1
- **Effort**: L
- **Risk**: HIGH
- **Depends on**: none
- **Category**: migration | correctness | direction
- **Planned at**: commit `633b57f`, 2026-12-23

## Why this matters

WebAssembly 3.0 shipped in September 2025 with WasmGC (Kotlin/Wasm, Dart, OCaml, Java), Multi-Memory, Memory64, and typed function references (`0x63`/`0x64`) as standard features. Today, `wasmshake` hard-fails on every WasmGC binary (`parse_module` rejects any Type section tag other than `0x60`), stores linear memories as an opaque `memory_raw` blob without per-memory remapping, rejects `tbl.init_expr` in `verify-shake`, and uses raw-byte type deduplication (`compute_canonical_types`) that would silently miscompile WasmGC `ref.cast`/`br_on_cast` across isorecursive `rec` groups. Making `wasmshake` Wasm 3.0 complete unlocks Kotlin/Wasm and Dart/Wasm bundles (often 10–20 MiB) while preserving strict soundness.

## Current state

- `src/wasm/module.odin` — binary parser/encoder:
  - `Func_Type` (lines 27–31) assumes every type entry starts with `0x60` (`parse_module` lines 346–353: `if tag != 0x60 { err = .Invalid_Type; break }` at line 353).
  - `Module` (lines 95–102) stores `memory_raw: []u8` and `has_memory: bool` instead of `memories: [dynamic]Memory_Def`.
  - `Table_Def` (lines 48–56) parses `init_expr` (`0x40 0x00 <reftype> <limits> <expr>`, lines 451–475), and `read_valtype_slice` (lines 198–208) accepts `0x63`/`0x64` + `sleb33`, but `shake.odin` does not scan or rewrite `tbl.init_expr` or type indices inside `0x63`/`0x64` valtypes in globals/tables/locals/elems!
  - `read_limits` (lines 210–246) already supports `flags & 0x04` (Memory64 `uleb64`), but active data/elem offset evaluation (`eval_const_i32_expr` in `bytecode.odin:770-804`) only handles `i32.const`, not `i64.const` for Memory64.
- `src/wasm/bytecode.odin` — `step_instruction` (lines 120–233) and `walk_expr` (lines 235–722) lack `0xFB` (WasmGC) and `0xE0..=0xE6` (Stack Switching) opcode decoding, and `skip_locals` / `rewrite_code_body` (lines 724–760) preserve locals byte-for-byte without remapping `(ref null? $tidx)` heaptype indices in local declarations!
- `src/wasm/shake.odin` — `compute_canonical_types` (lines 241–258) deduplicates types by raw bytes, which is UNSOUND for isorecursive WasmGC `rec` groups where two identical `struct` definitions in separate `rec` groups are distinct nominal types. Also `analyze_reachability` does not scan `m.tables[i].init_expr` or `(ref null? $tidx)` type references in `tables`, `globals`, `elems`, or function local declarations.
- `src/wasm/verify_shake.odin` — lines 137–142 reject `t.has_init`, compare `a.memory_raw` as a single blob, and `memory_image` (line 1173) rejects `d.mem_idx != 0`.

Key excerpts from live files:

```odin
// src/wasm/module.odin:346-353
		case SECTION_TYPE:
			cnt, ce := read_uleb32(&sr)
			if ce != .None { err = ce; break }
			for _ in 0 ..< cnt {
				tstart := sr.pos
				tag, te := read_byte(&sr)
				if te != .None { err = te; break }
				if tag != 0x60 { err = .Invalid_Type; break }
```

```odin
// src/wasm/shake.odin:241-258
compute_canonical_types :: proc(m: ^Module, allocator := context.allocator) -> ([]u32, int) {
	canon := make([]u32, len(m.types), allocator)
	seen := make(map[string]u32, len(m.types))
	defer delete(seen)
	next_id: u32 = 0

	for i in 0 ..< len(m.types) {
		key := string(m.types[i].raw)
		if cid, ok := seen[key]; ok {
			canon[i] = cid
		} else {
			seen[key] = next_id
			canon[i] = next_id
			next_id += 1
		}
	}
	return canon, int(next_id)
}
```

```odin
// src/wasm/verify_shake.odin:137-142
	if len(a.tables) != len(b.tables) { return "table count differs" }
	for t, i in a.tables {
		if string(t.raw) != string(b.tables[i].raw) { return fmt.tprintf("table %d definition differs", i) }
		if t.has_init { return "table initialiser expressions are not supported" } // may hold ref.func
	}
	if a.has_memory != b.has_memory || string(a.memory_raw) != string(b.memory_raw) { return "memory definition differs" }
```

Critical Wasm 3.0 specification constraints (MUST honor):
1. **Isorecursive `rec` groups (`0x4E`)**: Every standalone type definition in the Type section is implicitly a singleton `rec` group of length 1. An explicit `0x4E <vec(subtype)>` defines `k` consecutive type indices `[base .. base+k)`. **NEVER prune individual members of a `rec` group** and **NEVER deduplicate two `struct`/`array`/`sub` types across distinct `rec` groups** — doing so merges distinct nominal types and breaks `ref.test`, `ref.cast`, `br_on_cast`, and `call_ref`. Only whole `rec` groups may be dropped when zero members in the group are reachable, and only pure non-`sub` singleton `0x60` func types (outside any multi-member `rec` group) retain existing structural deduplication.
2. **Heap type encoding (`s33`)**: Negative values are abstract heap types (`-16` = `func`, `-17` = `extern`, `-18` = `any`, `-19` = `eq`, `-20` = `i31`, `-21` = `struct`, `-22` = `array`, `-15` = `nofunc`, `-14` = `noextern`, `-13` = `none`, `-23` = `exn`, `-12` = `noexn`); non-negative values `>= 0` are concrete `typeidx` references that MUST be traced in reachability and remapped through `type_map`.
3. **WasmGC `0xFB` sub-opcodes have heterogeneous immediates**: Never assume uniform immediate shapes.

## Commands you will need

| Purpose | Command | Expected on success |
|---|---|---|
| Build CLI (`-vet`) | `make build` | exit 0 |
| Odin unit tests (`-vet`) | `make test` | exit 0, all pass |
| Live V8 proposal verification | `make test-proposals` | exit 0 (Node 24 V8 validates WasmGC, Multi-Memory, Memory64, typed funcrefs!) |
| Differential fuzzer | `node scripts/fuzz_wasmshake.mjs` | exit 0 |
| Mutation verifier | `node scripts/mutate_verify.mjs` | exit 0 |

## Scope

**In scope**:
- `src/wasm/module.odin` (add `Rec_Group`, `Sub_Type`, `Type_Kind`, `Memory_Def`; replace `memory_raw`/`has_memory` with `memories: [dynamic]Memory_Def` + backwards-compatible helper; parse/encode `0x4E`/`0x50`/`0x4F`/`0x5F`/`0x5E` + packed `0x78`/`0x77` storage types)
- `src/wasm/bytecode.odin` (add complete enumerated `0xFB` WasmGC sub-opcode scanner/rewriter, `0xE0..=0xE6` stack-switching pass-through, `eval_const_i64_expr`, and local-declaration valtype scanning & `type_map` remapping in `scan_code_body`/`rewrite_code_body`)
- `src/wasm/shake.odin` (whole-`Rec_Group` reachability DAG & 2-level `(group, member)` remapping; scan/rewrite `tbl.init_expr`, `tbl.reftype`, `global.valtype`, `elem.ref_type`, and local valtypes; populate `mem_map` and gate single-mem32-only passes when `len(m.memories) + m.n_memory_imports > 1` or any memory is memory64)
- `src/wasm/verify_shake.odin` (verify `Rec_Group` equivalence without cross-group merging, verify `tbl.init_expr` via `pair_const_expr`, verify multi-memory `memories[]` + `d.mem_idx`, handle Memory64 `i64.const` offsets)
- `src/wasm/compact.odin` (preserve and remap `(ref null? $tidx)` local types when compacting dead locals)
- `src/wasm/dts.odin` (map GC/typed-ref valtypes `0x63`/`0x64`/abstract refs to `unknown` / `Function | null` cleanly instead of failing)
- `tests/wasmshake_test.odin` (comprehensive Wasm 3.0 unit tests)
- `scripts/verify_proposals_live.mjs` (live Node 24 V8 `WebAssembly.validate` + execution tests for WasmGC, Multi-Memory, Memory64, `tbl.init_expr`, typed funcrefs)

**Out of scope** (do NOT touch):
- `src/wasm/data_guard.odin` and `src/wasm/verify_guard.odin` — explicitly gate `--gc-data-profile=guarded` to fail closed with a clear error when `memory[0]` is memory64 (`(mem.flags & 0x04) != 0`), rather than rewriting guard helpers for 64-bit addressing in this plan.
- `src/wasm/egraph.odin` and `src/wasm/opt.odin` — GC opcodes act as natural barriers (`op_to_ekind` returns `false`, `peephole_expr_once` keeps them verbatim).
- `src/wasm/component.odin` — Component Model updates are out of scope for this plan.

## Git workflow

- Branch: `advisor/002-wasm3-wasmgc-and-spec-completeness`
- Commit per step; message style: `wasm3: ...` (e.g. `wasm3: parse and encode RecGroup/struct/array types in module.odin`)
- Do NOT push or open a PR unless instructed.

## Steps

### Step 1: Parse & encode WasmGC `Rec_Group` and `Memory_Def` in `src/wasm/module.odin`

1. Add structured type representation while keeping `m.types: [dynamic]Func_Type` populated for O(1) type-index lookup across existing passes:
   ```odin
   Type_Kind :: enum u8 { Func = 0x60, Struct = 0x5F, Array = 0x5E }
   Sub_Type :: struct {
       is_final:    bool,       // true for bare comp_type or 0x4F; false for 0x50
       supers:      []u32,      // supertype indices (0 or 1 in Wasm 3.0)
       kind:        Type_Kind,
       raw:         []u8,       // exact subtype bytes (including 0x50/0x4F header if present)
       params:      []u8,       // valid when kind == .Func
       results:     []u8,       // valid when kind == .Func
       type_refs:   []u32,      // all concrete heaptype/supertype indices referenced by this subtype
       rec_group:   u32,        // owning Rec_Group index
       rec_member:  u32,        // positional offset within owning Rec_Group
   }
   Rec_Group :: struct {
       explicit:    bool,       // true if encoded with 0x4E
       start_idx:   u32,        // first flat typeidx in m.types
       member_cnt:  u32,
       raw:         []u8,
   }
   ```
   Keep `m.types` (flat `[]Func_Type` or alias `Type_Def` retaining `.raw`, `.params`, `.results`, plus `.kind`, `.rec_group`, `.is_final`) and add `m.rec_groups: [dynamic]Rec_Group` so all existing callers (`m.types[t].params`, `len(m.types)`) continue compiling without churn!
2. In `parse_module` `SECTION_TYPE`:
   - Parse `0x4E <cnt> <subtype>*` (explicit rec group) or single `<subtype>` (implicit singleton rec group).
   - Parse `<subtype>`: optional `0x50 <vec(typeidx)>` (non-final sub) or `0x4F <vec(typeidx)>` (final sub), followed by `<comptype>`:
     - `0x60 <vec(valtype)> <vec(valtype)>` (func)
     - `0x5F <vec(fieldtype)>` (struct, where `fieldtype = storagetype + mut(0|1)`, `storagetype = valtype | 0x78 (i8) | 0x77 (i16)`)
     - `0x5E <fieldtype>` (array)
   - Extract all concrete `typeidx` references (`supers` + any `0x63`/`0x64` `sleb33 >= 0` inside params/results/fields) into `type_refs`.
   - Clamp every vector `cnt` against `reader_remaining(&sr)`.
3. Replace `m.memory_raw` / `m.has_memory` with `m.memories: [dynamic]Memory_Def` (`Memory_Def :: struct { flags: u8, min: u64, max: u64, has_max: bool, raw: []u8 }`), and update `encode_module` to serialize `m.rec_groups` (rewriting concrete `typeidx`s cleanly) and `m.memories`. Add a helper `module_has_memory(m: ^Module) -> bool` or keep `has_memory` derived/synced during migration if helpful, then remove raw-blob assumptions across the in-scope files.

**Verify**: `make build && make test` → exits 0 (all existing tests still pass).

### Step 2: Implement complete `0xFB` WasmGC + `0xE0..=0xE6` + local valtype rewriting in `src/wasm/bytecode.odin`

1. In `Expr_Refs`, add `mem_refs: [dynamic]u32` (recording every memory index touched by loads/stores/`memory.size`/`memory.grow`/`memory.init`/`memory.copy`/`memory.fill`/SIMD/atomics).
2. Add `rewrite_valtype(r: ^Reader, refs: ^Expr_Refs, remap: ^Index_Remap, out: ^[dynamic]u8)` handling `0x63`/`0x64` + `sleb33`: when `ht >= 0`, record `u32(ht)` in `refs.type_refs` and remap via `remap.type_map`.
3. Update `scan_code_body` and `rewrite_code_body` (and `compact.odin`) to scan & remap `(ref null? $tidx)` valtypes in the function's local declaration vector!
4. Add complete per-sub-opcode `0xFB` (WasmGC) decoding in BOTH `step_instruction` and `walk_expr` (enumerated explicitly — zero catch-all ranges):
   - `0x00 struct.new <tidx>`, `0x01 struct.new_default <tidx>`: 1 `typeidx`
   - `0x02 struct.get <tidx> <fidx>`, `0x03 struct.get_s <tidx> <fidx>`, `0x04 struct.get_u <tidx> <fidx>`, `0x05 struct.set <tidx> <fidx>`: `typeidx` + `fieldidx` (`uleb32`)
   - `0x06 array.new <tidx>`, `0x07 array.new_default <tidx>`: 1 `typeidx`
   - `0x08 array.new_fixed <tidx> <n>`: `typeidx` + `u32`
   - `0x09 array.new_data <tidx> <didx>`: `typeidx` + `dataidx` (record in `type_refs` and `data_refs`, remap both!)
   - `0x0A array.new_elem <tidx> <eidx>`: `typeidx` + `elemidx` (record in `type_refs` and `elem_refs`, remap both!)
   - `0x0B array.get <tidx>`, `0x0C array.get_s <tidx>`, `0x0D array.get_u <tidx>`, `0x0E array.set <tidx>`: 1 `typeidx`
   - `0x0F array.len`: no immediates
   - `0x10 array.fill <tidx>`: 1 `typeidx`
   - `0x11 array.copy <dst_tidx> <src_tidx>`: 2 `typeidx`s (remap both!)
   - `0x12 array.init_data <tidx> <didx>`: `typeidx` + `dataidx`
   - `0x13 array.init_elem <tidx> <eidx>`: `typeidx` + `elemidx`
   - `0x14 ref.test <ht>`, `0x15 ref.test null <ht>`, `0x16 ref.cast <ht>`, `0x17 ref.cast null <ht>`: `sleb33` heaptype (if `>= 0`, record & remap `typeidx`)
   - `0x18 br_on_cast <flags:u8> <lidx:u32> <ht1:sleb33> <ht2:sleb33>`, `0x19 br_on_cast_fail <flags:u8> <lidx:u32> <ht1:sleb33> <ht2:sleb33>`: byte flags + `labelidx` + 2 `sleb33` heaptypes (remap both if `>= 0`)
   - `0x1A any.convert_extern`, `0x1B extern.convert_any`, `0x1C ref.i31`, `0x1D i31.get_s`, `0x1E i31.get_u`: no immediates
5. Add `0xE0..=0xE6` (Stack Switching) pass-through immediates cleanly (or explicit error if `contidx` remapping is not present — if decoded, decode `cont.new <tidx>`, `cont.bind <tidx1> <tidx2>`, `suspend <tagidx>`, `resume <tidx> <vec(handler)>`, `resume_throw <tidx> <tagidx> <vec(handler)>`, `switch <tidx> <tagidx>`).
6. Add `eval_const_i64_expr(expr: []u8) -> (i64, bool)` mirroring `eval_const_i32_expr` (`0x42 i64.const`, `0x7C i64.add`, `0x7D i64.sub`, `0x7E i64.mul`) for Memory64 active data/elem offsets.

**Verify**: `make build && make test` → exits 0.

### Step 3: Make reachability & shaking `Rec_Group`-safe, Multi-Memory-aware, and `tbl.init_expr`-aware in `src/wasm/shake.odin`

1. Update `compute_canonical_types`:
   - For any type belonging to an explicit `rec` group (`explicit == true`) OR non-func (`Struct`/`Array`) OR non-final / having `supers`: assign a **unique** canonical ID per `(rec_group, rec_member)` — NEVER deduplicate across `rec` groups!
   - Keep structural deduplication ONLY for implicit singleton final `0x60` func types whose params/results contain no concrete heaptype indices.
2. In `analyze_reachability`:
   - Scan `m.tables[i].init_expr` (when `has_init`) and `m.tables[i].reftype` (`0x63`/`0x64` concrete `typeidx`).
   - Scan `m.globals[i].valtype` and `m.elems[i].ref_type` for concrete `typeidx`s.
   - Propagate type reachability at **whole `Rec_Group` granularity**: marking any member `t` live marks its entire `rec_groups[g]` live, and enqueues every `type_refs` of every member in `g` to fixed point.
   - Track `live_mem: []bool` (seeded from exported/imported memories, active data `mem_idx`, and `body_refs.mem_refs`). If a module has `> 1` memory or any memory64 (`(mem.flags & 0x04) != 0`), populate `remap.mem_map` cleanly (preserving memory index order for live memories, or keeping all memories when multi-memory data/guards apply) and explicitly fail closed on single-mem32-only passes (`--gc-data-profile=guarded` on memory64).
3. In `shake_module`:
   - Rebuild `out_mod.rec_groups` keeping live `Rec_Group`s intact, rewriting every concrete `typeidx` inside `Sub_Type` (`supers`, fieldtypes, params, results) through `type_map`.
   - Rewrite `tbl.reftype` and `tbl.init_expr` (re-encoding `tbl.raw`), `global.valtype`, and `elem.ref_type` through `type_map`/`func_map`/`global_map`.
   - For active data segments on a Memory64 memory, use `eval_const_i64_expr` + `make_i64_const_expr` when splitting zero runs (`--trim-data-zeros`).

**Verify**: `make build && make test` → exits 0.

### Step 4: Widen `verify_shake.odin` and `dts.odin` for Wasm 3.0

1. In `src/wasm/verify_shake.odin`:
   - Replace `t.has_init` rejection (line 139) with verification of `t.reftype` (through `pair_valtype`), limits equality, and `pair_const_expr(v, ta.init_expr, tb.init_expr)`.
   - Replace single `memory_raw` check (line 141) with per-memory verification over `a.memories` and `b.memories`, and extend `memory_image(m, mem_idx)` to verify every memory index `0 ..< total_memories` independently (supporting `i64.const` offsets for Memory64).
   - Update `same_type` / `pair_type` to compare full `Sub_Type` structure + owning `Rec_Group` shape and positional `rec_member` index (rejecting if two distinct `rec` groups were merged or a `rec` group member was dropped).
2. In `src/wasm/dts.odin`:
   - Map `0x63`/`0x64` and abstract GC reference types (`0x6E`..`0x73`) to valid TypeScript types (`unknown` / `Function | null`) so `wasmshake dts` succeeds on WasmGC binaries.

**Verify**: `make build && make test && make test-proposals` → exit 0.

### Step 5: Add live Node 24 V8 end-to-end Wasm 3.0 tests

In `scripts/verify_proposals_live.mjs`, add live V8 `WebAssembly.validate` + instantiation + runtime result parity tests for:
1. **WasmGC `rec` group nominal identity**: two byte-identical `struct (field i32)` types in *separate* `rec` groups + a 2-member mutually-recursive `rec` group (`struct A { ref B }`, `struct B { ref A }`), testing `struct.new`, `struct.get`, `ref.test`, `ref.cast`, `br_on_cast`, `array.new_fixed`, `array.copy`, plus a dead `rec` group that gets pruned. Assert `ref.test` distinguishes the two identical structs before AND after `shake` + `verify-shake`!
2. **Multi-Memory (`mem 0` + `mem 1`)**: active data segments on memory 1 (`flags = 2`), `i32.load` with `align | 0x40` memarg, `memory.copy 1 0`.
3. **Memory64**: memory with `flags = 0x04`, `i64.const` active data offset with zero-run splitting (`--trim-data-zeros`), `i64.const` load address.
4. **Table `init_expr` + typed funcref (`0x63`/`0x64`)**: `0x40 0x00 (ref $f) limits (ref.func $init)`, `call_ref`, and a typed-funcref local variable whose type index shifts after dead type pruning!

**Verify**: `make build && make test && make test-proposals && node scripts/fuzz_wasmshake.mjs && node scripts/mutate_verify.mjs` → all exit 0.

## Test plan

Model Odin tests after existing proposal tests in `tests/wasmshake_test.odin`:
1. `test_wasmgc_rec_group_no_cross_merge`: two identical structs in distinct `rec` groups stay distinct types after `shake`; a dead `rec` group is pruned; `verify_shake` accepts the shaken output and rejects a manually cross-merged version.
2. `test_wasmgc_0xfb_opcodes_and_remapping`: exercises `struct.new/get/set`, `array.new_fixed/new_data/new_elem/copy`, `ref.test/cast`, `br_on_cast` with shifted `typeidx`, `dataidx`, `elemidx`.
3. `test_typed_funcref_local_and_table_init_remap`: dead type 0 removed → `(ref $t1)` in local decls, global valtype, and `table.init_expr` remaps `1 -> 0` cleanly and passes `verify_shake`.
4. `test_multi_memory_shake_and_verify`: 2 memories with active data on mem 1 + `memory.copy 1 0`; passes `shake` and `verify_shake`.
5. `test_memory64_active_data_trim_and_verify`: memory64 active data segment with `i64.const` offset and zero run `>= 16B`; `--trim-data-zeros` splits cleanly with `i64.const` offsets and passes `verify_shake`.

Verification: `make test && make test-proposals` → all pass, including 5 new Odin tests and 4 new live V8 proposal suites.

## Done criteria

- [ ] `make build` exits 0 with zero `-vet` warnings
- [ ] `make test` exits 0 with all 5 new Wasm 3.0 unit tests passing
- [ ] `make test-proposals` exits 0 with live V8 validation + execution parity for WasmGC, Multi-Memory, Memory64, and `tbl.init_expr` + typed funcrefs
- [ ] `node scripts/fuzz_wasmshake.mjs` and `node scripts/mutate_verify.mjs` exit 0
- [ ] `grep -rn "table initialiser expressions are not supported" src/` returns no matches
- [ ] No files outside the in-scope list are modified (`git status`)
- [ ] `plans/README.md` status row for Plan 002 updated

## STOP conditions

Stop and report back (do not improvise) if:
- Any excerpt in "Current state" does not match the live code.
- Node 24 V8 rejects any Wasm 3.0 binary encoding you generated due to spec opcode/binary-format ambiguity — check the exact Wasm 3.0 spec binary encoding rather than guessing.
- Replacing `m.memory_raw` breaks >3 out-of-scope files (e.g., `fuse.odin`, `defrag.odin`, `split.odin`, `instrument.odin`) — stop and report the exact list of callers so scope can be widened cleanly (or keep a compatibility slice/helper inside `module.odin` if only 1–2 lines differ, otherwise STOP).
- Any step's verification fails twice after a reasonable fix attempt.

## Maintenance notes

- **Future interactions**: Once `memories[]` is populated, follow-up plans can enable multi-memory dead-memory pruning (`mem_map` compaction) and `data_guard.odin` Memory64 support.
- **PR scrutiny**: Double-check `br_on_cast` (`0xFB 0x18`/`0x19`) immediate order per the final WasmGC spec (`cast_flags: byte`, `labelidx: u32`, `rt1: heaptype`, `rt2: heaptype`) and verify `rec` group remapping preserves internal forward/backward positional indices inside multi-member groups.
- **Explicitly deferred**: Full Component Model (`component.odin`) type/resource shaking and WasmGC struct-field pruning (field pruning changes struct identity and requires whole-program cast analysis).
