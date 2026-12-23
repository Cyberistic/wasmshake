# `wasmshake`

> [!IMPORTANT]
> **Seeing little or no size reduction? You are running the static shake.**
> `wasmshake shake in.wasm -o out.wasm` without `--profile` only removes code that no input can ever reach. Rust LTO, Go, NetWasm and `wasm-opt` builds usually have almost none of that left, so ~0% is expected. The large reductions come from **profile-guided** mode, which removes code your real inputs never run:
>
> ```bash
> # 1. Add coverage counters
> wasmshake instrument app.wasm -o app.inst.wasm
> # 2. Run app.inst.wasm on representative inputs, then save its trace:
> #      import { extractTraceFromInstance } from "wasmshake/split";
> #      fs.writeFileSync("trace.json", JSON.stringify(extractTraceFromInstance(instance)));
> # 3. Shake with the profile
> wasmshake shake app.wasm -o app.small.wasm --profile=trace.json --on-cold=trap   # or --on-cold=split
> # 4. Check the result: same output as the original, or a trap, never a different answer
> wasmshake verify-shake app.wasm app.small.wasm
> ```
>
> Or let one command do all four steps: `train.mjs` and `unseen.mjs` load `process.env.WASMSHAKE_WASM_PATH` and print results; `--check` runs inputs the profile never saw and reports each as identical, trap (a coverage gap) or wrong (fails the command).
>
> ```bash
> npx wasmshake auto --wasm=app.wasm --run=train.mjs --check=unseen.mjs --out=dist/shaken
> ```
>
> - `--on-cold=trap`: an input that needs removed code stops with an error, so keep the full build as a fallback.
> - `--on-cold=split`: removed code moves to a second module that loads on first use.
> - The more your training inputs look like real traffic, the fewer traps. Untrusted, open-ended inputs (user-uploaded images, arbitrary SQL) are better served by `split` or by staying static.
> - `--static-only` makes the static guarantee explicit: any profile-guided flag becomes an error.
> - Avoid `--gc-data-profile` where a wrong result is unacceptable: it is the one option that is not fail-stop, and `verify-shake` rejects it.

**Zero-dependency WebAssembly tree-shaker in pure Odin + post-AST-DCE TypeScript bundler plugins (Vite / Rollup / Rolldown / esbuild).**

`wasmshake` parses modern WebAssembly binaries (Wasm 1.0 + Bulk-Memory, Reference Types, Multi-Value, Multi-Memory, Memory64, Sign-Extension, Saturating Truncation, Tail Calls, SIMD + Relaxed SIMD, Atomics/Threads, Extended Const Expressions, and Legacy + Modern `try_table` Exception Handling / Tag Section `13`), computes an export-rooted reachability graph, and emits a compact, spec-valid `.wasm` module — without LLVM, Binaryen, or recompiling from source.

---

## Self-Healing: `wasmshake heal`

A profile-guided binary traps where its training never went. Production trap stacks (V8 prints `wasm-function[N]:0x<offset>` per frame) say exactly where:

```bash
wasmshake heal app.wasm app.shaken.wasm --trace=trace.json --logs=traps.log -o trace.json
wasmshake shake app.wasm -o app.shaken.wasm --profile=trace.json --on-cold=trap   # rebuild
```

