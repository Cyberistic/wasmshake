# `wasmshake-plugin`

Post-AST-tree-shaking WebAssembly tree-shaker plugin for **Vite**, **Rollup**, **Rolldown**, and **esbuild** — **with a bundled self-hosted `wasmshake.wasm` engine (zero native binary installation required!)**.

Runs **after** your JS/TS bundler has eliminated dead JavaScript/TypeScript code, walks the surviving AST with zero regexes and zero hardcoded wrapper maps (including **Class-Method AST Shaking** for `wasm-bindgen` ES6 wrapper classes), extracts the exact Wasm exports actually reachable from your app, runs `wasmshake` (automatically using the native CLI fast-path when available or falling back seamlessly to the bundled 222 KiB self-hosted `wasmshake.wasm` in-process with SHA-256 content-addressable disk caching), and optionally strips dead JS import stubs (`stripDeadImportStubs: true`).

## Install

```bash
npm install -D wasmshake-plugin
```

Works **out of the box** on macOS, Linux, Windows, WebContainers, and CI with **zero native binary setup** via the bundled self-hosted `wasmshake.wasm` (byte-for-byte identical output to the native Odin CLI — including v0.7 `defragInProcess`, `toJsInProcess`, `bridgeInProcess`, `gpuLiftInProcess`, and `traceMemHwm`, plus v0.6 `generateDtsInProcess`, `emitDts`, `wasmshake-plugin/client`, `instantiateMultiSplitWasm`, and v0.5 `exposeGlobalsInProcess`, `preinitWasmInProcess`, `--opt`, `--reorder-funcs`, `--gc-data-profile`, `--prune-cold-blocks`, and `--on-cold=split`!).

If the native `wasmshake` binary is also installed on your `PATH` (or passed via `binPath`), `engine: 'auto'` (the default) uses it automatically as a native fast-path; set `engine: 'wasm'` (or `binPath: null`) to force pure in-process Wasm execution.

## Quickstart

### Vite

```ts
// vite.config.ts
import { defineConfig } from 'vite';
import { wasmshakeVitePlugin } from 'wasmshake-plugin/vite';

export default defineConfig({
  plugins: [
    wasmshakeVitePlugin({
      wasmPath: './src/assets/module.wasm',
      assetName: 'module.wasm',
      pruneIndirectBySig: true,
      trimDataZeros: true,
      icf: 'safe',
      stripCustom: true,
      stripDeadImportStubs: true,
      emitDts: true, // emits strict <assetName>.d.ts with ONLY surviving exports!
    }),
  ],
});
```

### v0.10.0 Highlights: Default Cloudflare Workers Zero-`WebAssembly.Module()` Trampolines (`wasmshake-plugin/cf-workers`) & Production 5-Codec Edge Image Worker

- **Eliminates the `dot-do/pglite` Cloudflare Workers Blocker With Zero Source Forks (`wasmshake-plugin/cf-workers`)**:
  - `wasmshake edge` now injects a compact pre-compiled callback trampoline pool (`--cf-trampolines`, opt-out with `--no-cf-trampolines`) **by default** whenever a module has an indirect `funcref` table (`table 0`) — growing `table.min` at the end with **0 slot shifts** (`+454 B` raw / `+227 B` gz for 22 slots across `v`, `vi`, `vii`, `viii`, `ii`, `iii`, `iiii`).
  - `createCfTrampolineRuntime(manifest)` provides `{ imports: { __ws_cb }, addFunction(fn, sig), removeFunction(slot), activeSlots() }` with **ZERO `WebAssembly.Module()` / `WebAssembly.compile()` / `eval` / `new Function` calls!**
  - `patchEmscriptenForWorkers(jsSource)` automatically rewrites unmodified Emscripten JS glue (`addFunction`, `removeFunction`, `convertJsFunctionToWasm`, `WebAssembly.instantiate(bytes, imports)`) to delegate to `Module.__wsAddFunction` / `Module.__wsRemoveFunction` and static `Module.wasmModule`.
  ```js
  import wasmModule from './shaken.wasm';
  import manifest from './edge-manifest.json';
  import { createCfTrampolineRuntime } from 'wasmshake-plugin/cf-workers';

  const rt = createCfTrampolineRuntime(manifest);
  const inst = await WebAssembly.instantiate(wasmModule, rt.imports);
  const cbSlot = rt.addFunction((ptr, len) => ptr + len, 'iii'); // ZERO WebAssembly.Module()!
  inst.exports.run_callback(cbSlot, 10, 32); // -> 42
  rt.removeFunction(cbSlot); // freed for reuse
  ```
