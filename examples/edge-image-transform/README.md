# Drop-In Cloudflare Workers `next-image-transformation` (v0.10.0)

Replace a **200+ MB Docker (`sharp` / `libvips`)** image optimization server (`coollabsio/next-image-transformation`) with a zero-Docker Cloudflare Workers image transformer powered by **WasmShake v0.10.0**. Needs the Workers Paid plan: the Free plan caps CPU at 10 ms per request.

- **Correct images or no image, never a wrong one.** Every codec build must pass `wasmshake verify-shake` (proven fail-stop) or the build fails. No `--gc-data-profile`, no optimizer rewrites. photon, WebP and AVIF are profile-shaken and **split** (`--on-cold=split`, verified with `--secondary`): the code the training used is in `<codec>.wasm`, the rest in `<codec>_cold.wasm`, loaded synchronously (from precompiled modules, no runtime compile) the first time an input needs it. HEIC, MozJPEG and the Odin JPEG decoder are statically shaken. A trap now means a real failure: the Worker serves the original image uncached, or returns 500 with `WASMSHAKE_ON_TRAP=error`.
- **Self-healing:** each cold load is logged as `wasmshake.cold_load` (Workers Logs are enabled). `npm run heal -- --from-cloudflare --rebuild` (or `--logs=<file>`) maps each load to the original function behind it and keeps it in the hot half on the next build; then `npm run deploy`.
- **Bundle**: 6.8 MiB raw / 2.3 MiB gzipped, well inside the 64 MiB Workers limit.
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

## Bundle Size Breakdown (WasmShake v0.10.0)

| Asset | Original Raw | Shaken Raw | Gzip | Brotli | Role |
|---|---:|---:|---:|---:|---|
| `wasm/photon.wasm` + `photon_cold.wasm` | 1,837.5 KiB | 629.6 + 755.1 KiB | 273.2 + 242.9 KiB | 218.8 + 184.9 KiB | PNG + WebP decode, PNG + JPEG encode (split, verified, healed for 17 PNG formats) |
| `wasm/jpeg_fast.wasm` | 12.0 KiB | 11.5 KiB | 4.7 KiB | 4.2 KiB | Pure-Odin Wasm SIMD128 baseline JPEG shrink-on-load (static, verified) |
| `wasm/mozjpeg_dec.wasm` | 162.6 KiB | 162.6 KiB | 62.5 KiB | 51.4 KiB | MozJPEG decoder, every mode (static, verified) |
| `wasm/webp_enc.wasm` + `webp_enc_cold.wasm` | 337.5 KiB | 240.5 + 101.0 KiB | 97.7 + 29.6 KiB | 80.7 + 23.9 KiB | Wasm SIMD128 LibWebP encoder (split, verified) |
| `wasm/libheif.wasm` | 1,422.7 KiB | 1,423.1 KiB | 472.8 KiB | 354.0 KiB | Apple `.heic` / H.265 decoder (static, verified) |
| `wasm/avif_enc.wasm` + `avif_enc_cold.wasm` | 3,404.2 KiB | 1,456.1 + 2,010.4 KiB | 595.5 + 516.2 KiB | 495.3 + 351.9 KiB | libaom AVIF encoder (split, verified) |
| **Total Wasm** | | **6,789.9 KiB** | **2,295.1 KiB** | **1,765.1 KiB** | 64 MiB Workers limit |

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
