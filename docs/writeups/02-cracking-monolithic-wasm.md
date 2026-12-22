# How We Shrank ONNX Runtime (-98.85%), FFmpeg (-95.56% gz), and ImageMagick (-98.60%) Without Recompiling

Point a static WebAssembly dead-code eliminator at a real C++ or Rust browser monolith and almost nothing happens:

- `onnxruntime-web` (`14.16 MiB`, `17,733` functions): static DCE saves **`-0.09%`**.
- `@imagemagick/magick-wasm` (`14.92 MiB`, `14,216` functions): static DCE saves **`-0.10%`**.
- `@swc/wasm-web` (`17.73 MiB`, `17,611` functions): static DCE saves **`-1.63%`**.

That is not a bug in static reachability analysis. It is a structural property of how C++ and Rust compile registries and polymorphism to WebAssembly. Cracking those binaries down to `166.2 KiB` (ONNX Runtime), `443.5 KiB` gz (FFmpeg), and `214.6 KiB` (ImageMagick)—with zero source edits and 100% live output parity—required dismantling four separate walls: indirect dispatch tables, opaque `.data` blobs, startup initialization code, and unspecialized bytecode.

---

## 1. Why Static DCE Hits a Brick Wall

WebAssembly's static call graph breaks down in three well-known places:

1. **Runtime operator registries**: `onnxruntime-web` places `22,787` entries in its indirect function table and registers 400+ ML operator kernels during `OrtInit`. ImageMagick's `MagickCoreGenesis` registers every image coder into a `9,988`-slot table with `18,841` `call_indirect` sites, `1,120` of which share the single C signature `(i32, i32) -> (i32)`. Static analysis sees every kernel reachable from startup.
2. **Uniform vtable signatures**: In Rust (`@swc/wasm-web` has `1,260` table slots sharing `(i32, i32) -> (i32)` and `364` sharing `(i32) -> ()`) and Go (`esbuild-wasm` has `5,288 / 5,307` functions sharing `(i32) -> (i32)`), signature-only `call_indirect` pruning cannot distinguish one `dyn Trait` implementation from forty others with the same method signature.
3. **Opaque `.data` segments**: Once `wasm-ld` strips symbols, `.rodata` lookup tables, syntax grammars, and vtables collapse into one flat active data segment. Even if you prove 87.5% of functions dead (as on a 120-language syntax highlighter, `136 → 17` functions), `429 KB` of unused grammar tables stay behind (`-4.1%` total).

WasmShake attacks these walls in layers—purely statically when relocation metadata exists, and dynamically (with zero-risk lazy fallback) on stripped third-party binaries.

---

## 2. Wall #1 (Static): Coupled 3-Way `CODE ↔ DATA ↔ TABLE` GC (`--gc-relocs`)

When a producer binary is linked with `wasm-ld --emit-relocs`, LLVM preserves three custom sections: `linking` (the symbol table mapping every `DATA` symbol to `(seg, off, size)`), `reloc.CODE`, and `reloc.DATA` (plus optional `reloc.GLOBAL`).

[`src/wasm/reloc_gc.odin`](../../src/wasm/reloc_gc.odin) parses these into a `Reloc_Graph` and solves a **coupled 3-way fixed point** during reachability:

- Live function → `reloc.CODE` `R_WASM_MEMORY_ADDR_*` (handling signed addends pointing into adjacent symbols!) → live `DATA` symbol.
- Live function → `reloc.CODE` `R_WASM_TABLE_INDEX_*` → live table-addressed function.
- Live `DATA` symbol → `reloc.DATA` `R_WASM_MEMORY_ADDR_*` → transitive live `DATA` symbols.
- Live `DATA` symbol → `reloc.DATA` `R_WASM_TABLE_INDEX_*` → **only** the function pointers embedded inside *that specific live vtable*.
- Closed-table `call_indirect` → **only** functions that are both table-addressed by a live code/data site *and* match the call signature.

Dead `DATA` symbols are zeroed in place (re-protecting any overlapping alias bytes), then split out losslessly by `--trim-data-zeros` (runs `>= 16 B`) with **zero address shifts and zero instruction patching**.

