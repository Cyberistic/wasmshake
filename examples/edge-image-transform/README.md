# Drop-In Cloudflare Workers Free-Tier `next-image-transformation` (v0.10.0)

Replace a **200+ MB Docker (`sharp` / `libvips`)** image optimization server (`coollabsio/next-image-transformation`) with a **production-hardened, zero-Docker Cloudflare Workers Free-Tier** Edge Image Transformer powered by **WasmShake v0.10.0**.

- **Deployable 5-codec bundle**: **`742.8 KiB` gzipped** (`591.5 KiB` brotli) — **72.5%** of the **1,024 KiB** Cloudflare Workers Free-Tier limit (**281.2 KiB headroom**, including a full shaken libaom AVIF encoder + MozJPEG + LibWebP + Apple HEIC/H.265 + Photon!)
- **Peak Wasm linear RAM**: **`103.38 MiB` / `128 MiB`** across **ALL 5 codecs simultaneously**, even after live-transforming a real **4000×3000 (12 MP) JPEG** + **2048×1536 tiled Apple `.heic`**!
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
| `worker.mjs` (bundled + minified) | — | 168.2 KiB | 56.7 KiB | 44.4 KiB | Worker + EXIF + fit + HMAC + ThumbHash + vendor glue |
| `wasm/photon.wasm` | 1,837.5 KiB | 299.6 KiB | 122.1 KiB | 99.8 KiB | PNG + WebP decode, PNG + JPEG encode |
| `wasm/mozjpeg_dec.wasm` | 162.6 KiB | 63.1 KiB | 24.1 KiB | 20.6 KiB | 12 MP MozJPEG decode (47 MiB RAM vs Photon's 171 MiB!) |
| `wasm/webp_enc.wasm` | 274.7 KiB | 137.3 KiB | 55.8 KiB | 45.0 KiB | Lossy LibWebP encoder |
| `wasm/libheif.wasm` | 1,422.7 KiB | 426.3 KiB | 157.2 KiB | 124.1 KiB | Apple `.heic` / H.265 HEVC decoder (incl. tiled 2048×1536) |
| `wasm/avif_enc.wasm` | 3,404.2 KiB | 899.6 KiB | 327.0 KiB | 257.7 KiB | Real libaom AV1 / AVIF encoder (`1,099.1 KiB` gz unshaken!) |
| **TOTAL DEPLOYABLE WORKER** | **7,101.7 KiB** (Wasm) | **1,994.1 KiB** | **742.8 KiB** | **591.5 KiB** | **72.5% of 1,024 KiB CF Free-Tier cap (281.2 KiB headroom!)** |

## Live High-Res Photo Benchmarks (Strict `workerd` Lockdown Sandbox)

| Input Photo | Operation | Output | Wall Latency | Peak Linear RAM (Cumulative) |
|---|---|---|---:|---:|
| **4000×3000 (12 MP) JPEG** (`689.0 KiB`) | `?width=800&quality=80&thumbhash=1` → WebP | `800×600` WebP (`49.3 KiB`) + valid ThumbHash | **196.7 ms** | **100.13 MiB / 128 MiB** |
| **2048×1536 Tiled Apple `.heic`** (`39.5 KiB`) | `?width=800&quality=80&thumbhash=1` → WebP | `800×600` WebP (`4.4 KiB`) + valid ThumbHash | **155.1 ms** | **103.38 MiB / 128 MiB** |

## Quickstart

```bash
# 1. Run full strict TypeScript, esbuild workerd bundle, 12 MP JPEG + 2K HEIC stress test,
#    AVIF/WebP/PNG/JPEG, EXIF auto-rotate, fit=cover/contain, redirect SSRF 403/502,
#    HMAC-SHA256 signing, 413 DoS guards, caches.default, & < 1,024 KiB gz / < 128 MiB RAM checks:
node examples/edge-image-transform/verify_edge_worker.mjs

# 2. Deploy directly to Cloudflare Workers Free Tier:
cd examples/edge-image-transform
npx wrangler deploy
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
