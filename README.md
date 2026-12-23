<p align="center">
  <img src="docs/images/logo.png" alt="wasmshake" width="100%">
</p>

# wasmshake

**Shake the dead code out of any WebAssembly binary.** No source code, no recompiling, same outputs.

A zero-dependency WebAssembly tree-shaker in pure [Odin](https://odin-lang.org/), with Vite, Rollup, Rolldown and esbuild plugins.

> **Check [`guide.md`](guide.md) for usage.** · `npm i -D wasmshake`

**Live:** [wasmshake.sudokw.com](https://wasmshake.sudokw.com) · [TanStack Start demo](https://wasmshake-tanstack.sudokw.com) · [Effect UI demo](https://wasmshake-effect.sudokw.com)

## Results

Unmodified npm builds, measured in V8, with identical outputs on inputs the profiler never saw:

| Package | Original | Shaken | Saved | Shaken, compressed | V8 compile |
|---|---:|---:|---:|---:|---:|
| `@biomejs/wasm-web` | 63.47 MiB | **1.29 MiB** | **−98.0%** | 414.9 KiB gz | **31.0×** faster |
| `@duckdb/duckdb-wasm` | 34.25 MiB | **2.21 MiB** | **−93.6%** | 747.2 KiB gz | **20.0×** faster |
| `@ffmpeg/core` | 30.64 MiB | **996.5 KiB** | **−96.8%** | 443.5 KiB gz | — |
| `onnxruntime-web` | 14.16 MiB | **166.2 KiB** | **−98.9%** | 54.1 KiB br | **13.0×** faster |
| `tiktoken` | 5.33 MiB | **1.36 MiB** | **−74.4%** | 631.9 KiB gz | **2.3×** faster |
| `@electric-sql/pglite` | 9.03 MiB | **1.77 MiB** | **−80.4%** | 769.6 KiB gz | **4.8×** faster |

## Image optimization on Cloudflare Workers

Cloudflare Images charges $0.50 per 1,000 transformations. We shook AVIF, WebP, MozJPEG, PNG, HEIC and ThumbHash into one Worker you host yourself. Every codec is proven fail-stop with `wasmshake verify-shake`: an image the profile never covered makes it trap, and the Worker retries with a full codec instead of serving a wrong image. Drop-in for **TanStack Start** (`@wasmshake/image-transform-tanstack`) and **Effect UI** (`@wasmshake/image-transform-effect`), with 0 ms ThumbHash blur-up and CDN caching.

## Also in the cup

- **Whole-binary shaking & PGO:** call-graph and `call_indirect` pruning, `CODE ↔ DATA ↔ TABLE` reloc GC, Wizer-style `preinit`, cold-block pruning, lazy chunk splitting.
- **Exact TypeScript types:** `.d.ts` generated from the shaken binary, so calling a pruned export is a compile error (`TS2339`).
- **Cloudflare Workers & Rivet Actors:** precompiled modules, no runtime `WebAssembly.Module()`, built-in `--cf-trampolines`.
- **WebGPU lifting:** hot numeric/SIMD loops become 64-lane WGSL with `WebGPU → Wasm → JS` fallback.

## License

[MIT](LICENSE)
