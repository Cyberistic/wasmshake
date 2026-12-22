# WasmShake Launch Video — 3 Storylines

## Core Fact Spine (Verified Real Outputs)
- **One line:** Ship 63 MiB Wasm toolchains, ML runtimes, FFmpeg, and 5-codec edge image pipelines under Cloudflare Workers' 1 MiB Free Tier — and lift Wasm SIMD loops straight to WebGPU WGSL — without recompiling from source.
- **Real verified numbers:**
  - `@biomejs/wasm-web`: `63.47 MiB → 1.33 MiB` raw (`17.5 MiB → 414.9 KiB` gz, `-97.7%`, `31.0×` faster V8 compile, CF Free Tier unlocked)
  - `@duckdb/duckdb-wasm` (Wasm EH): `34.25 MiB → 6.21 MiB` raw (`7.72 MiB → 1.84 MiB` gz, `1.30 MiB` br11, `62,515 → 5,432` funcs `-91.3%`, `12.8×` faster V8 compile)
  - `onnxruntime-web`: `14.16 MiB → 166.2 KiB` (`54.1 KiB` br11, `-98.85%`, startup `161.2 → 12.4 ms`)
  - `@ffmpeg/core`: `30.64 MiB → 443.5 KiB` gz (`-95.56%`, `22,108 → 1,028` funcs)
  - `tiktoken`: `5.33 MiB → 631.9 KiB` gz (`-74.2%`, CF Free Tier unlocked)
  - `gpu-lift`: raw `v128` `simd_saxpy` → `636 B` `@compute @workgroup_size(64)` WGSL (64/64 bit-exact)
  - Cloudflare Workers Edge Image: `7.18 MB → 770.8 KiB` gz, `4.7 KiB` Odin SIMD128 DCT JPEG (`43.3 ms` 12 MP + ThumbHash, `110 ms` 12/12 CDN batch)
  - Dual-kernel Lean 4 + Odin verification (`36` theorems, `11/11` bugs closed)

---

## Option A (Recommended) — "The 1 MiB Wall" (Sheet-Style Studio Tour × Real Before/After Collapse)
- **Why recommended:** Pairs the exact tactile studio craft of `sheet.dipxsy.app` with an immediately visceral engineering tension — Cloudflare's `1,024 KiB` red deploy limit — then proves 4 real big-name binaries breaking cleanly underneath it.
- **Device & Form:** *Life before and after* + *Object-to-object chain* (a failed deploy error turns into the WasmShake Studio workbench, which morphs into the GPU WGSL lifter, then opens the live Boba Taro Effect UI & TanStack masonry grid).
- **First 2 seconds:** Frame 0 opens on a crisp real terminal failing a Cloudflare Workers deploy (`✘ Script size 17.96 MiB exceeds 1,024 KiB Free Tier limit` on `@biomejs/wasm-web`); a large crisp cursor clicks `wasmshake auto` and the 17.96 MiB red bar physically collapses below the 1 MiB line to `414.9 KiB` in `336 ms`.
- **Beats:** `Hook (CF 1 MiB deploy wall breaks) → Tension (63 MiB Biome, 30 MiB FFmpeg, 14 MiB ONNX stacked) → Reveal (WasmShake studio rises over the twilight taro sky) → Proof 1 (Big-Name compression cascade: Biome -97.7%, ONNX -98.85%, FFmpeg -95.56%, tiktoken -74.2%) → Proof 2 (Studio clicks WebGPU Lifter: raw v128 loop transforms live into 636 B WGSL) → Payoff (Zooms into live 770.8 KiB Cloudflare Edge Image + zero-React Effect UI masonry painting 12/12 CDN HITs) → Claim (Zero-dep Odin · Formally proved in Lean 4) → End card (Boba Taro mascot + wasmshake.sudokw.com + npx wasmshake auto)`.
- **Look:** WasmShake's own painted twilight indigo & sunlit cream sky worlds, crisp Satoshi display type + JetBrains Mono numbers, macOS workbench chrome, rationed taro `#C9A7F5` & matcha `#86EFAC` highlights on exact measured numbers.
- **Sound:** 19 bundled offline tactile SFX (click on real cursor actions, soft key ticks on CLI command, pop on each binary dropping under 1 MiB, whoosh on container morphs) + silent bed (or drop in your own music track — HeyGen catalog not signed in).

