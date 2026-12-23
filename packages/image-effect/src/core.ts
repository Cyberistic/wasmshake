import { Context, Data, Effect, Layer, Schema } from "effect";
import { thumbHashToDataURL } from "./thumbhash";

export type ImageLayout = "constrained" | "fixed" | "fullWidth";
export type ImageFit = "cover" | "contain" | "scale-down";
export type ImageFormat = "auto" | "avif" | "webp" | "png" | "jpeg";

export const DEFAULT_CDN_URL = "https://wasmshake-img.sudokw.com";
export const DEFAULT_BREAKPOINTS: readonly number[] = [320, 480, 640, 750, 828, 960, 1080, 1280, 1600, 1920];

// --- Effect Schemas (compatible with @effect/ui / ui.effect.website Model & Schema contracts) ---

export const EdgeImageMetaSchema = Schema.Struct({
  width: Schema.Number,
  height: Schema.Number,
  originalWidth: Schema.Number,
  originalHeight: Schema.Number,
  format: Schema.String,
  bytes: Schema.Number,
  thumbhash: Schema.String,
});

export type RawEdgeImageMeta = Schema.Schema.Type<typeof EdgeImageMetaSchema>;

export interface EdgeImageMeta extends RawEdgeImageMeta {
  readonly placeholderDataUrl: string;
  readonly cacheStatus: string | null;
  readonly cfCacheStatus: string | null;
}

export class ImageFetchError extends Data.TaggedError("ImageFetchError")<{
  readonly url: string;
  readonly status?: number | undefined;
  readonly cause?: unknown;
}> {}

export class ImageDecodeError extends Data.TaggedError("ImageDecodeError")<{
  readonly url: string;
  readonly cause: unknown;
}> {}

export type ImageError = ImageFetchError | ImageDecodeError;

// --- Pure URL & responsive resolver ---

export interface EffectImageInput {
  readonly src: string;
  readonly alt: string;
  readonly cdnUrl?: string | undefined;
  readonly width?: number | undefined;
  readonly height?: number | undefined;
  readonly aspectRatio?: number | undefined;
  readonly layout?: ImageLayout | undefined;
  readonly fit?: ImageFit | undefined;
  readonly quality?: number | undefined;
  readonly format?: ImageFormat | undefined;
  readonly breakpoints?: readonly number[] | undefined;
  readonly sizes?: string | undefined;
  readonly priority?: boolean | undefined;
  readonly placeholder?: "thumbhash" | "empty" | undefined;
  readonly thumbhash?: string | undefined;
  /** Optional image opacity (`0..1`, default `1`) to blend between ThumbHash and full image. */
  readonly imageOpacity?: number | undefined;
}

export interface ImageUrlOptions {
  readonly cdnUrl?: string | undefined;
  readonly width?: number | undefined;
  readonly height?: number | undefined;
  readonly fit?: ImageFit | undefined;
  readonly quality?: number | undefined;
  readonly format?: ImageFormat | undefined;
  readonly thumbhash?: boolean | undefined;
  readonly meta?: boolean | undefined;
}

export function buildEdgeImageUrl(remoteSrc: string, opts: ImageUrlOptions = {}): string {
  const base = (opts.cdnUrl ?? DEFAULT_CDN_URL).replace(/\/+$/, "");
  const params = new URLSearchParams();
  if (opts.width !== undefined && opts.width > 0) params.set("width", String(Math.round(opts.width)));
  if (opts.height !== undefined && opts.height > 0) params.set("height", String(Math.round(opts.height)));
  if (opts.fit !== undefined) params.set("fit", opts.fit);
  params.set("quality", String(opts.quality ?? 80));
  if (opts.format !== undefined && opts.format !== "auto") params.set("format", opts.format);
  if (opts.thumbhash) params.set("thumbhash", "1");
  if (opts.meta) params.set("meta", "1");
  return `${base}/image/${encodeRemoteSrc(remoteSrc)}?${params.toString()}`;
}

