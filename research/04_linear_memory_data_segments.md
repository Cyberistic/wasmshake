# Data Liveness and Rodata Stripping in `wasmshake`

## 1. Linear-memory layout and pointer rigidity

LLVM emits static objects as active data segments: `.rodata` (strings, jump tables, type metadata), `.data` (initialized pointers and mutable globals), and `.bss` (logically zero-filled; often not emitted as bytes). `wasm-ld` places these at fixed linear-memory addresses, then the shadow stack and heap; exact order varies with `--stack-first`, and boundaries are exposed through symbols such as `__data_end` and `__heap_base`. Stack and heap pointers are dynamic. Static pointers are not: they are absolute `i32` addresses baked into code as `0x41 <s32>` (`i32.const`) and into initialized data words.

The final `.wasm` contains no relocation table describing those addresses. A pointer can be an immediate feeding a load/store, a parameter to a call, an `i32.add` base, a word inside another active segment, an Odin string header `{ptr, len}`, a vtable entry, or a frame in a table. Therefore **deleting bytes from an active segment shifts every later address in that segment**, and deleting a segment shifts later segments only if the linker/rewriter also moved them. Rewriting one requires finding and rewriting all absolute and derived pointers, plus data words whose type is unknowable at binary level. Treat this as a whole-program points-to problem, not a byte-removal pass. In a minimal rewriter: never shift offsets or change memory minimum, stack pointer initialization, or `__heap_base`.

## 2. Segment encoding and validation invariants

Section **11** (`Data`) payload is `vec(data)`. Segment encoding:

```text
flags:u32
flags 0: offset_expr, vec(byte)                 // active, memory 0
flags 1: vec(byte)                              // passive
flags 2: memidx:u32, offset_expr, vec(byte)     // active, explicit memory
```

For wasm32 the offset expression is `0x41 i32.const:s32 0x0b end`; `i32.const` uses signed LEB128 (`s32`), not `s33` (`s33` is block-type encoding). Memory64 uses `0x42 i64.const:s64`. Counts, lengths, memory indices, and data indices are unsigned LEB128 (`u32`); emit minimal encodings and accept padded input within the spec length limit.

Section **12** (`DataCount`) payload is a single `u32`. Ordering is fixed by role, not section ID: `1 Type, 2 Import, 3 Function, 4 Table, 5 Memory, 6 Global, 7 Export, 8 Start, 9 Element, 12 DataCount, 10 Code, 11 Data`; custom section **0** may appear anywhere. DataCount must precede Code because code may reference data segments before Section 11 is decoded. If present, its count must equal Section 11’s segment count. If code contains any data index (`memory.init`, `data.drop`), DataCount is required; omitting it makes that code invalid.

## 3. Safe pruning

- **Custom sections:** safe to drop (`name`, producers, debug info), but retain them offline as symbol/address hints before deletion.
- **Active trailing-zero suffix:** omitting trailing zero bytes preserves memory contents only because linear memory is zero-initialized, provided no overlapping earlier zero-writing segment would be exposed and no later semantic step changes memory-size checks/address layout. Zero-fill is observable if segments overlap and an earlier segment wrote nonzero bytes there. Keep offsets, memory limits, and heap symbols unchanged.
- **Passive segments:** trimming any referenced payload is unsafe. `memory.init` copies a dynamic range and traps when the source range exceeds the segment; shortening a segment can turn a trapping copy into a successful one. If a passive segment has no `memory.init` but is named by `data.drop`, its payload is never read: replace it with a zero-length payload and keep its index. If it has neither reference, delete the segment and renumber.
- **Renumbering:** deleting any segment shifts every later index, including active and passive segments. Rewrite all `memory.init` (`0xFC 0x08 dataidx:u32 memidx:u32`) and `data.drop` (`0xFC 0x09 dataidx:u32`) immediates, and update or remove DataCount consistently. Active segments still occupy indices and may appear in drop/init instructions, even though instantiation drops them after copying.
- **Do not trim active segments that are all zeros unless you know no overlapping segment writes there**; “unreferenced” is not provable without pointer analysis, and exported/imported memory makes writes host-visible after instantiation.

Scan code with an instruction-aware decoder over function bodies (locals, nested blocks, immediates), never byte search; data bytes can coincidentally contain `0xFC 0x08` or `0x41`.

## 4. Odin RTTI and string literals

Odin string literals become `.rodata` byte arrays referenced by `{ptr, len}` values; strings are not inherently NUL-terminated, literals may be deduplicated, and slices can point into the middle of another literal. Liveness is therefore per address range, and multiple owners can share one address.

`type_info_data` and related metadata contain kind tags, sizes, alignments, offsets, names, and absolute pointers to further metadata and strings. They are reached from code immediates, interface values, `any`, vtable-like tables, and other type-info records. At binary level a metadata word may be a size or a pointer; no type map survives to distinguish them. `i32.const` analysis alone misses pointers stored in data, and data-word scanning cannot tell pointers from integers. Removing one reference does not free shared rodata.

Use linker-level GC for real rodata/RTTI dead-stripping: compile with function/data sections, let `wasm-ld --gc-sections` use relocations and symbol roots, and inspect the map. Post-link binary pruning should only trim proven-dead passive payloads and trailing zeros, unless you implement conservative whole-program pointer analysis with all exported functions, start code, tables, and type metadata as roots.

## 5. Minimal rewriter algorithm

1. Decode sections strictly; verify order and reject malformed counts/LEBs.
2. Parse data segments, recording `(flags, memidx, offset, payload)`.
3. Scan all code for `memory.init`/`data.drop`; build referenced data-index set.
4. Drop unreferenced passive payloads; optionally trim active trailing zeros under the non-overlap rule. Never move offsets.
5. If indices change, remap data immediates and DataCount; recompute section sizes and re-emit DataCount before Code.
6. Preserve memory limits, globals, exports, and offsets. Assert final DataCount equals segment count and all data indices remain in range.

Expected yield: modest active-zero trimming plus passive/section cleanup. Deep `.rodata` and RTTI stripping is a linker/symbol/relocation job, not safely a binary-only one.
