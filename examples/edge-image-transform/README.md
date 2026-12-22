# Drop-In Cloudflare Workers Free-Tier `next-image-transformation` (v0.10.0)

Replace a **200+ MB Docker (`sharp` / `libvips`)** image optimization server (`coollabsio/next-image-transformation`) with a **production-hardened, zero-Docker Cloudflare Workers Free-Tier** Edge Image Transformer powered by **WasmShake v0.10.0**.

- **Deployable 6-module bundle**: **`770.6 KiB` gzipped** (`616.7 KiB` brotli) — **75.3%** of the **1,024 KiB** Cloudflare Workers Free-Tier limit (**253.4 KiB headroom**, including a full shaken libaom AVIF encoder + **`4.7 KiB` pure-Odin Wasm SIMD128 DCT shrink-on-load JPEG decoder** + zero-trap MozJPEG + Wasm SIMD128 LibWebP + Apple HEIC/H.265 + Photon!)
- **Peak Wasm linear RAM**: **`76.75 MiB` / `128 MiB`** across **ALL codecs simultaneously**, even after live-transforming a real **4000×3000 (12 MP) JPEG** (`43.3 ms`!) + **2048×1536 tiled Apple `.heic`** (`94.7 ms`!)!
- **Inputs**: PNG, **12 MP JPEG** (via shaken `mozjpeg_dec.wasm`, `24.1 KiB` gz, `82 ms` / `47.4 MiB` RAM), WebP, and **tiled Apple `.heic`** (real H.265/HEVC via shaken `libheif-js`)
- **Outputs**: **AVIF** (real libaom AV1 via shaken `@jsquash/avif`!), **WebP**, **PNG**, and **JPEG** (`quality=1..100`)
- **Production Features (v0.10.0)**:
  - URL contract: `GET /image/<remote_url>?width=800&height=600&fit=cover|contain|scale-down&quality=80&format=avif|webp|png|jpeg|json&thumbhash=1&meta=1[&sig=<hmac-sha256-hex>]`
  - Automatic `Accept: image/avif, image/webp` content negotiation + `Cache-Control: public, max-age=31536000, immutable` + `caches.default` edge caching
  - **EXIF Orientation Auto-Rotate (`exif.ts`)**: zero-dep JPEG APP1 EXIF Orientation (`0x0112`, both little-endian `II` & big-endian `MM`) parser + exact RGBA transform for all 8 orientations (`1..8`, swapping width↔height on `5..8`)
  - **`height` + `fit=contain|cover|scale-down` Center-Cropping**: exact aspect-preserving scale + center-crop (`fit=cover`), box fit (`fit=contain`), and no-upscale (`fit=scale-down`)
  - **Redirect-Hop SSRF Re-Validation (`fetchWithSafeRedirects`)**: `redirect: 'manual'` up to 5 hops; resolves relative `Location` and re-validates EVERY hop with `isAllowedRemoteUrl()` (blocks IMDS `169.254.169.254`, RFC1918, loopback, IPv6 ULA, disallowed domains with **`403 Forbidden`**, loops `> 5` hops with **`502 Bad Gateway`**)
  - **Optional HMAC-SHA256 Signed URL Verification (`env.SIGNING_SECRET`)**: Web Crypto `crypto.subtle` HMAC-SHA256 over canonical path + sorted query params (excluding `sig`) with constant-time comparison (`401 Unauthorized` on missing/tampered `sig`)
  - **DoS/OOM Safety Guards**: `MAX_INPUT_BYTES = 15 MiB` & `MAX_PIXELS = 20_000_000` (20 MP pre-decode header probe + post-decode check → **`413 Payload Too Large`**)
  - **Dimensions & ThumbHash**: `X-Image-Width`, `X-Image-Height`, `X-Original-Width`, `X-Original-Height`, optional `X-ThumbHash` (`?thumbhash=1`) & `?meta=1` JSON
  - **ZERO runtime `WebAssembly.compile`**, **ZERO `WebAssembly.Module()`**, **ZERO Node.js polyfills** — static `CompiledWasm` module imports ONLY (`[[rules]] type = "CompiledWasm"`)

## Shaken 5-Codec Bundle Size Breakdown (WasmShake v0.10.0)

