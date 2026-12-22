# REVIEW — WasmShake Deadpan Speed-Run (`wasmshake_speedrun_bench.mp4`)

## Creative Calls & Storylines Not Built
- **Built (Storyline B — Deadpan Speed-Run / Cheng Lou × Handwired Kinetic Neubrutalism):** Zero fluff, zero gradients, zero neon glow. Warm cream `#FFF7EB` dot-grid ground with 3–5 px `#121212` borders, hard offset shadows, Matcha `#A8E6A3`, Butter `#FFE169`, Taro `#C9A7F5`, and Coral `#FF8FAB`. Opens straight on a live V8 compile stopwatch race where the shaken Biome binary finishes in `0.45 s` (`1.49 ms · 31.0× FASTER`) while the 63.47 MiB original painfully grinds across the screen until `4.2 s` (`46.18 ms`).
- **Not built:** Narrative explainer walkthroughs with voiceover or dark-mode developer terminal screencasts — this cut is intentionally deadpan, high-contrast, and immediately legible muted or at phone width.
- **ThumbHash wipe without CSS filters:** Implemented a 6×4 palette-matched Neubrutalist mosaic overlay + Butter wiper bar over `04-shiba-vending.jpg` and `02-gem-tree-shake.jpg` driven by GPU `scaleX` / `x` transforms so there are zero CSS filters.

## Measured vs Looked At vs Unheard
- **Measured (`hyperframes check --json`):**
  - `ok: true`
  - `lint`: `0` errors, `0` warnings
  - `layout`: `0` errors, `0` warnings (safe area, clipping, contrast, overflow, text floor `>= 28 px`)
  - `craft`: `0` errors, `0` warnings (read-time floor, static sweep, frame 0 non-empty)
  - `audio`: `0` errors, `0` warnings (all 21 SFX clips active, trimmed onto audible windows with `data-media-start="2.22"` for `whoosh.mp3`, zero same-track overlaps)
- **Looked at (visual snapshot review):** Inspected rendered PNGs at `0.0s`, `0.6s`, `2.5s`, `4.8s`, `8.5s`, `11.0s`, `12.8s`, `14.5s`, `16.8s`, `20.0s`. Caught and fixed three real visual issues on pass 1:
  1. `t=0.0s` / `0.6s` (`r1_race`): added balanced `READY → COMPILING... → 100% DONE` status pill on the right card and moved initial hidden states from `tl.set(..., 0)` to immediate `gsap.set(...)` outside the timeline.
  2. `t=8.5s` (`r2_gauntlet`): eliminated `immediateRender: true` overlap on `#r2-s6` by collapsing to a single bar per row animating `scaleX` + `#ff8fab → #a8e6a3`, so uncollapsed monoliths read clearly as Coral before snapping down to Matcha.
  3. `t=16.8s` (`r3_edge_speed`): boxed the winning benchmark readouts (`43.3 ms`, `110 ms`, `770.8 KiB gz`) in Matcha/Butter bordered pills so they separate visually from the baseline numbers.
- **Not heard:** Audio mix was measured via `hyperframes check` and `hyperframes audio --json` (loudness, peak, onset/peak alignment 1 frame after visual hits), not auditioned by ear.

## Weakest Shot & Future Iteration
- **`r3_edge_speed` (`12.0s–12.8s`):** During the first `0.85 s` of the ThumbHash wipe, the right half of the frame is blank cream dot-grid before Card 1 slides in. With more time, the three right-hand card outlines could sit in place on entry at `12.05 s` with empty tracks that race sequentially, eliminating the brief right-side whitespace while preserving the left-to-right eye lead.

## Warnings Kept on Purpose
- **None** — `hyperframes check --json` passed with `0` errors and `0` warnings across lint, layout, craft, and audio.
