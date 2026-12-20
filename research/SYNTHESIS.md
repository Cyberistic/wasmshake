# `wasmshake` SOTA Research Synthesis & Architecture Blueprint

Synthesized from 10 parallel research reports in [`research/`](.):
`01_binaryen_metadce_wasmopt.md` through `10_validation_testing_benchmarking.md`.

---

## 1. Core Architectural Decisions (Radical Simplicity)

1. **Pure-Odin, Zero-Dependency, Decode-Scan-Rewrite Pipeline**
   - No full SSA/AST IR lifting (unlike Binaryen `wasm-opt` or `walrus`), and NO fragile raw-byte pattern scanning (which corrupts immediates).
   - Parse every section into clean Odin structs, decode every instruction in function bodies with an **exhaustive immediate-aware opcode walker** (failing closed on unknown opcodes), compute exact fixed-point reachability, and re-encode modified sections with canonical ULEB128/SLEB128 lengths computed bottom-up.
   - Preserve untouched sections verbatim; recompute `DataCount` (section 12) whenever `Data` (section 11) changes.

2. **Exact Section Order (NOT numeric order!)**
   `1 Type → 2 Import → 3 Function → 4 Table → 5 Memory → [13 Tag] → 6 Global → 7 Export → 8 Start → 9 Element → 12 DataCount → 10 Code → 11 Data`
   Custom sections (`0`) may appear anywhere; strip on `--strip-custom` or remap `name` subsections (`0` module, `1` func names, `2` local names) and drop stale `linking`/`reloc.*` sections when indices change.

3. **Two-Mode Sound Reachability & Zero-Index-Shift `call_indirect` Safety**
   - **Why table indices MUST NOT shift**: Odin compiles `proc` values (`Allocator_Proc`, `Logger_Proc`, vtables, callbacks) into raw `i32` table slot indices stored in linear memory, globals, and `i32.const`. Compacting/shifting table slots silently corrupts indirect dispatch.
   - **Conservative safe default**:
     - Roots = requested exports (plus implicit ABI roots like `memory` if exported, `start` section 8 if present, and any globals/tables exported).
     - Reachability traces `call` (`0x10`), `return_call` (`0x12`), `ref.func` (`0xD2`), global init exprs, and element segments.
     - If a reachable function executes `call_indirect` (`0x11` / `0x13`) on a table, conservative mode keeps functions in that table alive (or if no `call_indirect` is reachable at all, drops ALL table-only functions!).
   - **Signature-filtered `call_indirect` pruning (`--prune-indirect-by-sig`, opt-in or verified safe on closed tables)**:
     - A table is **closed** if it is neither imported nor exported and no reachable code leaks unknown `funcref`s via `table.get`/`table.set`/`table.grow`/`table.fill`/`table.copy`.
     - Canonicalize function types **structurally** (`params` + `results` byte equality), because runtime `call_indirect` checks structural type equivalence, not `typeidx` identity.
     - Worklist fixed point: whenever reachable code executes `call_indirect (typeidx, tableidx)`, record `canonical_sig(typeidx)` for `tableidx`. Only table entries whose structural signature matches a recorded reachable `call_indirect` signature (or that are referenced directly by `call`/`ref.func`/export/start) become live!
     - **Dead table slot handling (ZERO index shift!)**:
       - **Sparse active `elem` splitting** (default when active segment is `flags=0`, `i32.const` offset, closed local table, non-overlapping, in-bounds): split the active element segment into contiguous live runs at `offset + run_start`, leaving dead slots unwritten (`ref.null func`), so calling a dead slot traps with `uninitialized element` at ZERO slot shift and ZERO stub overhead!
       - **Shared `unreachable` trap stub fallback** (when segment cannot be split cleanly, e.g., passive/non-`i32.const` offset/overlapping): replace dead slot `funcidx` with a single tiny `()->()` stub (`00 00 0B`, 3 bytes) which traps with signature mismatch or `unreachable` at ZERO slot shift!

4. **Index-Space Compaction & Remapping**
   - **Functions**: Imports precede defined functions (`0..n_func_imports-1`, then `n_func_imports..`). Prune unreachable defined functions AND unused function imports (when `--prune-imports` is enabled; keep imports or prune unused ones cleanly while shifting defined func indices accordingly!).
   - **Globals**: Prune unexported globals not referenced by any live function/export/init-expr; remap `global.get` (`0x23`) / `global.set` (`0x24`) and const exprs.
   - **Types**: Deduplicate/prune unreferenced types; remap `typeidx` in Import (func), Function section, `call_indirect` (`0x11`), `return_call_indirect` (`0x13`), `call_ref` (`0x14`), and **non-negative `s33` blocktypes** (`block 0x02`, `loop 0x03`, `if 0x04`).
   - **Active Data Segments**: NEVER delete or shift active `data` segment offsets (no relocation table in linked `.wasm`; `.rodata` strings & Odin `type_info_data` RTTI pointers are baked as `i32.const` / linear memory words). Only prune provably unreferenced **passive** data segments (`flags=1`) and keep `DataCount` (section 12) synchronized with `Data` (section 11).