`heal` uses `verify-shake`'s instruction alignment to map each trap site back to what it stands for:
- **A pruned call:** the callee of the original `call`, or for `call_indirect` every function of that signature in the table.
- **A pruned branch** (`--prune-cold-blocks`): the arm in the trace's `block_trace`, plus every arm nested in it and the functions the arm calls.
- **A trap stub reached through a function pointer** (for example Emscripten's JS `invoke_*` wrappers, where no wasm caller names the target): the original functions behind every table slot that holds that stub.

Kept functions restore whole: their branch arms are marked executed too, so the rebuild doesn't trap one branch deeper. Everything they call directly comes along (`--exact` disables that). `--dry-run` only reports. `wasmshake auto --check` uses the same mapping to say where a held-out workload trapped. For `--on-cold=split` builds there are no traps: the split runtime's `onColdLoad` hook reports the stack when the cold half loads, and `wasmshake heal … --secondary=<cold.wasm>` maps the trampoline in it to the original function, which the next build keeps in the hot half. `verify-shake --secondary=<cold.wasm>` proves a split pair fail-stop by linking it back into one module first. `examples/edge-image-transform` wires this into a loop: the Worker's split codecs log `wasmshake.cold_load` to Workers Logs, `npm run heal -- --from-cloudflare --rebuild` heals each codec, and `npm run deploy` ships it. On photon, PNG formats outside the training set (16-bit, 1/2/4-bit greyscale, palette, tRNS) went from 12/17 trapping to 0/17 in two heal rounds for +1.5 KiB gz.

## TypeScript 7.1 Content Mapper for `.wasm`

TypeScript 7.1's content mappers let `tsc` and editors type-check non-TS files. `wasmshake` ships one for `.wasm`, so `import { add, memory } from "./app.wasm"` is checked against the binary's real exports with no generated `.d.ts`. Against a shaken binary, importing an export that was shaken out is a compile error (`TS2305`).

```jsonc
// tsconfig.json (run tsc --runExternalCode; in VS Code, allow content mappers for the workspace)
{ "contentMappers": [{ "package": "wasmshake" }] }
```

## Install & Quickstart

### Build from Source (Requires [Odin](https://odin-lang.org/))

```bash
git clone https://github.com/sudo-kw/wasmshake.git
cd wasmshake
make build   # odin build src -out:wasmshake -o:speed -vet (zero external deps)
make test    # odin test tests -vet
```

### CLI Quickstart

```bash
# Inspect section breakdown, top functions, table OPEN/CLOSED reasons, call_indirect signatures
./wasmshake inspect path/to/module.wasm --top=15 --per-export

# Profile exact dominator-tree retained sizes, shortest retainer chains, and actionable flags
./wasmshake bloat path/to/module.wasm --exports=run_filter_01 --top=20

# Tree-shake with signature filtering, ICF, zero-trimming, guarded devirt, and JSON metadce report
./wasmshake shake input.wasm -o output.wasm \
  --exports=tq_ping,tq_input_ptr,tq_alloc_input,tq_transpile \
  --prune-indirect-by-sig --icf --trim-data-zeros --devirt --strip-custom --report-json

# Tree-shake a binary linked with `wasm-ld --emit-relocs` (coupled 3-way CODE<->DATA<->TABLE vtable & .rodata GC!)
./wasmshake shake input_relocs.wasm -o output.wasm \
  --exports=run_filter_01 \
  --prune-indirect-by-sig --gc-relocs --icf --strip-custom

# Wizer-style build-time startup & session pre-initialization (v0.5.0 — pure .wasm -> .wasm!)
./wasmshake expose-globals ort.wasm -o ort.exposed.wasm
# (instantiate ort.exposed.wasm in Node, run OrtInit + OrtCreateSession, dump captureSnapshotFromInstance() -> ort.snap.bin)
./wasmshake preinit ort.wasm --snapshot=ort.snap.bin --drop-start \
  --noop=Eb,Xa,Za=1,_a=0,bb=0,cb=0,db=0,eb,fb=<sessionId> -o ort.preinit.wasm
./wasmshake instrument ort.preinit.wasm -o ort.preinit.inst.wasm --trace-data --data-block=64 --trace-blocks
# (run ONLY inference on 2-3 training inputs -> infer_trace.json)
./wasmshake shake ort.preinit.wasm -o ort.tiny.wasm \
  --profile=infer_trace.json --on-cold=trap --gc-data-profile=guarded --prune-cold-blocks \
  --opt --icf=safe --trim-data-zeros --strip-custom

# Zero-source binary instrumentation + extreme shrinking (functions + fail-stop 32B .data pruning + cold branches + --opt)
./wasmshake instrument magick.wasm -o magick.inst.wasm --trace-data --data-block=32 --trace-blocks
# (run 2-3 diverse sample inputs against magick.inst.wasm and dump extractTraceFromInstance() -> trace.json)
./wasmshake shake magick.wasm -o magick.tiny.wasm \
  --profile=trace.json --on-cold=trap --gc-data-profile=guarded --prune-cold-blocks \
  --opt --icf=safe --trim-data-zeros --strip-custom

# On-demand lazy module splitting (primary loads instantly; the secondary loads cold code on first use; prove the pair with verify-shake --secondary)
./wasmshake shake magick.wasm -o magick.primary.wasm \
  --profile=trace.json --on-cold=split --split-out=magick.secondary.wasm \
  --trim-data-zeros --strip-custom

# Zero-risk multi-chunk lazy splitting (v0.6.0 — primary + feature chunks + manifest.json + strict split .d.ts!)
./wasmshake shake magick.wasm --profile=hot.json --on-cold=split \
  --cluster-traces=blur.json,rotate.json --split-dir=dist/magick -o dist/magick/primary.wasm \
  --dts-out=dist/magick/primary.d.ts --trim-data-zeros --strip-custom
# Or automatic balanced call-graph community clustering into K chunks:
./wasmshake split app.wasm --profile=hot.json --clusters=4 --split-dir=dist/chunks --trim-data-zeros --strip-custom

# Strict TypeScript declarations directly from raw .wasm (v0.6.0 — passes --strict --noUncheckedIndexedAccess --exactOptionalPropertyTypes!)
./wasmshake dts output.wasm -o output.d.ts [--module-name="my-wasm"] [--split-manifest=manifest.json]

# Binary supercompilation / partial evaluation (v0.6.0 — Futamura projection #1 on raw .wasm, zero source!)
./wasmshake specialize photon.wasm --spec=resize:3=1 -o photon.nearest.wasm --dts-out=photon.nearest.d.ts

# Polyglot cross-language WebAssembly fusion (v0.6.0 — Multi-Memory + Multi-Table + cross-language ICF & --opt!)
./wasmshake fuse tinyquery.wasm photon.wasm c_lib.wasm --prefixes=tq_,photon_,c_ \
  -o polyglot.wasm --dts-out=polyglot.d.ts

# Linear-memory defragmentation & RAM compaction (v0.7.0 — relocation-exact .data packing & memory.min tightening!)
./wasmshake defrag app_relocs.wasm --defrag-relocs --exports=memory,fn1 \
  --prune-indirect-by-sig --closed-tables --trim-data-zeros --opt --strip-custom --stack-size=65536 -o app.defrag.wasm
./wasmshake instrument stripped.wasm --trace-mem-hwm -o stripped.hwm.wasm
./wasmshake defrag stripped.wasm --shrink-memory-min=auto --profile=trace.json -o stripped.tight.wasm

# Micro-Wasm -> Zero-Page Synchronous Pure-JS compiler (v0.7.0 — CSP-safe: executes with WebAssembly = undefined!)
./wasmshake to-js kernel.wasm -o kernel.mjs --dts-out=kernel.d.ts

# Zero-copy typed-array ESM bridge synthesizer (v0.7.0 — cached views, memory.grow refresh, auto-wired allocators!)
./wasmshake bridge module.wasm -o module.bridge.mjs --dts-out=module.bridge.d.ts --wasm-path=./module.wasm

# Hot Wasm numeric / v128 SIMD loop -> WebGPU WGSL compute shader lifter (v0.7.0 — WGSL + strict TS launcher!)
./wasmshake gpu-lift kernels.wasm --func=simd_saxpy -o saxpy.wgsl --ts-out=saxpy.launcher.ts

# Multi-Target Adaptive Tiering (v0.8.0 — WebGPU + Wasm + JS-CSP adaptive bundle + ~1.5 KB typed loader!)
./wasmshake tier app.wasm -o dist/adaptive --exports=memory,relu,add_bias --gpu-func=relu

# Autonomous one-command PGO + live parity CLI (v0.8.0 — zero trace boilerplate in workload.mjs!)
npx wasmshake auto --wasm=app.wasm --run=train.mjs --check=unseen.mjs --out=dist/shaken --split --markdown

# Cloudflare Workers Free-Tier Edge Compiler (v0.10.0 — pre-compiled CF trampoline pool ON by default + verifies < 1 MB gz & < 128 MB RAM + emits wrangler.toml, worker.ts, shaken.wasm, shaken.d.ts!)
./wasmshake edge app.wasm -o dist/cf-worker --profile=trace.json --worker-name=my-edge-worker --budget-kb=1024
# Opt-out or customize trampoline pool: --no-cf-trampolines | --cf-trampolines=vi:8,iii:4
./wasmshake shake app.wasm -o app.cf.wasm --cf-trampolines=vi:8,iii:4 --opt --superopt --report-json

# Pure-Odin E-Graph Algebraic Superoptimizer & Pure-Wasm Math Import Inliner (v0.9.0)
./wasmshake shake app.wasm -o app.opt.wasm --opt --superopt --inline-imports --icf=safe --trim-data-zeros --reorder-funcs

# Automatic O(log N) Binary Bisector for PGO cold traps (v0.9.0 — funcs, blocks, or .data!)
npx wasmshake bisect --wasm=app.wasm --profile=trace.json --test=check.mjs --mode=funcs --out=patched.json

# WebAssembly Component Model Shaker (v0.9.0 — shakes embedded core modules + prunes unused WIT exports!)
./wasmshake component app.component.wasm -o app.component.shaken.wasm --exports=add,double-val --opt --superopt

# Cryptographic SHA-256 Provenance, Subset Proof & Deterministic Reproducibility Attestation (v0.9.0)
./wasmshake attest app.wasm -o app.shaken.wasm --attest=attest.json --exports=run --opt --superopt
./wasmshake verify-attest attest.json --input=app.wasm --output=app.shaken.wasm

# Validate section framing & bytecode decoding
./wasmshake check output.wasm
```

### CLI Flags (`wasmshake shake`)

| Flag | Description |
|---|---|
| `--exports=a,b,c` | Comma-separated Wasm export names to retain (omit = keep all exports) |
| `--from-js=<entry.js>` | Statically extract required Wasm exports from a JS/TS file (fails open on dynamic `exports[...]`) |
| `--profile=<trace.json>` | Profile-guided tree-shaking from an execution trace produced by `wasmshake instrument` |
| `--on-cold=trap\|split` | Cold-function policy for `--profile` (`trap` folds cold refs into 1 shared 3B `unreachable` stub/sig; `split` emits `primary.wasm` + lazy `secondary.wasm`) |
| `--split-out=<sec.wasm>` | Output path for 2-way lazy-loaded secondary module when `--on-cold=split` |
| `--split-dir=<dir>` | **v0.6.0:** Output directory for multi-chunk lazy split (`primary.wasm`, `chunk_*.wasm`, `manifest.json`) |
| `--clusters=<K>` | **v0.6.0:** Automatic balanced call-graph community clustering of cold functions into `K` lazy chunks |
| `--cluster-traces=a,b,...` | **v0.6.0:** Explicit feature trace JSONs defining named lazy chunks (`chunk_<a>`, `chunk_<b>`, `chunk_shared`, `chunk_rest`) |
| `--dts-out=<out.d.ts>` | **v0.6.0:** Emit strict TypeScript declarations (`WasmImports`, `WasmExports`, `instantiate`, optional `SplitWasmInstance`) |
| `--gc-data-profile` | **v0.4/v0.5:** zero untouched linear-memory `.data` blocks (32B/64B/256B, active + passive `start`-init) using `data_trace` & split out zero runs `>= 16 B` (in `--on-cold=split`, moves cold `.data` to `secondary.wasm`!) |
| `--prune-cold-blocks` | **v0.4/v0.5:** replace never-executed `if`/`else`/`br_table` switch arms with 1-byte `unreachable` using `block_trace` + cascade DCE to newly unreachable callees |
| `--opt` | **v0.5.0:** pure-Odin post-shake bytecode optimizer (peephole/CFG cleanup, size-guarded Dead-Argument Elimination, size-guarded tiny leaf inlining, dead-local compaction + type dedup) |
| `--superopt` | **v0.9.0:** pure-Odin union-find E-Graph algebraic superoptimizer (`i32`/`i64` identities, strength reduction, `rotl`/`rotr` synthesis, constant reassociation, pure `select` folding, LEB128-aware extraction) |
| `--inline-imports` | **v0.9.0:** replace pure `Math.*` imports (`sqrt`/`abs`/`floor`/`ceil`/`trunc`/`min`/`max`/`exp`/`log`/`sin`/`cos`) with pure-Wasm bodies -> 0-import standalone `.wasm` + unlocks `to-js` |
| `--cf-trampolines[=spec]` | **v0.10.0:** inject pre-compiled Cloudflare Workers callback trampoline pool (`__ws_cb.invoke_<sig>`) at the end of `table 0` (0 slot shift, 0 runtime `WebAssembly.Module()`; **DEFAULT ON** in `wasmshake edge`, opt-out via `--no-cf-trampolines`) |
| `--keep-funcs=i1,i2,...` | **v0.9.0:** force specific defined function indices hot under `--profile` (emitted by `wasmshake bisect`) |
| `--attest=<out.json>` | **v0.9.0:** emit deterministic SHA-256 provenance & subset proof manifest (`wasmshake/attest/v1`) verifiable via `wasmshake verify-attest` |
| `--reorder-funcs` | DFS call-graph + 1-byte LEB128 hot-callee function reordering (remaps all code/exports/elems/start/name indices). Shrinks the raw file, but can **grow** gzip (measured: +0.6% to +11% on some modules, −3.6% on others) because it moves similar functions out of gzip's 32 KB window. Off by default everywhere; `wasmshake auto` builds both and keeps it only if neither gzip nor brotli grows |
| `--prune-indirect-by-sig` | Signature-filtered `call_indirect` table pruning on closed tables |
| `--closed-tables` | Treat imported/exported tables as closed (opt-in for Emscripten/`wasm-bindgen`) |
| `--closed-table=<idx>` | Treat a specific table index as closed (repeatable) |
| `--trim-data-zeros` | Losslessly strip/split zero runs (`>= 16 B`) in active data segments |
| `--gc-relocs` | Coupled 3-way `CODE ↔ DATA ↔ TABLE` vtable & `.rodata`/`.data` GC via `--emit-relocs` (alias: `--gc-data-relocs`, implies `--trim-data-zeros`) |
| `--icf[=safe\|all]` | Fixed-point Identical Code Folding (`safe` default preserves fn-ptr equality; `all` folds address-taken too) |
| `--devirt` | Devirtualize single-target `call_indirect` (guarded, 100% trap-preserving) |
| `--devirt-unchecked` | Devirtualize single-target `call_indirect` (unchecked: `drop; call`) |
| `--trap-stub` | Use shared `unreachable` trap stub instead of sparse active `elem` splitting |
| `--keep-imports` | Do not drop unused function/tag imports |
| `--strip-custom` | Strip all custom sections (`name`, `producers`, relocs, debug, etc.) |
| `--strict-exports` | Error if any requested export name is not found in the module |
| `--report-json` | Emit machine-readable JSON shake + metadce (`prunedImports`) report to stdout |
| `--quiet` | Suppress human-readable summary report |

### v0.10.0 Built-In Cloudflare Workers Zero-`WebAssembly.Module()` Trampolines & Production 5-Codec Edge Image Transformer (`scripts/verify_v010_cf_trampolines.mjs`, `examples/edge-image-transform/`)

**v0.10.0** eliminates the exact Emscripten/Cloudflare Workers runtime Wasm codegen blocker that forced `dot-do/pglite` to fork Postgres from C source — **automatically at the binary + JS-glue level with ZERO source forks (and ON BY DEFAULT in `wasmshake edge`!)** — and hardens the flagship Cloudflare Workers Free-Tier Edge Image Transformer with real 12 MP JPEG, tiled 2048×1536 HEIC, AVIF output, EXIF auto-rotate, center-cropping, redirect SSRF re-validation, and HMAC-SHA256 signed URLs:

1. **Pre-Compiled Cloudflare Workers Callback Trampoline Pool (`src/wasm/trampolines.odin`, `--cf-trampolines[=spec]`, DEFAULT ON in `wasmshake edge`)**:
   - Inspects `table 0` (`funcref`) and reserves a compact trampoline pool at the **end** of the table (growing `table.min` safely, **0 existing slot shifts**; creates exported `__indirect_function_table` only when explicitly forced on a table-less module).
   - Default 22-slot pool (`v:2,vi:4,vii:4,viii:2,ii:4,iii:4,iiii:2`) adds only **`+454 B` raw (`+227 B` gz)**: one `__ws_cb.invoke_<sig>(slot_idx, ...)` import per signature + tiny ~8-byte defined trampolines + one active `elem` segment, emitting a `trampolines` slot manifest in `edge-manifest.json` / `--report-json` and auto-wiring strict-TS trampoline runtime into generated `worker.ts`.
   - **`wasmshake-plugin/cf-workers` (`packages/wasmshake-plugin/cf-workers.mjs`)**: exports `createCfTrampolineRuntime(manifest)` (`imports`, `addFunction`, `removeFunction`, `activeSlots`) and `patchEmscriptenForWorkers(jsSource)` (rewrites unmodified Emscripten `addFunction`/`removeFunction`/`convertJsFunctionToWasm`/`WebAssembly.instantiate`). Verified live in a strict `workerd` lockdown that **throws** on `WebAssembly.Module`, `WebAssembly.compile`, `WebAssembly.compileStreaming`, `WebAssembly.instantiateStreaming`, `WebAssembly.instantiate(ArrayBuffer)`, `eval`, and `new Function`!

2. **Production-Hardened 5-Codec Cloudflare Workers Free-Tier `next-image-transformation` ([`examples/edge-image-transform/`](examples/edge-image-transform/))**:
   - **All 5 shaken codecs in ONE Free-Tier Worker**: `photon` (`122.1 KiB` gz) + `mozjpeg_dec` (`24.1 KiB` gz) + `webp_enc` (`55.8 KiB` gz) + `libheif` (`157.2 KiB` gz) + **`avif_enc` (`327.0 KiB` gz, down from `1,099.1 KiB` gz!)** + `worker.mjs` (`56.7 KiB` gz) = **`742.8 KiB` gzipped** (`591.5 KiB` brotli) — **72.5%** of the 1,024 KiB Cloudflare Free-Tier cap (**281.2 KiB headroom!**).
   - **Real High-Res Stress Tests (Strict `workerd` Lockdown)**:
     - **4000×3000 (12 MP) JPEG** → `800×600` WebP + ThumbHash in **`196.7 ms`** (peak linear RAM **`100.13 MiB`**; MozJPEG uses `47.4 MiB` vs Photon's `170.8 MiB` OOM!).
     - **2048×1536 Tiled Apple `.heic`** → `800×600` WebP + ThumbHash in **`155.1 ms`**; grand total peak linear RAM across **ALL 5 codecs simultaneously**: **`103.38 MiB / 128 MiB`**!
   - **Security & Production Extras**: Redirect-hop SSRF re-validation (`fetchWithSafeRedirects`, `redirect: 'manual'`, `302 → 169.254.169.254` blocked with `403`, loop `> 5` hops → `502`), `MAX_INPUT_BYTES` (15 MiB) & `MAX_PIXELS` (20 MP) → `413 Payload Too Large`, zero-dep EXIF Orientation `1..8` (`II`/`MM`) auto-rotate (`exif.ts`), `height` + `fit=cover|contain|scale-down` center-cropping, optional Web Crypto HMAC-SHA256 signed URLs (`env.SIGNING_SECRET` → `401`), and `?format=avif` / `Accept: image/avif` negotiation — **0 Node built-ins**, **0 `WebAssembly.compile`/`Module()`**, strict `tsc` **0 errors**!

### v0.9.0 Flagship Cloudflare Workers Free-Tier Edge Image Optimizer, E-Graph Superoptimizer, Component Model Shaker, Bisector, Math Inliner & Cryptographic Attestation (`scripts/verify_v09_ecosystem.mjs`)

**v0.9.0** turns `wasmshake` into a complete **edge-deployment, superoptimization, component-model, and verifiable-provenance toolchain** — zero external Odin dependencies, 0 `-vet` warnings, 0 memory leaks, and 100% live-verified:

1. **Flagship Showcase: Drop-In Cloudflare Workers Free-Tier `next-image-transformation` ([`examples/edge-image-transform/`](examples/edge-image-transform/)) + `wasmshake edge`**:
   - Replaces `coollabsio/next-image-transformation`'s **200+ MB Docker (`sharp`/`libvips`)** server with a **zero-Docker Cloudflare Workers Free-Tier** Worker supporting **PNG + JPEG + WebP + Apple `.heic` → Lanczos3 Resize → WebP / PNG / JPEG**, `Accept: image/webp` negotiation, `X-Image-Width/Height` + `X-Original-Width/Height`, optional Evan Wallace **ThumbHash** (`?thumbhash=1` → `X-ThumbHash`, `?meta=1` / `?format=json` → JSON), strict `ALLOWED_REMOTE_DOMAINS` + SSRF `403` guard, and `caches.default` caching — using **static `CompiledWasm` imports ONLY** (ZERO runtime `WebAssembly.compile`, ZERO Node polyfills, strict `tsc` 0 errors!).
   - **Verified Deployable Bundle & Codec Comparison**:
     - **Deployed Modular Edge Stack (`photon` + `webp_enc` + `libheif` + `worker.mjs`)**: `3,654.9 KiB → 838.9 KiB` raw | **`336.6 KiB` gzipped** (**32.9%** of 1,024 KiB Cloudflare Free-Tier cap, **687.4 KiB headroom!**) | **`275.8 KiB` brotli** | Peak Wasm RAM: **`33.75 MiB / 128 MiB`** (3 memories).
     - **Shaken FFmpeg (`@ffmpeg/core` 30.64 MiB → "only the good parts")**: `30.64 MiB → 996.5 KiB` raw (`-96.82%`) | **`9.75 MiB → 443.5 KiB` gzipped** (`-95.56%`, fits under 1 MiB CF Free-Tier cap!) | **`7.94 MiB → 369.6 KiB` brotli** (`-95.46%`) | `22,108 → 1,028` funcs in 273 ms with **100% byte-identical WebP parity**!
   - **`wasmshake edge <in.wasm> -o <out_dir>`**: chains `preinit` → `shake` (`--trim-data-zeros`, plus `--prune-cold-blocks` with a profile), **proven fail-stop by `verify-shake` before anything is written** (pass `--host-table-calls` for Emscripten modules, which export their table; the proof and its scope are recorded in `edge-manifest.json`) → strict `dts`. `--opt` adds `--opt --superopt --icf=safe` (about 0.4% smaller gzipped on photon) and marks the build unverified, because the checker doesn't model those rewrites yet. `--shrink-memory` lowers the initial memory (not fail-stop: `memory.size` changes). It statically enforces Cloudflare Workers `< --budget-kb` gzipped & `< 128 MiB` initial RAM caps, and emits `wrangler.toml`, `worker.ts`, `shaken.wasm`, `shaken.d.ts`, `env.d.ts`, and `edge-manifest.json`.

2. **Automatic `O(log N)` Binary Bisector (`npx wasmshake bisect`, `packages/wasmshake-plugin/bisect.mjs`)**:
   - Delta-debugging / binary search over pruned cold sets (`--mode=funcs|blocks|data`) against any check script (exit 0 = pass, non-0 = divergence/trap), pinpointing exact minimal culprit IDs in `~ceil(log2 N)` steps (`10` steps on 127 cold funcs; `9` steps on 64 cold `.data` blocks!) and emitting ready-to-use `--keep-funcs=...` + patched `trace.json`.

3. **Pure-Odin E-Graph Algebraic Superoptimizer (`src/wasm/egraph.odin`, `--superopt`)**:
   - Bounded union-find equality saturation over pure Wasm basic-block expression trees (`i32`/`i64` identities, constant reassociation, `x * 2^k → x << k`, `x + x → x << 1`, `(x << k) | (x >>> (32 - k)) → i32.rotl`, `~~x → x`, `select(x, x, c) → x`) with LEB128-aware minimum-byte extraction. Verified across **1,200 / 1,200** differential fuzz cases (`0` failures!) + self-hosted `wasmshake.wasm` byte-for-byte parity.

4. **WebAssembly Component Model Shaker (`src/wasm/component.odin`, `wasmshake component`)**:
   - Parses Component Model binaries (`00 61 73 6D 0D 00 01 00`), resolves component exports → `canon lift` → `alias core export` → `core instance`, prunes unrequested component exports & dead WIT adapters, shakes every embedded Core Module (section ID `1`) & nested Component (section ID `4`), and re-encodes a valid Component binary.

5. **Pure-Wasm Math/Import Inliner (`src/wasm/inline_imports.odin`, `--inline-imports`)**:
   - Replaces imported pure `Math.*` functions (`sqrt`/`abs`/`floor`/`ceil`/`trunc`/`min`/`max` via exact 0-ULP native IEEE-754 ops; `exp`/`log`/`sin`/`cos` via Cody-Waite + high-precision minimax polynomials, max error `4.30e-14`) with self-contained Wasm bodies — dropping imports to **`0`** and unlocking `wasmshake to-js` on math-heavy modules!

6. **Cryptographic Provenance & Subset Attestation (`src/wasm/attest.odin`, `wasmshake attest` & `verify-attest`)**:
   - Emits deterministic SHA-256 `wasmshake/attest/v1` manifests binding `input_sha256`, `output_sha256`, exact shake flags, optional `leadin_receipt_sha256`, and `structural_subset_proof` (`no_new_imports`, `no_new_exports`, `func_count_bounded`). `wasmshake verify-attest` independently re-hashes AND deterministically re-executes the shake to prove **byte-for-byte reproducibility** (`REPRODUCIBLE & VERIFIED`), failing closed on any 1-byte tamper!

### v0.8.0 Autonomous Tiering, CLI, PR Bloat-Diff Action, & Differential Fuzzing (`scripts/verify_v08_complete.mjs` + `scripts/fuzz_wasmshake.mjs`)

**v0.8.0** makes `wasmshake` **zero-config, multi-target adaptive, CI-native, and fuzz-hardened** — all zero-dependency in pure Odin + Node ESM, with 100% live differential parity and strict `tsc --noEmit --strict --noUncheckedIndexedAccess --exactOptionalPropertyTypes`:

1. **Multi-Target Adaptive Tiering (`wasmshake tier`)**:
   - From a single `.wasm`, emits a complete adaptive bundle directory (`app.wasm` shaken with `--opt --icf=safe --trim-data-zeros` + automatic `--defrag-relocs` when relocs are present, `app.csp.mjs` zero-Wasm synchronous pure-JS fallback when MVP-compatible, `app.<gpu_func>.wgsl` WebGPU compute shader when `--gpu-func` is liftable, `manifest.json`, and a tiny `< 2 KB` zero-dep `loader.mjs` + strict `loader.d.ts`).
   - `load()` automatically detects `navigator.gpu` (`"webgpu"`), `WebAssembly` (`"wasm"`), or strict-CSP / `WebAssembly = undefined` (`"js-csp"`), returning a strictly typed unified handle `{ tier, exports, instance?, gpu? }`.
   - Live-verified across all 3 tiers (`wasm` === `js-csp` === `webgpu`), including real `--emit-relocs` 120-lang highlighter (`971,015 B → 11,754 B` `app.wasm` + `42,658 B` `app.csp.mjs`, 100% identical HTML with `globalThis.WebAssembly = undefined`) and SIMD binaries (clean `cspJs` skip in `manifest.json`).

2. **Autonomous One-Command CLI (`npx wasmshake auto` in `packages/wasmshake-plugin`)**:
   - `packages/wasmshake-plugin` now ships `"bin": { "wasmshake": "./cli.mjs" }` (`auto`, `inspect`, `bloat`, `dts`, `shake`, plus full native forwarding & in-process `wasmshake.wasm` fallback).
   - `wasmshake auto --wasm=<in.wasm> --run=<train.mjs> --out=<out_dir> [--check=<unseen.mjs> ...] [--host-table-calls] [--split] [--preinit] [--markdown] [--json]` (fail-stop flags only, proven with `verify-shake`, held-out `--check` workloads) automatically instruments with `--trace-data --trace-blocks --trace-mem-hwm`, hooks `WebAssembly.Instance`/`instantiate` transparently via Node `--import` (zero trace boilerplate in `<workload.mjs>`!), shakes + emits strict `shaken.d.ts` + optional `--split`, re-runs `<workload.mjs>` against BOTH original and shaken binaries to **prove 100% live differential parity**, and prints a PR-ready Markdown table:
     - **120-lang Odin highlighter**: `452,557 B → 9,293 B (-97.9%)`, Brotli `36,051 B → 3,533 B (-90.2%)`, `136 → 11` funcs, `100%` live parity
     - **`@silvia-odwyer/photon-node` (1.88 MB Rust)**: `1,881,634 B → 60,574 B (-96.8%)`, Brotli `518,175 B → 31,071 B (-94.0%)`, `2,283 → 101` funcs, `100%` live parity

3. **One-Line PR Bloat-Diff GitHub Action (`.github/actions/wasmshake-pr/`)**:
   - Zero-dependency composite GitHub Action comparing base vs PR `.wasm` binaries via `wasmshake inspect` + `wasmshake bloat`, posting a Markdown PR comment with exact raw & Brotli-11 byte deltas, **Top-5 dominator retainers**, measured actionable optimization flags (`--gc-relocs`, `--prune-indirect-by-sig`, `--icf`, `--trim-data-zeros`, `--strip-custom`), and an optional `fail-on-increase-kb` CI size budget gate.
   ```yaml
   - uses: sudo-kw/wasmshake/.github/actions/wasmshake-pr@v0.8.0
     with:
       base: dist/base.wasm
       head: dist/pr.wasm
       fail-on-increase-kb: "10"
   ```

4. **1,200-Case Seeded Differential Fuzzer (`scripts/fuzz_wasmshake.mjs`)**:
   - Generates **1,200 deterministic spec-valid Wasm modules** across 22 control-flow, numeric, memory, table, DAE/ICF/inline, multi-value `s33`, bulk-memory, passive-data, multi-table, and trap-boundary families, verifying `shake --prune-indirect-by-sig --devirt --icf=safe --opt --trim-data-zeros --reorder-funcs` (1,200 cases), `specialize` (1,030 cases), 2-module multi-memory `fuse` (400 cases), and `to-js` (1,200 cases) with **0 failures** in ~4.6s.
   - **Real Bug Caught & Fixed**: Discovered and fixed a 1-ULP IEEE-754 double-rounding bug in `to-js` (`f32.convert_i64_s` / `f32.convert_i64_u` on 64-bit witnesses like `0x4000004000000001n`), replaced with exact sticky-bit single rounding (`_f32FromS64` / `_f32FromU64`) and locked in with a permanent Odin unit test (`test_to_js_f32_convert_i64_single_rounding`).

### v0.7.0 Frontier Breakthroughs (`scripts/verify_v07_frontiers.mjs`)

**v0.7.0** pushes `wasmshake` beyond download size into **runtime RAM compaction, zero-Wasm CSP execution, zero-copy JS bridges, and WebGPU WGSL compute lifting** — all zero-dependency in pure Odin, bundled in self-hosted `wasmshake.wasm`, and live-verified with 100% output parity and strict `tsc --noEmit --strict --noUncheckedIndexedAccess --exactOptionalPropertyTypes`:

1. **Linear-Memory Defragmentation & RAM Compaction (`wasmshake defrag` + `instrument --trace-mem-hwm`)**:
   - **Relocation-Exact `.data` Compaction (`--defrag-relocs`)**: Packs live `DATA` symbols tightly from a low aligned base (preserving 1..16B natural alignment), merges overlapping aliases into atomic clusters, rewrites every `R_WASM_MEMORY_ADDR_{LEB,SLEB,I32,REL_SLEB,LEB64,SLEB64,I64,REL_SLEB64}` in `reloc.CODE` / `reloc.DATA` / `reloc.GLOBAL` (preserving addends), updates `__data_end` / `__heap_base` / `__stack_pointer`, lowers `memory[0].min` tightly, and strips relocs cleanly!
   - **Dynamic Working-Set Min-Page Tightening (`--trace-mem-hwm` + `--shrink-memory-min=<pages|auto>`)**: Shrinks bloated initial `memory[0].min` reservations on stripped binaries while keeping `max` growable!
   - **Live V8 RAM (`memory.buffer.byteLength`) results**:
     - `tqc_relocs.wasm` (`tq_schema_diff`): **1,536 KiB → 512 KiB (-66.7% init RAM)**, `1,469` relocs patched, 100% SQL parity
     - `120-lang highlighter` (2/120 langs): **1,600 KiB → 256 KiB (-84.0% V8 RAM)**, `.data` span **560,460 B → 139,176 B (-75.2%)**, 100% HTML parity
     - `rust_dyn_trait.wasm` (`run_filter_01`): **128 KiB → 64 KiB (-50.0% V8 RAM)**, `.data` span **42,232 B → 1,060 B (-97.5%)**, 100% parity
     - Stripped `@tensorflow/tfjs-backend-wasm`: **16.00 MiB → 128 KiB (-99.2% initial RAM)** | `@imagemagick/magick-wasm`: **16.00 MiB → 9.31 MiB (-41.8%)**

2. **Micro-Wasm → Zero-Page Synchronous Pure-JS Compiler (`wasmshake to-js`)**:
   - Compiles MVP (+ sign-ext, saturating trunc, bulk memory, table ops, multi-value) `.wasm` modules directly into self-contained, synchronous ESM JavaScript (`createInstance(imports)`) + strict `.d.ts` (`SyncMemory`), sizing single-page buffers tightly (`4 KB` vs `64 KB`) and failing closed cleanly on `v128` SIMD / Atomics / EH!
   - **Strict CSP proof (`globalThis.WebAssembly = undefined`)**:
     - Specialized `apply_filter` (`95 B` Wasm → `7.6 KB` sync JS, `64 KB → 4 KB` RAM): 100% parity
     - Specialized Odin `nn_kernels` GELU (`398 B` Wasm → `8.9 KB` sync JS): 100% bit-exact `f32` parity
     - Shaken `120-lang highlighter` (`12.8 KB` Wasm → `43.7 KB` sync JS, 17 funcs): 100% HTML parity
     - Shaken `c_lib` (`836 B`) + real Rust `photon-node` (`grayscale`, 912 funcs, multi-value returns): 100% RGBA pixel parity!

3. **Zero-Copy Typed-Array Bridge Synthesizer (`wasmshake bridge`)**:
   - Generates minimal ESM wrappers (`u8()`/`i32()`/`u32()`/`f32()`/`f64()` cached views that auto-refresh on `memory.grow` detachment, zero-copy `writeBytes`/`readBytes`/`writeUtf8`/`readUtf8`/`writeF32`/`readF32`, auto-wired `malloc`/`free`/`__wbindgen_malloc`/`*_alloc` helpers, and strongly-typed export passthroughs) + strict `.d.ts`!
   - Live-verified on shaken `120-lang highlighter`, shaken `tinyquery` (`tq_alloc_input`), and `memory.grow` detachment + strict `tsc` (`0` errors).

4. **Hot Wasm Numeric/SIMD Loop → WebGPU WGSL Compute Shader Lifter (`wasmshake gpu-lift`)**:
   - Lifts scalar `f32`/`i32` loops, `v128` SIMD `f32x4`/`i32x4` vector loops (`array<vec4<f32>>`), and byte-level RGBA pixel kernels (`i32.load8_u`/`i32.store8` coalesced into race-free `array<u32>`) into spec-valid `@compute @workgroup_size(64)` WGSL shaders + strictly typed TypeScript launchers (`runOnWebGPU` + transparent `runWithFallback` to CPU-Wasm), failing closed cleanly on calls, `call_indirect`, `memory.grow`, and loop-carried dependencies!
   - **Live bit-exact WGSL parity**: `nn_relu_scale` (`546 B` `.wgsl`, 64/64 bit-exact), `simd_saxpy` (`636 B` `.wgsl`, 64/64 bit-exact), `rgba_grayscale` (`1,210 B` `.wgsl`, 64/64 pixels bit-exact), all `launcher.ts` verified with strict `tsc`!

### v0.6.0 Supercompiler Breakthroughs (`scripts/verify_v06_supercompiler.mjs`)

**v0.6.0** transforms `wasmshake` from a WebAssembly tree-shaker into a **zero-dependency WebAssembly binary supercompiler, multi-chunk splitter, polyglot linker, and strict TypeScript `.d.ts` emitter** — all verified live in V8 (`WebAssembly.validate === true`, 100% live output parity, and `tsc --noEmit --strict --noUncheckedIndexedAccess --exactOptionalPropertyTypes`):

1. **Full Strict TypeScript Typesafety (`wasmshake dts` + `generateDtsInProcess` + `emitDts`)**:
   - Emits `WasmImports`, `WasmExports` (ONLY surviving exports — calling any pruned export is a **compile-time TypeScript error** proven with `@ts-expect-error`!), `Readonly<WebAssembly.Global<...>>` vs mutable `WebAssembly.Global<...>`, multi-value tuple returns (`readonly [number, bigint]`), `name`-section parameter names, `instantiate(...)`, and typed `SplitWasmInstance<HotExports, ColdChunkExports>` when `--split-manifest` is given.
   - Bundled in self-hosted `wasmshake.wasm` (`generateDtsInProcess` byte-for-byte identical to native CLI), Vite/Rollup/esbuild `emitDts: true | string`, and `wasmshake-plugin/client` (`*.wasm?shake`).
2. **Binary Supercompilation / Partial Evaluation (`wasmshake specialize`)**:
   - Futamura projection #1 directly on raw `.wasm` binaries (zero source code): propagates constant `i32`/`i64`/`f32`/`f64` arguments through locals, immutable globals, arithmetic/bitwise/comparison/conversion ops, **read-only linear memory `.data` loads**, `select`, `br_if`, `if`/`else`, `br_table` switch ladders, and bounded transitive internal callees, narrowing exported signatures & `.d.ts` automatically (or preserving ABI with `--keep-signature`).
3. **Multi-Chunk Co-Execution Lazy Splitting (`wasmshake split --clusters=K` / `--cluster-traces=...`)**:
   - Generalizes 2-way splitting into `K`-way feature-clustered or automatic call-graph-clustered lazy chunks (`primary.wasm` + `chunk_*.wasm` + `manifest.json`) with synchronous on-demand chunk loading (`instantiateMultiSplitWasmSync` / `instantiateMultiSplitWasm`) and async `prefetchChunk(name)`.
4. **Polyglot Cross-Language Wasm Fusion (`wasmshake fuse`)**:
   - Fuses 2+ `.wasm` modules from different languages (Odin + Rust + C) into **ONE single WebAssembly Multi-Memory + Multi-Table binary** — rewriting every load/store/bulk-memory/SIMD/atomic `memarg`, `memory.size`/`grow`/`copy`/`fill`/`init`, active `.data`, and `call_indirect`/`table.*`/active `.elem` index cleanly, deduplicating identical imports, and running cross-language `--icf=safe --opt --trim-data-zeros --reorder-funcs`.

| v0.6.0 Frontier | Real-World Target | Observed Result (Live V8 + Strict `tsc`) |
|---|---|---|
| **1. Strict `.d.ts`** | `c_lib.wasm` shaken + rich multi-value/globals + `magick` split manifest | Native CLI == `wasmshake.wasm` byte-for-byte; `@ts-expect-error` proves pruned exports, readonly global writes, extra specialized args & invalid `ChunkName` are compile-time TS errors |
| **2A. Specialize (RO `.data` + `br_table`)** | 4-filter dispatcher (`apply_filter:3=2`) | `355 B → 95 B` (**`-73.2%`**), `5 → 2` funcs, `switchesFolded=1`, `loadsFolded=1`, narrowed 3-arg `.d.ts`, 100% parity |
| **2B. Specialize (Odin ML)** | Odin `nn_kernels` 5-op dispatcher (`run_op:0=1` GELU) | `5,078 B → 398 B` (**`-92.2%`**), dead `odin_env.exp` import pruned (`1 → 0`), 100% bit-exact `f32` parity |
| **2C. Specialize (Rust)** | `@silvia-odwyer/photon-node` `resize(Nearest=1)` | 5-filter `br_table` collapsed (`switches=1, ifs=4, deadArms=14`), narrowed 3-arg `.d.ts`, 100% live RGBA pixel parity |
| **3. Multi-Chunk Split** | `@imagemagick/magick-wasm` (`14.92 MiB`, `--cluster-traces=blur,rotate`) | Primary **`706.1 KiB`** (**`-95.38%`**, `165.7 KiB` br11); `chunk_blur=39.0 KiB`, `chunk_rotate=4.0 KiB`, `chunk_shared=0.8 KiB`; live loaded: `[] → [chunk_blur, chunk_shared] → [+chunk_rotate]` (`14.38 MiB` `chunk_rest` NEVER loaded!), 100% RGBA parity |
| **4. Polyglot Fusion** | **Odin** TinyQuery (`51.8 KiB`) + **Rust** Photon (`13.3 KiB`) + **C** SIMD (`226 B`) | **ONE `66.6 KiB` (`26.7 KiB` br11)** 3-memory / 4-table `.wasm` + strict `.d.ts`; SQL transpile + RGBA resize/grayscale + C SIMD `dot4` execute simultaneously in **1 `WebAssembly.Instance`** with 100% exact parity |

---

### v0.5.0 Breakthroughs & 8 Real-World TypeScript Showcases (`examples/real-world-ts/`)

**v0.5.0** breaks through the **startup initialization wall** (`__wasm_call_ctors`, `OrtInit`, ONNX protobuf parsing & graph optimization, `tfjs` init, `libheif` decoder registration) with **4 pure `.wasm → .wasm` zero-source levers**:

1. **Wizer-Style Build-Time Pre-Initialization (`expose-globals` + `preinit` + `wasmshake-plugin/preinit`)**: Exports internal mutable scalar globals (`__ws_g_<idx>`) + memory (`__ws_mem`), snapshots post-init globals & sparse non-zero linear memory into compact `WSS1` binary format, raises `memory[0]` min pages if needed, patches mutable global initializers to exact constants, neutralizes `--drop-start` and `--noop=fn[=ret]` one-shot init functions, and reconstructs zero-trimmed active `.data` segments. Following up with inference-only trace + shake eliminates ~17,400 unused ONNX Runtime functions (kernel registration + ONNX protobuf parser + graph optimizer) AND shrinks startup latency by **13–26×**!
2. **Finer-Grained `.data` Tracing (`--data-block=32` / `64`)**: Upgraded 2-level `64×64` `br_table` bitmask dispatch supports up to `4,096` packed `i64` globals (`262,144` blocks = **16 MiB @ 64 B** or **8 MiB @ 32 B**), shaving an extra `10–55 KB` off multi-MB C++/Rust `.data` sections.
3. **Pure-Odin Post-Shake Bytecode Optimizer (`--opt`)**: Iterative peephole & CFG cleanup (`nop`, `const/local.get/global.get + drop`, `local.tee + drop`, empty `else`, empty `if`, untargeted void `block`, `if unreachable else B end`), size-guarded Dead-Argument Elimination (DAE) on internal non-address-taken functions, and size-guarded tiny leaf function inlining (`<= 16 B`, 0 locals, no control flow).
4. **Function Reordering (`--reorder-funcs`, opt-in)**: Packs frequently-called functions into 1-byte LEB128 slots (`< 128`) and orders remaining functions by DFS call-graph locality + `(type, size)` clustering. This shrinks the raw file; the compressed effect depends on the module and can be negative, so measure (or let `auto` decide).

Every row below is verified by `examples/real-world-ts/run_all.mjs` (plus `scripts/verify_v05_preinit_opt.mjs`): `tsc --noEmit` (`0` errors across all 8 `.ts` scripts), `wasmshake check`, `WebAssembly.validate(buf) === true`, AND **100% live output parity on unseen inputs**:

| TypeScript Showcase (`examples/real-world-ts/`) | Real-World Library | Original | v0.3.0 | v0.4.0 | **v0.5.0** | **Saved** | **v0.5 Brotli** | **Startup (Orig → v0.5)** |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| [`01-tinyquery-transpile.ts`](examples/real-world-ts/01-tinyquery-transpile.ts) | TinyQuery SQL Transpiler (Odin) | `2.13 MiB` | `478.3 KiB` | `57.7 KiB` | **`56.2 KiB`** | **`-97.42%`** | **`23.4 KiB`** | `3.84 → 0.48 ms` |
| [`02-photon-resize-gray.ts`](examples/real-world-ts/02-photon-resize-gray.ts) | `@silvia-odwyer/photon-node` (Rust) | `1.79 MiB` | `358.1 KiB` | `16.2 KiB` | **`16.2 KiB`** | **`-99.12%`** | **`6.0 KiB`** | `4.24 → 1.90 ms` |
| [`03-heic-decode.ts`](examples/real-world-ts/03-heic-decode.ts) | `libheif-js` HEIC → RGBA (C++)* | `1.39 MiB` | `468.9 KiB` | `271.8 KiB` | **`266.6 KiB`** | **`-81.26%`** | **`85.6 KiB`** | `17.26 → 12.30 ms` |
| [`04-onnx-cnn-infer.ts`](examples/real-world-ts/04-onnx-cnn-infer.ts) | `onnxruntime-web` Vision CNN (**Preinit**) | `14.16 MiB` | `4.09 MiB` | `2.95 MiB` | **`166.2 KiB`** | **`-98.85%`** | **`54.1 KiB`** | `161.24 → 12.38 ms` |
| [`05-tfjs-conv2d.ts`](examples/real-world-ts/05-tfjs-conv2d.ts) | `@tensorflow/tfjs-backend-wasm` (**Preinit**) | `414.6 KiB` | `68.6 KiB` | `26.6 KiB` | **`24.3 KiB`** | **`-94.15%`** | **`10.7 KiB`** | `3.36 → 3.17 ms` |
| [`06-magick-resize.ts`](examples/real-world-ts/06-magick-resize.ts) | `@imagemagick/magick-wasm` Resize+Gray | `14.92 MiB` | `3.01 MiB` | `224.4 KiB` | **`214.6 KiB`** | **`-98.60%`** | **`73.1 KiB`** | `56.71 → 22.86 ms` |
| [`07-swc-strip-types.ts`](examples/real-world-ts/07-swc-strip-types.ts) | `@swc/wasm-web` TS → JS (Rust) | `17.73 MiB` | `2.77 MiB` | `778.9 KiB` | **`772.2 KiB`** | **`-95.75%`** | **`202.3 KiB`** | `60.07 → 23.35 ms` |
| [`08-highlighter-2langs.ts`](examples/real-world-ts/08-highlighter-2langs.ts) | 120-lang Highlighter (`--gc-relocs`) | `442.0 KiB` | `423.9 KiB` | `11.6 KiB` | **`11.6 KiB`** | **`-97.37%`** | **`3.6 KiB`** | `0.74 → 0.56 ms` |

*\*`libheif-js` with Wizer-style C-API preinit (`--noop=R,aa`, verified in `scripts/verify_v05_preinit_opt.mjs`) shrinks even further to **`244.4 KiB` (`-82.82%`) / `77.1 KiB` Brotli-11** with **`13.48 ms → 6.51 ms`** startup and 100% exact RGBA pixel parity!*

**Lazy Split (`--on-cold=split --gc-data-profile`) Cold `.data` Restoration (100% live hot + lazy cold parity):**
> Not fail-stop: these numbers held on their workloads, but the fuzzer found wrong answers for split + data pruning on inputs the profile missed (see `verify-shake` below), and `verify-shake --secondary` rejects it. Use plain `--on-cold=split` where results must be correct.

- **`@imagemagick/magick-wasm`**: `14.92 MiB → 704.8 KiB` primary (**`-95.39%`** initial payload!), moving **`2.42 MiB`** of cold `.data` to `secondary.wasm` (restored automatically on first lazy `blur` + `rotate` call!)
- **`onnxruntime-web`**: `14.16 MiB → 4.20 MiB` primary (**`-70.35%`** initial payload!), moving **`663.0 KiB`** of passive `.data` to `secondary.wasm` active segments (restored automatically on first lazy Transformer Block inference!)

### Bundler Plugin (`wasmshake-plugin`)

Zero-config post-AST-DCE plugins for **Vite**, **Rollup**, **Rolldown**, and **esbuild** live in [`packages/wasmshake-plugin/`](packages/wasmshake-plugin/) (see [`packages/wasmshake-plugin/README.md`](packages/wasmshake-plugin/README.md)):

```ts
// vite.config.ts (also works in rollup.config.mjs / rolldown.config.mjs)
import { defineConfig } from 'vite';
import { wasmshakeVitePlugin } from 'wasmshake-plugin/vite';

export default defineConfig({
  plugins: [
    wasmshakeVitePlugin({
      wasmPath: './src/assets/module.wasm',
      assetName: 'module.wasm',
      pruneIndirectBySig: true,
      trimDataZeros: true,
      stripCustom: true,
      stripDeadImportStubs: true,
    }),
  ],
});
```

```js
// esbuild
import * as esbuild from 'esbuild';
import { wasmshakeEsbuildPlugin } from 'wasmshake-plugin/esbuild';

await esbuild.build({
  entryPoints: ['src/index.ts'],
  bundle: true,
  format: 'esm',
  outdir: 'dist',
  plugins: [
    wasmshakeEsbuildPlugin({
      wasmPath: './src/module.wasm',
      assetName: 'module.wasm',
      pruneIndirectBySig: true,
      trimDataZeros: true,
      stripCustom: true,
    }),
  ],
});
```

### Library Author Guide: `--emit-relocs` + `--gc-data-relocs`

Stripped `.wasm` binaries merge all static constants into opaque active `.data` segments, so tree-shakers can strip dead functions and zero runs (`--trim-data-zeros`) but cannot identify dead non-zero `.rodata` (lookup tables, syntax grammars, RTTI). To let downstream apps tree-shake dead `.rodata` as well:

1. **Export independent operations separately** rather than routing all features through a single runtime string-dispatch table.
2. **Link with `wasm-ld --emit-relocs`** so `linking`, `reloc.CODE`, and `reloc.DATA` custom sections preserve exact `DATA` symbol boundaries:
   - **Odin**: `odin build . -target:js_wasm32 -o:size -extra-linker-flags:"--emit-relocs --gc-sections"`
   - **C / Clang**: `clang --target=wasm32 -Os -Wl,--emit-relocs,--gc-sections,--no-entry ...`
   - **Rust**: `RUSTFLAGS="-C link-arg=--emit-relocs" cargo build --target wasm32-unknown-unknown --release`
3. **Shake with `--gc-data-relocs --strip-custom`** (or `gcDataRelocs: true` in `wasmshake-plugin`). `wasmshake` traces transitive `DATA` symbol reachability from live functions, zeros dead symbols in place (zero address shifts), splits them out with `--trim-data-zeros`, and strips the relocation custom sections from the output binary.

---

## v0.3.0: Cracking 15–20 MB Browser ML & Monolithic C++/Rust Wasm

Monolithic C++ ML runtimes like `onnxruntime-web` (14.85 MB, 17,733 functions, 22,787 table slots) register 400+ operator kernels at startup into a single giant function table, causing static-only tree-shakers to keep **~99.9%** of the binary even when your `.onnx` model only uses 6 operators.

**WasmShake v0.3.0** solves this with zero source changes and zero multi-memory requirements:
1. **`wasmshake instrument <in.wasm> -o <inst.wasm>`**: Injects `ceil(N / 64)` packed mutable `i64` bitmask globals (only 278 globals for 17,733 functions — zero linear-memory collision, zero JS imports, works on shared-memory threads, Memory64, Emscripten, `wasm-bindgen`, SIMD, EH) + 3 introspection exports (`__wasmshake_num_funcs`, `__wasmshake_get_mask`, `__wasmshake_reset`).
2. **`--profile=<trace.json> --on-cold=trap`**: Deletes unreferenced cold functions completely, collapses all referenced cold functions into **one shared 3-byte `unreachable` stub per canonical signature** (zero table-index shifts, zero export breakage), and prunes cold-only imports/globals/types.
3. **`--profile=<trace.json> --on-cold=split --split-out=<secondary.wasm>`**: True **on-demand synchronous lazy module splitting**! `primary.wasm` ships ONLY hot code + tiny ~12-byte lazy trampolines + ONE JS import (`__ws_split.load`). When only hot workloads run, `secondary.wasm` is **never fetched, compiled, or instantiated (`loadCount === 0`)**. On the first cold call (e.g., loading an unseen Transformer model, Gaussian blur, or JS minifier), `primary.wasm` synchronously instantiates `secondary.wasm` against `primary`'s live memory, globals, tables, tags, and hot functions (`loadCount === 1`) and executes with **100% bit-exact parity** — zero async viralness!

### Heavy Browser ML & Monolithic C++/Rust Gauntlet (Live Node.js v26.8.1 Parity)

Reproducible via `node scripts/verify_ml_gauntlet.mjs` (every row passes `wasmshake check`, `WebAssembly.validate === true`, and **100% bit-exact float32 tensor / RGBA pixel / JS output parity** on unseen inputs + lazy cold fallback!):

| Library | Raw Orig | Static Only | PGO `--on-cold=trap` (Raw / Brotli-11) | PGO `--on-cold=split` Primary (Raw / Brotli-11) | Lazy Secondary | Hot / Orig Funcs | V8 Compile Speedup | Live Output Parity |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| **`onnxruntime-web`** (C++ SIMD+Threads) | 14.16 MiB | -0.09% | **4.64 MiB (-67.23%)** / **744.5 KiB (-68.88%)** | **4.85 MiB (-65.76%)** / **792.5 KiB (-66.87%)** | 9.56 MiB | 3,516 / 17,733 | **2.87×** (22.3ms → 7.8ms) | 100% Bit-Exact float32 (5 unseen Vision CNN → lazy Transformer) |
| **`@tensorflow/tfjs-backend-wasm`** (C++ SIMD) | 414.6 KiB | -0.15% | **70.3 KiB (-83.04%)** / **29.7 KiB (-71.46%)** | **80.7 KiB (-80.53%)** / **31.9 KiB (-69.37%)** | 345.7 KiB | 54 / 598 | **1.44×** (3ms → 2ms) | 100% Bit-Exact float32 (5 unseen Conv2D+ReLU → lazy MatMul+Sigmoid) |
| **`@imagemagick/magick-wasm`** (C++ Emscripten) | 14.92 MiB | -0.10% | **3.05 MiB (-79.58%)** / **1.09 MiB (-72.30%)** | **3.21 MiB (-78.46%)** / **1.13 MiB (-71.45%)** | 11.89 MiB | 362 / 14,216 | **5.32×** (17.8ms → 3.3ms) | 100% Exact RGBA Pixels (Resize+Grayscale → lazy Blur+Rotate) |
| **`@swc/wasm-web`** (Rust `wasm-bindgen`) | 17.73 MiB | -1.63% | **2.97 MiB (-83.26%)** / **748.3 KiB (-77.60%)** | **3.04 MiB (-82.88%)** / **763.3 KiB (-77.16%)** | 14.68 MiB | 850 / 17,611 | **6.23×** (21.5ms → 3.5ms) | 100% Exact JS (3 unseen TS→JS → lazy `minifySync`) |
| **Static `--emit-relocs` ML Kernels** (`nn_kernels.wasm`) | 45.4 KiB | — | **1.5 KiB (-96.60%)** via static `--gc-relocs` *(zero tracing!)* | — | — | 6 / 22 (3/9 table slots, 40.3 KB → 155 B `.rodata`) | — | 100% Bit-Exact float32 (5 unseen inputs) |

Drop-in lazy split instantiation via `wasmshake-plugin/split`:

```ts
import { instantiateSplitWasm } from 'wasmshake-plugin/split';

const { instance, getStats } = await instantiateSplitWasm(
  primaryBytes,
  () => secondaryBytes, // called synchronously ONLY on first cold function call!
  baseImports,
);
```

---

## Architecture

```
  input.wasm ──▶ parse_module (src/wasm/module.odin)
                      │  Exact section framing (1..9, 13 Tag, 12 DataCount, 10 Code, 11 Data, 0 Custom)
                      ▼
                 walk_expr (src/wasm/bytecode.odin)
                      │  Single-source-of-truth immediate-aware scanner, index rewriter, & devirtualizer
                      ▼
                 analyze_reachability (src/wasm/shake.odin)
                      │  Fixed-point worklist over exports, start, tags, globals, calls, ref.func,
                      │  call_indirect (conservative OR structural signature-filtered on closed tables)
                      ▼
                 zero-shift table pruning + index compaction + active .data optimization
                      │  • Dead table slots → sparse active elem runs (ref.null holes) OR shared `unreachable` stub
                      │  • Optional single-target call_indirect devirtualization (--devirt / --devirt-unchecked)
                      │  • Optional lossless active .data zero-run splitting & trimming (--trim-data-zeros)
                      │  • Optional relocation-guided dead .rodata/.data/.odinti GC (--gc-data-relocs)
                      │  • Compact funcs, imports, tags, globals, types (O(T) structural dedup), passive data, name section
                      ▼
  output.wasm ◀── encode_module (canonical LEB128, updated DataCount=12 before Code=10)
```

### Key Design Choices
- **Zero table-index shifting**: Compilers store function pointers (`Allocator_Proc`, vtables, callbacks) as raw `i32` table indices in linear memory and globals. `wasmshake` **never shifts runtime table indices**:
  - **Sparse active `elem` splitting (default)**: splits an in-bounds `flags=0` active element segment on a closed local table into contiguous live runs at exact original offsets, leaving dead slots as `ref.null func`.
  - **Shared `unreachable` trap stub (`--trap-stub` or fallback)**: when a segment cannot be safely split (passive, overlapping, multiple active segments, or indexed by `table.init`/`elem.drop`), dead slots point to a single 3-byte `()->()` stub (`00 00 0B`).
- **Sound exported/imported table handling (`--closed-tables`)**:
  - By default, any imported or kept-exported table (e.g., Emscripten / Rust `wasm-bindgen` `__indirect_function_table`) is treated as **OPEN** and all its entries stay live.
  - `wasmshake inspect` reports every table's `OPEN` vs `CLOSED` status and exact reason; library authors and bundlers who know JS never invokes arbitrary table slots can opt in via `--closed-tables` or `--closed-table=<idx>`.
- **Single-target `call_indirect` devirtualization (`--devirt` / `--devirt-unchecked`)**:
  - On closed tables, when a reachable `call_indirect` / `return_call_indirect` signature has exactly one live target slot `S` -> `$f`, `--devirt` rewrites it using multi-value `i32.const S; i32.eq; if (type $t) call $f else unreachable end` (zero scratch locals, 100% trap-preserving on wrong index!) and drops the now-unused table slot. `--devirt-unchecked` emits `drop; call $f`.
- **Active `.data` optimization (`--trim-data-zeros` & `--gc-data-relocs`)**:
  - `--trim-data-zeros` losslessly strips leading/trailing zeros and splits interior zero runs (`>= 16 B`) from active data segments with zero address shifts (reclaiming e.g. `396 KB` of `.bss` zeros on raw Odin and `56 KB` on `@swc/wasm-web`).
  - `--gc-data-relocs` parses `linking` + `reloc.CODE` + `reloc.DATA` from `wasm-ld --emit-relocs` builds, computes transitive reachability of individual `DATA` symbols from live functions, zeros dead symbols in place (zero address shifts), and splits them out with `--trim-data-zeros` — **cracking the active `.data` floor**.

---

## Multi-Language & Huge-Binary (13–23 MB) Stress Gauntlet

Tested across **5 compiled languages** (C/Clang, Rust, Zig, Go, Odin), **4 real-world production npm Wasm binaries** (`sql.js`, `esbuild-wasm`, `lightningcss-wasm`, `@swc/wasm-web`), and a **25,000-function / 16,500-type synthetic stress module** (exercising 3-byte `s33` blocktypes `> 16,384`, `try_table` + `throw` + tags, `return_call`, SIMD, `--devirt`, and `--trim-data-zeros`).

Every row below passed **`WebAssembly.validate(buf) === true`** in Node v26.8.1 (V8) AND **100% live differential execution** (plus byte-for-byte initial linear memory equality on `--trim-data-zeros` targets) via [`scripts/verify_corpus.mjs`](scripts/verify_corpus.mjs):

| Benchmark | Lang | Raw B (Delta) | Gzip-9 B (Delta) | Brotli B (Delta) | Funcs | Zeros Trimmed | Shake ms | Peak RSS | Inst ms (Orig→Shak) | Valid + Diff |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|:---:|
| `c_lib`: math+simd+sparse (closed+devirt+trim) | C (Clang) | 9,416 → **410 (-95.6%)** | 322 (-89.1%) | 290 (-89.0%) | 11→4 | 4,086 B | 0.5 | 1.7 MiB | 0.2 → 0.1 | PASS |
| `rust_lib` (stripped): sparse only | Rust | 55,113 → **5,326 (-90.3%)** | 3,036 (-85.3%) | 2,706 (-84.7%) | 113→1 | 4,094 B | 0.4 | 1.9 MiB | 0.2 → 0.1 | PASS |
| `rust_lib` (stripped): `dyn Trait` `rust_scale` | Rust | 55,113 → 43,832 (-20.5%) | 18,080 (-12.5%) | 15,288 (-13.3%) | 113→94 | 4,094 B | 0.9 | 2.1 MiB | 0.1 → 0.2 | PASS |
| `zig_lib`: simd+sparse (trim zeros) | Zig | 4,705 → **295 (-93.7%)** | 252 (-50.2%) | 223 (-53.8%) | 7→2 | 4,092 B | 0.2 | 1.7 MiB | 0.1 → 0.1 | PASS |
| `go_app.wasm` (3.1 MB): shake+trim | Go | 3,069,947 → 3,006,081 (-2.1%) | 856,544 (-2.1%) | 645,516 (-1.8%) | 2004→2003 | 0 B | 22.9 | 41.4 MiB | 2.8 → 4.8 | PASS |
| `tqc_relocs`: `schemaDiff` (`--gc-data-relocs`) | Odin | 933,138 → **163,812 (-82.4%)** | 74,398 (-66.8%) | 62,178 (-64.1%) | 449→184 | 423,770 B | 5.7 | 4.7 MiB | 0.8 → 0.3 | PASS |
| `tqc_relocs`: `tq_ping` (`--gc-data-relocs`) | Odin | 933,138 → **61 (-100.0%)** | 81 (-100.0%) | 65 (-100.0%) | 449→1 | 463,032 B | 4.9 | 4.2 MiB | 2.1 → 0.1 | PASS |
| `sql.js` (SQLite): closed+sig+trim | C/Emscripten | 688,280 → 688,171 (-0.0%) | 337,765 (-0.0%) | 290,822 (+0.0%) | 1970→1966 | 0 B | 8.1 | 7.4 MiB | 5.6 → 0.0 | PASS |
| `esbuild-wasm` (14 MB, 98k data segs): sig+trim | Go (npm) | 13,978,850 → 13,976,317 (-0.0%) | 3,754,830 (-0.0%) | 3,063,456 (+0.0%) | 5307→5306 | 0 B | 111.3 | 112.4 MiB | 9.2 → 9.5 | PASS |
| `lightningcss` (15.8 MB): closed+sig+trim | Rust (npm) | 15,844,785 → 15,844,597 (-0.0%) | 3,757,861 (-0.0%) | 2,460,733 (-0.0%) | 5483→5483 | 0 B | 137.1 | 108.2 MiB | 16.2 → 14.2 | PASS |
| `@swc/wasm-web` (18.6 MB, 17.6k funcs): `parseSync`+trim | Rust (npm) | 18,592,224 → 18,545,925 (-0.2%) | 5,558,041 (+0.1%) | 3,962,136 (+0.2%) | 17611→17595 | **56,362 B** | 165.3 | 124.0 MiB | 18.5 → 19.2 | PASS |
| `stress_25k` (22.9 MB, 25k funcs, 16.5k types): `cluster_0` | Synthetic 25k | 22,923,493 → **2,182,627 (-90.5%)** | 13,589 (-90.2%) | 5,746 (-90.0%) | 25000→2400 | **65,516 B** | **72.9** | **52.8 MiB** | 18.9 → **1.4** | PASS |

> **Honest multi-language finding on Rust `dyn Trait` / Go dispatch fanout**: On C, Zig, and Odin binaries with well-separated indirect signatures, signature-filtered `call_indirect` pruning removes 75–96% of unused subsystems. On Rust binaries heavy in `dyn Trait` / `Drop` (`@swc/wasm-web` has 1,260 table slots sharing `(i32,i32)->(i32)` and 364 slots sharing `(i32)->()`), or Go binaries where 5,288/5,307 functions share the uniform Go ABI `(i32)->(i32)`, signature-only indirect analysis over-approximates across vtables — though `wasmshake` still parses, validates, trims zero-runs (`56 KB` on SWC), and re-encodes 14–23 MB binaries in **73–165 ms** at **53–124 MiB peak RSS**.

---

## Real-World Production Results on TinyQuery (Odin `js_wasm32`)

Tested read-only against TinyQuery's production Odin Wasm binaries (already built with `wasm-ld --gc-sections --strip-all` + `wasm-opt -Oz`), via [`scripts/verify_tinyquery.mjs`](scripts/verify_tinyquery.mjs):
- `tq.wasm`: **2,524,457 B** raw | **959,506 B** gzip-9 | **744,212 B** brotli-11 (`1,549` defined funcs, `108` table slots)
- `tq-compiler.wasm`: **335,892 B** raw | **146,234 B** gzip-9 | **119,981 B** brotli-11 (`383` defined funcs, `22` table slots)

| Scenario | Raw B (Delta) | Gzip-9 B (Delta) | Brotli-11 B (Delta) | Funcs | Table Live | Shake ms | Inst ms | Valid + Diff |
|---|---:|---:|---:|---:|---:|---:|---:|:---:|
| `tq.wasm`: all exports (round-trip, sig) | 2,524,455 (-0.0%) | 959,495 (-0.0%) | 744,190 (-0.0%) | 1549→1548 | 107/108 | 31.4 | 2.4 | PASS |
| `tq.wasm`: compiler subset (conservative) | 924,531 (-63.4%) | 370,590 (-61.4%) | 298,447 (-59.9%) | 1549→792 | 108/108 | 20.6 | 1.3 | PASS |
| `tq.wasm`: compiler subset (sig + sparse-elem) | **542,440 (-78.5%)** | **222,802 (-76.8%)** | **183,437 (-75.4%)** | 1549→465 | 60/108 | 17.6 | 0.9 | PASS |
| `tq.wasm`: compiler subset (sig + trap-stub) | 542,506 (-78.5%) | 222,813 (-76.8%) | 183,351 (-75.4%) | 1549→466 | 60/108 | 15.8 | 0.9 | PASS |
| `tq.wasm`: transpile only (conservative) | 885,784 (-64.9%) | 355,921 (-62.9%) | 287,520 (-61.4%) | 1549→764 | 108/108 | 17.0 | 1.0 | PASS |
| `tq.wasm`: transpile only (sig + sparse-elem) | **495,611 (-80.4%)** | **203,153 (-78.8%)** | **168,908 (-77.3%)** | 1549→415 | 54/108 | 14.9 | 0.8 | PASS |
| `tq.wasm`: `schemaDiff` only (sig + sparse-elem) | **371,628 (-85.3%)** | **150,014 (-84.4%)** | **125,100 (-83.2%)** | 1549→216 | 48/108 | 16.3 | 0.5 | PASS |
| `tq.wasm`: `planMissBatch` only (sig + sparse-elem) | **683,406 (-72.9%)** | **270,539 (-71.8%)** | **220,639 (-70.4%)** | 1549→582 | 80/108 | 22.8 | 3.1 | PASS |
| `tq.wasm`: `--from-js` (transpile+diff, sig) | **570,297 (-77.4%)** | **234,414 (-75.6%)** | **192,661 (-74.1%)** | 1549→485 | 54/108 | 17.6 | 1.1 | PASS |
| `tq.wasm`: `tq_ping` only (sig + sparse-elem) | **254,162 (-89.9%)** | **101,520 (-89.4%)** | **83,140 (-88.8%)** | 1549→1 | 0/108 | 13.3 | 0.3 | PASS |
| `tq-compiler.wasm`: all exports (round-trip) | 334,126 (-0.5%) | 145,175 (-0.7%) | 119,192 (-0.7%) | 383→380 | 20/22 | 9.1 | 0.8 | PASS |
| `tq-compiler.wasm`: `schemaDiff` only (sig) | **172,270 (-48.7%)** | **76,238 (-47.9%)** | **63,888 (-46.8%)** | 383→161 | 9/22 | 5.5 | 0.4 | PASS |
| `tq-compiler.wasm`: `build` only (sig) | 262,749 (-21.8%) | 115,856 (-20.8%) | 96,751 (-19.4%) | 383→313 | 20/22 | 7.2 | 0.8 | PASS |
| `tq-compiler.wasm`: `tq_ping` only (sig) | **64,829 (-80.7%)** | **30,254 (-79.3%)** | **24,320 (-79.7%)** | 383→1 | 0/22 | 4.6 | 0.1 | PASS |

### v0.2.0 Breakthroughs: Coupled 3-Way `CODE ↔ DATA ↔ TABLE` Vtable GC, ICF, Bloat Profiler, Class-Method AST Shaking & Self-Hosted `wasmshake.wasm`

Verified live in [`scripts/verify_v02_breakthroughs.mjs`](scripts/verify_v02_breakthroughs.mjs) with `WebAssembly.validate` + live V8 differential execution:

#### 1. Cracking Rust `dyn Trait` & C++ Vtables via Coupled 3-Way `--gc-relocs`

When linked with `--emit-relocs`, `wasmshake` runs a **coupled 3-way fixed-point (`CODE ↔ DATA ↔ TABLE`)** over `reloc.CODE` and `reloc.DATA` (`R_WASM_MEMORY_ADDR_*`, `R_WASM_TABLE_INDEX_*`, `R_WASM_FUNCTION_INDEX_*`, `R_WASM_GLOBAL_INDEX_*`). Dead `dyn Trait` / C++ virtual methods whose vtables are unreachable are **100% eliminated even when all methods share the exact same signature**:

| Benchmark | Orig B | Sig-Only (Slots / Funcs / B) | 3-Way `--gc-relocs` (Slots / Funcs / B) | Delta vs Sig-Only | Live V8 |
|---|---:|---|---|---:|:---:|
| Rust 40-impl `dyn Filter` (all 80 methods same sig) | 71,959 | 80/80 slots · 82 fn · 47,864 B | **2/80 slots · 4 fn · 1,342 B** | **-97.2%** | PASS |
| C++ 30-subclass virtual hierarchy (all 60 methods same sig) | 45,007 | 60/60 slots · 62 fn · 36,074 B | **2/60 slots · 4 fn · 1,330 B** | **-96.3%** | PASS |
| Odin TinyQuery `tqc_relocs`: `tq_ping` | 933,138 | 0/22 slots · 1 fn · 67,036 B | **0/22 slots · 1 fn · 61 B** | **-99.9%** | PASS |
| Odin TinyQuery `tqc_relocs`: `schemaDiff` | 933,138 | 9/22 slots · 183 fn · 190,125 B | **5/22 slots · 178 fn · 163,424 B** | **-14.0%** | PASS |
| Odin TinyQuery `tqc_relocs`: `build` | 933,138 | 20/22 slots · 369 fn · 291,248 B | **20/22 slots · 367 fn · 276,786 B** | **-5.0%** | PASS |

#### 2. Pure-Odin Identical Code Folding (`--icf=safe`) & Built-in Dominator Bloat Profiler (`wasmshake bloat`)

`--icf=safe` hashes `(canonical_type, normalized_body)` to fixed point while preserving distinct address-taken function pointers (`elem` / `ref.func`):

| Real-World Binary | Orig Funcs | Folded (`--icf=safe`) | Code Saved | Total Size (no-ICF → `--icf`) | Time ms | Valid + Parity |
|---|---:|---:|---:|---|---:|:---:|
| Rust: `photon-node` (1.88 MB) | 2,283 | **36** | **13,067 B** | 1,725,773 → **1,712,603 B** (-0.8%) | 45.8 | PASS |
| Rust: `@swc/wasm-web` (18.6 MB) | 17,611 | **373** | **211,054 B** | 18,547,206 → **18,288,674 B** (-1.4%) | 658.5 | PASS |
| C/C++: `magick-wasm` x86 (15.6 MB) | 14,216 | **25** | **14,886 B** | 15,647,232 → **15,632,292 B** (-0.1%) | 326.5 | PASS |
| Odin: TinyQuery `tq.wasm` (1.92 MB) | 1,473 | 0 | 0 B | 2,201,576 → 2,201,576 B (0.0%) | 70.4 | PASS |

`wasmshake bloat <in.wasm>` computes the exact Cooper-Harvey-Kennedy dominator tree, retained bytes per function and `call_indirect` signature group, shortest retainer chains, and dynamic flag recommendations.

#### 3. Self-Hosted `wasmshake.wasm` (Zero Native Binary Required!)

`src/wasm_api/wasm_entry.odin` compiles the core engine directly to **`packages/wasmshake-plugin/wasmshake.wasm`** (`144,727 B` raw / `50,238 B` gzip-9 after self-shaking with `--prune-indirect-by-sig --trim-data-zeros --icf --strip-custom`, pruning 1 unused import, 6 dead functions, 2 table slots, and folding 2 identical functions). Running self-shaken `wasmshake.wasm` on itself achieves a **byte-for-byte identical bootstrap fixed-point** vs the native Odin binary:

| Target (`engine: "wasm"`, `binPath: null`) | Orig B | Shaken B (Delta) | In-Process ms | == Native Binary | Live Exec |
|---|---:|---:|---:|:---:|:---:|
| `photon-node` (esbuild + Rollup, class-method shake) | 1,881,634 | **578,138 (-69.3%)** | 27.7 | **EXACT** | PASS |
| TinyQuery `tqc_relocs.wasm` (`schemaDiff`, 3-way relocs + ICF) | 933,138 | **163,424 (-82.5%)** | 20.0 | **EXACT** | PASS |
| `@jsquash/png` (`decode` only) | 181,088 | **121,219 (-33.1%)** | 1.9 | **EXACT** | PASS |
| 120-lang Odin highlighter (TS+SQL, `--gc-relocs`) | 971,015 | **11,901 (-98.8%)** | 105.7 | **EXACT** | PASS |

---

## Production Post-AST-DCE TypeScript Bundler Plugins (`packages/wasmshake-plugin`)

[`packages/wasmshake-plugin/`](packages/wasmshake-plugin/) ships publishable ESM + TypeScript declarations (`index.mjs`, `vite.mjs`, `esbuild.mjs`, `ast-extract.mjs`, `index.d.ts`) with **ZERO hardcoded wrapper maps and ZERO regex scanning**:
- Runs **AFTER** Rollup / Vite / Rolldown (`generateBundle` using `this.parse`) or esbuild (`onEnd` + `metafile` using `acorn`) has already tree-shaken dead JS/TS code.
- Traces real lexical scope bindings, destructuring, chained aliases, and factory-returned facade objects (`bindInstance` / `loadTinyQuerySync`), failing open cleanly on dynamic `exports[key]` or object rest `{ ...exports }`.
- Bidirectional `metadce`: consumes `wasmshake --report-json` to report pruned Wasm imports and optionally strip matching dead JS import stubs (`stripDeadImportStubs: true`).

Verified end-to-end with real `tsc --noEmit`, `esbuild 0.25`, and `rollup 4.71` in [`examples/ts-e2e/run_ts_e2e.mjs`](examples/ts-e2e/run_ts_e2e.mjs) (App 1 includes colliding `Fake.build()` / `Fake.queryParquet()` / `Fake.schemaDiff()` decoys; App 2 includes colliding `decoy.c_hash_sparse()` / `decoy.c_binop()`):

| App | Bundler | Extracted Exports (Zero Hardcoding) | Orig B | Shaken B (Delta) | Pruned Imports | Stripped JS Stubs | Live Exec |
|---|---|---|---:|---:|---:|---:|:---:|
| `app1-tinyquery` (real `tq.ts` + `Fake` decoys) | esbuild | `memory, tq_alloc_input, tq_input_ptr, tq_transpile` | 2,524,457 | **495,594 (-80.4%)** | 5 | 5 | PASS |
| `app1-tinyquery` (real `tq.ts` + `Fake` decoys) | Rollup | `memory, tq_alloc_input, tq_input_ptr, tq_transpile` | 2,524,457 | **495,594 (-80.4%)** | 5 | 5 | PASS |
| `app2-clib` (C Wasm + decoys, closed+devirt+trim) | esbuild | `c_math_square, c_simd_dot4, memory` | 9,416 | **291 (-96.9%)** | 0 | 0 | PASS |
| `app2-clib` (C Wasm + decoys, closed+devirt+trim) | Rollup | `c_math_square, c_simd_dot4, memory` | 9,416 | **291 (-96.9%)** | 0 | 0 | PASS |
| `app3-rustlib` (Rust Wasm `dyn Trait`) | esbuild | `memory, rust_scale` | 55,113 | **43,763 (-20.6%)** | 0 | 0 | PASS |
| `app3-rustlib` (Rust Wasm `dyn Trait`) | Rollup | `memory, rust_scale` | 55,113 | **43,763 (-20.6%)** | 0 | 0 | PASS |

---

## Real-World Case Studies: Image Libraries & Code Highlighters

Verified via [`scripts/verify_realworld_highlight_image.mjs`](scripts/verify_realworld_highlight_image.mjs) against real unmodified npm Wasm packages (`@silvia-odwyer/photon-node`, `@jsquash/png`, `@jsquash/resize`, `@jsquash/webp`, `@imagemagick/magick-wasm` x86 & Memory64 x64, `@syntect/wasm`, `vscode-oniguruma`, `web-tree-sitter` + live `tree-sitter-json.wasm`) and a compiled 120-language Odin syntax highlighter (`typescript` + `sql` only). Every row passes `wasmshake check`, `WebAssembly.validate(buf) === true`, and live Node.js output parity (byte-for-byte pixels / WebP / HTML / AST):

| Track | Benchmark | Raw B (Delta) | Gzip-9 B (Delta) | Brotli B (Delta) | Funcs | Data B | Shake ms | Peak RSS | Live Parity |
|---|---|---:|---:|---:|---:|---:|---:|---:|:---:|
| Image | `@silvia-odwyer/photon-node`: `resize`+`grayscale` (sig+trim+strip) | 1,881,634 → **578,416 (-69.3%)** | 254,488 (-62.3%) | 205,740 (-60.3%) | 2283→960 | 347,784→344,744 | 7.0 | 8.7 MiB | PASS |
| Image | `@jsquash/png`: `decode` only (`png -> webp` pipeline) | 181,088 → **121,219 (-33.1%)** | 59,389 (-30.4%) | 49,635 (-31.1%) | 214→93 | 59,111→59,111 | 1.2 | 2.5 MiB | PASS |
| Image | `@jsquash/resize`: `resize` (sig+trim+strip) | 34,545 → **30,804 (-10.8%)** | 15,262 (-10.5%) | 13,166 (-11.2%) | 67→57 | 3,312→3,312 | 0.5 | 2.0 MiB | PASS |
| Image | `@jsquash/webp`: `webp_enc` (sound open-table Embind) | 281,261 → 281,261 (+0.0%) | 114,911 (+0.0%) | 90,860 (+0.0%) | 181→181 | 35,506→35,506 | 2.6 | 3.5 MiB | PASS |
| Image | `@imagemagick/magick-wasm` x86 (15.6 MB): 23/717 exps (sig+closed+trim) | 15,647,232 → 15,346,328 (-1.9%) | 5,375,314 (-2.2%) | 4,711,239 (-1.9%) | 14216→13452 | 2,646,276→2,646,276 | 127.8 | 107.6 MiB | PASS |
| Image | `@imagemagick/magick-wasm` x64 Memory64 (16.0 MB): closed+sig+trim | 16,029,589 → 15,672,317 (-2.2%) | 5,484,713 (-2.5%) | 4,815,312 (-2.8%) | 14252→14071 | 2,760,716→2,760,716 | 141.3 | 109.3 MiB | PASS |
| Highlight | `@syntect/wasm` (1.57 MB): `highlight` only (no `getCSS`) | 1,566,312 → **1,336,697 (-14.7%)** | 661,972 (-10.5%) | 557,910 (-9.6%) | 800→704 | 670,524→669,986 | 8.6 | 7.3 MiB | PASS |
| Highlight | `@syntect/wasm` (1.57 MB): `getCSS` only (no `highlight`) | 1,566,312 → **976,686 (-37.6%)** | 549,070 (-25.8%) | 472,310 (-23.5%) | 800→441 | 670,524→669,986 | 6.4 | 6.5 MiB | PASS |
| Highlight | `vscode-oniguruma` (Shiki): scanner only (closed+sig+trim) | 473,151 → 472,063 (-0.2%) | 160,475 (-0.3%) | 106,163 (-0.4%) | 227→218 | 302,901→302,901 | 2.4 | 4.0 MiB | PASS |
| Highlight | `web-tree-sitter` (`dylink.0`): parse+AST only (no `ts_query`) | 212,756 → **115,470 (-45.7%)** | 47,427 (-43.6%) | 39,473 (-42.6%) | 282→121 | 14,960→14,960 | 3.1 | 2.8 MiB | PASS |
| Highlight | 120-lang Odin highlighter (std): TS+SQL (code+trim) | 452,557 → 434,124 (-4.1%) | 73,718 (-5.7%) | 33,227 (-7.8%) | 136→17 | 429,332→429,329 | 0.7 | 3.2 MiB | PASS |
| Highlight | 120-lang Odin highlighter (`--emit-relocs`): TS+SQL (`--gc-data-relocs`) | 452,557 → **11,901 (-97.4%)** | **4,685 (-94.0%)** | **3,691 (-89.8%)** | 136→17 | **560,460→7,073** | 73.0 | 4.2 MiB | PASS |

**Zero-config TypeScript bundler plugins (`packages/wasmshake-plugin`)** with **Class-Method AST Shaking** on real `wasm-bindgen` (`--target web` & `--target bundler`) and 120-language highlighter apps (both `esbuild` and `Rollup` produce identical shaken binaries with live parity):
- `@silvia-odwyer/photon-node/photon_rs_bg.js` (`import { PhotonImage, resize, grayscale }`): `1,881,634 B` → **`578,138 B (-69.3%)`**, funcs `2283→957` (class-method AST shaking drops unreferenced `PhotonImage` JPEG/WebP/PNG/base64 prototype methods automatically, unlocking the full `-69.3%` zero-config with exact RGBA pixel parity!).
- `@jsquash/png` (`import { initSync, decode }`): `181,088 B` → **`121,219 B (-33.1%)`**, funcs `214→93` (extracts `__wbindgen_free, __wbindgen_malloc, decode, memory` automatically).
- 120-lang highlighter (`import { initHighlighter, highlightTypeScript, highlightSQL }`, `gcDataRelocs: true`): `452,557 B` → **`11,901 B (-97.4%)`**, funcs `136→17`, data `560,460→7,073 B`.

**Honest architectural diagnosis — why real-world libraries shake by X%**:
1. **Per-operation exports win huge (`photon-node` -69.3%, `web-tree-sitter` -45.7%, `@jsquash/png` -33.1%)**: When a library exposes independent operations as separate Wasm exports, `wasmshake` immediately eliminates unused decoders/filters/query engines (`photon-node`'s code section drops `-83.2%`, removing WebP/JPEG/TIFF/TTF decoders completely).
2. **Runtime format/grammar registries defeat static pruning (`magick-wasm` -1.9%, `@syntect/wasm` -14.7%)**: ImageMagick's `MagickCoreGenesis` registers every static codec into a single 9,988-slot table (`18,841` `call_indirect` sites sharing uniform C signatures like `(i32,i32)->(i32)` = 1,120 slots), while `@syntect/wasm` deserializes all bundled TextMate grammars at runtime from one `670 KB` opaque `.data` blob via string lookup.
3. **Exported tables matter for Embind (`@jsquash/webp`)**: Forcing `--closed-tables` on Embind's `webp_enc.wasm` breaks `embind__requireFunction` (`table.get(2)` from JS), empirically validating `wasmshake`'s default sound `OPEN` table policy.
4. **Reclaiming dead `.rodata` grammar tables requires per-language exports + `--emit-relocs`**: On the 120-language highlighter, code-only shaking drops 87.5% of functions (`136→17`) yet leaves `429 KB` of unused grammar tables (`-4.1%` total); adding `--emit-relocs` + `--gc-data-relocs` reclaims **98.4% of `.rodata`** (`452.6 KB → 11.9 KB`, **`-97.4%`** raw, **`-89.8%`** brotli).

---

## Testing & Verification Suites

```bash
# Build CLI (zero external Odin dependencies, zero -vet warnings)
make build

# Run all Odin unit tests (0 memory leaks, 0 -vet warnings)
make test

# Run live V8 proposal & guarded devirt trap-semantics verification
make test-proposals

# Run end-to-end TypeScript bundler suite (tsc + esbuild + Rollup)
make test-ts

# Run live V8 TinyQuery 14-scenario differential verification
node scripts/verify_tinyquery.mjs

# Run live V8 12-scenario multi-language & 13–23 MB corpus gauntlet
node scripts/verify_corpus.mjs

# Run v0.2.0 breakthrough verification suite (3-way Rust/C++/Odin vtables, ICF, bloat, class-method AST, self-hosted wasmshake.wasm)
make test-v02

# Run real-world image library & code highlighter verification suite (15 CLI + 6 bundler scenarios)
node scripts/verify_realworld_highlight_image.mjs
```

---

## Proving a Shake Is Safe: `verify-shake` + Profile-Guided Fuzzing

Static shaking only deletes code nothing can reach. Profile-guided shaking (`--profile`) deletes code your traces never ran, which real inputs *can* reach. The guarantee to want is **fail-stop**: on any input the shaken binary returns exactly what the original returns, or traps. It must never return a different answer.

```bash
wasmshake verify-shake app.wasm app.shaken.wasm                      # OK ... | FAIL <reason>
wasmshake verify-shake app.wasm app.shaken.wasm --host-table-calls   # Emscripten: JS only calls table entries
```

`verify-shake` checks one output against its original (translation validation, `src/wasm/verify_shake.odin`). It infers the index renaming from exports, start, the initial table image and every reference in kept code. It then requires every reachable function to be either the original body (instruction for instruction, up to renaming; inserted `unreachable`, the dead arm after it, dropped `nop`s and compacted locals allowed) or a 3-byte `unreachable` stub with the same signature. Globals, imports and the initial memory image must be identical. It accepts static shakes and `--on-cold=trap` with or without `--prune-cold-blocks`. It rejects optimizer rewrites (`--opt`, `--superopt`, `--icf`, `--devirt`), preinit snapshots and `--gc-data-profile`.

`scripts/fuzz_wasmshake.mjs` now runs a profile-guided round on every generated module: instrument, train on 1–2 inputs, shake five ways, run 6 unseen inputs, and run `verify-shake` on every trap-mode output. Last run (1,200 modules, 9,000 runs per variant):

| Variant | identical | trap on unseen input | wrong answer | `verify-shake` |
|---|---:|---:|---:|---|
| `--on-cold=trap` | 8,167 | 833 | **0** | 1,200 / 1,200 ok |
| `+ --prune-cold-blocks` | 7,445 | 1,555 | **0** | 1,200 / 1,200 ok |
| `+ --gc-data-profile` | 8,061 | 833 | **106** | 188 rejected, 0 wrong answers among the accepted |
| `--on-cold=split` | 9,000 | 0 | **0** | (two modules, out of scope) |
| `split + --gc-data-profile` | 8,894 | 0 | **106** | (out of scope) |

## Publish-Readiness & Honest Limitations

**Ready for `v0.2.0`** across Rust, C/C++, Odin, Zig, and modular Wasm libraries:
- Zero external Odin dependencies, `0` `-vet` warnings, `0` memory leaks across 15 unit test suites, validated across 50+ live V8 differential execution scenarios up to 23 MB / 25,000 functions / 16,500 types.
- Post-AST-DCE Rollup/Vite/Rolldown and esbuild plugins require zero per-library configuration, ship a bundled self-hosted `wasmshake.wasm` (`141 KiB` raw / `50 KiB` gzip) requiring zero native binary installation, shake unused ES6 class methods, and fail open safely on dynamic reflection or `exports[...]`.

**Honest remaining limitations**:
1. **Stripped binaries without `--emit-relocs`**: Coupled 3-way `CODE ↔ DATA ↔ TABLE` vtable GC and non-zero `.rodata` GC require linking the producer `.wasm` with `--emit-relocs` and passing `--gc-relocs`. On already-stripped binaries without `linking`/`reloc.*`, `--prune-indirect-by-sig`, `--icf`, `--devirt`, and `--trim-data-zeros` still apply cleanly.
2. **Wasm GC (`struct`/`array`/`rec` types)**: Core Wasm 2.0 + EH + Tail Calls + SIMD + Relaxed SIMD + Atomics + Multi-Memory + Memory64 + Extended Const are supported; full Wasm GC (`0xFB` prefix & `rec`/`sub` type groups) is future work.
3. **`--gc-data-profile` is not fail-stop**: it zeroes `.data` blocks the trace never touched. A kept function that reads one on an unseen input gets `0` and silently computes a different answer, in trap and split mode alike (the fuzzer reproduces this). Function and branch pruning are fail-stop; data pruning is only as good as the trace's coverage. `verify-shake` rejects it.

---

## Project Layout

- [`src/main.odin`](src/main.odin) — CLI (`inspect`, `bloat`, `shake`, `check`, `--report-json`)
- [`src/wasm/leb.odin`](src/wasm/leb.odin) — Checked LEB128 (`u32`/`u64`/`s32`/`s33`/`s64`) reader & canonical writer
- [`src/wasm/module.odin`](src/wasm/module.odin) — Wasm section parser & encoder (including `Tag=13`, `DataCount=12`, `Elem` 0..7, `Data` 0..2, `name`)
- [`src/wasm/bytecode.odin`](src/wasm/bytecode.odin) — Unified immediate-aware opcode scanner, index rewriter, extended const evaluator, & devirtualizer
- [`src/wasm/shake.odin`](src/wasm/shake.odin) — Coupled fixed-point reachability, open/closed table policy, zero-shift sparse `elem` / trap-stub pruning, `--trim-data-zeros`, `--devirt`
- [`src/wasm/reloc_gc.odin`](src/wasm/reloc_gc.odin) — Coupled 3-way `CODE ↔ DATA ↔ TABLE` relocation graph & active `.data`/`.rodata` GC (`--gc-relocs`)
- [`src/wasm/icf.odin`](src/wasm/icf.odin) — Pure-Odin fixed-point Identical Code Folding (`--icf=safe|all`)
- [`src/wasm/bloat.odin`](src/wasm/bloat.odin) — Dominator-tree retainer & bloat profiler (`wasmshake bloat`)
- [`src/wasm/inspect.odin`](src/wasm/inspect.odin) — Section, top-N, table openness, indirect-signature, and per-export analyzer
- [`src/wasm/js_extract.odin`](src/wasm/js_extract.odin) — CLI `--from-js` static extractor with fail-open safety
- [`src/wasm_api/wasm_entry.odin`](src/wasm_api/wasm_entry.odin) — Thin `js_wasm32` ABI entrypoint compiled to self-hosted `wasmshake.wasm`
- [`tests/wasmshake_test.odin`](tests/wasmshake_test.odin) — 15 Odin unit test suites (0 leaks)
- [`packages/wasmshake-plugin/`](packages/wasmshake-plugin/) — Publishable post-AST-DCE Rollup/Vite/Rolldown + esbuild plugin package with bundled self-hosted `wasmshake.wasm` (`index.mjs`, `ast-extract.mjs`, `vite.mjs`, `esbuild.mjs`, `wasmshake.wasm`, `index.d.ts`, `README.md`)
- [`examples/ts-e2e/`](examples/ts-e2e/) — Real `tsc` + `esbuild` + `rollup` end-to-end TypeScript apps (TinyQuery, C, Rust)
- [`scripts/verify_proposals_live.mjs`](scripts/verify_proposals_live.mjs), [`scripts/verify_tinyquery.mjs`](scripts/verify_tinyquery.mjs), [`scripts/verify_corpus.mjs`](scripts/verify_corpus.mjs), [`scripts/verify_realworld_highlight_image.mjs`](scripts/verify_realworld_highlight_image.mjs), [`scripts/verify_v02_breakthroughs.mjs`](scripts/verify_v02_breakthroughs.mjs), [`scripts/gen_stress_wasm.mjs`](scripts/gen_stress_wasm.mjs) — Live V8 validation, differential execution, real-world image/highlighter & vtable case studies, & 25k-function stress harness
- [`Makefile`](Makefile), [`.github/workflows/ci.yml`](.github/workflows/ci.yml), [`.github/workflows/release.yml`](.github/workflows/release.yml), [`LICENSE`](LICENSE) — Build, self-host Wasm build, CI, cross-platform release automation, and MIT license

## License

[MIT](LICENSE)
