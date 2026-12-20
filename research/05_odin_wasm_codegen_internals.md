# wasmshake: Odin wasm codegen and size

## 1. Pipeline
`odin build -target:js_wasm32|wasi_wasm32` lowers Odin → LLVM IR → wasm32 relocatable objects/archives → `wasm-ld --gc-sections`. wasm-ld GC is section-granular, not semantic: roots are exports, start/entry, `__wasm_call_ctors`, undefined symbols, and relocations from live code into tables/functions. It cannot infer that a table slot is never called. `js_wasm32` links `env` JS imports/exports; `wasi_wasm32` links `wasi_snapshot_preview1` and normally roots `_start` unless `-no-entry-point` is used. One exported wrapper retains its whole reachable graph.

## 2. Odin bloat drivers
- **`context`**: procedures using context receive a hidden context pointer. `context.allocator`/`temp_allocator` contain `{procedure, data}`; alloc/free/resize execute through `call_indirect` (`0x11`). Default `Allocator_Proc`/`Logger_Proc` implementations are address-taken (`ref.func` `0xD2`) and placed in the table, so they survive even when never dynamically invoked. Default temp allocator initialization can also retain memory-growth and runtime paths.
- **`type_info_data`/RTTI**: globals in data/rodata holding type names, package paths, field layouts, and signatures. Retained by `any`, `typeid`, `reflect`, `fmt`’s `%v`, and runtime type assertions. `-no-rtti` removes it but breaks consumers that need dynamic type information.
- **`core:fmt`/`any`**: pulls formatter, decimal/float, Unicode, and type-info code plus format strings. Even one dynamic `fmt.println` keeps a large cone.
- **Checks/panics**: each array/slice index check, type assert, assert, and explicit `panic` retains compare/branch code plus a panic call, message, and source path/line strings. `-o:size` does not delete these.
- **`@(export)`/`@(init)`**: every export is a root. `@(init)` is retained when `__wasm_call_ctors`/start reaches it; `-no-entry-point` suppresses entry synthesis, but ctors can still be rooted by start/exported wrappers.

## 3. Flags
- `-o:size`: LLVM `-Os`-style size optimization; no semantic dead-code, check, or RTTI removal.
- `-disable-assert`: removes explicit `assert` only; bounds/type checks and panics remain.
- `-no-bounds-check`: removes bounds checks and their branches/panic strings; OOB becomes unsafe/UB.
- `-no-type-assert`: removes runtime type-assert checks/failure paths; a bad cast is unsafe.
- `-no-rtti`: omits `type_info_data`; incompatible with code requiring runtime type info (`fmt` of `any`, `reflect`, `type_info_of`).
- `-no-entry-point`: suppresses Odin entry/start generation; use for host-invoked `@(export)` libraries, dropping startup and anything only it reaches.

## 4. `call_indirect` closure and minimal rewriter
Binary facts: section IDs are type 1, import 2, function 3, table 4, memory 5, global 6, export 7, start 8, element 9, code 10, data 11, data count 12, tag 13; data count (12) precedes code (10). Indices, counts, and section/body sizes are uleb128. Blocktype is s33 (≤5 bytes: `0x40` empty, valtypes such as `0x7F` i32, or nonnegative typeidx). u32/s32/s33 take ≤5 bytes. Function bodies are locals vector + expression ending `0x0B`.

Call edges: `call` `0x10` (funcidx), `call_indirect` `0x11` (typeidx, tableidx), plus `return_call` `0x12`/`return_call_indirect` `0x13` when present. Element flags 0–7 distinguish active/passive/declarative and funcidx/expression encodings. Active entries populate tables; declarative (3/7) only declare functions for `ref.func`; passive (1/5) feed `table.init` (`0xFC 12`). Tables mutate via `table.set` `0x26` and bulk ops `0xFC 12,14,15,17` (`table.init`, `table.copy`, `table.grow`, `table.fill`). Exported/imported tables are externally observable/mutable. Runtime `call_indirect` matches structural function types, not merely type indices—canonicalize signatures.

Algorithm:
1. Decode sections and expressions with an immediate-aware opcode walker. Build direct edges from `call`, `return_call`, plus `ref.func` and table-initializer sets.
2. Compute indirect closure to a fixpoint: for every live `call_indirect` of signature S, every obtainable function of signature S is a target. Conservatively include all address-taken functions of S if a table is exported, imported, or mutated; otherwise only functions actually placed in the relevant table. Add caller→target edges and repeat as code/refs become live.
3. Roots: explicit export allowlist, `start`, reachable ctors/init, and imports. Keep imports by default—removing them changes the JS/WASI interface. Declarative element entries are not roots unless a live `ref.func` or table operation needs them.
4. Sweep unreachable defined functions. Drop passive data/element segments only if no `memory.init`/`data.drop`/`table.init`/`elem.drop` uses them. Rewrite funcidx/typeidx/tableidx/globalidx/data/elem indices in exports, start, elements, globals, and code. Replace removed table slots with `ref.null` (`0xD0` func form) and retain table size unless the table is provably unobservable. Strip `name`/debug custom sections or remap indices. Recompute section sizes, body sizes, and data count.

Footguns: never byte-scan for `0x0B` (`end`) without decoding immediates—`br_table` vectors, memarg align/offset, `0xFC`/`0xFD`/`0xFE` subopcodes, blocktype s33, locals. Reject overlong/malformed LEB. Validate output and differentially execute exported procs.

**Recommendation:** ship first as a closed-world, function-only shaker that preserves imports, tables, data, and full `ref.func`/indirect closure; add table/data GC only after the closure is proven.
