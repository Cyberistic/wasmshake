# wasmshake: reachability, passes, and a pure-Odin byte shaker

## 1. Cross-language reachability (`wasm-metadce`)

`wasm-metadce` is a **graph-driven module DCE**, not a JavaScript analyzer. JS→Wasm edges must be supplied; the tool cannot infer callbacks, `eval`, event listeners, or dynamic imports.

Model a directed **“live source needs target”** graph:

- **Roots:** true program entrypoints—top-level JS, event handlers, module initializers—plus the Wasm **start** function (section `8`); it executes at instantiation. An exported Wasm function is only a root when live JS reaches that export. Exporting alone is not reachability.
- **Imports:** from a live Wasm caller → the imported JS/function node. An unused import is not a root.
- **Exports:** from a live JS node → the exported Wasm function. Wasm can call back into JS, then back into another Wasm export: this cycle becomes live only if a root enters it.
- **Internal nodes:** Wasm functions; also track tables, globals, and function references, since JS can obtain functions through exported tables/globals, and `call_indirect`/`table.get` makes entries dynamically reachable.

Run a worklist fixed point: mark roots; when node `n` is marked, mark every successor; repeat until no additions. For cyclic graphs, plain DFS with a visited set is sufficient once all roots are seeded; SCCs are only needed for reporting or ordering.

**Soundness rule:** removed nodes must have no incoming edge from a live node, and live nodes must retain every referenced index after renumbering. Removing an unreferenced cycle is correct; removing a cycle reached from JS is not.

## 2. Relevant `wasm-opt` passes

| Pass | Scope and consequence |
|---|---|
| `--dce` | Function-local unreachable/dead code removal; not cross-function liveness. |
| `--vacuum` | Removes trivial no-ops, redundant drops/sets, empty blocks and similar local residue. |
| `--dae` | Dead-argument elimination: changes signatures, call sites, local numbering and type entries. Not byte-local. |
| `--remove-unused-module-elements` | Whole-module reference closure over funcs, globals, tables, tags, segments and their exports. Closest analogue to `wasmshake`. |
| `--remove-unused-types` | Drops unreferenced types and GC recursion groups; remaps every `typeidx` in imports, functions, `call_indirect`, block types and tags. |
| `--table-packing` | Compacts/reassigns table and element layouts; changes indices visible to `call_indirect`, `table.get/set`, exports and `ref.func`. |
| `--strip-debug` | Removes debug/name/producer custom sections. Never treat all custom sections as junk: `linking`, `reloc.*`, `dylink.*`, `target_features` can be semantically/toolchain-significant. |

## 3. What a lightweight pure-Odin shaker can capture

Without lifting Wasm to an IR, implement **function-level whole-module shaking with precise reference rewriting**:

1. Parse header (`00 61 73 6D 01 00 00 00`) and section framing. Reject relocatable/linking objects; otherwise reject unknown opcodes rather than guessing lengths.
2. Decode enough instruction immediates to scan every code body for direct references: `call`, `ref.func`, `global.get`, and element/global const expressions.
3. Build roots: start function, selected exported functions, plus conservative escapes—functions in active element segments, functions in segments installable into live tables, and `ref.func` targets in live globals. Any exported or indirectly used table should make its reachable element entries roots.
4. Fixed-point traversal through direct calls. Treat `call_indirect` as dynamic: it cannot identify a target but should retain all functions that can populate the dispatched table.
5. Remove unreferenced defined functions from both function section `3` and code section `10`, and from exports/elements if safe. Recompute every section size and count as unsigned LEB128.
6. Remap function indices across **imports first, then defined functions**: import section `2`, export descriptors (`0x00`=func), start `8`, element segments `9`, global init expressions, and every `call`/`return_call`/`ref.func` immediate.

Do **not** attempt DAE, local-variable DCE, signature optimization, or table packing in v1. Keep imports, types, globals, memories and passive data; removal of those requires additional index-space rewrites.

## 4. Binary-decoder footguns

- **Section order is not numeric order:** type `1`, import `2`, function `3`, table `4`, memory `5`, tag `13`, global `6`, export `7`, start `8`, element `9`, **data count `12`, code `10`, data `11`**. Custom section `0` may appear anywhere. Never sort sections by ID.
- **LEB128:** `u32`/`s32`/`s33` up to 5 bytes; `s64` up to 10. Block types (`0x02` block, `0x03` loop, `0x04` if) are **signed s33**: `0x40` is empty, `0x7F/7E/7D/7C` are numeric value types, `0x7B` v128, `0x70` funcref, `0x6F` externref; non-negative values are type indices.
- **Opcodes:** `call 0x10 funcidx`; `call_indirect 0x11 typeidx tableidx`; `return_call 0x12`; `return_call_indirect 0x13`; `call_ref 0x14 typeidx`; `ref.func 0xD2 funcidx`; `global.get 0x23 globalidx`; `i32.const 0x41 s32`; `i64.const 0x42 s64`; `f32.const 0x43` + 4 bytes; `f64.const 0x44` + 8 bytes; `br_table 0x0E` + vec(labelidx) + default; `select t* 0x1C` + vec(valtype).
- **Prefixes:** `0xFC` bulk/table ops have variable immediates—e.g. `memory.init 0xFC 0x08 dataidx memidx`, `data.drop 0xFC 0x09 dataidx`, `memory.copy 0xFC 0x0A dst src`, `table.init 0xFC 0x0C elemidx tableidx`, `elem.drop 0xFC 0x0D`, `table.copy 0xFC 0x0E dst src`. `0xFD` SIMD and `0xFE` atomics use decoded subopcodes; memarg width depends on memory64/multi-memory. Assume nothing is “reserved zero”.
- **Segments:** element flags `0..7` change payload shape; data flags `0..2` distinguish active/passive/explicit-memory. Active segment initialization is observable and can trap on out-of-bounds; never delete an active data/element segment merely because its contents look unreferenced. Data count `12` must agree with data segments and is required when code indexes data.
- **Metadata:** stripping the `name` section is safe for execution but makes indices undebuggable; stale names after renumbering are misleading. Rebuild or remove it deliberately.
- **Do not preserve dead exports as roots by accident, and do not drop start:** section `8` is a single function index and must be remapped like an internal root.
