# WasmShake Edge Image Transform — Reproducible Speed, Memory & CDN Batch Benchmarks

All local compute measurements use **fresh Node/V8 processes per scenario** (`3` rounds/scenario, gated on free RAM and load average, with an interleaved A/B noise floor) to avoid JIT warm-up artifacts and GC skew. Live batch measurements run over public HTTPS against our deployed Cloudflare Workers Free-Tier edge worker (`https://wasmshake-edge-image-transform.cyb3ristic.workers.dev`).

---

## 1. Deployable Cloudflare Workers Free-Tier Bundle (`770.8 KiB / 1,024 KiB` gz)

| Asset | Original Raw | Shaken Raw | Shaken Gzip | Shaken Brotli | Role |
|---|---:|---:|---:|---:|---|
| `worker.mjs` (bundled + minified) | — | 170.0 KiB | 57.2 KiB | 45.0 KiB | Worker + EXIF + SWAR resize + fit + HMAC + ThumbHash + CORS/CDN |
| `wasm/photon.wasm` | 1,837.5 KiB | 267.9 KiB | 109.6 KiB | 89.0 KiB | PNG (RGB/RGBA/Gray/Palette, all 5 filters) + WebP decode, PNG/JPEG encode |
| `wasm/jpeg_fast.wasm` | 12.0 KiB | 11.4 KiB | **4.7 KiB** | 4.2 KiB | Pure-Odin Wasm SIMD128 Baseline JPEG DCT shrink-on-load (`1/2`, `1/4`, `1/8`, 0 imports) |
| `wasm/mozjpeg_dec.wasm` | 162.6 KiB | 162.6 KiB | 62.5 KiB | 51.4 KiB | Static-shaken zero-trap MozJPEG fallback (progressive SOF2, 1/1, CMYK, all modes) |
| `wasm/webp_enc.wasm` | 337.5 KiB | 216.8 KiB | 88.2 KiB | 73.2 KiB | Wasm SIMD128 LibWebP encoder (`method=1`, 4.2× faster than scalar `method=4`) |
| `wasm/libheif.wasm` | 1,422.7 KiB | 426.3 KiB | 157.2 KiB | 124.1 KiB | Apple `.heic` / H.265 HEVC decoder (incl. tiled 2048×1536 & 12 MP) |
| `wasm/avif_enc.wasm` | 3,404.2 KiB | 822.7 KiB | 291.4 KiB | 230.0 KiB | Real libaom AV1 / AVIF encoder (`speed=9`, `1,099.1 KiB` gz unshaken) |
| **TOTAL DEPLOYABLE WORKER** | **7,176.5 KiB** (Wasm) | **2,077.7 KiB** | **770.8 KiB** | **616.9 KiB** | **75.3% of 1,024 KiB CF Free-Tier cap (`253.2 KiB` headroom)** |

---

## 2. Multi-Size Compute Scaling & Optimization Progression (19/19 Passing, 0 Traps)

*Gate: `avail = 5,696–5,890 MB`, `load1 = 5.53–6.45`, `3` fresh processes/scenario, interleaved A/B noise floor `18.22 ms` vs `18.07 ms` (`Δ = +0.14 ms`).*

