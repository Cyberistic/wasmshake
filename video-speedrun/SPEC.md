# SPEC — WasmShake Deadpan Speed-Run (Video 2)

GOAL:    Prove in 22 seconds of unedited numbers that WasmShake shrinks real-world WebAssembly monoliths 10x–31x faster without touching source code, driving developers to run `npx wasmshake auto`.
OUTPUT:  HyperFrames, 1920 x 1080, 30 fps
TIME:    22.0 s x 30 fps = 660 frames; kinetic SFX-driven beat clock (zero music bed, precision foley hits 1 frame after each visual slam)
LOOK:    ground #FFF7EB warm cream with radial-gradient dot grid (1.5 px dots in rgba(18,18,18,0.14) on 28 px pitch);
         ink #121212 for all borders (3–5 px solid), primary copy, and hard offset drop shadows (6 px 6 px 0 #121212; 8–12 px on hero cards);
         accents: Matcha #A8E6A3 (shaken winner / pass), Butter #FFE169 (totals / primary stamp), Taro #C9A7F5 (secondary proof / CLI shadow), Coral #FF8FAB (original monolith / slow baseline);
         display face: Archivo Black 400 (38–116 px, tracking -0.02 to -0.03em) & Outfit 800/900 (30–36 px);
         numeric/data face: JetBrains Mono 600/700 (28–84 px, tabular-nums);
         medium: Cute Neubrutalist printed proof cards (Gleam / Gumroad x Boba Taro) — flat fills, zero gradients, zero blur/glow, crisp mechanical motion.
OBJECTS:
         - Side-by-side V8 compile stopwatch bench cards with live ms counters and scaleX progress tracks
         - 6-row live-collapsing monolith scoreboard with full-width dual-layer shrink bars
         - Framed Shiba vending & gem tree-shake artwork (`04-shiba-vending.jpg`, `02-gem-tree-shake.jpg`) with blocky SVG ThumbHash mosaic wipe bar decoding into sharp WebP pixels
         - Boba Taro mascot stamp (`wasmshake-taro-logo.jpg`) inside a thick-bordered square card with Matcha/Butter URL pills and dark CLI strip
MOTION:
         - enter: power4.out (6–10 frames / 0.20–0.33s) for cards and badges; back.out(1.5–1.7) (12–16 frames / 0.40–0.52s) for hero stamps and mascot drop
         - move: linear (`none`) for slow baseline stopwatch (3.8s) vs power3.out (0.45s) for shaken winner; expo.out (0.35s) for monolith bar collapses; power2.inOut (1.1s) for ThumbHash wipe
         - exit: hard frame cuts on exact scene boundaries (6.0s, 12.0s, 18.0s)
         - staggers: 0.48s per monolith row collapse; 0.14s per badge pop
SHOTS:
         - r1_race (f0–f180, 0.0s–6.0s): Frame 0 shows full split V8 benchmark cards (Coral Original 63.47 MiB vs Matcha Shaken 1.29 MiB). At 0.4s both tracks race; right finishes at 0.85s with `1.49 ms · 31.0× FASTER` + `CF FREE TIER ✓` impact; deadpan Taro caption lands at 2.6s while left track grinds to `46.18 ms` at 4.2s. Sound: click@0.42s, impact@0.88s, key@2.63s, pop@4.22s. Hard cut to r2_gauntlet.
         - r2_gauntlet (f180–f360, 6.0s–12.0s): 6-row scoreboard of real monoliths collapses row-by-row (`@biomejs/wasm-web`, `@duckdb/duckdb-wasm`, `@ffmpeg/core`, `onnxruntime-web`, `tiktoken`, `@electric-sql/pglite`) from 6.5s to 9.4s; Butter total stamp `115.8 MiB → 14.4 MiB · 129,482 → 12,783 FUNCS` slams in at 10.2s. Sound: whoosh@6.0s, rotating key/click/pop per row, impact@10.23s. Hard cut to r3_edge_speed.
         - r3_edge_speed (f360–f540, 12.0s–18.0s): Left framed artwork decodes from blocky ThumbHash mosaic to crisp pixels (12.35s–13.55s); right 3 stopwatch cards snap in (`203 ms → 43.3 ms`, `1,730 ms → 110 ms`, `7.18 MB → 770.8 KiB gz`); bottom 3 package badges lock in at 16.4s. Sound: whoosh@12.0s, pop@13.25s, pop@14.45s, click@15.65s, key@16.45s. Hard cut to r4_stamp.
         - r4_stamp (f540–f660, 18.0s–22.0s): Boba Taro mascot drops into thick-bordered square card (`back.out(1.5)`), `WasmShake` slams beside it, Matcha (`wasmshake.sudokw.com`) and Butter (`github.com/Cyberistic/wasmshake`) pills pop at 18.85s, dark CLI strip (`npx wasmshake auto --wasm=app.wasm --run=workload.mjs`) locks at 19.35s and holds rock-steady for 2.35s to 22.0s. Sound: whoosh@18.0s, impact@18.28s, pop@18.88s, key@19.35s.
BANNED:
         - black or dark navy void ground
         - glow, bloom, neon, mesh gradients, glass cards, CSS filter blur
         - serif display fonts, italic accents, numbered "01 / 02" labels
         - text below 28 px at 1080p
         - empty frame 0
         - CSS transform on GSAP-animated nodes, `repeat: -1`, `Date.now()`, `Math.random()`, network URLs
         - mentioning "Next.js"
QA:
         - t=0.6s (r1 mid-race, right almost done, left barely moved, readable thumbnail)
         - t=2.5s (r1 winner stamp landed `1.49 ms · 31.0× FASTER`, left still grinding)
         - t=8.5s (r2 scoreboard mid-collapse, rows crisp and aligned)
         - t=14.5s (r3 ThumbHash wiped sharp, 12 MP + 12-image CDN bars snapped)
         - t=20.0s (r4 end card completely settled, mascot + WasmShake + pills + CLI crisp inside safe area)