- **Production-Hardened 5-Codec Cloudflare Workers Free-Tier Edge Image Transformer (`examples/edge-image-transform/`)**:
  - Real **4000×3000 (12 MP) JPEG** (via shaken `mozjpeg_dec.wasm`, `24.1 KiB` gz, `196.7 ms`), **2048×1536 tiled Apple `.heic`** (`155.1 ms`), **AVIF output** (shaken `@jsquash/avif`, `327.0 KiB` gz), EXIF Orientation `1..8` auto-rotate, `fit=cover|contain|scale-down`, redirect-hop SSRF re-validation (`403`/`502`), HMAC-SHA256 signed URLs (`401`), and `413` DoS limits — all in **`742.8 KiB` gzipped** (`< 1,024 KiB` Free Tier) and **`103.38 MiB` peak linear RAM** (`< 128 MiB`)!

### v0.9.0 Highlights: `npx wasmshake bisect`, `--superopt`, `--inline-imports`, `edge`, `component`, & `attest`

- **Automatic `O(log N)` Binary Bisector (`npx wasmshake bisect`, `wasmshake-plugin/bisect`)**:
  ```bash
  npx wasmshake bisect --wasm=./app.wasm --profile=./trace.json --test=./check.mjs --mode=funcs --out=./patched.json
  ```
  Pinpoints exact missing cold functions, branches, or `.data` blocks in `~ceil(log2 N)` steps and emits `--keep-funcs=...` + a patched `trace.json` restoring 100% parity!
- **Bundled `wasmshake.wasm` v0.9.0**: Supports `superopt: true` (pure-Odin E-Graph algebraic superoptimizer) and `inlineImports: true` (pure-Wasm `Math.*` import inliner -> 0 imports!) byte-for-byte identically to the native CLI, plus transparent forwarding for `edge`, `component`, `attest`, and `verify-attest`.
- **Flagship Cloudflare Workers Free-Tier Showcase (`examples/edge-image-transform/`)**: Complete drop-in `next-image-transformation` Worker (`PNG + JPEG + WebP + Apple .heic → Lanczos3 Resize → WebP/PNG/JPEG + ThumbHash`) in **`336.6 KiB` gzipped** (**32.9%** of 1 MB Cloudflare Free-Tier cap, **33.75 MiB / 128 MiB** peak RAM, zero Docker, zero runtime `WebAssembly.compile`!).

### v0.8.0 Highlights: Autonomous `npx wasmshake auto` CLI & Unified Binary Entrypoint

- **One-Command Autonomous CLI (`npx wasmshake auto`)**:
  ```bash
  npx wasmshake auto --wasm=./app.wasm --run=./train.mjs --check=./unseen.mjs --out=./dist/shaken --split --markdown
  ```
  Automatically instruments your `.wasm` (`--trace-data --trace-blocks --trace-mem-hwm`), captures the live execution trace via a zero-boilerplate `WebAssembly` preload hook (your `workload.mjs` only reads `process.env.WASMSHAKE_WASM_PATH`!), shakes + emits strict `shaken.d.ts` + optional `--split`, re-runs `workload.mjs` on BOTH original and shaken binaries to **prove 100% live differential parity**, and prints a PR-ready Markdown report (`runAuto` is also exported from `wasmshake-plugin/auto`).
- **Unified `wasmshake` Bin**: Also exposes `npx wasmshake inspect`, `bloat`, `dts`, `shake`, and `tier` (transparently using native `wasmshake` when installed or falling back to bundled `wasmshake.wasm` in-process).

### v0.7.0 Highlights: RAM Defragmentation, Pure-JS Compiler, Zero-Copy Bridges, & WebGPU WGSL Lifting

