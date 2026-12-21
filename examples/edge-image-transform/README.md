# Drop-In Cloudflare Workers Free-Tier `next-image-transformation`

Replace a **200+ MB Docker (`sharp` / `libvips`)** image optimization server (`coollabsio/next-image-transformation`) with a **zero-Docker, native Cloudflare Workers Free-Tier** Edge Image Transformer powered by **WasmShake v0.9.0**.

- **Deployable bundle**: **`336.6 KiB` gzipped** (`275.8 KiB` brotli) — **32.9%** of the **1,024 KiB** Cloudflare Workers Free-Tier limit (**687.4 KiB headroom!**)
- **Peak Wasm linear RAM**: **`33.75 MiB`** across all 3 codecs — **26.4%** of the **128 MiB** Cloudflare Workers RAM limit!
- **Inputs**: PNG, JPEG, **WebP**, and **Apple `.heic`** (real H.265/HEVC via shaken `libheif-js`)
- **Outputs**: Resized **WebP** (lossy with `quality=1..100`), **PNG**, and **JPEG** (with `quality=1..100`)
- **Features**:
  - Exact `next-image-transformation` URL contract: `GET /image/<remote_url>?width=400&quality=80&format=webp|png|jpeg|json&thumbhash=1&meta=1`
  - Automatic `Accept: image/webp` content negotiation + `Cache-Control: public, max-age=31536000, immutable` + `caches.default` edge caching
  - Dimensions headers on every response: `X-Image-Width`, `X-Image-Height`, `X-Original-Width`, `X-Original-Height`
  - Optional Evan Wallace **ThumbHash** (`?thumbhash=1` → `X-ThumbHash: <base64>` header, or `?meta=1` / `?format=json` → typed JSON)
  - Strict `ALLOWED_REMOTE_DOMAINS` allowlist + SSRF guard (blocks RFC1918, loopback, cloud IMDS `169.254.169.254`, `*.internal` with `403 Forbidden`)
  - **ZERO runtime `WebAssembly.compile`**, **ZERO Node.js polyfills** — uses Cloudflare Workers static `CompiledWasm` module imports (`[[rules]] type = "CompiledWasm"`)

## Side-by-Side Codec Stack Comparison (Shaken by WasmShake v0.9.0)

| Stack | Supported Pipeline | Original Raw | Original Gzip | Shaken Raw | Shaken Gzip | Shaken Brotli | Fits CF Free Tier (`< 1,024 KiB` gz)? |
|---|---|---:|---:|---:|---:|---:|---|
| **Deployed Modular Edge Stack** (`photon` + `webp_enc` + `libheif` + `worker.mjs`) | **PNG + JPEG + WebP + Apple `.heic` → Lanczos3 Resize → WebP / PNG / JPEG + ThumbHash** | 3,654.9 KiB | 1,294.3 KiB | **838.9 KiB** | **336.6 KiB** | **275.8 KiB** | **YES (32.9% of cap!)** |
| **Shaken FFmpeg (`@ffmpeg/core` 30.64 MiB)** | PNG + JPEG → scale → WebP (100% byte-identical parity!) | 31,375.4 KiB | 9,984.0 KiB | **996.5 KiB** (`-96.82%`) | **443.5 KiB** (`-95.56%`) | **369.6 KiB** (`-95.46%`) | **YES (43.3% of cap!)** |
| **Docker `next-image-transformation` (`sharp`/`libvips`)** | PNG/JPEG/WebP/HEIC → resize → WebP | ~210,000 KiB | ~75,000 KiB | N/A (container) | N/A | N/A | No (requires VPS/Docker) |

## Quickstart

```bash
# 1. Verify TypeScript strictness, esbuild workerd bundle, all 4 image formats, ThumbHash, SSRF 403, caches.default, & CF Free-Tier budgets:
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
