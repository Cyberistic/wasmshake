# WasmShake Launch Film — SPEC.md ("The 1 MiB Wall")

```text
GOAL:    Viewer sees a 17.54 MiB gzipped Wasm deploy crash into Cloudflare's 1 MiB Free Tier wall, watches WasmShake collapse five real production binaries underneath it, lifts a raw v128 SIMD loop to WebGPU WGSL, and finishes on the live 770.8 KiB Edge Image app ready to run `npx wasmshake auto`.

OUTPUT:  HyperFrames, 1920 x 1080, 30 fps, MP4 (delivery quality)
         Target file: /Users/cyberistic/Documents/wasmshake/out/wasmshake_launch_studio.mp4

TIME:    30.0 s x 30 fps = 900 frames
         s1_wall      0.0 s -  6.0 s  (frames   0 - 180, 180 f)
         s2_bignames  6.0 s - 13.5 s  (frames 180 - 405, 225 f)
         s3_gpu      13.5 s - 20.5 s  (frames 405 - 615, 210 f)
         s4_edge     20.5 s - 26.0 s  (frames 615 - 780, 165 f)
         s5_end      26.0 s - 30.0 s  (frames 780 - 900, 120 f)

LOOK:    Two worlds rooted in WasmShake's real painted sky artwork and live UI:
         - World 1 (Twilight Studio — s1, s2, s3, s5):
           Ground: assets/img/hero-sky-dark.jpg (1344x756 full-bleed cover)
           Workbench surface: #0C0D14 obsidian, 2 px border #2A2D42, 24 px radius,
             drop shadow 0 28px 64px rgba(4, 5, 12, 0.62)
           Primary ink: #F8FAFC (contrast > 16:1 on #0C0D14)
           Secondary ink: #CBD5E1 (contrast > 11:1 on #0C0D14)
         - World 2 (Sunlit Cream Neubrutalist Studio — s4):
           Ground: assets/img/hero-sky-light.jpg (1344x756 full-bleed cover)
           Cards & browser frame: #FFF7EB cream, 3 px solid #121212 ink border,
             hard offset shadow 8px 8px 0 #121212, 20 px radius
           Primary ink: #121212 (contrast > 17:1 on #FFF7EB)
         - Rationed accents:
           Taro   #C9A7F5 (brand mark, WasmShake command, GPU scan beam, Tier 2)
           Matcha #86EFAC (deployed under 1 MiB, bit-exact verification, Tier 1)
           Alert  #FB7185 (ONLY on failing 17.54 MiB deploy bar and 1,024 KiB limit wall in s1)
           Butter #FFE169 (ONLY on s4 warm neubrutalist metric tile matching live UI)
         - Typography (bundled fonts only — zero @font-face errors):
           Display: Outfit 800/900, tracking -0.03em, 44-112 px
           Monospace/Numbers: JetBrains Mono 500/700, 29-42 px (tabular-nums)
           Hard floor: EVERY text element >= 29 px (>= 2.68% of 1080 px short side)
         - Safe area: 72 px top/bottom, 96 px left/right (content inside 1728 x 936 px)

OBJECTS: 1. Cloudflare Deploy Terminal (s1): 1540 x 760 px dark obsidian window with macOS title bar,
            real wrangler error line, scaled byte bar crossing a red dashed 1,024 KiB vertical wall,
            interactive `wasmshake auto` button, and 82 px crisp white/ink SVG cursor.
         2. Big-Name Collapse Workbench (s2): 1680 x 860 px studio table with 5 real binary rows
            (@biomejs/wasm-web, @duckdb/duckdb-wasm, @ffmpeg/core, onnxruntime-web, tiktoken),
            proportional scaleX bars, and aggregate summary strip.
         3. GPU Lifter Split Workbench (s3): Two 790 x 470 px side-by-side code panes (raw Wasm v128
            vs 636 B WebGPU WGSL), a 10 px taro scan beam sweeping left-to-right across the panes,
            a Matcha bit-exact stamp, and a 3-tier execution ladder along the bottom.
         4. Live Edge Image Browser Showcase (s4): Crisp 1100 x 602 px real product viewport displaying
            assets/img/effect_ui_live.png transitioning to assets/img/masonry_live_tanstack.png
            paired with a 540 px right-hand column of 4 verified neubrutalist metric cards.
         5. End Card Lockup (s5): 216 x 216 px rounded-36px Boba Taro mascot
            (assets/img/wasmshake-taro-logo.jpg) + 112 px Outfit 900 "WasmShake" wordmark +
            34 px verification line + 2 side-by-side CTA pills held 2.2 s.

MOTION:  - Enter: power4.out (0.28 - 0.45 s / 8 - 14 f)
         - Collapse / shrink bars: expo.inOut (0.65 s / 20 f) via scaleX (transform-origin: left center)
         - Cursor sweep: power3.inOut (0.45 s / 14 f), click press: 0.08 s scale 0.84 -> 1.0
         - Mascot spring: back.out(1.45) (0.50 s / 15 f) on scale + y only
         - Wordmark reveal: clipPath inset(0 100% 0 0) -> inset(0 0% 0 0), power3.out (0.42 s / 13 f)
         - Zero CSS transform on GSAP-animated elements; gsap.fromTo() exclusively.

AUDIO:   Bundled offline tactile SFX (no external music bed available; documented in REVIEW.md):
         - click.mp3   (peak +0.073s, vol 0.85, dur 0.35s) on real cursor clicks (1.85s, 23.1s)
         - key.mp3     (peak +0.076s, vol 0.72, dur 0.32s) on CLI command snap (2.05s)
         - impact.mp3  (peak +0.073s, vol 0.52, dur 1.05s, fade-out 0.25s) on 1 MiB wall break (2.52s) and end mark lock (26.25s)
         - whoosh.mp3  (media-start 2.15s, peak +0.35s, vol 0.50, dur 0.85s, fade-out 0.20s) on world shifts (5.85s, 13.35s, 20.35s, 25.85s) and GPU scan sweep (14.7s)
         - pop.mp3     (peak +0.229s, vol 0.58, dur 0.55s, fade-out 0.15s) on binary collapses, WGSL stamp, and metric cards

SHOTS:   S1 (f0-180, 0.0-6.0s): Frame 0 shows failing 17.54 MiB gz deploy bar past 1,024 KiB red wall.
            Cursor enters f42 (1.4s), clicks `wasmshake auto` f56 (1.87s), command snaps f62 (2.07s),
            red bar collapses under 1,024 KiB to 414.9 KiB gz (-97.7%, 31.0x compile) f75-96 (2.5-3.2s),
            green DEPLOYED banner lands f98 (3.27s), holds to 6.0s.
         S2 (f180-405, 6.0-13.5s): Workbench enters f180. Five real big-name rows shrink sequentially
            every 20 f (0.67s): Biome -> DuckDB EH -> FFmpeg -> ONNX -> tiktoken. Aggregate footer
            `7 Big-Name Targets · 115.8 MiB -> 14.4 MiB (-87.5%) · 100% Unseen Parity` lands f318 (10.6s).
         S3 (f405-615, 13.5-20.5s): Split GPU lifter enters f405. Left pane highlights raw v128 SAXPY
            instructions; taro scan beam sweeps left->right f444-480 (14.8-16.0s); Right pane
            materializes 636 B WGSL compute shader + `64/64 Float32 bit-exact` stamp f495 (16.5s);
            3-tier ladder lights up Tier 1 -> Tier 2 -> Tier 3 f516-555 (17.2-18.5s).
         S4 (f615-780, 20.5-26.0s): Sunlit cream world reveals live Effect UI screenshot (effect_ui_live.png)
            with 4 verified stat cards popping right; at f696 (23.2s) cursor switches viewport to live
            TanStack Edge Image masonry (masonry_live_tanstack.png), holding cleanly through 26.0s.
         S5 (f780-900, 26.0-30.0s): Twilight sky returns; Boba Taro mascot springs in f786 (26.2s),
            WasmShake wordmark wipes in f798 (26.6s), Lean 4 subline + CTA pills settle by f834 (27.8s),
            rock-solid hold for 2.2s to f900 (30.0s).

BANNED:  - Empty or dark void frame 0
         - Glow / neon bloom / floating particle orbs / purple gradient backdrops
         - Glassmorphism cards or CSS blur filters on images
         - Small text (< 29 px) or cramped multi-line overflow
         - Tilted 3D screenshots or dimmed screenshots under text
         - Corner-docked logo or decorative HUD corner brackets
         - Mentioning "Next.js" anywhere
         - CSS transform on GSAP-animated elements; gsap.from(); repeat: -1; network fetches

QA:      Snapshots at 0.5s, 3.5s, 9.5s, 16.5s, 23.0s, 28.5s + full `--review` contact sheets:
         - 0.5s: Red failing 17.54 MiB deploy bar crossing 1,024 KiB limit, non-empty crisp thumbnail
         - 3.5s: Collapsed 414.9 KiB gz green bar below 1,024 KiB wall + DEPLOYED banner
         - 9.5s: 5 big-name rows readable, bars shrunk, zero clipped text
         - 16.5s: Raw Wasm v128 left, 636 B WGSL right, 64/64 bit-exact badge crisp
         - 23.0s: Sunlit cream world, real Effect UI + 4 crisp metric cards, high contrast
         - 28.5s: Centered Boba Taro mascot + WasmShake wordmark + Lean 4 subline + CTA pills
```
