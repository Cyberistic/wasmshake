# Drop-In Cloudflare Workers `next-image-transformation` (v0.10.0)

Replace a **200+ MB Docker (`sharp` / `libvips`)** image optimization server (`coollabsio/next-image-transformation`) with a zero-Docker Cloudflare Workers image transformer powered by **WasmShake v0.10.0**. Needs the Workers Paid plan: the Free plan caps CPU at 10 ms per request.

- **Correct images or no image, never a wrong one.** Every codec build must pass `wasmshake verify-shake` (proven fail-stop) or the build fails. No `--gc-data-profile`, no optimizer rewrites. All **5 SIMD128 codecs** (`fast_codecs.wasm`, `jpeg_fast.wasm`, `mozjpeg_dec.wasm`, `libheif.wasm`, `avif_enc.wasm`) are **100% statically shaken** with **zero cold splits**, **zero PGO traps**, and **zero Emscripten glue** for WebP, AVIF, HEIC, PNG, or fast JPEG. A trap now means a real codec failure: the Worker serves the original image uncached, or returns 500 with `WASMSHAKE_ON_TRAP=error`.
- **Bundle**: **4.40 MiB raw / 1.53 MiB gzipped / 1.21 MiB brotli** (down from 6.82 MiB raw / 2.31 MiB gz), well inside the 64 MiB Workers limit.
- **Peak Wasm linear RAM**: **`55.63 MiB` / `128 MiB`** across **ALL 5 codecs simultaneously**, even after live-transforming a real **4000×3000 (12 MP) JPEG** + **2048×1536 tiled Apple `.heic`**!
- **Inputs**: PNG (`zune-png` SIMD128), **12 MP JPEG** (Odin SIMD128 `jpeg_fast.wasm` + `mozjpeg_dec.wasm` fallback for progressive/CMYK), WebP (embedded `libwebp 1.6.0` SIMD128), and **tiled Apple `.heic`** (SIMD128 `libheif v1.19.5` + `libde265 v1.0.15`)
- **Outputs**: **AVIF** (0-import SIMD128 `libaom v3.12.1`!), **WebP** (embedded SIMD128 `libwebp 1.6.0` + zero-copy planar YUV420 transcode), **PNG** (`fdeflate` SIMD128), and **JPEG** (Odin SIMD128 4:2:0, `quality=1..100`)
- **Production Features (v0.10.0)**:
  - URL contract: `GET /image/<remote_url>?width=800&height=600&fit=cover|contain|scale-down&quality=80&format=avif|webp|png|jpeg|json&thumbhash=1&meta=1[&sig=<hmac-sha256-hex>]` and `POST /transform?...` (raw image bytes body, `cache-control: no-store`, emits `X-Transform-Ms` & `Server-Timing`)
  - Automatic `Accept: image/avif, image/webp` content negotiation + `Cache-Control: public, max-age=31536000, immutable` + `caches.default` edge caching
  - **EXIF Orientation Auto-Rotate (`exif.ts`)**: zero-dep JPEG APP1 EXIF Orientation (`0x0112`, both little-endian `II` & big-endian `MM`) parser + exact RGBA transform for all 8 orientations (`1..8`, swapping width↔height on `5..8`)
  - **`height` + `fit=contain|cover|scale-down` Center-Cropping**: exact aspect-preserving scale + center-crop (`fit=cover`), box fit (`fit=contain`), and no-upscale (`fit=scale-down`)
  - **Redirect-Hop SSRF Re-Validation (`fetchWithSafeRedirects`)**: `redirect: 'manual'` up to 5 hops; resolves relative `Location` and re-validates EVERY hop with `isAllowedRemoteUrl()` (blocks IMDS `169.254.169.254`, RFC1918, loopback, IPv6 ULA, disallowed domains with **`403 Forbidden`**, loops `> 5` hops with **`502 Bad Gateway`**)
  - **Optional HMAC-SHA256 Signed URL Verification (`env.SIGNING_SECRET`)**: Web Crypto `crypto.subtle` HMAC-SHA256 over canonical path + sorted query params (excluding `sig`) with constant-time comparison (`401 Unauthorized` on missing/tampered `sig`)
  - **DoS/OOM Safety Guards**: `MAX_INPUT_BYTES = 15 MiB` & `MAX_PIXELS = 20_000_000` (20 MP pre-decode header probe + post-decode check → **`413 Payload Too Large`**)
  - **Dimensions & ThumbHash**: `X-Image-Width`, `X-Image-Height`, `X-Original-Width`, `X-Original-Height`, optional `X-ThumbHash` (`?thumbhash=1`) & `?meta=1` JSON
  - **ZERO runtime `WebAssembly.compile`**, **ZERO `WebAssembly.Module()`**, **ZERO Node.js polyfills** — static `CompiledWasm` module imports ONLY (`[[rules]] type = "CompiledWasm"`)

## Bundle Size Breakdown (WasmShake v0.10.0 — 100% Static SIMD128, 0 Cold Splits)

