# Launch thread

Assets are in `out/thread/`, numbered to match the posts.
Post Tue–Thu, 8–10am US Pacific. Reply to your own post 1 for 2–8; don't add links until the last post.

---

**1/** · `01_hero.mp4`

> My dear friends, I'd like to show you what I've been building.
>
> Introducing wasmshake: tree-shake any WebAssembly binary.
> – no source code, no recompiling
> – DuckDB-wasm 34 MB → 2.2 MB
> – same outputs, now with exact TypeScript types

**2/** · `02_images_demo.mp4`

> Cloudflare charges $0.50 per 1,000 image optimizations.
>
> So we shook a whole image pipeline (AVIF, WebP, JPEG, PNG, HEIC + ThumbHash) into one Worker you host yourself. Drop-in for TanStack Start and Effect UI.
>
> 1M images a month: $497.50 vs about $5.

**3/** · `03_results.png`

> Don't believe us? Unmodified npm packages, same outputs on inputs the profiler never saw:
>
> biome 63.5 MB → 1.3 MB
> ffmpeg 30.6 MB → 997 KB
> onnxruntime 14.2 MB → 166 KB

**4/** · `04_pglite.png`

> Some packages don't run on Cloudflare or Rivet at all. PGlite compiles WebAssembly at runtime, and Workers forbid that.
>
> wasmshake precompiles it. Same package, no fork, and 9 MB → 1.8 MB on the way.

**5/** · `05_types.png`

> It also writes exact types for whatever survives the shake. Call something we removed and it's a compile error, not a crash in production.

**6/** · `06_monologue.mp4`

> We also made a short film about dead code.

**7/** (no media)

> Self-hosted, MIT, and written in Odin with zero dependencies. Your binaries never leave your machine.

**8/** (links)

> wasmshake.sudokw.com
> github.com/sudo-kw/wasmshake
> npm i -D wasmshake

---

## Notes

- **"$497.50 vs about $5"**: Cloudflare Images is $0.50 per 1,000 unique transformations after 5,000 free. The Workers number is the $5 Paid plan (10M requests + 30M CPU-ms included) at ~43 ms CPU per 12 MP photo. Don't say "free": the Workers Free plan caps CPU at 10 ms per request.
- **No "1 MiB Free Tier" anywhere.** Cloudflare's current limits are 64 MiB per Worker with no compressed-size limit; the real limits are 1 s startup and 128 MB memory.
- **Numbers source**: `benchmarks/big-name-targets.json` and README. PGlite figure is the README's updated 1.77 MiB.

---

## Instagram carousel

Slides in `out/instagram/` (1080×1350, 4:5), post in filename order. Videos 01, 02, 05, 06 share one continuous track, so the music carries across swipes.

Caption:

> Most of your WebAssembly never runs. 🧋
>
> wasmshake shakes the dead code out of any .wasm: no source, no recompiling, same outputs. DuckDB 34 MB → 2.2 MB.
>
> Plus image optimization for TanStack Start and Effect UI on your own Cloudflare Worker, with ThumbHash blur-up.
>
> Self-hosted, MIT, written in Odin. Link in bio.