export function buildEdgeMetaUrl(
  remoteSrc: string,
  opts: Omit<ImageUrlOptions, "meta" | "thumbhash"> = {},
): string {
  return buildEdgeImageUrl(remoteSrc, {
    ...opts,
    width: opts.width ?? 120,
    quality: opts.quality ?? 70,
    meta: true,
  });
}

export interface ImageSrcSetOptions {
  readonly cdnUrl?: string | undefined;
  readonly width?: number | undefined;
  readonly aspectRatio?: number | undefined;
  readonly layout?: ImageLayout | undefined;
  readonly fit?: ImageFit | undefined;
  readonly quality?: number | undefined;
  readonly format?: ImageFormat | undefined;
  readonly breakpoints?: readonly number[] | undefined;
  readonly thumbhash?: boolean | undefined;
}

export function buildEdgeImageSrcSet(
  remoteSrc: string,
  opts: ImageSrcSetOptions = {},
): string {
  const layout: ImageLayout = opts.layout ?? "constrained";
  const fit: ImageFit = opts.fit ?? "scale-down";
  const bps = computeBreakpoints(opts.width, layout, opts.breakpoints);
  return bps
    .map((bp) => {
      const bpH = fit === "cover" && opts.aspectRatio ? Math.round(bp / opts.aspectRatio) : undefined;
      const url = buildEdgeImageUrl(remoteSrc, {
        cdnUrl: opts.cdnUrl,
        width: bp,
        height: bpH,
        fit,
        quality: opts.quality ?? 80,
        format: opts.format ?? "auto",
        thumbhash: opts.thumbhash ?? false,
      });
      return `${url} ${bp}w`;
    })
    .join(", ");
}

function computeBreakpoints(
  width: number | undefined,
  layout: ImageLayout,
  custom?: readonly number[],
): number[] {
  if (layout === "fixed" && width !== undefined) return [width, width * 2];
  const source = custom && custom.length > 0 ? custom : DEFAULT_BREAKPOINTS;
  if (layout === "fullWidth" || width === undefined) return [...source].sort((a, b) => a - b);
  const maxW = width * 2;
  const filtered = source.filter((bp) => bp <= maxW);
  if (!filtered.includes(width)) filtered.push(width);
  if (!filtered.includes(maxW) && maxW <= 3840) filtered.push(maxW);
  return filtered.sort((a, b) => a - b);
}

// --- Elm Architecture / @effect/ui (ui.effect.website) Model + Message + Update + View ---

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

export type ImageModel = Schema.Schema.Type<typeof ImageModelSchema>;

export type ImageMessage =
  | { readonly _tag: "MetaRequested" }
  | { readonly _tag: "MetaSucceeded"; readonly meta: EdgeImageMeta }
  | { readonly _tag: "MetaFailed"; readonly message: string }
  | { readonly _tag: "ImageLoaded" }
  | { readonly _tag: "ImageFailed"; readonly message: string };

export const ImageMessage = {
  MetaRequested: (): ImageMessage => ({ _tag: "MetaRequested" }),
  MetaSucceeded: (meta: EdgeImageMeta): ImageMessage => ({ _tag: "MetaSucceeded", meta }),
  MetaFailed: (message: string): ImageMessage => ({ _tag: "MetaFailed", message }),
  ImageLoaded: (): ImageMessage => ({ _tag: "ImageLoaded" }),
  ImageFailed: (message: string): ImageMessage => ({ _tag: "ImageFailed", message }),
} as const;

export function initImageModel(input: Pick<EffectImageInput, "thumbhash" | "placeholder">): ImageModel {
  if (input.thumbhash) {
    return {
      status: "ready",
      loaded: false,
      thumbhash: input.thumbhash,
      placeholderDataUrl: thumbHashToDataURL(input.thumbhash),
      originalWidth: null,
      originalHeight: null,
      cacheStatus: null,
      cfCacheStatus: null,
      errorMessage: null,
    };
  }
  return {
    status: input.placeholder === "empty" ? "ready" : "idle",
    loaded: false,
    thumbhash: null,
    placeholderDataUrl: null,
    originalWidth: null,
    originalHeight: null,
    cacheStatus: null,
    cfCacheStatus: null,
    errorMessage: null,
  };
}