| Asset | Original Raw | Shaken Raw | Shaken Gzip | Shaken Brotli | Role |
|---|---:|---:|---:|---:|---|
| `worker.mjs` (bundled + minified) | — | 169.3 KiB | 57.1 KiB | 44.7 KiB | Worker + EXIF + SWAR resize + fit + HMAC + ThumbHash + vendor glue |
| `wasm/photon.wasm` | 1,837.5 KiB | 267.9 KiB | 109.6 KiB | 89.0 KiB | PNG (RGB/RGBA/Gray/Palette, all 5 filters) + WebP decode, PNG + JPEG encode |
| `wasm/jpeg_fast.wasm` | 12.0 KiB | 11.4 KiB | 4.7 KiB | 4.2 KiB | Pure-Odin Wasm SIMD128 Baseline JPEG DCT shrink-on-load (`1/2`, `1/4`, `1/8` IDCT, 0 imports!) |
| `wasm/mozjpeg_dec.wasm` | 162.6 KiB | 162.6 KiB | 62.5 KiB | 51.4 KiB | Static-shaken zero-trap MozJPEG fallback (progressive SOF2, 1/1 scale, all subsamplings) |
| `wasm/webp_enc.wasm` | 337.5 KiB | 216.8 KiB | 88.2 KiB | 73.2 KiB | Wasm SIMD128 Lossy LibWebP encoder (`method=1`, 4× faster than scalar `method=4`) |
| `wasm/libheif.wasm` | 1,422.7 KiB | 426.3 KiB | 157.2 KiB | 124.1 KiB | Apple `.heic` / H.265 HEVC decoder (incl. tiled 2048×1536 & 12 MP) |
| `wasm/avif_enc.wasm` | 3,404.2 KiB | 822.7 KiB | 291.4 KiB | 230.0 KiB | Real libaom AV1 / AVIF encoder (`speed=9`, `1,099.1 KiB` gz unshaken!) |
| **TOTAL DEPLOYABLE WORKER** | **7,176.5 KiB** (Wasm) | **2,077.1 KiB** | **770.6 KiB** | **616.7 KiB** | **75.3% of 1,024 KiB CF Free-Tier cap (253.4 KiB headroom!)** |

## Live Multi-Size Benchmarks (Strict `workerd` Lockdown Sandbox, Warm Medians)

| Input Photo | Operation | Output | Warm Latency | Peak Linear RAM |
|---|---|---|---:|---:|
| **256×192 JPEG** | `→ 128×96 WebP` | `3.8 KiB` | **2.0 ms** | **17.2 MiB** |
| **640×480 JPEG** | `→ 320×240 WebP` | `18.2 KiB` | **7.0 ms** | **17.6 MiB** |
| **1280×720 JPEG** | `→ 640×360 WebP (+ ThumbHash)` | `53.4 KiB` | **18.0 ms** (`+0.6 ms` ThumbHash) | **18.6 MiB** |
| **1280×720 JPEG** | `→ 640×360 AVIF` | `75.9 KiB` | **37.3 ms** | **18.6 MiB** |
| **1920×1080 JPEG** | `→ 800×450 WebP` | `48.4 KiB` | **33.3 ms** | **20.4 MiB** |
| **2048×1536 JPEG** | `→ 800×600 WebP` | `64.7 KiB` | **46.2 ms** | **22.1 MiB** |
| **4000×3000 (12 MP) JPEG** (`689 KiB`) | `→ 800×600 WebP + ThumbHash` | `54.6 KiB` | **43.3 ms** | **73.50 MiB / 128 MiB** |
| **2048×1536 Tiled Apple `.heic`** (`39.5 KiB`) | `→ 800×600 WebP + ThumbHash` | `4.2 KiB` | **94.7 ms** | **76.75 MiB / 128 MiB** |

## Quickstart

```bash
# 1. Run full strict TypeScript, esbuild workerd bundle, 12 MP JPEG + 2K HEIC stress test,
#    AVIF/WebP/PNG/JPEG, EXIF auto-rotate, fit=cover/contain, redirect SSRF 403/502,
#    HMAC-SHA256 signing, 413 DoS guards, caches.default, & < 1,024 KiB gz / < 128 MiB RAM checks:
node examples/edge-image-transform/verify_edge_worker.mjs

# 2. Deploy directly to Cloudflare Workers Free Tier (Alchemy v2 or Wrangler):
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
