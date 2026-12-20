# Minimal zero-dep Wasm rewriter in Odin

## 1. Container and section order

Use checked byte slices and growable `[dynamic]u8`; never trust lengths. Section format: `id:u8, size:u32(LEB), payload[size]`.

- `0 Custom`: anywhere, repeatable.
- Non-custom sections: each at most once, in exact order: `1 Type, 2 Import, 3 Function, 4 Table, 5 Memory, [13 Tag], 6 Global, 7 Export, 8 Start, 9 Element, 12 DataCount, 10 Code, 11 Data`.
- DataCount (`12`) sits **before** Code (`10`). Optional EH Tag (`13`) sits between Memory and Global.
- Preserve unmodified sections as raw slices; recompute length prefixes for rewritten sections.

## 2. Bytecode scanner and immediate decoder

You do not need full validation, but you need an **exhaustive instruction skipper**: one missed immediate corrupts everything after it. Implement checked `readULEB32/64`, `readSLEB32/33/64`; accept padded encodings, reject overflow/overlong. Max bytes: u32/s32/s33 = 5, u64/s64 = 10.

**`blocktype` is `s33`, not `u32`.** Encodings: `0x40` empty, negative valtypes (`0x7F` i32, `0x7E` i64, `0x7D` f32, `0x7C` f64, `0x7B` v128, `0x70` funcref, `0x6F` externref), non-negative typeidx. Typeidx `64` is signed LEB `C0 00`; `40` means empty. Re-encode positive typeidx as signed LEB.

| Opcode(s) | Immediates |
|---|---|
| `0x02/03/04` block/loop/if | `blocktype:s33` |
| `0x0B` end | none |
| `0x0C/0D` br/br_if | `labelidx:u32` |
| `0x0E` br_table | `vec(u32)`, default `u32` |
| `0x10/12` call/return_call | `funcidx:u32` |
| `0x11/13` call_indirect/return_call_indirect | `typeidx:u32`, `tableidx:u32` |
| `0x14/15` call_ref/return_call_ref | `typeidx:u32` |
| `0x1C` typed select | `vec(valtype)` |
| `0x20–0x22` local.get/set/tee | `u32` |
| `0x23–0x24` global.get/set | `u32` |
| `0x25–0x26` table.get/set | `tableidx:u32` |
| `0x28–0x3E` loads/stores | `memarg` |
| `0x3F–0x40` memory.size/grow | `memidx:u32` |
| `0x41/42` i32/i64.const | `s32` / `s64` |
| `0x43/44` f32/f64.const | 4 / 8 bytes |
| `0xD0` ref.null | `heaptype:s33` |
| `0xD2` ref.func | `funcidx:u32` |
| `0xD5/0xD6` br_on_null/non_null | `labelidx:u32` |

`0x45–0xC4`, `0xD1`, `0xD3`, `0xD4` have no immediates. `memarg` = `align:u32, offset:u32`, then if `align & 0x40 != 0`, `memidx:u32`; exponent is `align & 0x3F`.

- `0xFC subop:u32`: `0–7` none; `8 memory.init dataidx memidx`; `9 data.drop dataidx`; `10 memory.copy dstmem srcmem`; `11 memory.fill memidx`; `12 table.init elemidx tableidx`; `13 elem.drop elemidx`; `14 table.copy dsttable srctable`; `15–17 tableidx`.
- `0xFD subop:u32` SIMD: `0x00–0x0B` memarg; `0x0C v128.const` 16 bytes; `0x0D shuffle` 16 lane bytes; `0x54–0x5B` memarg + lane byte; `0x5C–0x5D` memarg; others none.
- `0xFE subop:u32` atomics: `0x03 atomic.fence` + reserved `0x00`; all others memarg.
- Unsupported `0xFB` (GC) or `0x06–0x0A` (EH) must fail closed with a typed error.

Scanner: initialize `depth=1` for the implicit function frame. On block/loop/if `depth++`; on end `depth--`; stop when zero; else is neutral. Collect edges and byte spans for `call`, `return_call`, `ref.func`. Also scan element funcidx lists/expressions and global/table const expressions. `call_indirect` adds **no** edge.

## 3. Index spaces and remapping

Each space is independent; imports always precede definitions. Function index = function imports in import order, then defined functions in Function/Code order. Tables, memories, globals, tags follow the same rule.

Minimal sound policy: keep imports, types, tables, memories, globals, elements, and data; compact only defined functions.

1. Roots: exported funcs, start func, every func referenced by elements or const expressions, and imports. Close over scanned code edges.
2. Build `oldToNew`: imported funcs unchanged; defined `old = nFuncImports + p`; keep live entries in order, new index `nFuncImports + newPos`.
3. Drop dead Function entries and matching Code bodies together. Counts must match.
4. Rewrite funcidx in Export (kind `0x00`), Start, Element (all flag forms), const expressions, Code, and Name. Other indices unchanged.
5. Recompute body size (`locals + instructions + final end`), Code section size, and ULEB length prefixes.

If remapping type indices, also rewrite `call_indirect`/`call_ref` typeidx, non-negative `blocktype`, and `ref.null` typeidx. Never prune data without updating DataCount and `memory.init`/`data.drop`; keep element segment count stable unless rewriting `table.init`/`elem.drop`.

Efficient patcher: record replacement spans from the scanner; copy old body bytes and splice canonical ULEB new indices. Only referenced immediates need re-encoding.

## 4. Custom and `name` sections

Custom payload: `name:string`, then raw bytes. `name` payload is subsections `id:u8, size:u32, bytes`.

- `0`: module name string; unchanged.
- `1`: `vec(funcidx, name)`; filter dead and remap funcidx.
- `2`: `vec(funcidx, vec(localidx, name))`; filter/remap outer funcidx; inner localidx unchanged.
- `3` (label names) is also function-keyed; remap or drop. Unknown/function-keyed subsections must not survive unrewritten.

Simplest safe output: strip **all** custom sections, including `name`; the module stays valid. Never preserve `linking`/`reloc.*` verbatim after changing indices.