/** Pure Elm-style state transition (matches `ui.effect.website` `update` semantics). */
export function updateImageModel(model: ImageModel, msg: ImageMessage): ImageModel {
  switch (msg._tag) {
    case "MetaRequested":
      return { ...model, status: "loading", errorMessage: null };
    case "MetaSucceeded":
      return {
        ...model,
        status: "ready",
        thumbhash: msg.meta.thumbhash,
        placeholderDataUrl: msg.meta.placeholderDataUrl || null,
        originalWidth: msg.meta.originalWidth,
        originalHeight: msg.meta.originalHeight,
        cacheStatus: msg.meta.cacheStatus,
        cfCacheStatus: msg.meta.cfCacheStatus,
        errorMessage: null,
      };
    case "MetaFailed":
      return { ...model, status: "error", errorMessage: msg.message };
    case "ImageLoaded":
      return { ...model, loaded: true };
    case "ImageFailed":
      return { ...model, loaded: true, status: "error", errorMessage: msg.message };
  }
}

export interface HostAgnosticImageView {
  readonly aspectRatio: number | undefined;
  readonly wrapperStyle: Readonly<Record<string, string | number>>;
  readonly imgAttrs: {
    readonly src: string;
    readonly srcSet: string | undefined;
    readonly sizes: string | undefined;
    readonly width: number | undefined;
    readonly height: number | undefined;
    readonly alt: string;
    readonly loading: "eager" | "lazy";
    readonly decoding: "sync" | "async" | "auto";
    readonly fetchPriority: "high" | "auto";
  };
  readonly imgStyle: Readonly<Record<string, string | number>>;
}

/**
 * Host-agnostic View descriptor ready for `@effect/ui/html` (`h.el("span", ..., h.el("img", ...))`)
 * OR React (`@wasmshake/image-effect/react`).
 */
export function buildImageViewDescriptor(
  input: EffectImageInput,
  model: ImageModel,
  defaultCdnUrl: string = DEFAULT_CDN_URL,
): HostAgnosticImageView {
  const cdnUrl = input.cdnUrl ?? defaultCdnUrl;
  const layout: ImageLayout = input.layout ?? "constrained";
  const fit: ImageFit = input.fit ?? (input.width && input.height ? "cover" : "scale-down");
  const ratio =
    input.aspectRatio ??
    (input.width && input.height
      ? input.width / input.height
      : model.originalWidth && model.originalHeight
        ? model.originalWidth / Math.max(1, model.originalHeight)
        : undefined);

  const w = input.width ?? (input.height && ratio ? Math.round(input.height * ratio) : undefined);
  const h = input.height ?? (w && ratio ? Math.round(w / ratio) : undefined);

  const bps = computeBreakpoints(w, layout, input.breakpoints);
  const srcSet = buildEdgeImageSrcSet(input.src, {
    cdnUrl,
    width: w,
    aspectRatio: ratio,
    layout,
    fit,
    quality: input.quality ?? 80,
    format: input.format ?? "auto",
    breakpoints: input.breakpoints,
  });

  const primaryW = w ?? bps[Math.min(3, bps.length - 1)] ?? 640;
  const primaryH = fit === "cover" && ratio ? Math.round(primaryW / ratio) : undefined;
  const src = buildEdgeImageUrl(input.src, {
    cdnUrl,
    width: primaryW,
    height: primaryH,
    fit,
    quality: input.quality ?? 80,
    format: input.format ?? "auto",
  });

  const sizes =
    input.sizes ??
    (layout === "fullWidth"
      ? "100vw"
      : layout === "constrained" && w !== undefined
        ? `(min-width: ${w}px) ${w}px, 100vw`
        : undefined);

  const wrapperStyle: Record<string, string | number> = {
    position: "relative",
    overflow: "hidden",
    display: "block",
    width: layout === "fixed" && w !== undefined ? w : "100%",
  };
  if (ratio !== undefined) wrapperStyle.aspectRatio = `${ratio}`;
  if (layout === "constrained" && w !== undefined) wrapperStyle.maxWidth = w;
  if (model.placeholderDataUrl) {
    wrapperStyle.backgroundImage = `url(${model.placeholderDataUrl})`;
    wrapperStyle.backgroundSize = "cover";
    wrapperStyle.backgroundPosition = "center";
  } else {
    wrapperStyle.backgroundColor = "rgba(128,128,128,0.12)";
  }

  const clampedOpacity = Math.min(1, Math.max(0, input.imageOpacity ?? 1));
  // Never hide `priority` (LCP hero) images at opacity: 0 waiting for hydration + fade-in.
  const showImmediately = model.loaded || input.placeholder === "empty" || input.priority === true;
  const imgStyle: Record<string, string | number> = {
    display: "block",
    width: "100%",
    height: "100%",
    objectFit: fit === "scale-down" ? "cover" : fit,
    opacity: showImmediately ? clampedOpacity : 0,
  };
  if (!(input.priority === true && clampedOpacity >= 1)) {
    imgStyle.transition =
      clampedOpacity < 1
        ? "opacity 60ms linear"
        : "opacity 280ms cubic-bezier(0.22, 1, 0.36, 1)";
  }

  return {
    aspectRatio: ratio,
    wrapperStyle,
    imgAttrs: {
      src,
      srcSet: srcSet.length > 0 ? srcSet : undefined,
      sizes,
      width: w,
      height: h,
      alt: input.alt,
      loading: input.priority ? "eager" : "lazy",
      decoding: input.priority ? "auto" : "async",
      fetchPriority: input.priority ? "high" : "auto",
    },
    imgStyle,
  };
}

