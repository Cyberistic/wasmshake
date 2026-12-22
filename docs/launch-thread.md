# WasmShake X / Twitter Launch Thread Kit

Inspired by Cheng Lou's deadpan technical show-and-tell cadence + Gleam/Gumroad cute Neubrutalism (Boba Taro Shake brand mark). Zero hype words, concrete numbers, live clickable Cloudflare Workers demos, and reproducible benchmarks.

---

## Video Assets Ready to Attach (All 1080p MP4 — Zero Static-Screenshot Substitutes)

| Tweet | Video File | Duration & Vibe |
|---|---|---|
| **Tweet 1 (Hero Launch Film)** | [`out/wasmshake_launch_studio.mp4`](../out/wasmshake_launch_studio.mp4) (`5.4 MB`, 1080p 30fps) | **30 s Sheet-Style Studio Tour ("The 1 MiB Wall"):** Cloudflare `1,024 KiB` deploy wall breaking on Biome (`17.54 MiB → 414.9 KiB gz`), 7-monolith cascade incl. DuckDB-Wasm, live WebGPU WGSL lifting, and sunlit 770.8 KiB Edge Image + zero-React Effect UI payoff |
| **Tweet 4 (Benchmarks Speed-Run)** | [`out/wasmshake_speedrun_bench.mp4`](../out/wasmshake_speedrun_bench.mp4) (`1.9 MB`, 1080p 30fps) | **22 s Cheng Lou / Handwired Neubrutalist Proof Cut:** Side-by-side `31.0×` V8 compile race (`46.18 ms` vs `1.49 ms`), 7 monoliths shrinking (`115.8 → 14.4 MiB`), `4.7×` faster 12 MP Edge Image (`203 → 43.3 ms`) + `110 ms` 12/12 CDN batch |
| **Tweet 7 (Comedy Finale / Option B Hook)** | [`out/wasmshake_monologue.mp4`](../out/wasmshake_monologue.mp4) (`40.9 MB`, 18.1 MB web cut in `apps/site/public/media/`) | **50 s Tim Burton gothic stop-motion monologue:** *"THEY SAID WASM SHAKING WASN'T POSSIBLE"* |
| **Brand / GitHub Avatar** | [`docs/launch-assets/wasmshake-taro-logo.jpg`](./launch-assets/wasmshake-taro-logo.jpg) | 1:1 Kawaii Boba Taro Shake mascot mark |

---

## Option A — Cute Neubrutalist Boba Taro Shake Lead (Recommended)

### Tweet 1 (Hook)
> Everyone says "Wasm is fast, shame you can't tree-shake it."
>
> So I wrote a zero-dependency WebAssembly tree-shaker in Odin, shook 5 real production image codecs (libaom AVIF, LibWebP SIMD128, MozJPEG, Apple HEIC/H.265, Photon) from **7.18 MB → 770.8 KiB gzipped**, and deployed the whole thing to **Cloudflare Workers Free Tier** (< 1 MiB cap).
>
> Live interactive Masonry demo (TanStack Start + Effect + Cloudflare CDN):
> https://wasmshake-masonry-demo.cyb3ristic.workers.dev
>
> 🧵👇
>
> *(Attach: `out/wasmshake_launch_studio.mp4`)*

### Tweet 2 (The "Wait, how?" Reveal)
> Why couldn't you run an edge image transformer on Cloudflare Workers Free Tier before?
>
> Unshaken Wasm codecs are huge:
> • libaom AVIF encoder alone: 3.4 MB (1.1 MB gz — already over the 1 MiB cap)
> • Photon (PNG/WebP/JPEG): 1.84 MB
> • libheif (Apple `.heic` / H.265): 1.42 MB
> • LibWebP SIMD128 + MozJPEG: 500 KB
>
> WasmShake traces live executions, prunes unreachable functions/indirect-table slots/data segments, folds identical functions, runs an E-graph superoptimizer, and patches Emscripten glue for zero runtime `WebAssembly.Module()` / `eval` in `workerd`.
>
> Final deployable Worker (all codecs + JS): **770.8 KiB gz** (`253 KiB` Free-Tier headroom).

