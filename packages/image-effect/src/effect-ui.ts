import { Effect, Layer, Schema } from "effect";
import { Command, Component, UiSchema } from "effect/ui";
import { Html } from "effect/ui/html";
import {
  buildEdgeImageSrcSet,
  buildEdgeImageUrl,
  buildEdgeMetaUrl,
  buildImageViewDescriptor,
  DEFAULT_CDN_URL,
  ImageModelSchema,
  ImageTransformer,
  ImageTransformerLive,
  initImageModel,
  makeImageTransformerLayer,
  type EffectImageInput,
  type ImageTransformerConfig,
} from "./core";

export {
  buildEdgeImageSrcSet,
  buildEdgeImageUrl,
  buildEdgeMetaUrl,
  DEFAULT_CDN_URL,
  ImageModelSchema,
  ImageTransformer,
  ImageTransformerLive,
  makeImageTransformerLayer,
};

export const ImageLayoutSchema = Schema.Literals(["constrained", "fixed", "fullWidth"]);
export const ImageFitSchema = Schema.Literals(["cover", "contain", "scale-down"]);
export const ImageFormatSchema = Schema.Literals(["auto", "avif", "webp", "png", "jpeg"]);
export const ImagePlaceholderSchema = Schema.Literals(["thumbhash", "empty"]);

export const EdgeImagePropsSchema = Schema.Struct({
  src: Schema.String,
  alt: Schema.String,
  cdnUrl: Schema.optional(Schema.String),
  width: Schema.optional(Schema.Number),
  height: Schema.optional(Schema.Number),
  aspectRatio: Schema.optional(Schema.Number),
  layout: Schema.optional(ImageLayoutSchema),
  fit: Schema.optional(ImageFitSchema),
  quality: Schema.optional(Schema.Number),
  format: Schema.optional(ImageFormatSchema),
  breakpoints: Schema.optional(Schema.Array(Schema.Number)),
  sizes: Schema.optional(Schema.String),
  priority: Schema.optional(Schema.Boolean),
  placeholder: Schema.optional(ImagePlaceholderSchema),
  thumbhash: Schema.optional(Schema.String),
  imageOpacity: Schema.optional(Schema.Number),
  className: Schema.optional(Schema.String),
  imgClassName: Schema.optional(Schema.String),
});

export type EdgeImageProps = typeof EdgeImagePropsSchema.Type;

export const EdgeImageMessage = UiSchema.TaggedEnum({
  RequestedMeta: {},
  SucceededMeta: {
    thumbhash: Schema.String,
    placeholderDataUrl: Schema.String,
    originalWidth: Schema.Number,
    originalHeight: Schema.Number,
    cacheStatus: Schema.NullOr(Schema.String),
    cfCacheStatus: Schema.NullOr(Schema.String),
  },
  FailedMeta: { reason: Schema.String },
  LoadedImage: {},
  FailedImage: { reason: Schema.String },
  ChangedSource: {},
});

export type EdgeImageMessage = typeof EdgeImageMessage.Type;

export const EdgeImageEvents = UiSchema.TaggedEnum({
  MetaLoaded: {
    src: Schema.String,
    thumbhash: Schema.String,
    cacheStatus: Schema.NullOr(Schema.String),
    cfCacheStatus: Schema.NullOr(Schema.String),
  },
  Loaded: {
    src: Schema.String,
    thumbhash: Schema.NullOr(Schema.String),
  },
  Failed: {
    src: Schema.String,
    reason: Schema.String,
  },
});

export type EdgeImageEvents = typeof EdgeImageEvents.Type;

/**
 * Effect UI `Command.Service` that fetches responsive image metadata & ThumbHash
 * from the Cloudflare Edge Image Transform Worker via `ImageTransformer`.
 */
export class FetchImageMeta extends Command.Service<FetchImageMeta>()(
  "@wasmshake/image-effect/FetchImageMeta",
  {
    args: {
      src: Schema.String,
      cdnUrl: Schema.optional(Schema.String),
      width: Schema.optional(Schema.Number),
      quality: Schema.optional(Schema.Number),
      format: Schema.optional(ImageFormatSchema),
    },
    success: EdgeImageMessage,
  },
) {
  static readonly layer = this.toLayer(
    Effect.gen(function* () {
      const transformer = yield* ImageTransformer;
      return ({ src, cdnUrl, width, quality, format }) =>
        transformer
          .fetchMeta(src, {
            cdnUrl,
            width: width ?? 120,
            quality: quality ?? 70,
            format,
          })
          .pipe(
            Effect.match({
              onSuccess: (meta) =>
                EdgeImageMessage.SucceededMeta({
                  thumbhash: meta.thumbhash,
                  placeholderDataUrl: meta.placeholderDataUrl,
                  originalWidth: meta.originalWidth,
                  originalHeight: meta.originalHeight,
                  cacheStatus: meta.cacheStatus,
                  cfCacheStatus: meta.cfCacheStatus,
                }),
              onFailure: (error) =>
                EdgeImageMessage.FailedMeta({
                  reason:
                    error._tag === "ImageFetchError"
                      ? `HTTP ${error.status ?? "network"} for ${error.url}`
                      : `Decode failed for ${error.url}`,
                }),
            }),
          );
    }),
  );
}

/** Alias matching functional Command naming conventions. */
export const fetchImageMeta = FetchImageMeta;

function shouldFetchMeta(props: EdgeImageProps): boolean {
  return props.placeholder !== "empty" && !props.thumbhash;
}

function toMetaArgs(props: EdgeImageProps) {
  return {
    src: props.src,
    cdnUrl: props.cdnUrl,
    width: 120,
    quality: 70,
    format: props.format,
  };
}

