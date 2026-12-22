# WasmShake Launch Film — REVIEW.md

## Creative Calls Made (and Storylines Not Built)
- **Chosen storyline:** Storyline A ("The 1 MiB Wall" — Sheet-Style Studio Tour × Real Before/After Collapse), 1920×1080 at 30 fps, 30.0 s (900 frames).
- **World shift:** Deep twilight taro studio (`assets/img/hero-sky-dark.jpg` + `#0C0D14` obsidian workbenches) for engineering proof (`s1_wall`, `s2_bignames`, `s3_gpu`, `s5_end`), shifting cleanly to sunlit cream neubrutalist studio (`assets/img/hero-sky-light.jpg` + `#FFF7EB` cards with `#121212` ink borders and hard offset shadows) in `s4_edge` so the real captured `effect_ui_live.png` and `masonry_live_tanstack.png` product screenshots sit natively in their own visual world.
- **Bundled typography only:** `Outfit` (800/900) for display titles and `JetBrains Mono` (500/700) for numbers, CLI commands, and Wasm/WGSL code — every single text element sits at `>= 29 px` (`>= 2.68%` of 1080p height) so every label stays legible even on a 360 px mobile viewport.
- **Not built here:** Storyline B ("Deadpan Speed-Run" V8 stopwatch cut) and Storyline C ("Inside the Monolith" treemap dive) remain documented in `STORYLINES.md` as separate variants.

## Review Pass Findings & Fixes Applied
1. **`t=22.2s, 24.5s · s4_edge (.s4-shot)` (P0 — fixed):** `object-fit: cover` inside the `1136×754` viewport cropped ~100 px off the left/right edges of `effect_ui_live.png` and `masonry_live_tanstack.png`. Switched to `object-fit: contain; object-position: center; background: #FFF7EB`, restoring 100% of both real UIs (mascot, `18.0 ms` card, `Worker /healthz`, masonry cards) with seamless cream framing.
2. **`t=0.5s · s1_wall (.s1-proof-tile & .s1-scale-limit)` (P1 — fixed):** Bottom payoff tiles started at `opacity: 0.25` (prematurely revealing results before the cursor click), and `1,024 KiB FREE TIER WALL` sat slightly right of the `36%` dashed wall. Changed tiles to start at `opacity: 0` (landing at `3.06s–3.30s`), re-weighted the scale flex widths (`14% / 44% / 42%`) so the limit label centers at `36.0%` directly over the dashed wall, and tightened the status swap timing (`2.76s–2.96s`).
3. **`t=6.0s, 13.5s, 20.5s, 26.0s · all scene cut seams` (P1 — fixed):** Primary containers previously faded from `opacity: 0` at local `t=0`, producing a 1-frame empty-sky flash on hard cuts. Changed container entrances to start at `opacity: 0.78–0.85` with mechanical `y`/`scale` settle so every scene cut lands immediately on the next workbench.
4. **Lint & craft cleanups (fixed to 0 errors / 0 warnings):** Replaced `inset: 0` on `#s1-bar-red`/`#s1-bar-green` with explicit `left/top/width/height`, moved initial hidden states from `tl.set(..., 0)` into CSS with `immediateRender: false` on chained `fromTo` tweens, shortened the pre-click command line to `$ wrangler deploy --env prod` to clear `line_unread`, and switched `s2_bignames` metric entry from `x: +14` to `y: +6` to eliminate right-edge container overflow.

## What Was Measured vs. Only Looked At vs. Not Checked
- **Measured automatically (`npx hyperframes check --json`):**
  - `lint`: **0 errors, 0 warnings, 0 info**
  - `layout`: **0 errors, 0 warnings, 0 info** (23 overlap samples + 10 layout samples)
  - `contrast`: **80/80 passed, 0 errors, 0 warnings**
  - `craft`: **0 errors, 0 warnings** (240 samples across 0–30 s: zero `line_unread`, zero `text_below_floor`, zero `dead_stretch`, zero `first_frame_empty`)
  - `audio`: **0 errors, 0 warnings**; final rendered MP4 verified with `ffprobe` (duration, resolution, stream codecs) and `npx hyperframes audio` (peak times, LUFS, true peak, zero clipping).
- **Visually inspected via rendered PNGs & review sheets:**
  - Full-res snapshots at `0.5s`, `1.86s`, `3.5s`, `6.0s`, `9.5s`, `11.5s`, `16.5s`, `18.8s`, `20.5s`, `22.2s`, `23.0s`, `24.5s`, `26.0s`, `28.5s`, plus `review-beats.jpg`, `review-phone.jpg` (360 px width), `review-seam-01..04.jpg`, and 2 decoded frames extracted from the final rendered MP4 via `ffmpeg`.
- **Not checked by human ears:**
  - All audio (15 bundled tactile SFX clips: `click`, `key`, `impact`, `whoosh` trimmed at `media-start=2.15s`, and `pop`) was **measured programmatically, not heard**. No external music bed was included because no HeyGen/local BGM track was supplied; a background track can be dropped onto `index.html` (`<audio id="bgm" class="clip" src="assets/sfx/bgm.mp3" data-start="0" data-duration="30" data-volume="0.22" data-fade-out="1.2" data-track-index="4"></audio>`).

## Weakest Shot & Future Polish
- **`s3_gpu` (`13.5s–20.5s`)** is the densest technical beat: viewers reading both the raw `v128` loop and the 7-line WGSL compute shader have ~4.2 s once the scan beam finishes. With more time (e.g., a 35 s cut), giving `s3_gpu` an extra 1.5 s or punching in briefly on `f32x4.mul / f32x4.add → fma(a, x[gid.x], y[gid.x])` would make the SIMD-to-WGSL correspondence even more dramatic.

## Warnings Kept on Purpose
- **None.** Final `npx hyperframes check --json` returned `ok: true` with `0` errors, `0` warnings, and `0` info findings across all 5 audit categories.