// --- Effect v4 Service & Layer ---

export interface ImageTransformerShape {
  readonly cdnUrl: string;
  readonly fetchMeta: (
    src: string,
    opts?: Omit<ImageUrlOptions, "meta" | "thumbhash"> & { readonly fetchCache?: RequestCache | undefined },
  ) => Effect.Effect<EdgeImageMeta, ImageError>;
  readonly prefetchBatch: (
    srcs: readonly string[],
    opts?: Omit<ImageUrlOptions, "meta" | "thumbhash"> & {
      readonly concurrency?: number | undefined;
      readonly fetchCache?: RequestCache | undefined;
    },
  ) => Effect.Effect<readonly EdgeImageMeta[], ImageError>;
  readonly buildView: (input: EffectImageInput, model: ImageModel) => HostAgnosticImageView;
}

export class ImageTransformer extends Context.Service<ImageTransformer, ImageTransformerShape>()(
  "@wasmshake/image-effect/ImageTransformer",
) {}

export interface ImageTransformerConfig {
  readonly cdnUrl?: string | undefined;
  readonly defaultConcurrency?: number | undefined;
  readonly fetchImpl?: typeof globalThis.fetch | undefined;
}

const MAX_MEMO_ENTRIES = 500;

function withCallerSignal<T>(shared: Promise<T>, signal: AbortSignal): Promise<T> {
  if (signal.aborted) {
    return Promise.reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
  }
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => {
      reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
    };
    signal.addEventListener("abort", onAbort, { once: true });
    shared.then(
      (value) => {
        signal.removeEventListener("abort", onAbort);
        resolve(value);
      },
      (err) => {
        signal.removeEventListener("abort", onAbort);
        reject(err);
      },
    );
  });
}