function toHtmlStyle(style: Readonly<Record<string, string | number>>): Html.Style {
  const out: Record<string, string> = {};
  for (const [key, value] of Object.entries(style)) {
    if (typeof value === "number") {
      out[key] = key === "opacity" ? String(value) : `${value}px`;
    } else if (value !== "") {
      out[key] = value;
    }
  }
  return out as Html.Style;
}

/**
 * Unprovided `effect/ui` `Html.component` for WasmShake Edge Images.
 * Useful in tests or apps providing a custom `FetchImageMeta` / `ImageTransformer` Layer.
 */
export const EdgeImageComponentNoDeps = Html.component({
  name: "EdgeImage",
  props: EdgeImagePropsSchema,
  model: ImageModelSchema,
  message: EdgeImageMessage,
  events: EdgeImageEvents,
}).make({
  init: ($) => {
    const initial = initImageModel($.props);
    if (shouldFetchMeta($.props)) {
      return $.set({ ...initial, status: "loading" }).run(FetchImageMeta.make(toMetaArgs($.props)));
    }
    return initial;
  },
  onPropsChange: (props, prev) =>
    props.src !== prev.src ||
    props.cdnUrl !== prev.cdnUrl ||
    props.format !== prev.format ||
    props.quality !== prev.quality ||
    props.placeholder !== prev.placeholder ||
    props.thumbhash !== prev.thumbhash
      ? EdgeImageMessage.ChangedSource()
      : undefined,
  update: {
    RequestedMeta: ($) =>
      $.evolve({ status: "loading", errorMessage: null }).run(
        FetchImageMeta.make(toMetaArgs($.props)),
      ),
    SucceededMeta: ($, payload) =>
      $.evolve({
        status: "ready",
        thumbhash: payload.thumbhash,
        placeholderDataUrl: payload.placeholderDataUrl || null,
        originalWidth: payload.originalWidth,
        originalHeight: payload.originalHeight,
        cacheStatus: payload.cacheStatus,
        cfCacheStatus: payload.cfCacheStatus,
        errorMessage: null,
      }).emit(
        EdgeImageEvents.MetaLoaded({
          src: $.props.src,
          thumbhash: payload.thumbhash,
          cacheStatus: payload.cacheStatus,
          cfCacheStatus: payload.cfCacheStatus,
        }),
      ),
    FailedMeta: ($, { reason }) =>
      $.evolve({ status: "error", errorMessage: reason }).emit(
        EdgeImageEvents.Failed({ src: $.props.src, reason }),
      ),
    LoadedImage: ($) =>
      $.evolve({ loaded: true }).emit(
        EdgeImageEvents.Loaded({
          src: $.props.src,
          thumbhash: $.model.thumbhash,
        }),
      ),
    FailedImage: ($, { reason }) =>
      $.evolve({ loaded: true, status: "error", errorMessage: reason }).emit(
        EdgeImageEvents.Failed({ src: $.props.src, reason }),
      ),
    ChangedSource: ($) => {
      const next = initImageModel($.props);
      if (shouldFetchMeta($.props)) {
        return $.set({ ...next, status: "loading" }).run(FetchImageMeta.make(toMetaArgs($.props)));
      }
      return $.set(next);
    },
  },
  view: (h, model) => {
    const input: EffectImageInput = h.props;
    const descriptor = buildImageViewDescriptor(input, model, h.props.cdnUrl ?? DEFAULT_CDN_URL);

    return h.span
      .class(h.props.className)
      .style(toHtmlStyle(descriptor.wrapperStyle))
      .attrs({
        "data-image-engine": "effect-ui",
        "data-effect-status": model.status,
        "data-loaded": model.loaded ? "true" : "false",
        "data-thumbhash": model.thumbhash ?? undefined,
      })
      .children(
        h.img
          .class(h.props.imgClassName)
          .style(toHtmlStyle(descriptor.imgStyle))
          .attrs({
            src: descriptor.imgAttrs.src,
            srcset: descriptor.imgAttrs.srcSet,
            sizes: descriptor.imgAttrs.sizes,
            width:
              descriptor.imgAttrs.width !== undefined
                ? String(descriptor.imgAttrs.width)
                : undefined,
            height:
              descriptor.imgAttrs.height !== undefined
                ? String(descriptor.imgAttrs.height)
                : undefined,
            alt: descriptor.imgAttrs.alt,
            loading: descriptor.imgAttrs.loading,
            decoding: descriptor.imgAttrs.decoding,
            fetchpriority: descriptor.imgAttrs.fetchPriority,
          })
          .on("load", EdgeImageMessage.LoadedImage())
          .on("error", EdgeImageMessage.FailedImage({ reason: "Image element failed to load" })),
      );
  },
});

/**
 * Create a self-contained `effect/ui` `EdgeImageComponent` wired to a custom
 * `ImageTransformer` Layer (e.g. custom Cloudflare Worker URL or concurrency).
 */
export function makeEdgeImageComponent(config: ImageTransformerConfig = {}) {
  const transformerLayer = makeImageTransformerLayer(config);
  return EdgeImageComponentNoDeps.pipe(
    Component.provide(FetchImageMeta.layer.pipe(Layer.provide(transformerLayer))),
  );
}

/**
 * Default ready-to-mount `effect/ui` `Html.component` wired to `ImageTransformerLive`.
 */
export const EdgeImageComponent = EdgeImageComponentNoDeps.pipe(
  Component.provide(FetchImageMeta.layer.pipe(Layer.provide(ImageTransformerLive))),
);