### Tweet 3 (TanStack + Effect — Two Separate Zero-Bloat Packages)
> To make it drop-in for real apps (like Unpic, with built-in zero-dep SSR-safe **ThumbHash** blur-up & zero-CLS `srcSet`), I shipped two strictly separated packages:
>
> 1. **`@wasmshake/image-tanstack`** (zero Effect deps)
>    • `imageMetaQueryOptions` + `prefetchImageBatch` built directly for **TanStack Query** & **TanStack Start** loaders
>
> 2. **`@wasmshake/image-effect`** (zero TanStack deps)
>    • **Effect v4** `Context.Service` + `Layer` + `Schema` + bounded-concurrency batch prefetch + pure Elm-Architecture `Model / Message / update` program compatible with **ui.effect.website** (`@effect/ui`)
>
> Toggle between both live in the Masonry Grid demo — zero layout shift, identical ThumbHash blur-up, cached at the edge.
>
> *(Attach: live screenshot of `wasmshake-masonry-demo.cyb3ristic.workers.dev`)*

### Tweet 4 (Benchmarks & What Happens at Batches)
> "Okay cool, but isn't Wasm slow compared to native libvips?"
>
> It was — at first (`64 ms` for 720p, `203 ms` for 12 MP). Then we:
> • Switched to Wasm SIMD128 LibWebP (`method=1`) + AVIF `speed=9`
> • Wrote a **4.7 KiB gzipped pure-Odin Wasm SIMD128 Baseline JPEG decoder** with native ITU-T T.81 DCT `1/2`, `1/4`, `1/8` shrink-on-load (0 imports, 0 JS glue)
> • Replaced float resize with SWAR `Uint32Array` integer area-box / Q8 bilinear
>
> Observed numbers (3 fresh V8 procs/scenario, `Δ = +0.14 ms` noise floor):
> • `256×192 → 128w` WebP: **2.0 ms**
> • `1280×720 → 640w` WebP + ThumbHash: **18.6 ms** (3.9× faster, ThumbHash = +0.6 ms)
> • `1920×1080 → 800w` WebP: **33.3 ms**
> • **12 MP `4000×3000` JPEG → `800w` WebP + ThumbHash**: **43.3 ms** (4.7× faster — right alongside/ahead of native `libvips`, peak RAM `73.5 MiB / 128 MiB`)
>
> Live 12-image concurrent Masonry batch on Cloudflare Edge:
> • Batch #1 (cold miss + upstream fetch): `1,730 ms` (`12/12` OK, `0` OOMs)
> • Batch #2–3 (**Cloudflare CDN HIT**): **`110 ms` wall** (`12/12 cf-cache-status: HIT`, `p50 = 68 ms`)
>
> *(Attach: `out/wasmshake_speedrun_bench.mp4`)*

### Tweet 5 (Honest Tradeoffs — Cheng Lou Style)
> Being honest about where native cloud still wins:
> • 12 MP Apple `.heic` (H.265) in single-threaded scalar Wasm is `~828 ms` (though `2048×1536` tiled HEIC is `~89 ms` and fits `< 104 MiB` RAM)
> • Progressive JPEGs fall back to static-shaken MozJPEG (zero traps on arbitrary internet JPEGs, ~2× slower than our Odin DCT fast-path)
> • Cloudflare Free Tier's `10 ms` CPU cap covers thumbnails/avatars (`2–7 ms`); Paid (`$5/mo`) unlocks 30s CPU for 12 MP bursts — and once transformed, Cloudflare CDN serves repeat hits in `< 1 ms` CPU.