export function makeImageTransformerLayer(config: ImageTransformerConfig = {}): Layer.Layer<ImageTransformer> {
  const cdnUrl = (config.cdnUrl ?? DEFAULT_CDN_URL).replace(/\/+$/, "");
  const defaultConcurrency = config.defaultConcurrency ?? 6;
  const fetchFn = config.fetchImpl ?? globalThis.fetch.bind(globalThis);
  const memo = new Map<string, Promise<EdgeImageMeta>>();

  const runFetch = async (
    metaUrl: string,
    fetchCache: RequestCache | undefined,
    signal?: AbortSignal,
  ): Promise<EdgeImageMeta> => {
    const res = await fetchFn(metaUrl, {
      ...(signal !== undefined ? { signal } : {}),
      ...(fetchCache !== undefined ? { cache: fetchCache } : {}),
      headers: { accept: "image/avif,image/webp,*/*" },
    });
    if (!res.ok) {
      throw new ImageFetchError({ url: metaUrl, status: res.status });
    }
    const json: unknown = await res.json();
    const decoded = Schema.decodeUnknownSync(EdgeImageMetaSchema)(json);
    return {
      ...decoded,
      placeholderDataUrl: decoded.thumbhash ? thumbHashToDataURL(decoded.thumbhash) : "",
      cacheStatus: res.headers.get("x-cache"),
      cfCacheStatus: res.headers.get("cf-cache-status"),
    };
  };

  const fetchMeta: ImageTransformerShape["fetchMeta"] = (src, opts = {}) => {
    const metaUrl = buildEdgeMetaUrl(src, { ...opts, cdnUrl: opts.cdnUrl ?? cdnUrl });
    const skipStore = opts.fetchCache === "no-store";
    const bypassMemo =
      opts.fetchCache === "no-cache" ||
      skipStore ||
      opts.fetchCache === "reload";
    return Effect.tryPromise({
      try: (signal) => {
        if (skipStore) {
          return runFetch(metaUrl, opts.fetchCache, signal);
        }
        if (!bypassMemo) {
          const existing = memo.get(metaUrl);
          if (existing !== undefined) return withCallerSignal(existing, signal);
        }
        // Decouple the shared memoized fetch from any single caller's AbortSignal so
        // unmounting/interrupting caller 1 never aborts caller 2.
        const p = runFetch(metaUrl, opts.fetchCache);
        p.catch(() => {
          if (memo.get(metaUrl) === p) memo.delete(metaUrl);
        });
        if (!memo.has(metaUrl) && memo.size >= MAX_MEMO_ENTRIES) {
          const oldestKey = memo.keys().next().value;
          if (oldestKey !== undefined) memo.delete(oldestKey);
        }
        memo.set(metaUrl, p);
        return withCallerSignal(p, signal);
      },
      catch: (cause): ImageError =>
        cause instanceof ImageFetchError
          ? cause
          : cause instanceof ImageDecodeError
            ? cause
            : new ImageFetchError({ url: metaUrl, cause }),
    });
  };

  const prefetchBatch: ImageTransformerShape["prefetchBatch"] = (srcs, opts = {}) =>
    Effect.all(
      srcs.map((src) => fetchMeta(src, opts)),
      { concurrency: opts.concurrency ?? defaultConcurrency },
    );

  const buildView: ImageTransformerShape["buildView"] = (input, model) =>
    buildImageViewDescriptor(input, model, cdnUrl);

  return Layer.succeed(ImageTransformer, {
    cdnUrl,
    fetchMeta,
    prefetchBatch,
    buildView,
  });
}

export const ImageTransformerLive = makeImageTransformerLayer();

/**
 * Create a self-contained `@effect/ui` (`ui.effect.website`) compatible component specification
 * (Model + Message + init + update + loadMeta Effect + host-agnostic View descriptor).
 */
export function createEffectUiImageSpec(input: EffectImageInput) {
  return {
    name: "WasmShakeImage",
    model: ImageModelSchema,
    init: () => initImageModel(input),
    update: updateImageModel,
    loadMetaEffect: Effect.gen(function* () {
      const svc = yield* ImageTransformer;
      return yield* svc.fetchMeta(input.src, {
        cdnUrl: input.cdnUrl,
        width: 120,
        quality: 70,
        format: input.format,
      });
    }),
    viewDescriptor: (model: ImageModel, cdnUrl = DEFAULT_CDN_URL) =>
      buildImageViewDescriptor(input, model, cdnUrl),
  } as const;
}

/** The remote URL rides in the path, so its own `?`/`#`/`%` must be escaped (the worker decodeURIComponent()s it). */
function encodeRemoteSrc(src: string): string {
  return src.replace(/%/g, "%25").replace(/\?/g, "%3F").replace(/#/g, "%23");
}