- **RAM Defragmentation (`defragInProcess` + `instrumentWasmInProcess({ traceMemHwm: true })`)**: Relocation-exact `.data` compaction + dynamic `memory[0].min` tightening in-process (`-66.7%` to `-99.2%` initial V8 RAM!).
- **Zero-Wasm Pure-JS Compiler (`toJsInProcess`)**: Compiles micro-Wasm modules directly into synchronous pure ESM JS (`createInstance`) + strict `.d.ts` that runs with `globalThis.WebAssembly = undefined`!
- **Zero-Copy Typed-Array Bridge (`bridgeInProcess`)**: Synthesizes cached typed-array views (auto-refreshing on `memory.grow`), UTF-8/`f32`/byte slice helpers, auto-wired allocators, and strict `.d.ts`!
- **WebGPU WGSL Compute Lifter (`gpuLiftInProcess`)**: Lifts hot scalar/`v128` SIMD/RGBA Wasm loops into `@compute @workgroup_size(64)` WGSL shaders + strictly typed TypeScript launchers with CPU-Wasm fallback!

### v0.6.0 Highlights: Strict `.d.ts` Emission, `*.wasm?shake`, & Multi-Chunk Lazy Splitting

- **Strict `.d.ts` Generation (`generateDtsInProcess` / `emitDts: true | string`)**: Generates `strict: true` + `noUncheckedIndexedAccess: true` + `exactOptionalPropertyTypes: true` TypeScript declarations directly from shaken/split `.wasm` binaries (calling any pruned export becomes a compile-time TypeScript error!).
- **Ambient `?shake` Module Typing (`wasmshake-plugin/client`)**: Add `/// <reference types="wasmshake-plugin/client" />` for `*.wasm?shake` imports.
- **Multi-Chunk Synchronous Lazy Splitting (`instantiateMultiSplitWasm` / `instantiateMultiSplitWasmSync`)**: Co-executes `primary.wasm` + `K` feature-clustered lazy chunks (`chunk_*.wasm` + `manifest.json`) with synchronous on-demand chunk loading and async `prefetchChunk(chunkName)` pre-compilation (`@imagemagick/magick-wasm`: `14.92 MiB → 706.1 KiB` primary + `39.0 KiB` `chunk_blur` + `4.0 KiB` `chunk_rotate`!).

### Rollup / Rolldown

```js
// rollup.config.mjs (or rolldown.config.mjs)
import { wasmshakeVitePlugin } from 'wasmshake-plugin/vite';

export default {
  input: 'src/index.js',
  output: { dir: 'dist', format: 'esm' },
  plugins: [
    wasmshakeVitePlugin({
      wasmPath: './src/module.wasm',
      assetName: 'module.wasm',
      pruneIndirectBySig: true,
      trimDataZeros: true,
      icf: 'safe',
      stripCustom: true,
    }),
  ],
};
```

### esbuild

```js
// build.mjs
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
      icf: 'safe',
      stripCustom: true,
      stripDeadImportStubs: true,
      emitDts: true, // emits strict <assetName>.d.ts with ONLY surviving exports!
    }),
  ],
});
```

### Programmatic In-Process API (Zero Disk I/O, Zero Native Binary)

```js
import { readFileSync } from 'node:fs';
import { shakeWasmInProcess } from 'wasmshake-plugin';

const { bytes, report } = shakeWasmInProcess(readFileSync('./module.wasm'), {
  exportsList: ['memory', 'decode', '__wbindgen_malloc', '__wbindgen_free'],
  pruneIndirectBySig: true,
  trimDataZeros: true,
  icf: 'safe',
  stripCustom: true,
});
```

## v0.5.0 Highlights: Wizer-Style Pre-Initialization (`wasmshake-plugin/preinit`), `--opt`, `--reorder-funcs` & 32B/64B `.data` Tracing

Eliminate one-shot C++/Rust startup constructors (`__wasm_call_ctors`, `OrtInit`, frozen `OrtCreateSession` / ONNX protobuf parsing!) at build time — purely `.wasm → .wasm` with zero source code:

```ts
import { readFileSync } from 'node:fs';
import { preinitWasm } from 'wasmshake-plugin/preinit';
import {
  instrumentWasmInProcess,
  extractTraceFromInstance,
  shakeWasmInProcess,
} from 'wasmshake-plugin';

// 1. Pre-initialize startup state & snapshot post-init globals + sparse linear memory
const { bytes: preinitBytes } = await preinitWasm(
  readFileSync('./module.wasm'),
  async (exposedBytes) => {
    const inst = new WebAssembly.Instance(new WebAssembly.Module(exposedBytes));
    inst.exports.__wasm_call_ctors();
    return { instance: inst };
  },
  { noopFuncs: ['__wasm_call_ctors'], dropStart: true },
);

// 2. Instrument with 32B/64B .data tracing + block tracing, trace runtime workload, & shake with --opt --reorder-funcs
const { bytes: instBytes } = instrumentWasmInProcess(preinitBytes, {
  traceData: true,
  dataBlockSize: 64,
  traceBlocks: true,
});
// ... run inference-only sample inputs -> trace = extractTraceFromInstance(inst) ...
const { bytes: tinyWasm } = shakeWasmInProcess(preinitBytes, {
  profile: trace,
  gcDataProfile: true,
  pruneColdBlocks: true,
  opt: true,
  reorderFuncs: true,
  icf: 'safe',
  trimDataZeros: true,
  stripCustom: true,
});
```

- **Verified v0.5.0 Results (100% live parity on unseen inputs)**:
  - `onnxruntime-web` Vision CNN (frozen-session preinit): `14.16 MiB → 166.2 KiB` (**-98.85%**, **`54.1 KiB` Brotli-11**, startup+5inf `161.2 ms → 12.4 ms`!)
  - `@tensorflow/tfjs-backend-wasm` (preinit): `414.6 KiB → 24.3 KiB` (**-94.15%**, **`10.7 KiB` Brotli-11**)
  - `libheif-js` (C-API preinit): `1.39 MiB → 244.4 KiB` (**-82.82%**, **`77.1 KiB` Brotli-11**, startup `13.5 ms → 6.5 ms`; unmodified `HeifDecoder`: `266.6 KiB` / `85.6 KiB` br)
  - `@imagemagick/magick-wasm`: `14.92 MiB → 214.6 KiB` (**-98.60%**, **`73.1 KiB` Brotli-11**)
  - `@swc/wasm-web`: `17.73 MiB → 772.2 KiB` (**-95.75%**, **`202.3 KiB` Brotli-11**)
  - `TinyQuery`: `2.13 MiB → 56.2 KiB` (**-97.42%**, **`23.4 KiB` Brotli-11**)

## v0.4.0 Highlights: Extreme `.data` Tracing, Cold-Block Pruning & Dead-Local Compaction

Push stripped monolithic C++/Rust/Odin Wasm binaries past the `.data` and giant-function wall **without `--emit-relocs` and without shifting a single linear-memory address**:

- **Dynamic Linear-Memory `.data` Tracing & Pruning (`traceData: true` + `gcDataProfile: true`)**: Traces every memory load/store/SIMD/atomic/`memory.copy`/JS-import `.rodata` pointer across both active segments AND Emscripten `-pthread` passive start-init segments, zeroes untouched blocks, and splits out zero runs `>= 16 B`. In `splitWasmInProcess(..., { gcDataProfile: true })`, cold `.data` moves into `secondary.wasm` active segments and restores automatically on lazy load!
- **Branch/Switch-Arm Pruning (`traceBlocks: true` + `pruneColdBlocks: true`) + Cold-Call Folding + Pass C Compaction**: Prunes cold `if`/`else`/`br_table` arms to 1-byte `unreachable`, folds direct calls to cold functions, truncates unreachable tails, strips `nop`s, and compacts dead locals.
- **Verified v0.4.0 Extreme Reductions (100% live output parity on unseen inputs)**:
  - `@silvia-odwyer/photon-node`: `1.79 MiB → 16.2 KiB` (**-99.12%**, `6.0 KiB` br)
  - `@imagemagick/magick-wasm`: `14.92 MiB → 224.4 KiB` (**-98.53%**, `76.5 KiB` br; split primary `704.8 KiB` **-95.39%**)
  - `120-lang Highlighter`: `442.0 KiB → 11.6 KiB` (**-97.37%**, `3.6 KiB` br)
  - `TinyQuery`: `2.11 MiB → 57.5 KiB` (**-97.34%**, `24.0 KiB` br)
  - `@swc/wasm-web`: `17.73 MiB → 777.8 KiB` (**-95.72%**, `203.7 KiB` br)
  - `@tensorflow/tfjs-backend-wasm`: `414.6 KiB → 26.6 KiB` (**-93.58%**, `11.5 KiB` br)
  - `libheif-js` (real `.heic` → RGBA): `1.39 MiB → 271.8 KiB` (**-80.90%**, `87.1 KiB` br)
  - `onnxruntime-web`: `14.16 MiB → 2.95 MiB` (**-79.19%**, `374.9 KiB` br; split primary `4.20 MiB` moving `663 KiB` cold `.data`)