| Scenario (Input → Output) | Initial Scalar Build | +SIMD WebP & AVIF `speed=9` | **+Odin 4.7 KiB DCT JPEG & SWAR Resize** | Total Speedup | Wasm RAM |
|---|---:|---:|---:|---:|---:|
| **JPEG `256×192` → `128×96` WebP** | `4.8 ms` | `2.6 ms` | **`2.0 ms`** | **2.4×** | `17.2 MiB` |
| **JPEG `640×480` → `320×240` WebP** | `23.3 ms` | `10.0 ms` | **`7.0 ms`** | **3.3×** | `17.6 MiB` |
| **JPEG `1280×720` → `640×360` WebP** | `64.0 ms` | `26.3 ms` | **`18.0 ms`** | **3.6×** | `18.6 MiB` |
| **JPEG `1280×720` → `640×360` WebP + ThumbHash** | `72.0 ms` | `26.8 ms` | **`18.6 ms`** (`+0.6 ms`) | **3.9×** | `18.6 MiB` |
| **JPEG `1280×720` → `640×360` JPEG** | `27.6 ms` | `24.2 ms` | **`15.5 ms`** | **1.8×** | `6.8 MiB` |
| **JPEG `1280×720` → `640×360` PNG** | `29.0 ms` | `26.0 ms` | **`16.7 ms`** | **1.7×** | `8.6 MiB` |
| **JPEG `1280×720` → `640×360` AVIF** | `TRAPPED` → `69.8 ms` | `45.0 ms` | **`37.3 ms`** | **1.9×** | `18.6 MiB` |
| **JPEG `256×192` → `128×96` AVIF** | `13.8 ms` | `5.3 ms` | **`4.8 ms`** | **2.9×** | `17.2 MiB` |
| **JPEG `1920×1080` → `800×450` WebP** | `103.3 ms` | `48.8 ms` | **`33.3 ms`** | **3.1×** | `20.4 MiB` |
| **JPEG `2048×1536` → `800×600` WebP** | `148.4 ms` | `74.3 ms` | **`46.2 ms`** | **3.2×** | `22.1 MiB` |
| **12 MP JPEG (`689 KiB` photo) → `800×600` WebP + ThumbHash** | `202.9 ms` | `124.5 ms` | **`41.6–43.3 ms`** | **4.7×** | `73.5 MiB` |
| **12 MP JPEG (`7.6 MB` dense noise) → `800×600` WebP** | `267.9 ms` | `202.8 ms` | **`109.5 ms`** | **2.4×** | `27.4 MiB` |
| **PNG `256×192` → `128×96` WebP** | `TRAPPED` → `5.6 ms` | `2.6 ms` | **`2.8 ms`** | **2.0×** | `18.4 MiB` |
| **PNG `1280×720` → `640×360` WebP** | `TRAPPED` → `65.9 ms` | `26.5 ms` | **`26.3 ms`** | **2.5×** | `30.4 MiB` |
| **PNG `1920×1080` → `800×450` WebP** | `TRAPPED` → `113.7 ms` | `53.3 ms` | **`52.9 ms`** | **2.1×** | `45.6 MiB` |
| **WebP `1280×720` → `640×360` WebP** | `TRAPPED` → `107.6 ms` | `69.7 ms` | **`69.8 ms`** | **1.5×** | `27.8 MiB` |
| **HEIC `256×192` → `128×96` WebP** | `10.0 ms` | `7.2 ms` | **`6.9 ms`** | **1.4×** | `32.3 MiB` |
| **HEIC `1280×720` → `640×360` WebP** | `122.2 ms` | `79.6 ms` | **`81.2 ms`** | **1.5×** | `32.3 MiB` |
| **HEIC `2048×1536` tiled (`39.5 KiB`) → `800×600` WebP + TH** | `160.2 ms` | `89.3 ms` | **`89.3–94.7 ms`** | **1.8×** | `76.8 MiB` |
| **HEIC `4000×3000` (12 MP) → `800×600` WebP** | `949.3 ms` | `837.8 ms` | **`828.3 ms`** | **1.15×** | `103.8 MiB` |

---

## 3. Comparison vs Cloud Image Services