### Tweet 6 (Beyond Images: 7 Big-Name Wasm Monoliths + WebGPU Lifting + Lean 4 Proofs)
> WasmShake works on any `.wasm` (Rust, C/C++, Emscripten, Odin, Zig) — zero source code required:
> • `@biomejs/wasm-web`: `63.5 MiB → 1.33 MiB` (**`414.9 KiB` gz**, `31.0×` faster V8 compile, Cloudflare Free Tier unlocked)
> • `@duckdb/duckdb-wasm` (Wasm EH): `34.25 MiB → 6.21 MiB` (**`1.30 MiB` br11**, `62,515 → 5,432` funcs, `12.8×` faster compile)
> • `@ffmpeg/core`: `30.64 MiB → 443.5 KiB` gz (`-95.56%`)
> • `onnxruntime-web`: `14.16 MiB → 166.2 KiB` (`54.1 KiB` br11, `13×` faster startup)
> • `tiktoken` (`cl100k_base`): `5.33 MiB → 631.9 KiB` gz (Free Tier unlocked)
> • `@electric-sql/pglite` (Postgres 17): `9.25 MiB → 4.69 MiB` + 22-slot zero-`compile()` CF trampoline pool
> • `@resvg/resvg-wasm` (`185.8 KiB` gz), `@sqlite.org/sqlite-wasm` (`168.1 KiB` gz), `quickjs` (`84.8 KiB` gz)
> • **`wasmshake gpu-lift`**: lifts raw Wasm `v128` SIMD & RGBA loops straight to `@compute @workgroup_size(64)` **WebGPU WGSL** (`546–1,210 B`, 64/64 bit-exact) with 3-tier fallback (`WebGPU → Wasm → Zero-Wasm CSP JS`)
> • Core Odin passes formally proved in Lean 4 + Odin dual-kernel (**36 theorems, 0 sorry, 11/11 edge-case bugs proved closed**).

### Tweet 7 (Open Source + Website + Write-Ups + Film)
> Everything is open source — pure Odin binary, self-hosted `50 KiB` Wasm plugin, Vite/Rolldown/esbuild plugins, `@wasmshake/image-tanstack`, `@wasmshake/image-effect/ui` (`effect@4.2.1` zero-React `effect/ui`), Alchemy Cloudflare deploys, and 5 engineering deep-dives:
>
> Website & Write-Ups: https://wasmshake.sudokw.com
> Zero-React Effect UI Demo: https://wasmshake-effect-ui-demo.cyb3ristic.workers.dev
> TanStack Start Masonry Demo: https://wasmshake-masonry-demo.cyb3ristic.workers.dev
> Live Edge Worker: https://wasmshake-edge-image-transform.cyb3ristic.workers.dev/healthz
> Repo: https://github.com/Cyberistic/wasmshake
>
> And yes, we also made a 50-second Tim Burton stop-motion short about shaking Wasm trees until a monolith crushes you:
>
> *(Attach: `out/wasmshake_monologue.mp4`)*

---

## Option B — Tim Burton Stop-Motion Hook (Maximum Viral Contrast)

Lead **Tweet 1** directly with `out/wasmshake_monologue.mp4`:
> "THEY SAID WASM TREE-SHAKING WASN'T POSSIBLE."
>
> So we shook 5 production image codecs (AVIF, SIMD WebP, MozJPEG, Apple HEIC, Photon) from **7.18 MB → 770.8 KiB gz**, added a **4.7 KiB pure-Odin SIMD128 DCT JPEG decoder** (`43.3 ms` on 12 MP!), and shipped it live to Cloudflare Workers Free Tier with **TanStack** + **Effect** + **ThumbHash**.
>
> Live Masonry demo + benchmarks below 🧵👇
>
> *(Attach: `out/wasmshake_monologue.mp4`)*

Then follow immediately with Tweets 2–7 above (using `thread_card_hero.jpg` on Tweet 2 and `thread_card_benchmarks.jpg` on Tweet 4) — giving the dark gothic comedy hook upfront, then surprising readers with the adorable pastel Boba Taro Shake Neubrutalist demo!