---

## Option B — "Deadpan Speed-Run" (Cheng Lou / Handwired Kinetic Proof Cut)
- **Device & Form:** *A number lands* + *One frame that rebuilds* (a single high-contrast tactile workbench grid that never leaves the frame, snapping crisply between raw binary sizes, V8 compile stopwatches, live side-by-side Wasm vs WGSL, and live 12-image masonry load races).
- **First 2 seconds:** Frame 0 opens on a raw side-by-side V8 compile race: `biome_wasm_bg.wasm (63.47 MiB)` crawling at `46.18 ms` on the left while `shaken.wasm (1.33 MiB)` finishes at `1.49 ms` (`31.0×` faster) on the right before the first second ends.
- **Beats:** `Hook (31× V8 compile race) → Tension ("You can't tree-shake Wasm") → Proof 1 (4-row rapid-fire byte collapse: Biome, ONNX, FFmpeg, DuckDB/PGlite/tiktoken) → Proof 2 (12 MP photo: 203 ms → 43.3 ms via 4.7 KiB Odin SIMD128 DCT) → Proof 3 (Same .wasm loop lifted to 636 B WebGPU WGSL + zero-Wasm CSP JS) → Payoff (Live Effect UI 0 KB React + TanStack Start 12/12 CF CDN HIT) → End card (Boba Taro stamp + wasmshake.sudokw.com)`.
- **Look:** Cute Neubrutalist warm cream `#FFF7EB` dot-grid paper, bold `#121212` 2.5 px ink strokes, hard offset shadows, matcha `#A8E6A3` / butter `#FFE169` / taro `#C9A7F5` status fills (matching our live Masonry & Effect UI demos and launch cards).
- **Sound:** Crisp percussive bundled offline SFX synced to each stopwatch stop and byte counter snap (no music bed unless supplied).

---

## Option C (The Bold One) — "Inside the Monolith" (Camera Dives Inside a Single `.wasm` File)
- **Device & Form:** *The object is the explanation* + *An endless zoom* (the camera starts outside a massive `63.47 MiB` `.wasm` section map, dives straight into its `Code`, `Elem`, and `Data` sections watching 44,224 dead functions and 9.7 MB of cold `.data` dissolve away in real time, then zooms through one surviving `v128` SIMD loop that unfolds into a 64-lane WebGPU compute grid).
- **First 2 seconds:** Frame 0 fills the screen with a physical proportional treemap of `biome_wasm_bg.wasm` (`45,956` functions packed like dense city blocks); at `0.5 s` the hot trace lights up `1,732` violet blocks and the other `97.7%` shears cleanly off-screen.
- **Beats:** `Hook (45,956-function treemap shears down to 1,732) → Tension (Why static DCE fails on vtables & .data) → Reveal (WasmShake's 3-way reloc + PGO + E-graph pass) → Proof 1 (Camera dives into one hot v128 loop → lifts to 636 B WGSL shader) → Proof 2 (Camera pulls out to 5 shaken codecs fitting inside a single 770.8 KiB Cloudflare Worker) → Payoff (Live Boba Taro masonry & Effect UI message timeline) → End card (Boba Taro mascot + wasmshake.sudokw.com)`.
- **Look:** High-contrast architectural blueprint / dark obsidian studio (`#0C0D14`) shifting into warm sunlit cream (`#FFF7EB`) at the payoff when the live image gallery arrives.
- **Sound:** Rising tension offline SFX + impact hit when 97.7% of the monolith shears away; silent bed unless a track is provided.
