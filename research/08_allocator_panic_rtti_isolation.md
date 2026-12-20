# Pruning allocator, panic, and RTTI weight from Wasm

## 1. Why formatting drags in `core:fmt` and allocators

A bounds check, `assert`, failed type assertion, or `panic` typically calls one shared runtime failure proc. Because Wasm has no dead-edge concept inside a retained function, that call makes the formatter live; formatting allocates buffers, making the allocator live; the default Odin `Context` can reference allocator and failure hooks, keeping further runtime code live.

Separate two effects:

- **Diagnostic weight:** source location strings, formatting, allocation, and output imports exist only to report the failure.
- **Safety checks:** Odin bounds checks protect slices within a larger linear-memory allocation. Wasm’s trap `unreachable` (`0x00`) only catches access outside the memory, so removing checks enables intra-allocation corruption. Never delete checks automatically in a tree-shaker.

## 2. Binary snipping and stubbing

Parse before rewriting. Sections are ID-tagged: custom `0`, type `1`, import `2`, function `3`, table `4`, memory `5`, global `6`, export `7`, start `8`, element `9`, code `10`, data `11`, data-count `12`, tag `13`. Logical order is not numeric order: data-count precedes code, and tag precedes global. A function type starts `0x60`; body sizes and section sizes are u32 LEB128 (at most five bytes). Opcode immediates use signed LEB128 (`i32.const` s32, five bytes; `i64.const` s64, ten bytes); block types are `0x40`, a value type, or a nonnegative s33 type index (five bytes). Decode every instruction and immediate; never search bytes for `end` (`0x0B`) or store byte offsets to branches.

A trap stub has body bytes `00 00 0B`—zero local declarations, `unreachable`, `end`—with body size `03`. It validates for any signature because `unreachable` makes the operand stack polymorphic. Calls still target it, but its formatting/allocator dependencies disappear. Replacing panic callees is an explicit behavioral choice: the host gets an unreachable trap, not a message or stack trace. Later, rewriting selected `call` sites to `unreachable` can delete the stub entirely.

For whole-function pruning:

1. Root exports, start, active/passive/declarative element entries, global initializers, `ref.func` (`0xD2`), and tables reachable through indirect calls.
2. Traverse `call` (`0x10`) and `ref.func` edges over retained defined functions.
3. Compact function indices and rewrite every function-index reference, export, start, call, and element entry; re-encode body and section lengths. Do not silently remove imports or change their index space.
4. Match the target feature set. Prefixed `0xFC` bulk-memory operations and `0xFD` SIMD subopcodes have u32 LEB immediates; reject unknown prefixes rather than desynchronizing. `call_indirect` (`0x11`) takes a type index followed by a table index—not a legacy reserved byte assumption.

**Table footgun:** any live `call_indirect` with an unknown index makes every function in a reachable, mutable table a root. RTTI/vtables may encode table slot indices as ordinary i32 values in linear memory; neither validators nor bytecode scans recognize those as function references. Compacting slots therefore corrupts dispatch unless the table is proven private, immutable after instantiation, and every index consumer rewritten. Drop or regenerate name/DWARF/linking metadata after index changes.

## 3. Tree-shakable Odin library design

Split pure compilation/math/encoding into packages importing neither `core:fmt` nor allocators. Return typed errors or status codes; let an explicit checked wrapper trap. Keep panic, `any`, `typeid`, reflection, and dynamic-dispatch tables out of shared initialization and pure exports. Prefer monomorphized generics and static dispatch over `any`; RTTI metadata can refer to procedures and instantiate machinery for types never passed across the boundary.

Provide two artifacts: a checked build preserving diagnostics, and a minimal runtime build whose failure proc traps and never formats. Compile exported pure procedures as contextless and verify no retained path reads the default context. Do not merely stub panic after promising formatted errors.

## 4. Startup, constructors, and context

The start section (`8`) names at most one function that runs during instantiation, before exports are usable. Keep it unless proven side-effect-free. Treat `_start` as the WASI command entry, not ordinary dead code; libraries should instead use reactor semantics with `_initialize`, which installs runtime state and runs constructors once. `__wasm_call_ctors` can be removed only when proven empty or unnecessary; constructors may initialize globals, RTTI, allocator state, or TLS.

`default_context_ptr` is mutable global state, set by constructor/startup code—not by Wasm global initializers, whose expressions cannot call functions. Retain its initialization while any live path can use default allocators, temporary allocators, logging, or failure hooks. Remove it only after proving all retained exports are contextless. If wrappers mutate the default context, exports are non-reentrant and unsafe under host re-entry or shared-memory concurrency.