| Asset | Raw | Gzip-9 | Brotli-11 | Role |
|---|---:|---:|---:|---|
| `worker.mjs` (bundled+minified) | 56.5 KiB | 20.0 KiB | 17.6 KiB | Edge Worker router, EXIF, ThumbHash, SSRF/HMAC guards, MozJPEG glue |
| `wasm/fast_codecs.wasm` | 728.1 KiB | 241.6 KiB | 187.7 KiB | Rust + embedded `libwebp 1.6.0` SIMD128 (PNG dec/enc, WebP dec/enc/YUV420 transcode, 0 imports) |
| `wasm/jpeg_fast.wasm` | 44.3 KiB | 15.5 KiB | 13.4 KiB | Pure-Odin SIMD128 baseline JPEG 1/1..1/8 dec + 4:2:0 enc + Lanczos3/Box + EXIF 1..8 (0 imports) |
| `wasm/mozjpeg_dec.wasm` | 162.6 KiB | 62.5 KiB | 51.4 KiB | MozJPEG fallback decoder for progressive/CMYK/exotic JPEGs (static, verified) |
| `wasm/libheif.wasm` | 1,070.2 KiB | 317.4 KiB | 236.4 KiB | SIMD128 `libheif v1.19.5` + `libde265 v1.0.15` Apple `.heic` decoder (static, verified, 0 JS glue) |
| `wasm/avif_enc.wasm` | 2,447.4 KiB | 906.0 KiB | 734.8 KiB | SIMD128 `libaom v3.12.1` AVIF encoder (static, verified, 0 imports, 0 JS glue) |
| **Total Deployable Worker** | **4,509.1 KiB** | **1,563.1 KiB** | **1,241.3 KiB** | **4.40 MiB / 64 MiB Workers limit (`1.53 MiB` gz!)** |

## Live Multi-Size Benchmarks (Apple M2 Pro, Warm Medians — Node V8 & Live `workerd 2026-11-17`)

| Input Photo | Operation | Output | Node V8 (med) | Live `workerd` (in-worker) | Native `sharp 1T` | Peak Linear RAM |
|---|---|---|---:|---:|---:|---:|
| **64×48 JPEG** | `→ 32w JPEG` | `877 B` | **0.07 ms** | **<1 ms** | 0.77 ms | **1.25 MiB** |
| **1920×1080 JPEG** | `→ 800×450 JPEG` | `45.7 KiB` | **9.08 ms** | **10 ms** | 13.93 ms | **23.75 MiB** |
| **1920×1080 JPEG** | `→ 800×450 WebP` | `27.2 KiB` | **15.12 ms** | **17 ms** | 19.77 ms | **23.75 MiB** |
| **1920×1080 PNG** | `→ 800×450 PNG` | `578.6 KiB` | **22.82 ms** | **26 ms** | 26.36 ms | **23.75 MiB** |
| **1920×1080 WebP** | `→ 800×450 WebP` | `26.4 KiB` | **25.16 ms** | **27 ms** | 22.65 ms (2T) | **23.75 MiB** |
| **4000×3000 (12 MP) JPEG** (`689 KiB`) | `→ 800×600 WebP` | `57.3 KiB` | **21.09 ms** | **23 ms** | 23.09 ms | **23.75 MiB** |
| **4000×3000 (12 MP) JPEG** (`689 KiB`) | `→ 800×600 AVIF` | `56.9 KiB` | **25.91 ms** | **29 ms** | 30.16 ms | **39.00 MiB** |
| **4000×3000 (12 MP real)** (`3.7 MiB`) | `→ 800×600 JPEG` | `56.2 KiB` | **36.69 ms** | **38 ms** | 40.03 ms | **23.75 MiB** |
| **4000×3000 (12 MP real)** (`3.7 MiB`) | `→ 800×600 WebP` | `43.7 KiB` | **44.98 ms** | **48 ms** | 49.22 ms | **23.75 MiB** |
| **2048×1536 Tiled Apple `.heic`** | `→ 800×600 WebP` | `4.3 KiB` | **35.78 ms** | **39 ms** | ERR (unsupported) | **59.31 MiB / 128 MiB** |

## Quickstart

```bash
# 1. Run full strict TypeScript, esbuild workerd bundle, 12 MP JPEG + 2K HEIC stress test,
#    AVIF/WebP/PNG/JPEG, EXIF auto-rotate, fit=cover/contain, redirect SSRF 403/502,
#    HMAC-SHA256 signing, 413 DoS guards, caches.default, cold-trap recovery, size & < 128 MiB RAM checks:
node examples/edge-image-transform/verify_edge_worker.mjs

# 2. Deploy to Cloudflare Workers (Alchemy v2):
cd examples/edge-image-transform
npm run deploy   # Alchemy v2 (alchemy.run.ts)
# or: npx wrangler deploy
```

## Next.js Integration

Point `next.config.js` at [`next-image-loader.ts`](./next-image-loader.ts):

```js
module.exports = {
  images: {
    loader: 'custom',
    loaderFile: './next-image-loader.ts',
  },
};
```
