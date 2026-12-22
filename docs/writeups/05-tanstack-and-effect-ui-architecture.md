# Zero-Dependency Edge Images & ThumbHash for TanStack Query and Effect UI

An edge image worker is only half the story. If your frontend still dumps raw `<img src>` tags onto the page without aspect-ratio reservations, responsive `srcSet` breakpoints, deduplicated metadata prefetching, or instant blur-up placeholders, users still get Cumulative Layout Shift (CLS) and blank gray boxes while images decode.

At the same time, React ecosystems are fiercely opinionated about state and effects. Teams using **TanStack Query / TanStack Start** do not want `effect` in their dependency graph, and teams building with **Effect v4** and **`@effect/ui` (`ui.effect.website`)** do not want `@tanstack/react-query` dragged into their pure Elm-Architecture models.

We shipped two strictly isolated packages—[`@wasmshake/image-tanstack`](../../packages/image-tanstack/) and [`@wasmshake/image-effect`](../../packages/image-effect/)—that share the same edge worker URL contract, zero-CLS responsive layout math, and zero-dependency SSR-safe ThumbHash decoder without sharing a single runtime dependency.

---

## 1. Strict Dependency Isolation

Look at the two `package.json` manifests side by side:

| Package | Runtime Dependencies | Peer Dependencies | Entrypoints |
|---|---|---|---|
| **`@wasmshake/image-tanstack`** | **None (`0`)** | `@tanstack/react-query >= 5`, `react >= 18` | `.` (`Image`, `imageMetaQueryOptions`, `prefetchImageMeta`, `prefetchImageBatch`, `useImageMeta`, `thumbHashToDataURL`, `resolveResponsiveImage`) |
| **`@wasmshake/image-effect`** | `effect` (`4.1.2`) | `react >= 18` (**optional**) | `.` (pure Effect v4 core + `@effect/ui` spec — **zero React**), `./react` (`ImageTransformerProvider`, `EffectImage`, `useEffectImage`) |

`@wasmshake/image-tanstack` has **zero Effect imports**. `@wasmshake/image-effect` has **zero TanStack imports**, and its root entrypoint `.` runs cleanly in Node, Cloudflare Workers, Bun, or non-React `@effect/ui/html` hosts without React installed at all.

---

## 2. Zero-Dependency SSR-Safe ThumbHash Decoding (Stored-DEFLATE PNG)

Evan Wallace's ThumbHash packs a blurry aspect-ratio-preserving preview (plus optional alpha channel) into ~25 bytes of Base64 DCT coefficients. The usual browser implementation paints the decoded RGBA pixels onto an HTML `<canvas>` and calls `canvas.toDataURL("image/png")`.

That fails completely during SSR (Cloudflare Workers, Node, TanStack Start loaders)—there is no `<canvas>` and no DOM.

Both packages ship a 217-line zero-dependency pure-TypeScript decoder (`src/thumbhash.ts`) that turns a Base64 ThumbHash string straight into a `data:image/png;base64,...` URI anywhere JavaScript runs:

1. **Pure Base64 + DCT decode (`thumbHashToRGBA`)**: Unpacks the 40-bit header (`lDc`, `pDc`, `qDc`, `lScale`, `pScale`, `qScale`, `hasAlpha`, `isLandscape`), decodes 4-bit AC nibbles for luminance, chroma (`P`/`Q`), and alpha, and evaluates the inverse 2D cosine basis at `max(w, h) = 32` pixels.
2. **Stored-DEFLATE PNG encoder (`rgbaToPngDataURL`)**: Emits a valid RGBA PNG directly into a single `Uint8Array` without any compression library:
   - 8-byte PNG magic (`89 50 4E 47 0D 0A 1A 0A`) + 13-byte `IHDR` (`bitDepth = 8`, `colorType = 6` RGBA).
   - One `IDAT` chunk starting with zlib header `0x78 0x01`, followed by `h` uncompressed RFC 1951 stored blocks (`BFINAL = y === h - 1 ? 1 : 0`, little-endian `LEN` and `~LEN`, PNG filter byte `0x00`, and `w * 4` raw RGBA bytes) while computing the streaming Adler-32 checksum (`s1`, `s2` mod `65521`).
   - IEEE CRC-32 (`0xEDB88320`) over `IHDR`, `IDAT`, and `IEND`.
3. **Bounded memoization**: `thumbHashToDataURL` caches decoded URIs in a 512-entry `Map` so repeated masonry renders pay zero decode cost.

For a `32×24` placeholder, the stored-DEFLATE PNG is ~3.2 KB of inline data URI, renders on frame 0 in SSR HTML before JavaScript hydrates, and requires zero `<canvas>`, zero `node:zlib`, and zero `Buffer`.

---

## 3. Unpic-Style Zero-CLS Responsive `srcSet` Resolution

Both packages implement the same layout math (`resolveResponsiveImage` in `@wasmshake/image-tanstack/src/url.ts`, `buildImageViewDescriptor` in `@wasmshake/image-effect/src/core.ts`):

