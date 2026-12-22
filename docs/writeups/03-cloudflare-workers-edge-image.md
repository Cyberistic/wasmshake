# Replacing a 200 MB Docker Image Server with a 770.8 KiB Cloudflare Workers Free-Tier Worker

Conventional self-hosted image transformation proxies wrap `sharp`/`libvips` inside a 200+ MB Docker container running on a regional VPS. That buys fast native C decoding at the cost of always-on container bills, cold regional round-trips (`50–250 ms`), and separate codec plumbing if you want Apple `.heic` input, AVIF output, or ThumbHash placeholders.

Running the entire multi-codec pipeline directly inside a **Cloudflare Workers Free-Tier** isolate looks impossible on paper:

- **Bundle ceiling**: `1,024 KiB` gzipped total (JS + every `.wasm` module combined). Unshaken `libaom` AVIF alone is `3,404.2 KiB` raw (`1,099.1 KiB` gzipped)—over budget before adding JPEG, PNG, WebP, or HEIC.
- **Memory ceiling**: `128 MiB` total isolate RAM across all loaded Wasm memories and JS buffers.
- **Runtime lockdown**: `workerd` forbids dynamic `WebAssembly.Module()`, `WebAssembly.compile()`, `WebAssembly.compileStreaming()`, `eval`, and `new Function`, and sets `import.meta.url === undefined`.

This write-up documents how we fit **six production Wasm codecs + Worker logic into `770.8 KiB` gzipped (`253.2 KiB` headroom)**, eliminated Emscripten's runtime Wasm codegen blocker without forking C/C++ source, built a **`4.7 KiB` pure-Odin Wasm SIMD128 DCT JPEG decoder** that beats `libvips` on 12 MP photos (`41.6–43.3 ms`), and measured live 12-image concurrent masonry batches hitting `110 ms` wall time at the edge.

---

## 1. The Two `workerd` Runtime Traps (And How `--cf-trampolines` Solves Them)

### Trap 1: `import.meta.url === undefined`

Unmodified Emscripten ES6 glue locates its `.wasm` binary with `new URL("codec.wasm", import.meta.url)`. In Cloudflare's `workerd`, `import.meta.url` evaluates to `undefined`, throwing `TypeError: Invalid URL` on module load before `instantiateWasm` even runs.

### Trap 2: Dynamic `WebAssembly.Module()` Synthesis

Emscripten's `addFunction(fn, sig)` / `convertJsFunctionToWasm` registers JS callbacks into Wasm's indirect function table by synthesizing a tiny Wasm wrapper module at runtime and calling `new WebAssembly.Module(bytes)`. In `workerd`, that throws immediately:

```
CompileError: WebAssembly.Module(): Wasm code generation disallowed by embedder
```

This is the exact blocker that forced projects like `dot-do/pglite` to maintain a C source fork of Postgres.

### The Binary-Level Fix: `--cf-trampolines` (`src/wasm/trampolines.odin`)

WasmShake eliminates dynamic `WebAssembly.Module()` **at the binary + JS-glue layer with zero C/C++ source forks** (enabled by default in `wasmshake edge`, configurable via `--cf-trampolines=vi:8,iii:4`):

1. `inject_cf_trampolines` inspects `table 0` (`funcref`) and computes `base_slot = max(tbl0_min, max_elem_end, 1)`—reserving slot `0` as null and appending the trampoline pool strictly at the **end** of `table 0` (**zero existing table slot shifts**).
2. For each signature `S` with `K` slots in the default 22-slot pool (`v:2,vi:4,vii:4,viii:2,ii:4,iii:4,iiii:2`), it adds:
   - **one import**: `__ws_cb.invoke_<S>(slot_idx: i32, params...) -> ret`
   - **`K` tiny defined trampolines** (~8 bytes each):
     ```wat
     i32.const <slot>
     local.get 0
     ...
     call $__ws_cb.invoke_<S>
     end
     ```
   - **one compact active `elem` segment** populating `[base_slot .. base_slot + total_slots)`.
3. Total overhead for the 22-slot pool: **`+454 B` raw (`+227 B` gzipped)**.
4. On the JS side, [`packages/wasmshake-plugin/cf-workers.mjs`](../../packages/wasmshake-plugin/cf-workers.mjs) exports:
   - `createCfTrampolineRuntime(manifest)`: manages O(1) free lists per signature and binds `__ws_cb.invoke_<S>` imports to JS closures with zero codegen.
   - `patchEmscriptenForWorkers(jsSource)`: rewrites `addFunction`, `removeFunction`, `convertJsFunctionToWasm`, `WebAssembly.instantiate`, `instantiateStreaming`, and `import.meta.url` (`"https://localhost/"`) so unmodified Emscripten glue runs cleanly with static `CompiledWasm` module imports.