5. **`wasmshake inspect` (Twiggy-inspired Analyzer)**
   - Exact section-by-section byte breakdown + percentages.
   - Function, import, table, memory, global, element, data, and custom section counts.
   - Top-N largest functions (shallow code bytes + optional `name` section resolution) AND per-export **exclusive retained size** (how many code bytes disappear if each export is dropped, or how many bytes each single export retains!).
   - `call_indirect` summary: table count, slot count, distinct structural signatures in table vs called via `call_indirect`.

6. **JS/TS Static Export Extractor (`--from-js`) & Vite/Rollup Companion Plugin (`plugin/`)**
   - Trace JS/TS call sites / imports to determine which Wasm exports are actually referenced, automatically adding implicit ABI roots (`memory`, `default_context_ptr`, `tq_input_ptr`, `tq_alloc_input`, etc.) and failing open on dynamic `exports[key]`.
   - Content-addressable cache keyed by `sha256("wasmshake/v1\0" || flags || wasm_bytes || sorted_roots)`.
   - Dev mode = instant passthrough; Prod mode = shake in `renderStart` / build step and emit hashed `.wasm` asset.

---

## 2. Critical Binary Spec Edge-Case Checklist

- [ ] **Header**: `\x00asm\x01\x00\x00\x00`. Reject Component Model (`\x00asm\x0d\x00\x01\x00`) or malformed magic.
- [ ] **LEB128 bounds**: `u32`/`s32`/`s33` max 5 bytes; `u64`/`s64` max 10 bytes. Reject truncated/overlong encodings.
- [ ] **`s33` Blocktype (`0x02`/`0x03`/`0x04`)**:
  - `0x40` (`-64`) = empty block.
  - Negative 1-byte value types (`0x7F` i32, `0x7E` i64, `0x7D` f32, `0x7C` f64, `0x7B` v128, `0x70` funcref, `0x6F` externref).
  - Non-negative `s33` = `typeidx`! E.g. `typeidx = 64` encodes as `0xC0 0x00`; `typeidx = 127` encodes as `0xFF 0x00` (NOT `0xFF 0x7F`!).
- [ ] **Opcode immediates**:
  - `0x0E` (`br_table`): `vec(u32)` + default `u32`.
  - `0x10`/`0x12` (`call`/`return_call`): `funcidx:u32`.
  - `0x11`/`0x13` (`call_indirect`/`return_call_indirect`): `typeidx:u32`, `tableidx:u32`.
  - `0x1C` (typed `select`): `vec(valtype)`.
  - `0x28..0x3E` (load/store `memarg`): `align:u32`, if `(align & 0x40) != 0` then `memidx:u32`, then `offset:u32`.
  - `0x3F`/`0x40` (`memory.size`/`grow`): `memidx:u32`.
  - `0x41`/`0x42` (`i32.const`/`i64.const`): `s32`/`s64`. `0x43`/`0x44`: 4/8 raw bytes.
  - `0xD0` (`ref.null`): `heaptype:s33`. `0xD2` (`ref.func`): `funcidx:u32`.
  - `0xFC` (`u32` subop): `0..7` saturating trunc (none); `8` `memory.init` (`dataidx`, `memidx`); `9` `data.drop` (`dataidx`); `10` `memory.copy` (`dst`, `src`); `11` `memory.fill` (`memidx`); `12` `table.init` (`elemidx`, `tableidx`); `13` `elem.drop` (`elemidx`); `14` `table.copy` (`dst`, `src`); `15..17` `table.grow/size/fill` (`tableidx`).
  - `0xFD` (`u32` SIMD subop): `0x00..0x0B` memarg; `0x0C` 16 bytes; `0x0D` 16 bytes; `0x15..0x22` 1 lane byte; `0x54..0x5B` memarg + 1 lane byte; `0x5C..0x5D` memarg; all other standard SIMD ops have no immediates.
  - `0xFE` (`u32` atomics subop): `0x03` 1 reserved byte (`0x00`); all others memarg.
- [ ] **Control depth tracking**: Start at `depth = 1` for function body; `block`/`loop`/`if` increment; `end` (`0x0B`) decrements; body ends when `depth == 0`.
- [ ] **`elem` flags `0..7`**: Handle all 8 variants properly (active/passive/declarative, `vec(funcidx)` vs `vec(expr)`).
- [ ] **DataCount (section 12)**: Must appear before Code (section 10) and equal section 11 count whenever present or whenever `memory.init`/`data.drop` appear in code.
- [ ] **Verification**: Every shaken binary verified by (1) `wasmshake` re-parse round-trip, (2) V8 `WebAssembly.validate(buf) === true`, and (3) live differential execution against original TinyQuery exports in Node.js!
