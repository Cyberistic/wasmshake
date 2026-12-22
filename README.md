<p align="center">
  <img src="docs/images/logo.png" alt="WasmShake logo" width="100%">
</p>

# wasmshake

**Tree-shake any WebAssembly binary — zero LLVM, zero Binaryen, zero source recompilation.**

`wasmshake` is a zero-dependency WebAssembly tree-shaker, binary supercompiler, and WebGPU compute lifter in pure [Odin](https://odin-lang.org/), with Vite, Rollup, Rolldown, and esbuild plugins.

> **Check [`guide.md`](guide.md) for usage** (CLI commands, flags, bundler plugins, and verification suites).

**Live:** [wasmshake.sudokw.com](https://wasmshake.sudokw.com) · [TanStack Start (& Query) Image Demo](https://wasmshake-masonry-demo.cyb3ristic.workers.dev) · [Effect UI (0 KB React) Image Demo](https://wasmshake-effect-ui-demo.cyb3ristic.workers.dev)

---

## Real-World Results

Measured live in V8 against unmodified npm builds with 100% unseen-input parity:

| Target | Original | WasmShake | Saved | Edge / Wire | V8 Compile |
|---|---:|---:|---:|---:|---:|
| `@biomejs/wasm-web` | 63.47 MiB | **1.29 MiB** | **-98.0%** | **414.9 KiB gz** (CF Free) | **31.0×** |
| `@ffmpeg/core` | 30.64 MiB | **996.5 KiB** | **-96.8%** | **443.5 KiB gz** (CF Free) | — |
| `onnxruntime-web` | 14.16 MiB | **166.2 KiB** | **-98.9%** | **54.1 KiB br** (CF Free) | **13.0×** |
| `@duckdb/duckdb-wasm` | 34.25 MiB | **2.21 MiB** | **-93.6%** | **747.2 KiB gz** (CF Free) | **20.0×** |
| `tiktoken` | 5.33 MiB | **1.36 MiB** | **-74.4%** | **631.9 KiB gz** (CF Free) | **2.3×** |
| `@electric-sql/pglite` | 9.03 MiB | **4.58 MiB** | **-49.3%** | 22-slot CF trampolines | **2.7×** |
| **Edge Image Worker** | 200+ MB Docker | **770.8 KiB gz** | **-99.6%** | 5 Codecs + 4.7 KiB Odin DCT | **4.7×** |

---

## Capabilities

- **Whole-binary shaking & PGO:** call-graph & `call_indirect` pruning, 3-way `CODE ↔ DATA ↔ TABLE` reloc GC, Wizer-style `preinit`, cold-block pruning, and multi-chunk lazy splitting.
- **Strict TypeScript `.d.ts`:** emits exact `WasmExports` from the shaken binary — pruned exports fail at compile time (`TS2339`).
- **Cloudflare Workers & Rivet Actors:** zero runtime `WebAssembly.Module()`, built-in `--cf-trampolines`, and static `< 1 MiB` Free-Tier checks.
- **WebGPU WGSL lifting & RAM compaction:** lifts numeric/SIMD loops to 64-lane WGSL with 3-tier fallback (`WebGPU → Wasm → Pure JS-CSP`) and cuts initial RAM up to 99.2%.
- **Edge Image Optimization:** drop-in `@wasmshake/image-tanstack` and `@wasmshake/image-effect` with 0 ms ThumbHash blur-up and Cloudflare CDN caching.

---

## Usage & License

Check [`guide.md`](guide.md) for usage. Licensed under [MIT](LICENSE).