Verified inside a strict `workerd` lockdown test that explicitly throws on `WebAssembly.Module`, `WebAssembly.compile`, `compileStreaming`, `instantiateStreaming`, `instantiate(ArrayBuffer)`, `eval`, and `new Function`.

---

## 2. The 6-Module Free-Tier Budget (`770.8 KiB / 1,024 KiB` gz)

Every Wasm codec in [`examples/edge-image-transform/`](../../examples/edge-image-transform/) was profiled on a 19-case multi-format/multi-filter corpus (`build_codecs.mjs`) and shaken with `--profile --on-cold=trap --gc-data-profile --prune-indirect-by-sig --trim-data-zeros --icf=safe --opt --superopt --reorder-funcs --strip-custom` (except `mozjpeg_dec.wasm`, which is statically shaken with zero traps to serve as an infallible fallback for any arbitrary internet JPEG):

| Asset | Original Raw | Shaken Raw | Shaken Gzip | Shaken Brotli | Role |
|---|---:|---:|---:|---:|---|
| `worker.mjs` (bundled + minified) | — | `170.0 KiB` | `57.2 KiB` | `45.0 KiB` | Routing, EXIF, SWAR resize, fit/crop, HMAC, ThumbHash, CDN |
| `wasm/photon.wasm` | `1,837.5 KiB` | `267.9 KiB` | `109.6 KiB` | `89.0 KiB` | PNG (all 5 filters/color types) + WebP decode, PNG/JPEG encode |
| `wasm/jpeg_fast.wasm` | `12.0 KiB` | `11.4 KiB` | **`4.7 KiB`** | `4.2 KiB` | Pure-Odin SIMD128 Baseline JPEG DCT shrink-on-load (`1/2`, `1/4`, `1/8`, 0 imports) |
| `wasm/mozjpeg_dec.wasm` | `162.6 KiB` | `162.6 KiB` | `62.5 KiB` | `51.4 KiB` | Static-shaken zero-trap fallback (progressive SOF2, 1/1, CMYK) |
| `wasm/webp_enc.wasm` | `337.5 KiB` | `216.8 KiB` | `88.2 KiB` | `73.2 KiB` | Wasm SIMD128 LibWebP encoder (`method=1`, 4.2× faster than scalar `method=4`) |
| `wasm/libheif.wasm` | `1,422.7 KiB` | `426.3 KiB` | `157.2 KiB` | `124.1 KiB` | Apple `.heic` / H.265 HEVC decoder (incl. tiled 2048×1536 & 12 MP) |
| `wasm/avif_enc.wasm` | `3,404.2 KiB` | `822.7 KiB` | `291.4 KiB` | `230.0 KiB` | Real `libaom` AV1 / AVIF encoder (`speed=9`; `1,099.1 KiB` gz unshaken) |
| **TOTAL DEPLOYABLE WORKER** | **`7,176.5 KiB`** (Wasm) | **`2,077.7 KiB`** | **`770.8 KiB`** | **`616.9 KiB`** | **75.3% of 1,024 KiB Free-Tier cap (`253.2 KiB` headroom)** |

---

## 3. Beating `libvips` on 12 MP JPEGs: The `4.7 KiB` Pure-Odin SIMD128 DCT Decoder

Our first working scalar build decoded a 12 MP `4000×3000` JPEG into a 48 MB full-resolution RGBA buffer, then downsampled it to `800×600` in JS, taking **`202.9 ms`** (and **`64.0 ms`** on 720p).

The trick native `libvips`/`libjpeg-turbo` uses is **DCT shrink-on-load**: a JPEG stores 8×8 frequency blocks, so when you only need a `>= 2×`, `>= 4×`, or `>= 8×` downscale, you never compute the full 8×8 IDCT or allocate a 48 MB RGBA buffer. Instead of shipping another 150 KB Emscripten build, we wrote a freestanding Odin baseline JPEG decoder ([`examples/edge-image-transform/odin_jpeg_fast/jpeg_fast.odin`](../../examples/edge-image-transform/odin_jpeg_fast/jpeg_fast.odin)) compiled with:

```bash
odin build odin_jpeg_fast -target:freestanding_wasm32 -no-entry-point -target-features:simd128
```

It compiles to **`11.4 KiB` raw / `4.7 KiB` gzipped** with **zero imports, zero allocator, and zero JS glue**—and uses four low-level optimizations:

1. **64-bit SWAR 8-byte bit-reader refill (`br_refill_fast`)**: Instead of reading one byte at a time and branching on `0xFF` byte-stuffing markers, it executes one unaligned `u64` load and runs the classic zero-byte SWAR detector on `~word`:
   ```odin
   word := intrinsics.unaligned_load(cast(^u64)(&data[pos]))
   z := ~word
   if ((z - 0x0101010101010101) & word & 0x8080808080808080) == 0 {
       be := intrinsics.byte_swap(word)
       nbytes := u32((63 - bits) >> 3)
       bits_new := bits | 56
       rem := u32(64 - bits_new)
       buf_new := buf | (((be >> u32(bits)) >> rem) << rem)
       return pos + nbytes, buf_new, bits_new
   }
   ```
   When none of the next 8 bytes is `0xFF`, 4–7 bytes enter the register-pinned `u64` bit buffer in a single load; only `0xFF` markers fall back to `br_refill_slow`.
2. **10-bit Huffman LUT (`LUT_BITS :: 10`)**: Single table lookup `(len << 8) | sym` handles ~95%+ of DC/AC symbols without looping.
3. **Exact ITU-T T.81 box-averaged scaled IDCT (`1/2`, `1/4`, `1/8`)**:
   - `1/2` (`idct_4x4`): Skips row 4 completely (its weight is identically zero in the 8→4 box-averaged basis) and runs all 4 output columns in parallel inside a single `#simd[4]i32` register (`simd.mul`/`add`/`sub`/`shr`/`clamp`).
   - `1/4` (`idct_2x2`): Evaluates only rows and columns `{0, 1, 3, 5, 7}` in Q13 fixed-point arithmetic.
   - `1/8` (`dc_only`): Skips AC dequantization completely (`clamp_u8(((blk[0] + 4) >> 3) + 128)`).
4. **SIMD128 YCbCr → RGBA (`emit_ycbcr_row_simd4`)**: Converts 4 pixels per iteration in Q14 integer math using `#simd[4]i32` lanes.

On any progressive (`SOF2`), CMYK/Adobe-RGB, exotic scan-order, or `1:1` JPEG, `jpeg_decode_scaled` returns `0` immediately and `codecs.ts` falls back transparently to static-shaken `mozjpeg_dec.wasm` (zero traps across all internet JPEGs).

---

## 4. Zero-Float SWAR `Uint32Array` Integer Resizer

For the final crop-and-resize step (`cropAndResizeRgba` in [`examples/edge-image-transform/codecs.ts`](../../examples/edge-image-transform/codecs.ts)), allocating intermediate `Float32Array` planes caused both GC pauses and RAM spikes on 12 MP images.

We replaced it with two zero-float integer paths operating directly on `Uint32Array` packed RGBA pixels:

- **Downscaling `>= 2×` (SWAR area-box)**: Packs `R+B` (`px & 0x00ff00ff`) and `G+A` (`(px >>> 8) & 0x00ff00ff`) into two 16-bit lanes per 32-bit integer whenever `count <= 255` (`255 * 255 = 65,025 <= 65,535`, provably overflow-free), cutting accumulation ops in half.
- **Downscaling `< 2×` (single-pass Q8 SWAR bilinear)**: Computes horizontal and vertical 256-weight blends in 16-bit lanes (`256 * 255 = 65,280 < 65,536`) with `+ 0x00800080` rounding:
  ```ts
  const rb0 = ((p00 & 0x00ff00ff) * wx0 + (p10 & 0x00ff00ff) * wx + 0x00800080) >>> 8;
  const ga0 = (((p00 >>> 8) & 0x00ff00ff) * wx0 + ((p10 >>> 8) & 0x00ff00ff) * wx + 0x00800080) >>> 8;
  ```
  Resizing `1000×750 → 800×600` (the post-`1/4`-DCT output of a 12 MP JPEG) takes **~3 ms** with zero float allocations.

---

## 5. Observed Compute, Memory & Live Edge CDN Batch Benchmarks

All local compute numbers come from [`benchmarks/edge-image-transform.md`](../../benchmarks/edge-image-transform.md): **3 fresh Node/V8 processes per scenario**, gated on free memory (`5,696–5,890 MB`) and load average (`5.53–6.45`), with an interleaved A/B noise floor of `18.22 ms` vs `18.07 ms` (`Δ = +0.14 ms`).