- **Three layouts**: `"constrained"` (fluid up to `maxWidth: w`, default), `"fixed"` (exact `[w, 2w]` retina pairs), and `"fullWidth"` (`sizes="100vw"`).
- **Default breakpoints**: `[320, 480, 640, 750, 828, 960, 1080, 1280, 1600, 1920]`, pruned at `<= width * 2` for constrained images (ensuring `width` and `min(width * 2, 3840)` are included).
- **Aspect-ratio lock (Zero CLS)**: Resolves `aspectRatio` from explicit `aspectRatio`, explicit `width / height`, or `originalWidth / originalHeight` returned by the edge worker's `?meta=1` endpoint, applying CSS `aspect-ratio` on the outer wrapper `<span>` before image bytes arrive.
- **Format negotiation & CDN caching**: Every `srcSet` URL omits `format` when `format="auto"`, letting the edge worker negotiate `image/avif` vs `image/webp` from the browser's `Accept` header under `Vary: Accept` and `Cache-Control: public, max-age=31536000, immutable`.
- **Blur-up fade**: The wrapper displays `backgroundImage: url(${placeholderDataUrl})` (`backgroundSize: "cover"`), while the `<img>` transitions `opacity: 0 → 1` over `280ms cubic-bezier(0.22, 1, 0.36, 1)` on `onLoad`.
- **Priority vs lazy**: `priority={true}` sets `loading="eager"`, `decoding="sync"`, `fetchPriority="high"` (for above-the-fold hero/top-row cards); below-the-fold images default to `loading="lazy"`, `decoding="async"`, `fetchPriority="auto"`.

---

## 4. Architecture #1: TanStack Query (`@wasmshake/image-tanstack`)

`@wasmshake/image-tanstack` models edge image metadata as a permanent, immutable TanStack Query resource (`src/query.ts`):

```ts
export function imageMetaQueryOptions(params: ImageMetaQueryParams) {
  const cdnUrl = params.cdnUrl ?? DEFAULT_CDN_URL;
  const metaUrl = buildEdgeMetaUrl(params.src, {
    cdnUrl,
    width: params.width ?? 160,
    quality: params.quality ?? 75,
    format: params.format,
  });

  return queryOptions<EdgeImageMeta>({
    queryKey: ["wasmshake-image-meta", cdnUrl, params.src, params.width ?? 160, params.format ?? "auto"],
    staleTime: Number.POSITIVE_INFINITY,
    gcTime: 1000 * 60 * 60,
    retry: 1,
    queryFn: async ({ signal }) => {
      const res = await fetch(metaUrl, {
        signal,
        headers: { accept: "image/avif,image/webp,*/*" },
      });
      if (!res.ok) throw new Error(`Edge image meta failed (${res.status}) for ${params.src}`);
      const raw = await res.json();
      return {
        ...raw,
        placeholderDataUrl: raw.thumbhash ? thumbHashToDataURL(raw.thumbhash) : "",
        cacheStatus: res.headers.get("x-cache"),
        cfCacheStatus: res.headers.get("cf-cache-status"),
      };
    },
  });
}
```

Why `queryOptions(...)` is the right boundary for TanStack Start & TanStack Router:
- **Route-loader SSR prefetch**: Call `prefetchImageBatch(queryClient, items)` (which maps `queryClient.ensureQueryData(imageMetaQueryOptions(item))` inside `Promise.allSettled`) in your route `loader`. By the time `<Image>` renders on the server or hydrates on the client, both `originalWidth`/`originalHeight` and the decoded `placeholderDataUrl` are already in the cache.
- **Automatic deduplication**: Multiple components referencing the same image share a single in-flight fetch via the structured `queryKey`.
- **Zero-network fast path**: Passing a pre-stored `thumbhash` prop disables `useImageMeta` completely (`enabled = false`) and decodes the PNG data URI synchronously.

---

## 5. Architecture #2: Effect v4 + Elm Architecture (`@wasmshake/image-effect`)

`@wasmshake/image-effect` takes the completely opposite—and equally idiomatic—design from Effect v4 and `ui.effect.website` (`@effect/ui`): explicit typed errors, dependency-injected `Context.Service` + `Layer`, runtime `Schema` decoding, bounded concurrency, and a pure Elm-Architecture state machine (`Model / Message / init / update / View`).

### 5.1 Typed Service, Schema & Bounded Concurrency (`src/core.ts`)

```ts
export const EdgeImageMetaSchema = Schema.Struct({
  width: Schema.Number,
  height: Schema.Number,
  originalWidth: Schema.Number,
  originalHeight: Schema.Number,
  format: Schema.String,
  bytes: Schema.Number,
  thumbhash: Schema.String,
});

export class ImageFetchError extends Data.TaggedError("ImageFetchError")<{
  readonly url: string;
  readonly status?: number | undefined;
  readonly cause?: unknown;
}> {}

export class ImageDecodeError extends Data.TaggedError("ImageDecodeError")<{
  readonly url: string;
  readonly cause: unknown;
}> {}

export class ImageTransformer extends Context.Service<ImageTransformer, ImageTransformerShape>()(
  "@wasmshake/image-effect/ImageTransformer",
) {}
```

