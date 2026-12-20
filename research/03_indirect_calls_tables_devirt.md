# `wasmshake`: `call_indirect`, `elem`, and Safe Function Pruning

## 1. Never shift `funcref`/table indices

Odin compiles `proc` values and indirect dispatch to plain `i32` table indices used with `call_indirect` (`0x11 typeidx tableidx`). Those indices are also materialized as untyped `i32`s in data segments, globals (`i32.const`), linear-memory structs (`Allocator_Proc`), and Odin vtables/typeinfo. A stale index either traps (type mismatch) or, worse, silently calls another function of the same signature. `i32` values are statically indistinguishable from ordinary integers, so remapping table slots globally is not decidable. Preserve **table indices**, **function indices**, **type indices**, and **elem indices**; rewrite only structured references you parse or bodies you can hollow.

## 2. Zero-index-shift pruning strategies

### (a) Shared `unreachable` trap stub in dead slots (preferred)
Keep the table size and every slot index unchanged. For dead entries, either:

- Replace elem entry `funcidx` with one appended stub function, or
- Better: hollow each dead function in place.

**Hollowing in place** keeps every structured reference valid, including those in unreachable code still type-checked module-wide: rewrite the dead function body to `00 00 0B` (0 locals, `unreachable` `0x00`, `end` `0x0B`); body size = `3`. Preserve its func/type entry. Calls/table dispatch reach it and trap; distinct pointers remain distinct. Imported functions cannot be hollowed.

If using a shared stub: append `typeidx` for `()->()`, append to func section, append body `03 00 00 0B` to code section (preserving section order; section 1 type, 3 func, 10 code; datacount 12 precedes code 10). Stub traps on type mismatch or at `unreachable`.

### (b) Sparse active segments with holes (risky; use narrowly)
Splitting an active segment replaces one segment with multiple active segments at `offset+delta`, leaving dead entries unwritten (null if table was zero-initialized and no overlap). Footguns:

- Active segments run in order; overlaps are last-writer-wins.
- Original segment bounds-check traps as a whole. Omitting a dead tail that originally exceeded table size can turn a failed instantiation into a success.
- Offset expr is a constant expr, usually `i32.const` (**s32** signed LEB128), but may be `global.get` of an imported immutable global; splitting then needs synthesized const arithmetic.
- Only split when the table is defined locally, limits known, offset is `i32.const`, the whole original segment is provably in bounds, and no segment overlaps. In-place replacement keeps order/bounds semantics for free.

### (c) Signature-filtered reachability
Roots: exported funcs, start func, `ref.func` in global initializers, and all funcs placed into *open* tables. A table is **open** if imported/exported (host or another module may `call_indirect` with unknown signatures), or if reachable code performs `table.get`, unknown `table.set`, `table.grow`, or `table.copy`/`table.fill` with escaping refs. Closed-table entries are signature-filterable.

Worklist over live funcs. While scanning a live body (conservatively all instructions, including after `br`/`unreachable`), note:

- `call_indirect`/`return_call_indirect` (`0x11`/`0x13`, `typeidx tableidx`): record signature per table; mark matching entries live.
- `ref.func` (`0xD2 funcidx`): mark func live (also needs declaration).
- `table.init` (`0xFC 0x0C elemidx tableidx`), `table.copy` (`0xFC 0x0E`), `table.set` (`0x26`): propagate entry signatures into target table; unknown ref source opens the table.
- `elem.drop` (`0xFC 0x0D elemidx`): no reachability; idempotent.
- Tail calls `return_call` (`0x12 funcidx`), `call_ref` (`0x14`), SIMD `0xFD`, misc `0xFC`: decode immediates fully; never scan raw bytes.

Match signatures **structurally** (`0x60` functype params/results), not by `typeidx` identity: runtime `call_indirect` checks type equality, so duplicate type entries are equivalent. Iterate to fixed point: newly live funcs introduce new `call_indirect` signatures and targets.

### (d) Elem flags `0..7` and lifecycle edges

Flags are `u32` LEB128. Flags `0–3` carry `vec(funcidx)` (elemkind `0x00` = funcref; omitted in flag 0). Flags `4–7` carry `vec(expr)` + reftype (`0x70` funcref, `0x6F` externref).

- `0`: active table 0, offset expr, funcidx vec.
- `1`: passive, elemkind, funcidx vec.
- `2`: active `tableidx`, offset, elemkind, funcidx vec.
- `3`: declarative, elemkind, funcidx vec — declares funcs for `ref.func` validation; **not roots**.
- `4`: active table 0, offset, expr vec (implicit funcref).
- `5`: passive, reftype, expr vec.
- `6`: active tableidx, offset, reftype, expr vec.
- `7`: declarative, reftype, expr vec.

Key rules: `ref.func x` validates only if `x` occurs in **some** elem segment (any mode). Blanking/removing segments while retaining `ref.func` requires a declarative segment covering declarations. Active segments are implicitly dropped after instantiation; `table.init` with nonzero length on them traps. Dropped passive segments behave as length 0: `table.init` with `n=0,s=0` succeeds, otherwise traps. Removing a segment renumbers later `elemidx` immediates; blank to a zero-length passive segment (`01 00 00`) to preserve index when unreferenced, or `00 41 00 0B 00` for an empty active no-op. `table.init` binary order is `elemidx, tableidx`; WAT order is table then elem.

## 3. Minimal pure-Odin rewriter plan

1. Parse sections; keep all indices stable; preserve raw bytes for untouched sections.
2. Map func→type across imports then defined funcs; canonicalize functypes structurally.
3. Track tables: imported/exported ⇒ open; defined limits otherwise.
4. Compute live set (roots + fixed point). Decode every instruction with exact immediates (memarg alignment/offset u32, `br_table`, `select` types, `0xFC`/`0xFD`).
5. Hollow non-live, non-imported funcs to `unreachable`; recompute body size, code payload size, section size as **u32 LEB128** bottom-up. Do not touch type/func/table/elem/export/global sections or custom/name sections (names become stale but remain valid custom data).
6. Trap-stub replacement or segment rewriting is optional; avoid reindexing unless you rewrite every reference in all code, including unreachable instructions and `s33` blocktypes.