| Scenario (Input → Output) | Initial Scalar Build | +SIMD WebP & AVIF `speed=9` | **+Odin 4.7 KiB DCT & SWAR Resize** | Speedup | Peak Wasm RAM |
|---|---:|---:|---:|---:|---:|
| JPEG `256×192` → `128×96` WebP | `4.8 ms` | `2.6 ms` | **`2.0 ms`** | **2.4×** | `17.2 MiB` |
| JPEG `640×480` → `320×240` WebP | `23.3 ms` | `10.0 ms` | **`7.0 ms`** | **3.3×** | `17.6 MiB` |
| JPEG `1280×720` → `640×360` WebP | `64.0 ms` | `26.3 ms` | **`18.0 ms`** | **3.6×** | `18.6 MiB` |
| JPEG `1280×720` → `640×360` WebP + ThumbHash | `72.0 ms` | `26.8 ms` | **`18.6 ms`** (`+0.6 ms`) | **3.9×** | `18.6 MiB` |
| JPEG `1280×720` → `640×360` AVIF | `69.8 ms` | `45.0 ms` | **`37.3 ms`** | **1.9×** | `18.6 MiB` |
| JPEG `1920×1080` → `800×450` WebP | `103.3 ms` | `48.8 ms` | **`33.3 ms`** | **3.1×** | `20.4 MiB` |
| **12 MP JPEG (`689 KiB` photo) → `800×600` WebP + TH** | `202.9 ms` | `124.5 ms` | **`41.6–43.3 ms`** | **4.7×** | `73.5 MiB` |
| PNG `1280×720` → `640×360` WebP | `65.9 ms` | `26.5 ms` | **`26.3 ms`** | **2.5×** | `30.4 MiB` |
| HEIC `2048×1536` tiled → `800×600` WebP + TH | `160.2 ms` | `89.3 ms` | **`89.3–94.7 ms`** | **1.8×** | **`76.8 MiB`** |
| HEIC `4000×3000` (12 MP) → `800×600` WebP | `949.3 ms` | `837.8 ms` | **`828.3 ms`** | **1.15×** | `103.8 MiB` |

Every single scenario stays safely under Cloudflare's `128 MiB` isolate ceiling (`73.5 MiB` on 12 MP JPEG, `76.8 MiB` on 2K tiled Apple HEIC, `103.8 MiB` even on 12 MP HEIC).

### Live 12-Image Concurrent Masonry Batch on Cloudflare Edge

Measured over public HTTPS against the deployed Worker (`https://wasmshake-edge-image-transform.cyb3ristic.workers.dev`) requesting 12 concurrent 1200px+ progressive JPEGs (`480w` WebP + ThumbHash):

| Run | Wall Time (12 Concurrent) | Success | `cf-cache-status: HIT` | Per-Image p50 / p95 | Total Payload |
|---|---:|---:|---:|---:|---:|
| **Batch #1 (Cold MISS)** | `1,730 ms` | `12/12` | `0/12` | `1,177 ms / 1,707 ms` | `473.6 KB` |
| **Batch #2 (CDN HIT)** | **`170 ms`** | `12/12` | **`12/12`** | `164 ms / 168 ms` | `473.6 KB` |
| **Batch #3 (CDN HIT)** | **`110 ms`** | `12/12` | **`12/12`** | **`68 ms / 108 ms`** | `473.6 KB` |

With `Cache-Control: public, max-age=31536000, immutable` + `CDN-Cache-Control` + `Vary: Accept`, every warm masonry page loads all 12 images in **`110 ms` wall time** straight from Cloudflare's edge cache without touching Wasm.

### Production Hardening Built Into `worker.ts`

- **Redirect-hop SSRF re-validation (`fetchWithSafeRedirects`)**: Fetches with `redirect: 'manual'` (max 5 hops) and re-validates every `Location` target against `ALLOWED_REMOTE_DOMAINS` and private/link-local/RFC1918/IPv6 ranges (`302 → 169.254.169.254` returns `403`; redirect loops `> 5` hops return `502`).
- **Pre-decode pixel-bomb & size guards**: `MAX_INPUT_BYTES` (`15 MiB`) and fast PNG/JPEG SOF header probing (`probeHeaderDimensions`, `MAX_PIXELS = 20,000,000`) return `413 Payload Too Large` before allocating codec RAM.
- **EXIF Orientation `1..8` (`exif.ts`)**: Parses both little-endian (`II`) and big-endian (`MM`) TIFF IFDs with zero dependencies and rotates/mirrors RGBA pixels before cropping.
- **Optional HMAC-SHA256 Signed URLs**: Constant-time `crypto.subtle` verification when `env.SIGNING_SECRET` is set (`401` on invalid/missing `sig`).

### Honest Operational Limits

Cloudflare Free Tier enforces a `10 ms` CPU limit per invocation, which covers small thumbnails/avatars (`2–7 ms`) and all CDN cache hits (`< 1 ms` CPU). Transforming cold 12 MP photos (`43 ms`) or 12 MP Apple `.heic` (`828 ms`, single-threaded scalar H.265) requires Workers Paid (`$5/mo`, 30 s CPU bursts)—while the exact same `770.8 KiB` artifact deploys to both tiers with zero Docker containers to run or patch.