`makeImageTransformerLayer({ cdnUrl, defaultConcurrency = 6, fetchImpl })` constructs a `Layer.Layer<ImageTransformer>` that:
- Memoizes in-flight promises by canonical `metaUrl` (evicting on failure so retries recover cleanly),
- Validates every edge JSON response with `Schema.decodeUnknownSync(EdgeImageMetaSchema)`,
- Runs batch prefetches via `Effect.all(srcs.map((s) => fetchMeta(s, opts)), { concurrency: opts.concurrency ?? 6 })`—preventing a 50-card masonry page from flooding a cold edge isolate with 50 simultaneous misses, and
- Accepts an injected `fetchImpl` so unit tests run deterministically with zero network mocks.

### 5.2 Pure Elm-Architecture Program (`Model / Message / update / HostAgnosticImageView`)

```ts
export const ImageModelSchema = Schema.Struct({
  status: Schema.Literals(["idle", "loading", "ready", "error"]),
  loaded: Schema.Boolean,
  thumbhash: Schema.NullOr(Schema.String),
  placeholderDataUrl: Schema.NullOr(Schema.String),
  originalWidth: Schema.NullOr(Schema.Number),
  originalHeight: Schema.NullOr(Schema.Number),
  cacheStatus: Schema.NullOr(Schema.String),
  cfCacheStatus: Schema.NullOr(Schema.String),
  errorMessage: Schema.NullOr(Schema.String),
});

export type ImageMessage =
  | { readonly _tag: "MetaRequested" }
  | { readonly _tag: "MetaSucceeded"; readonly meta: EdgeImageMeta }
  | { readonly _tag: "MetaFailed"; readonly message: string }
  | { readonly _tag: "ImageLoaded" }
  | { readonly _tag: "ImageFailed"; readonly message: string };
```

`createEffectUiImageSpec(input)` bundles `{ name, model, init, update, loadMetaEffect, viewDescriptor }` into a host-agnostic specification:
- `updateImageModel(model, msg)` is a pure total reducer over the 5 tagged messages.
- `buildImageViewDescriptor(input, model, cdnUrl)` returns plain objects (`wrapperStyle`, `imgAttrs`, `imgStyle`) consumable directly by `@effect/ui/html` (`h.el("span", ..., h.el("img", ...))`) **or** by React.
- In `@wasmshake/image-effect/react` (`src/react.tsx`), `useEffectImage` drives `useReducer(updateImageModel, input, initImageModel)` and executes `loadMetaEffect` through `Effect.runPromiseExit(program, { signal: ac.signal })`, automatically interrupting the Effect fiber via `ac.abort()` if the card unmounts mid-flight.

---

## 6. Side-by-Side Comparison

| Dimension | `@wasmshake/image-tanstack` | `@wasmshake/image-effect` |
|---|---|---|
| **Mental model** | Query cache (`queryOptions` + `QueryClient`) | Functional service (`Context.Service` + `Layer`) + Elm `Model / Message / update` |
| **Error handling** | Thrown `Error` captured by TanStack Query `error` state | Typed `ImageFetchError \| ImageDecodeError` in the Effect error channel + `Exit` |
| **Response validation** | TypeScript cast on JSON | Runtime `Schema.decodeUnknownSync(EdgeImageMetaSchema)` |
| **Batch prefetch** | `prefetchImageBatch(queryClient, items)` (`Promise.allSettled`) | `svc.prefetchBatch(srcs, { concurrency: 6 })` (`Effect.all` bounded concurrency) |
| **Cancellation** | TanStack Query `AbortSignal` | `Effect.runPromiseExit` + `AbortController` fiber interruption on unmount |
| **Non-React hosts** | `url.ts` + `thumbhash.ts` pure helpers | Full `.` core + `createEffectUiImageSpec` (`@effect/ui/html` ready) |
| **DOM / CLS / CDN output** | Identical `<span style="aspect-ratio: ..."><img>` + stored-DEFLATE PNG ThumbHash + `110 ms` CF CDN HIT batch | Identical `<span style="aspect-ratio: ..."><img>` + stored-DEFLATE PNG ThumbHash + `110 ms` CF CDN HIT batch |

In our live interactive Masonry Grid demo (`https://wasmshake-masonry-demo.cyb3ristic.workers.dev`), you can toggle between `@wasmshake/image-tanstack` and `@wasmshake/image-effect` at runtime over the exact same Cloudflare Edge Worker—verifying identical zero-CLS geometry, identical SSR-safe ThumbHash blur-up, and identical `12/12 cf-cache-status: HIT` edge caching with zero cross-contamination between the two ecosystems.
