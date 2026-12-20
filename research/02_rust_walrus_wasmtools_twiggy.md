# wasmshake: prior art and a minimal binary rewriter

## 1. `walrus` vs streaming `wasmparser` + `wasm-encoder`

`walrus` eagerly parses the whole module into an arena IR with stable IDs. Its GC is a mark phase over roots and instruction operands, then an emit phase that densely renumbers functions, types, globals, tables, memories, elements, and data, rewriting every index immediate and recomputing sizes. Correctness is easier, but memory is O(module), output is re-encoded (custom/name sections need explicit preservation), and byte fidelity is lost.

`wasmparser` + `wasm-encoder` favors streaming: pass 1 scans sections and stores instruction spans; mark; pass 2 emits retained items. Keep instructions as `(opcode, immediates, byte-span)` and copy unchanged bytes. Parse with an immediate table, not heuristics; support prefixes `0xfc` (bulk/table), `0xfd` (SIMD, subopcode is u32 LEB), `0xfb` (GC), `0xfe` (threads), and fail closed on unknown opcodes. Required immediates include `call` `0x10` (funcidx), `call_indirect` `0x11` (typeidx, tableidx), `ref.func` `0xd2` (funcidx), and block/loop/if (`0x02`–`0x04`) **blocktype**, which is signed 33-bit LEB (`s33`), not u32 or a byte: `0x40` means empty, `0x7f` means `i32`, and typeidx 64 is `c0 00`. Decode/re-encode canonical LEB; u32/s33 are ≤5 bytes, s64 ≤10. Recompute function body sizes, vector counts, data-count, and section sizes bottom-up; never backpatch into fixed space.

**Section footguns:** IDs are `0 custom, 1 type, 2 import, 3 function, 4 table, 5 memory, 6 global, 7 export, 8 start, 9 element, 10 code, 11 data, 12 data-count, 13 tag`. Order is not numeric: data-count(12) precedes code(10), and tag(13) sits between memory(5) and global(6). Preserve input order. Custom `name` subsections 1/2 contain function/local index maps—remap or drop. Function index space is imports first, then defined functions; function and code sections must stay parallel.

**Minimal rule:** keep type/table/memory/global index spaces stable in v1; prune functions, optional imports, and unreachable elements/data. Treat exported funcs, `start`, active element entries of retained tables, `ref.func`, and any table reachable through `call_indirect`/`table.*` as conservative roots. Run worklist to fixpoint when retaining code marks a table/global/element.

## 2. `wasm-snip`: stub, then DCE

`wasm-snip` matches functions by name/regex (custom `name` section, optionally exports), then replaces the body with empty locals, `unreachable` (`0x00`), `end` (`0x0b`), preserving signature and body size field. Because `unreachable` makes validation stack-polymorphic, arbitrary result types remain valid; callers still type-check. This deliberately converts panic/formatting paths into traps and eliminates their outgoing edges. **Order matters:** snip **before** GC. GC after snip removes now-unreferenced fmt/panic helpers; GC before snip leaves them retained. Exported or table-reachable stubs remain live as tiny roots. Snip matching needs the name section; stripped modules need an explicit symbol map or index list. Do not blanket-snip formatting if live code still formats—those paths become traps.

## 3. `twiggy` and `wasmshake inspect`

Twiggy reports **shallow** (an item’s own encoded bytes) vs **retained** size (shallow size plus all items it dominates), a dominator tree rooted at exports/start, and **retainers** (incoming edges/paths explaining liveness). Use the same graph as GC: edges from `call`, `ref.func`, global initializers, element segments, exports, and start; `call_indirect` needs conservative type-matched edges or a synthetic indirect-call node, clearly marked imprecise.

For `wasmshake inspect`, implement iterative dominators (Cooper–Harvey–Kennedy over reverse postorder; Lengauer–Tarjan if needed) on the reachable function/data graph. Report total size, top shallow functions, top retained dominators, retainers for a queried function, and a BFS `why-live` path to a root. Track metadata/header overhead so shallow sums reconcile with file size. Unreachable nodes are garbage. Do not call shallow size “savings”; deleting a dominated node saves its retained size, deleting an exported root saves nothing until its export is removed.

## 4. `wasm-bindgen` JS glue shaking

Glue is bidirectional: JS exports wrappers/classes; wasm imports `__wbg_*` JS shims; JS calls wasm exports such as `__wbindgen_malloc`, `__wbindgen_start`, and `memory`. Removing a wasm export requires removing its JS wrapper; removing wasm imports lets corresponding `__wbg_*` shims disappear, but retained wasm imports must remain in the import object. Bundlers can DCE unused wrapper exports if the module is side-effect-free; generated top-level initialization and snippets can block this. Use `--split-linked-modules` where supported so bundlers can shake linked JS modules, and prefer `--target bundler` with correct `sideEffects` metadata.

**Safe pipeline:** collect actually used exports plus glue-required internals (`memory`, `__wbindgen_*`, start) → prune wasm exports → GC wasm functions → remove now-unused imports → let bundler drop unused JS wrappers/snippets (or regenerate glue). Never prune an export still called by unshaken glue; `wasmshake` should emit a kept-export manifest rather than pretending to rewrite JS.