```ts
import { readFileSync } from 'node:fs';
import {
  instrumentWasmInProcess,
  extractTraceFromInstance,
  shakeWasmInProcess,
} from 'wasmshake-plugin';

// 1. Instrument with function + .data + block tracing
const { bytes: instBytes } = instrumentWasmInProcess(readFileSync('./magick.wasm'), {
  traceData: true,
  dataBlockSize: 64,
  traceBlocks: true,
  minBlockArm: 128,
});
// ... run 2-3 diverse sample inputs on instBytes ...
const trace = extractTraceFromInstance(instInstance);

// 2. Shake with v0.4.0 Extreme passes
const { bytes: tinyWasm } = shakeWasmInProcess(readFileSync('./magick.wasm'), {
  profile: trace,
  gcDataProfile: true,
  pruneColdBlocks: true,
  icf: 'safe',
  trimDataZeros: true,
  stripCustom: true,
});
```

## v0.3.0 Highlights: Zero-Source PGO & On-Demand Lazy Module Splitting

- **In-Process Binary Instrumentation (`instrumentWasmInProcess`)** & **Trace Extraction (`extractTraceFromInstance`)**: Instruments any `.wasm` binary with packed `i64` bitmask globals (zero linear-memory collision, works on `onnxruntime-web`, `tfjs-backend-wasm`, `magick-wasm`, `@swc/wasm-web`).
- **Profile-Guided Shaking (`shakeWasmInProcess(bytes, { profile })`)**: Shrinks `onnxruntime-web` (`14.16 MiB → 4.64 MiB`, **-67.23%** / Brotli-11 **-68.88%**), `@tensorflow/tfjs-backend-wasm` (**-83.04%**), `@imagemagick/magick-wasm` (`14.92 MiB → 3.05 MiB`, **-79.58%**), and `@swc/wasm-web` (`17.73 MiB → 2.97 MiB`, **-83.26%**) with **100% exact output parity**.
- **True Synchronous Lazy Module Splitting (`splitWasmInProcess` + `wasmshake-plugin/split`)**:

```ts
import { readFileSync } from 'node:fs';
import {
  instrumentWasmInProcess,
  extractTraceFromInstance,
  splitWasmInProcess,
  instantiateSplitWasm,
} from 'wasmshake-plugin';

// 1. Offline: instrument, run representative workload, capture trace
const { bytes: instBytes } = instrumentWasmInProcess(readFileSync('./ort-wasm.wasm'));
// ... run workload on instBytes ...
const trace = extractTraceFromInstance(instInstance);

// 2. Build: split into tiny primary.wasm + lazy secondary.wasm
const { primaryBytes, secondaryBytes } = splitWasmInProcess(readFileSync('./ort-wasm.wasm'), trace);

// 3. Runtime: load primary.wasm immediately; secondary.wasm loads ONLY on first cold call!
const { instance, getStats } = await instantiateSplitWasm(
  primaryBytes,
  () => secondaryBytes,
  baseImports,
);
```

## v0.2.0 Highlights