| Target (All Methods Same Signature) | Original | Sig-Only Static | Coupled 3-Way `--gc-relocs` | Delta vs Sig-Only |
|---|---:|---|---|---:|
| Rust 40-impl `dyn Filter` (80 methods) | `71,959 B` | `80/80` slots · `82` fn · `47,864 B` | **`2/80` slots · `4` fn · `1,342 B`** | **`-97.2%`** |
| C++ 30-subclass virtual hierarchy (60 methods) | `45,007 B` | `60/60` slots · `62` fn · `36,074 B` | **`2/60` slots · `4` fn · `1,330 B`** | **`-96.3%`** |
| 120-lang Odin highlighter (TS + SQL only) | `452,557 B` | `136 → 17` fn · `434,124 B` | **`17` fn · `11,901 B`** (`.data`: `560 KB → 7.1 KB`) | **`-97.4%`** |

---

## 3. Wall #2 (Stripped Binaries): Zero-Source Packed `i64` PGO Instrumentation

Third-party npm packages (`onnxruntime-web`, `@ffmpeg/core`, `@imagemagick/magick-wasm`, `@swc/wasm-web`) ship stripped. There are no relocations and you cannot recompile them.

[`src/wasm/instrument.odin`](../../src/wasm/instrument.odin) (`wasmshake instrument`) rewrites any stripped `.wasm` in place to collect exact execution traces without touching linear memory or adding JS imports:

1. **Function bitmask (`ceil(N / 64)` mutable `i64` globals)**: Every defined function `f` gets a 5-instruction prologue: `global.get $mask[f>>6]; i64.const (1<<(f&63)); i64.or; global.set $mask[f>>6]`. For `onnxruntime-web`'s `17,733` functions, that is only **278 globals**—zero linear memory collision, safe under shared-memory threads, Memory64, Emscripten, `wasm-bindgen`, SIMD, and EH.
2. **Fine-grained `.data` block tracing (`--trace-data --data-block=32|64`)**: Instruments loads/stores/bulk copies touching active memory-0 segments (and Emscripten constant start-init passive segments). A generated helper `$__ws_set_data_bit(blk)` uses a **2-level `64×64` `br_table` dispatch** (nesting depth `<= 130`), supporting up to `4,096` packed `i64` globals = **`262,144` blocks** (`16 MiB @ 64 B` or `8 MiB @ 32 B`) in `O(1)` time.
3. **Branch / switch-arm tracing (`--trace-blocks`)**: Instruments `if`/`else`/`br_table` arms using the exact same `find_block_sites` enumeration consumed by `--prune-cold-blocks`, so never-executed arms collapse to 1-byte `unreachable` (`0x00`) and cascade DCE into newly dead callees.

Three introspection exports (`__wasmshake_num_funcs`, `__wasmshake_get_mask`, `__wasmshake_reset`) dump `trace.json` after running 2–3 representative inputs.

---

## 4. Wall #3 (The Startup Wall): Wizer-Style `.wasm → .wasm` Pre-Initialization

Even after PGO strips unused inference kernels, `onnxruntime-web` still weighs `2.95 MiB`—because 80% of what executed during tracing was **one-shot startup**: `__wasm_call_ctors`, `OrtInit`, ONNX protobuf parsing, and graph optimization.

[`src/wasm/preinit.odin`](../../src/wasm/preinit.odin) breaks the startup wall purely at the binary level:

1. `wasmshake expose-globals ort.wasm -o ort.exposed.wasm` appends exports for every defined mutable scalar global (`__ws_g_<idx>`) and memory 0 (`__ws_mem`).
2. A build-time Node script instantiates `ort.exposed.wasm`, runs `OrtInit` + `OrtCreateSession` once, and serializes post-init globals and sparse non-zero linear memory chunks into a compact `WSS1` binary snapshot (`ort.snap.bin`).
3. `wasmshake preinit ort.wasm --snapshot=ort.snap.bin --drop-start --noop=Eb,Xa,Za=1,...`:
   - raises `memory[0]` min pages if `snap.mem_pages` grew during init,
   - rewrites every captured mutable global's `init_expr` to its exact post-init constant,
   - replaces `--noop` init exports with minimal valid return-constant bodies (e.g. returning the baked `sessionId`),
   - drops the `start` section (and neutralizes `start_func` when unexported so its passive `memory.init` refs disappear), and
   - reconstructs zero-trimmed active `.data` segments (splitting zero runs `>= 16 B`).
4. Now re-instrumenting `ort.preinit.wasm` and running **inference only** leaves the entire protobuf parser, graph optimizer, and ~17,400 registration functions completely cold.

