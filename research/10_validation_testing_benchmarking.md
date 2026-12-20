# Validating Rewritten `.wasm`

## 1. Layered verification (cheapest → strongest)

- **Structural round-trip.** Parse → emit → reparse and compare a canonical structural hash (section ids, ids/indices, immediates, instruction bytes), never raw bytes: LEB widths and custom-section order may legitimately change. Require `shake(shake(m)) ≡ shake(m)` (idempotence). Also compare against input: only expected deltas.
- **Spec validation.** V8 is the production truth; run `WebAssembly.Module.bytes` in a host harness. In pure Odin, expose `wasmshake check` and optional CI hooks to Node/V8 plus `wasm-tools validate --features=...` as a second engine. Validate the *original* first; a pre-existing invalid module must be reported, not "fixed". Pin feature flags to the target engine — validating with all features on can accept `0xFC`/`0xFD` code V8 rejects.
- **Live differential execution.** Instantiate original and shaken in fresh realms with identical import stubs and identical initial memory/table/globals. For each retained export, invoke with seeded typed inputs; reset state per trial (share nothing mutable). Compare:
  - returns **bitwise** (`-0.0` vs `+0.0`; NaN payloads — canonicalize only when comparing across engines, not same-engine);
  - traps by **class** (unreachable, OOB memory/table, div-by-zero, integer overflow, indirect-call mismatch, null/uninitialized, stack exhaustion), never by message;
  - post-state: full memory bytes, table entries, mutable globals, and ordered trace of imported calls.
  - Start function runs during instantiation — capture its memory/global side effects.
  Keep stubs total and deterministic; avoid host `Date`/randomness. Differential fuzz: mutation seeds over exported arities plus valid corpus modules.

## 2. Subtle invariants to test

- **`call_indirect` (0x11 `typeidx` `tableidx`).** Pre-reference-types the table byte is reserved `0x00`; with reference types it is a `uleb` table index. Trap taxonomy: OOB table index → *undefined element*; null slot → *uninitialized element*; signature mismatch → *indirect call type mismatch*. Never leave a removed function's index pointing at another retained function. Two valid strategies: (a) zero the slot (null) so calls trap with the same trap class, or (b) install a generated trapping stub with the **original signature** — stubs are observable in instantiation size and `table.get`/reference equality, so test both. Element segments (flags `0..7`: active/passive/declarative, funcidx vs expr forms) and `table.init`/`elem.drop` (`0xFC 12` / `0xFC 13`) all carry function or segment indices that must be remapped. Keep declarative element segments covering retained `ref.func` (`0xD2`) targets, or validation fails.
- **`s33` blocktype (`block` 0x02, `loop` 0x03, `if` 0x04).** Blocktype is `0x40` | valtype (`0x7F` i32, `0x7E` i64, `0x7D` f32, `0x7C` f64, `0x7B` v128, `0x70` funcref, `0x6F` externref) | **signed** 33-bit typeidx. Typeidx 127 encodes as `0xFF 0x00`, not unsigned `0xFF 0x7F` — the latter decodes to `-1`/i32 valtype. Type-index remapping/dedup must rewrite blocktypes; type indices ≥64 need two bytes. Never renumber inside GC recursion groups.
- **`br_table` (0x0E).** `vec(labelidx)` + default `labelidx`; counts are `uleb`. If block structure or label depths change, every entry plus default must be rewritten. Preserve vector length exactly; trust no scan-based rewriting.
- **Index spaces.** `funcidx`, `typeidx`, `tableidx`, `memidx`, `globalidx`, `tagidx`, `elemidx`, `dataidx` each have independent import-first numbering. Deleting one import shifts every defined index in that space. Remap everywhere: import descriptors, function-section typeidx, exports, start, element funcidx/exprs, const-expr `global.get` (0x23), `call` (0x10), `ref.func` (0xD2), `call_indirect` type/table, `table.init`/`table.copy`/`table.grow`/`table.size`/`table.fill` (`0xFC 12–17`), `memory.init`/`copy`/`fill` (`0xFC 8,10,11`), `data.drop` (0xFC 9), data-segment offset exprs. Imports remain a prefix; never reorder a definition before an import.
- **Section 12 DataCount.** Numeric id 12 sits *between* Element (9) and Code (10) in section order. It must equal the Data section (11) segment count and is mandatory when code uses `memory.init`/`data.drop`. Dropping unused data segments without updating it breaks validation.
- **`0xFC`/`0xFD` prefixes.** Both take a `uleb` subopcode; decode prefix + subopcode as one instruction and skip immediates per subopcode. `0xFC`: 0–7 saturating truncations, 8–17 bulk/table ops. `0xFD`: SIMD (`v128.const`, `i8x16.shuffle` has 16 literal lane bytes, load/store-lane have `memarg` + lane index). Never byte-scan for opcodes — immediates can contain arbitrary bytes. Overlong LEB or unknown subopcodes are invalid even in unreachable code: validation still decodes the whole body (polymorphic stack after `unreachable` 0x00).
- **Const-expr / limits flags.** Preserve memory/table limits flag bytes (`0x00/0x01`, shared `0x03`, memory64 `0x04/0x05`); preserve extended-const opcodes in globals/data offsets.