- **Zero-Install Self-Hosted `wasmshake.wasm`**: `144,727 B` (`50.2 KiB` gzip-9), verified **byte-for-byte identical** to the native Odin binary across `photon-node`, TinyQuery `tqc_relocs.wasm`, `@jsquash/png`, and a 120-language highlighter.
- **Class-Method AST Shaking**: Detects ES6 `class C { m() { wasm.x() } }` and `C.prototype.m = ...` inside Wasm wrapper modules, excludes unreferenced non-lifecycle class methods from Wasm export extraction, and fails open safely on `C.prototype[dyn]`, `for..in`, `Object.getOwnPropertyNames(C.prototype)`, or exported classes. Shrinks zero-config `@silvia-odwyer/photon-node` in both esbuild and Rollup from `1,881,634 B` (`1.88 MB`) down to **`578,138 B (-69.3%)`** with 100% RGBA pixel parity!
- **Coupled 3-Way `CODE ↔ DATA ↔ TABLE` Relocation GC (`gcDataRelocs: true`)**: Eliminates dead Rust `dyn Trait` / C++ vtable methods even when they share the exact same signature, plus their dead vtables and `.rodata` tables!
- **Identical Code Folding (`icf: 'safe' | 'all'`)**: Fixed-point duplicate function folding preserving function-pointer equality by default (`'safe'`).

## Library Author Guide: Reclaiming Dead Vtables & `.rodata` with `--emit-relocs`

Standard stripped `.wasm` binaries merge all `.rodata`/`.data` symbols into opaque active data segments and erase which functions belong to which vtables.

If you publish a `.wasm` library and want downstream consumers to tree-shake dead vtables, dead same-signature `dyn Trait` / virtual methods, and dead `.rodata` too:

1. **Expose independent operations as separate Wasm exports** (avoid a single runtime string-dispatch registry that retains all subsystems).
2. **Link with `wasm-ld --emit-relocs`** so `linking`, `reloc.CODE`, and `reloc.DATA` preserve exact `DATA` symbol and `TABLE_INDEX` vtable edges:
   - **Odin**: `odin build . -target:js_wasm32 -o:size -extra-linker-flags:"--emit-relocs --gc-sections"`
   - **C / C++**: `clang++ --target=wasm32 -Oz -Wl,--emit-relocs,--gc-sections,--no-entry ...`
   - **Rust**: `rustc --target=wasm32-unknown-unknown -C opt-level=z --emit=obj ...` + `wasm-ld --emit-relocs --gc-sections ...`
3. **Enable `gcDataRelocs: true`** in the plugin options (or `--gc-relocs` in the CLI).

## Options

| Option | Default | Description |
|---|---|---|
| `wasmPath` | *(required)* | Path to input `.wasm` binary |
| `assetName` | `'module.wasm'` | Emitted `.wasm` filename in output directory |
| `outWasmPath` | `null` | *(esbuild only)* Explicit output path for shaken `.wasm` |
| `engine` | `'auto'` | `'auto'` (native fast-path + `wasmshake.wasm` fallback), `'wasm'` (in-process only), or `'native'` |
| `binPath` | auto-detected | Explicit path to `wasmshake` binary, or `null` to force `wasmshake.wasm` |
| `cacheDir` | `'.wasmshake-cache'` | SHA-256 content-addressable cache directory |
| `implicitExports` | `['memory']` | Exports always kept if present in the binary |
| `pruneIndirectBySig` | `true` | Signature-filtered `call_indirect` pruning on closed tables |
| `closedTables` | `false` | Treat imported/exported tables as closed |
| `trimDataZeros` | `true` | Losslessly strip/split zero runs (`>= 16 B`) in active data |
| `gcDataRelocs` | `false` | Coupled 3-way `CODE ↔ DATA ↔ TABLE` reloc GC via `--emit-relocs` |
| `icf` | `false` | Identical Code Folding (`false`, `true` / `'safe'`, or `'all'`) |
| `devirt` | `false` | Guarded, trap-preserving single-target `call_indirect` devirtualization |
| `devirtUnchecked` | `false` | Unchecked single-target `call_indirect` devirtualization |
| `trapStub` | `false` | Shared `unreachable` stub instead of sparse active `elem` splitting |
| `stripCustom` | `true` | Strip custom sections (`name`, `producers`, relocs, debug) |
| `keepImports` | `false` | Keep unused function/tag imports |
| `opt` | `false` | Pure-Odin post-shake optimizer (peephole/CFG, size-guarded DAE & tiny leaf inlining) |
| `reorderFuncs` | `false` | Compression-aware DFS call-graph & hot-LEB function reordering |
| `stripDeadImportStubs` | `false` | Strip pruned Wasm import stubs from emitted JS via AST |
| `onReport` | `null` | Callback receiving `PluginReportEvent` metrics |

## License

MIT