### Observed Production Monolith Results (Live V8 Parity Verified)

| Production Library | Original | After WasmShake | Saved | Brotli / Gzip | Startup (Orig → Shaken) |
|---|---:|---:|---:|---:|---:|
| **`onnxruntime-web`** (Vision CNN, Preinit + PGO + `--opt`) | `14.16 MiB` | **`166.2 KiB`** | **`-98.85%`** | `54.1 KiB` br11 | **`161.24 → 12.38 ms`** (**13.0×**) |
| **`@imagemagick/magick-wasm`** (Resize + Gray) | `14.92 MiB` | **`214.6 KiB`** | **`-98.60%`** | `73.1 KiB` br11 | `56.71 → 22.86 ms` |
| **`@ffmpeg/core`** (WebP pipeline, `22,108 → 1,028` funcs) | `30.64 MiB` (`9.75 MiB` gz) | **`996.5 KiB`** (`443.5 KiB` gz) | **`-96.82%`** raw (**`-95.56%`** gz) | `369.6 KiB` br11 | 100% byte-identical WebP |
| **`@silvia-odwyer/photon-node`** (Rust) | `1.79 MiB` | **`16.2 KiB`** | **`-99.12%`** | `6.0 KiB` br11 | `4.24 → 1.90 ms` |
| **`@swc/wasm-web`** (TS → JS, Rust) | `17.73 MiB` | **`772.2 KiB`** | **`-95.75%`** | `202.3 KiB` br11 | `60.07 → 23.35 ms` |
| **`@tensorflow/tfjs-backend-wasm`** (Conv2D, Preinit) | `414.6 KiB` | **`24.3 KiB`** | **`-94.15%`** | `10.7 KiB` br11 | `3.36 → 3.17 ms` |
| **`libheif-js`** (HEIC → RGBA, C-API Preinit) | `1.39 MiB` | **`244.4 KiB`** | **`-82.82%`** | `77.1 KiB` br11 | `13.48 → 6.51 ms` |

---

## 5. Zero-Risk Multi-Chunk Lazy Splitting (`--on-cold=split`)

Trap-on-cold (`--on-cold=trap`) is ideal when the workload is closed (like a fixed CNN inference model). When an app can unexpectedly hit a cold feature (a user applies Gaussian blur or loads a second model architecture), trapping is unacceptable.