## 3. Benchmarks

- **Size:** per-module table and aggregate: raw, `gzip -9 -n` (deterministic), brotli `-q 11` (pin CLI version), plus section breakdown (type, import, func, table, element, code, data, datacount, custom). Report custom-section bytes separately (`name`, `.debug_*`, `producers` dominate untouched builds). Compare to `wasm-opt -Oz` baseline and report percent removed. Shake with debug stripped and unstripped.
- **Runtime:** separate `WebAssembly.compile` time from `WebAssembly.instantiate` time; cold (fresh process/isolate) vs warm; median + p95 over fresh runs. Re-run exported hot paths original vs shaken to detect regressions from stubbed slots or lost inlining. Count nulled/stubbed table slots and emitted stub bytes.
- **`wasmshake` latency:** wall time per module and MB/s, peak RSS (`/usr/bin/time -l`), fresh process per measurement plus batched invocation to separate startup from transform cost. Record corpus commit/hash, flags, tool versions; assert output determinism via hash.

## 4. High-value Odin unit tests

1. **LEB codecs:** table-driven `s32/s33/s64/u32/u64`: boundaries `-65..-63, -1, 0, 63, 64, 127, 128, 2^32-1`; reject truncated, overlong, fifth-byte overflow; `s33` encode 127 → `FF 00`; decode `FF 7F` as `-1`.
2. **Parser:** minimal valid module; out-of-order sections; duplicate section; bad order of section 12; custom sections interleaved; function/code count mismatch; truncated section; trailing bytes; section size beyond EOF.
3. **Round-trip corpus:** real Odin `.wasm` outputs: parse→emit→parse structural equality, V8 validates both, shake idempotent.
4. **Remap properties:** seeded PRNG index maps; retention set closed under imports used by retained code; every emitted index in new range and inverse-maps correctly; removing first import retains defined-function call edges.
5. **Blocktype ≥64:** module with >64 types and empty block of typeidx 127 and a multi-value block; dedupe types then verify bytes and execution.
6. **Traps:** `i32.div_s(INT_MIN, -1)` traps; `i32.rem_s(INT_MIN, -1) == 0` (no trap); `trunc_sat` never traps; OOB load; `call_indirect` null vs wrong signature; table.grow/fill.
7. **`br_table`:** default-only, duplicate targets, deep labels; compare behavior with original.
8. **`0xFC`/`0xFD`:** `memory.copy` overlap, `memory.fill`, `memory.init`+`data.drop`; `v128.const`, `i8x16.shuffle`, load-lane; verify decoder consumes exact immediates and rejects bad subopcodes.
9. **Differential harness self-tests:** stub imports that mutate memory and log calls; ensure trap classes and traces match and state divergence fails loudly.