| Dimension | WasmShake Edge Worker (CF Workers) | Cloudflare Images (`/cdn-cgi/image`) | Vercel Image Optimization (`sharp`) | Self-Hosted Docker (`imgproxy`/`next-image-transform`) | Cloudinary / imgix |
|---|---|---|---|---|---|
| **HD `1280×720 → 640w` WebP (compute)** | **`18.0 ms`** (baseline JPEG) / `26.3 ms` (PNG) | ~12–20 ms (native C/SIMD) | ~15–25 ms + serverless cold start | ~12–20 ms + cross-region RTT (50–250 ms) | ~15–30 ms + proxy RTT |
| **12 MP `4000×3000 → 800w` WebP (compute)** | **`41.6–43.3 ms`** (baseline JPEG) / `109 ms` (dense) | ~50–100 ms (native `libvips`) | ~60–120 ms (often hits RAM cap) | ~60–100 ms (200+ MB Docker) | ~80–150 ms |
| **Edge Cache HIT (12-image masonry batch)** | **`130 ms` wall** (`12/12 cf-cache-status: HIT`) | ~100–150 ms wall | ~120–200 ms wall | Depends on external CDN | ~120–180 ms wall |
| **Apple `.heic` input + AVIF output + ThumbHash** | **Built-in (`770.8 KiB` gz, 1 Worker)** | No ThumbHash; paid add-on | No HEIC; no ThumbHash | Requires libheif + libvips container | Paid add-ons |
| **Zero-Docker Free Tier** | **Yes** (fits CF Free Tier `1 MiB` gz; Paid `$5/mo` for 30s CPU bursts) | Paid per-transform | Metered per-source-image | VPS/container always-on cost | Metered credits + bandwidth |

---

## 4. What Happens at Batches? (Live 12-Image Concurrent Masonry Test)

Tested live over public HTTPS against `https://wasmshake-edge-image-transform.cyb3ristic.workers.dev` with **12 concurrent 1200px+ progressive JPEGs (`480w` WebP + ThumbHash)**:

| Run | Wall Time (All 12 Concurrent) | Success | `cf-cache-status: HIT` | `x-cache: HIT` | Per-Image p50 / p95 | Total Payload |
|---|---:|---:|---:|---:|---:|---:|
| **Batch #1 (Cold MISS)** | **`1,730 ms`** | `12/12` | `0/12` | `0/12` | `1,177 ms / 1,707 ms` | `473.6 KB` |
| **Batch #2 (CDN HIT)** | **`170 ms`** | `12/12` | **`12/12`** | **`12/12`** | **`164 ms / 168 ms`** | `473.6 KB` |
| **Batch #3 (CDN HIT)** | **`110 ms`** | `12/12` | **`12/12`** | **`12/12`** | **`68 ms / 108 ms`** | `473.6 KB` |

**Takeaway on batches**:
- **Cold miss batch**: all 12/12 succeed with zero OOMs; wall time is dominated by upstream origin fetches (`picsum.photos` 302 → Fastly) plus per-isolate V8 single-threaded queuing when multiple cold requests hit the same PoP simultaneously.
- **Warm CDN batch**: `Cache-Control: public, max-age=31536000, immutable` + `CDN-Cache-Control` + `Vary: Accept` puts every transformed image directly into **Cloudflare's edge CDN (`cf-cache-status: HIT`)** — repeat masonry loads serve **all 12 images in ~130 ms** without invoking Wasm at all!
- **Client-side concurrency best practice**: `@wasmshake/image-effect` bounds metadata prefetch concurrency (`concurrency: 6` default via `Effect.all`), and `@wasmshake/image-tanstack` deduplicates via TanStack Query (`staleTime: Infinity`), while `priority={index < 4}` + `loading="lazy"` staggers below-the-fold images so initial paint never floods a cold isolate.

---

## 5. Reproduce Locally or Live

```bash
# 1. Verify Cloudflare Workers Free-Tier bundle (< 1 MiB gz) + 12 MP JPEG + 2K HEIC + EXIF + SSRF + HMAC:
node examples/edge-image-transform/verify_edge_worker.mjs

# 2. Run gated 19-scenario multi-size local benchmark (fresh V8 process per measurement):
node benchmarks/bench_edge_images.mjs

# 3. Run live 12-image concurrent masonry CDN batch benchmark against Cloudflare Edge:
node benchmarks/bench_live_batch.mjs https://wasmshake-edge-image-transform.cyb3ristic.workers.dev
```