`--on-cold=split` (and v0.6.0's `K`-way `--cluster-traces=blur.json,rotate.json` / automatic call-graph `--clusters=K`) replaces each cold function in `primary.wasm` with a ~12-byte trampoline calling ONE JS import (`__ws_split.load`). On the first cold call, `primary.wasm` **synchronously** instantiates only the required cold chunk against `primary`'s live memory, globals, tables, tags, and hot functions—**and restores that chunk's cold `.data` segments into linear memory before executing**, with zero async contagion in the Wasm ABI.

On `@imagemagick/magick-wasm` (`14.92 MiB`) with `--cluster-traces=blur.json,rotate.json`:
- **`primary.wasm`**: **`706.1 KiB`** (`-95.38%`, `165.7 KiB` br11), moving `2.42 MiB` of cold `.data` out of the initial payload.
- **`chunk_blur.wasm`**: `39.0 KiB` | **`chunk_rotate.wasm`**: `4.0 KiB` | **`chunk_shared.wasm`**: `0.8 KiB`.
- Live execution trace of loaded chunks: `[] → [chunk_blur, chunk_shared] → [+chunk_rotate]`. The remaining **`14.38 MiB` `chunk_rest.wasm` is never fetched or compiled**, with 100% exact RGBA pixel parity.

---

## 6. Post-Shake Superoptimization, Specialization, Fusion & Bisection

Once dead code is gone, four binary-level passes squeeze out the remaining size and eliminate manual debugging:

### 6.1 Pure-Odin Union-Find E-Graph Superoptimizer (`--superopt`)

[`src/wasm/egraph.odin`](../../src/wasm/egraph.odin) runs bounded equality saturation (`MAX_ENODES_PER_RUN = 512`, `MAX_SAT_ITERS = 6`) over maximal pure expression runs inside Wasm basic blocks—strictly excluding trapping or side-effecting ops (`div`/`rem`/`load`/`call`).

- **Soundness**: At most one pre-existing operand-stack value (`Stack_Slot`) may enter a run; a rewrite is committed only if `Stack_Slot` appears either once as the leftmost leaf of the extracted expression or zero times (charging a 1-byte `drop` `0x1A` to the cost model), and only if the extracted bytecode is **strictly shorter in bytes** than the original.
- **Rewrites**: `i32`/`i64` constant folding & reassociation (`(x + c1) + c2 → x + (c1 + c2)`), strength reduction (`x * 2^k → x << k`, `x + x → x << 1`), boolean simplification (`i32.eqz(i32.eq(a,b)) → i32.ne(a,b)`), pure `select(x, x, c) → x`, and **rotate synthesis**: `(x << k1) | (x >>> k2) → i32.rotl(x, k1)` when `k1 + k2 == 32` (and `64` for `i64`).
- **LEB128-aware extraction**: `eg_compute_costs` scores every node using exact `sleb32_len` / `sleb64_len` / `uleb32_len` byte counts rather than AST node count, so an algebraically "simpler" rewrite that inflates a 1-byte constant into a 5-byte SLEB is automatically rejected.

### 6.2 Binary Partial Evaluation (`wasmshake specialize`)

Futamura projection #1 on raw `.wasm`: given `--spec=resize:3=1`, WasmShake propagates constant arguments through locals, immutable globals, arithmetic, **read-only active `.data` loads**, `select`, `if`/`else`, `br_table` switches, and bounded internal callees, narrowing the exported signature and `.d.ts` automatically:

- 4-filter dispatcher (`apply_filter:3=2`): `355 B → 95 B` (`-73.2%`), `switchesFolded=1`, `loadsFolded=1`.
- Odin `nn_kernels` 5-op ML dispatcher (`run_op:0=1` GELU): `5,078 B → 398 B` (`-92.2%`), dead `odin_env.exp` import eliminated (`1 → 0`).
- Rust `@silvia-odwyer/photon-node` `resize(Nearest=1)`: 5-filter `br_table` collapsed (`switches=1, ifs=4, deadArms=14`), 100% live RGBA parity.

### 6.3 Polyglot Cross-Language Fusion (`wasmshake fuse`)

[`src/wasm/fuse.odin`](../../src/wasm/fuse.odin) merges 2+ `.wasm` modules compiled from different languages into **one single Multi-Memory + Multi-Table `.wasm`**—rewriting every load/store/bulk-memory/SIMD/atomic `memarg`, `memory.*`, active `.data`, `call_indirect`, `table.*`, and active `.elem` index to each module's isolated memory/table slot, deduplicating identical imports, and running cross-language `--icf=safe --opt --trim-data-zeros --reorder-funcs`.

Live-verified fusion of **Odin** TinyQuery (`51.8 KiB`) + **Rust** Photon (`13.3 KiB`) + **C** SIMD (`226 B`) produces **one `66.6 KiB` (`26.7 KiB` br11) 3-memory / 4-table binary** executing SQL transpilation, RGBA resize/grayscale, and C SIMD `dot4` inside a single `WebAssembly.Instance`.

### 6.4 Automatic `O(log N)` Binary Bisector (`npx wasmshake bisect`)

When an aggressive PGO trace misses a rare branch in production and triggers a cold trap, manual debugging across thousands of pruned functions is miserable. [`packages/wasmshake-plugin/bisect.mjs`](../../packages/wasmshake-plugin/bisect.mjs) runs $O(k \lceil \log_2 N \rceil)$ delta-debugging over `--mode=funcs|blocks|data` against any failing reproduction script:

- Sanity-checks `evaluate([]) === FAIL` and `evaluate(coldPool) === PASS`.
- Binary-searches the remaining cold pool (`lo..mid`), keeping a prefix when the left half alone fails, and repeats until `evaluate(culprits) === PASS`.
- Pinpoints exact minimal culprits in **`10` steps on 127 cold functions** and **`9` steps on 64 cold `.data` blocks**, emitting both `--keep-funcs=...` and a patched `trace.json`.

No single trick shrinks every WebAssembly binary. Combining relocation-exact vtable GC, packed `i64` PGO, `WSS1` preinit snapshots, synchronous cold-data lazy splitting, E-graph superoptimization, and `O(log N)` bisection turns 15–30 MiB monoliths into kilobyte-class modules without ever touching upstream C++ or Rust build systems.
