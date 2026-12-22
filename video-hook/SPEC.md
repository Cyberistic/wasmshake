# WasmShake — 16s Viral Hook Launch Film (`video-hook`)

## Format & Constraints
- Canvas: `1920 × 1080`, `30 fps`, `16.0 s` (`480` frames)
- Fonts (bundled only): `Archivo Black` (display slams), `Outfit` (900 headings), `JetBrains Mono` (700 telemetry/badges)
- Minimum readable text size: `>= 32px` everywhere; action-safe padding `>= 60px` vertical / `96px` horizontal
- Palette:
  - Dark twilight ground: `#0C0D14` over `hero-sky-dark.jpg`
  - Sunlit cream ground (Scene 4): `#FFF7EB` over `hero-sky-light.jpg` with `#141222` ink
  - Double-bar comparison system:
    - **Theirs / Original**: Red `#FB7185`
    - **WasmShake (Ours)**: Purple→Green gradient `#C9A7F5 → #86EFAC`
- Banned defaults: zero slow cursor drifts, zero multi-second static holds before the first visual payoff, zero dense walls of code, zero CSS `filter` on images, zero `transform` conflicts between CSS and GSAP.
- Audio: tactile offline SFX (`impact.mp3`, `pop.mp3`, `click.mp3`, `key.mp3`, `whoosh.mp3` trimmed with `data-media-start="2.18"`) synced 1 frame after every visual slam and cut; true peak kept under `-1 dBTP`.

## Shot List (16.0 s Total)
1. **`h1_hook` (`0.0s–2.6s`, 2.6s) — Instant Shock Hook**
   - `0.00s` (Thumbnail frame): Colossal RED `63.5 MB` slab (`@biomejs/wasm-web`) smashed against dashed red `1 MiB WALL` over twilight sky.
   - `0.45s`: Boba Taro mascot slams in (`back.out(1.9)`) and violently shakes the slab across 4 tremor beats (`0.55s–0.92s`).
   - `0.95s`: Explosive double-bar collapse — RED `63.5 MB` stays on top as reference while PURPLE→GREEN bar snaps underneath to `415 KB gz` inside the 1 MiB limit, followed by `-98% · 31× FASTER` matcha stamp at `1.10s`.
2. **`h2_crush` (`2.6s–7.2s`, 4.6s) — Rapid-Fire Double-Bar Crush**
   - Header: `THEIRS` (RED pill) `vs` `WASMSHAKE` (PURPLE→GREEN pill).
   - 5 monolith rows slam in every `0.65s` with synced `pop.mp3`:
     - `@biomejs/wasm-web` · `63.5 MB → 1.3 MB` · `31×`
     - `@duckdb/duckdb-wasm` · `34.3 MB → 6.2 MB` · `12.8×`
     - `@ffmpeg/core` · `30.6 MB → 444 KB gz` · `-96%`
     - `onnxruntime-web` · `14.2 MB → 166 KB` · `13×`
     - `tiktoken` · `5.3 MB → 632 KB gz` · `FREE TIER`
3. **`h3_ts_gpu` (`7.2s–10.6s`, 3.4s) — Type-Safe `.d.ts` + 64-Lane WebGPU Flash**
   - `7.2s–8.8s` Left panel: `STRICT TS FROM RAW .WASM` — red strikethrough `deadExport()` (`TS2339 BLOCKED`) vs green `resize()` (`TYPED .d.ts ✓`).
   - `8.8s–10.6s` Right panel: `RAW WASM → WEBGPU` — 1 red CPU dot bursts into 64-tile purple/green GPU compute grid (`546 B WGSL · 64/64 EXACT`).
4. **`h4_tanstack_edge` (`10.6s–13.9s`, 3.3s) — Image Optimization for TanStack & Effect on Cloudflare**
   - Snaps to bright sunlit cream `#FFF7EB`.
   - Left: Live ThumbHash mosaic → razor-sharp Shiba Boba (`04-shiba-vending.jpg`) & Gem Tree (`02-gem-tree-shake.jpg`) wipe in `0.7s`.
   - Right: Three double-bar cards (`200 MB Docker` vs `770.8 KB CF Free Tier`; `12 MP: 203 ms` vs `43.3 ms (4.7×)`; `12-Img CDN Batch: 1,730 ms` vs `110 ms · 12/12 HIT`).
   - Bottom compatibility pills: `TanStack Start` · `Effect UI (0 KB React)` · `Cloudflare + Rivet Ready`.
5. **`h5_slam` (`13.9s–16.0s`, 2.1s) — Punchy End Slam**
   - Twilight sky; Boba Taro mascot springs in (`back.out(1.8)`) beside giant `WasmShake` + `wasmshake.sudokw.com`, held crisp `>= 2.0s` to `16.0s`.
