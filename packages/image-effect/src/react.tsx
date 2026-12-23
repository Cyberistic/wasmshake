import {
  createContext,
  useContext,
  useEffect,
  useMemo,
  useReducer,
  useRef,
  type CSSProperties,
  type ImgHTMLAttributes,
  type ReactNode,
} from "react";
import { Effect, Exit, Layer } from "effect";
import {
  DEFAULT_CDN_URL,
  ImageMessage,
  ImageTransformer,
  initImageModel,
  makeImageTransformerLayer,
  updateImageModel,
  type EffectImageInput,
  type ImageModel,
} from "./core";

interface EffectImageContextValue {
  readonly layer: Layer.Layer<ImageTransformer>;
  readonly cdnUrl: string;
}

const defaultLayer = makeImageTransformerLayer({ cdnUrl: DEFAULT_CDN_URL });

const EffectImageContext = createContext<EffectImageContextValue>({
  layer: defaultLayer,
  cdnUrl: DEFAULT_CDN_URL,
});

export interface ImageTransformerProviderProps {
  readonly cdnUrl?: string | undefined;
  readonly concurrency?: number | undefined;
  readonly layer?: Layer.Layer<ImageTransformer> | undefined;
  readonly children: ReactNode;
}

export function ImageTransformerProvider({
  cdnUrl = DEFAULT_CDN_URL,
  concurrency = 6,
  layer,
  children,
}: ImageTransformerProviderProps) {
  const value = useMemo<EffectImageContextValue>(
    () => ({
      cdnUrl,
      layer: layer ?? makeImageTransformerLayer({ cdnUrl, defaultConcurrency: concurrency }),
    }),
    [cdnUrl, concurrency, layer],
  );

  return <EffectImageContext.Provider value={value}>{children}</EffectImageContext.Provider>;
}

export function useImageTransformerContext() {
  return useContext(EffectImageContext);
}

type LocalImageAction =
  | ImageMessage
  | { readonly _tag: "__Reset"; readonly next: ImageModel };

function localImageReducer(state: ImageModel, action: LocalImageAction): ImageModel {
  if (action._tag === "__Reset") return action.next;
  return updateImageModel(state, action);
}

/**
 * React hook driving the pure Effect + Elm-Architecture (`initImageModel` / `updateImageModel`)
 * state machine with automatic Effect fiber interruption on unmount.
 */
export function useEffectImage(input: EffectImageInput): {
  readonly model: ImageModel;
  readonly dispatch: (msg: ImageMessage) => void;
} {
  const { layer } = useImageTransformerContext();
  const [model, rawDispatch] = useReducer(localImageReducer, input, initImageModel);
  const prevKeyRef = useRef({
    src: input.src,
    thumbhash: input.thumbhash,
    placeholder: input.placeholder,
  });

  useEffect(() => {
    const prev = prevKeyRef.current;
    if (
      prev.src !== input.src ||
      prev.thumbhash !== input.thumbhash ||
      prev.placeholder !== input.placeholder
    ) {
      prevKeyRef.current = {
        src: input.src,
        thumbhash: input.thumbhash,
        placeholder: input.placeholder,
      };
      rawDispatch({ _tag: "__Reset", next: initImageModel(input) });
    }
  }, [input.src, input.thumbhash, input.placeholder]);

  useEffect(() => {
    if (input.placeholder === "empty" || input.thumbhash) return;
    let active = true;
    rawDispatch(ImageMessage.MetaRequested());

    const program = Effect.gen(function* () {
      const svc = yield* ImageTransformer;
      return yield* svc.fetchMeta(input.src, {
        cdnUrl: input.cdnUrl,
        width: 120,
        quality: 70,
        format: input.format,
      });
    }).pipe(Effect.provide(layer));

    const ac = new AbortController();
    Effect.runPromiseExit(program, { signal: ac.signal }).then((exit) => {
      if (!active) return;
      if (Exit.isSuccess(exit)) {
        rawDispatch(ImageMessage.MetaSucceeded(exit.value));
      } else {
        rawDispatch(ImageMessage.MetaFailed(String(exit.cause)));
      }
    });

    return () => {
      active = false;
      ac.abort();
    };
  }, [input.src, input.cdnUrl, input.format, input.placeholder, input.thumbhash, layer]);

  return { model, dispatch: rawDispatch };
}

export interface EffectImageProps
  extends EffectImageInput,
    Omit<ImgHTMLAttributes<HTMLImageElement>, "src" | "width" | "height" | "placeholder" | "alt" | "sizes"> {
  readonly onMetrics?: ((info: { readonly loaded: boolean; readonly src: string; readonly thumbhash?: string | null | undefined }) => void) | undefined;
}

/**
 * React adapter for `@wasmshake/image-effect` — runs the exact Effect v4 Service +
 * Elm-Architecture (`ui.effect.website`) Image program with ThumbHash blur-up and Cloudflare CDN caching.
 */
export function EffectImage({
  src,
  alt,
  cdnUrl,
  width,
  height,
  aspectRatio,
  layout = "constrained",
  fit,
  quality = 80,
  format = "auto",
  breakpoints,
  sizes,
  priority = false,
  placeholder = "thumbhash",
  thumbhash,
  imageOpacity,
  onMetrics,
  className,
  style,
  onLoad,
  onError,
  ...rest
}: EffectImageProps) {
  const ctx = useImageTransformerContext();
  const input: EffectImageInput = {
    src,
    alt,
    cdnUrl: cdnUrl ?? ctx.cdnUrl,
    width,
    height,
    aspectRatio,
    layout,
    fit,
    quality,
    format,
    breakpoints,
    sizes,
    priority,
    placeholder,
    thumbhash,
    imageOpacity,
  };

  const { model, dispatch } = useEffectImage(input);
  const imgRef = useRef<HTMLImageElement>(null);

  // Resolve the ImageTransformer service once per layer rather than running an Effect fiber on every model state update.
  const transformer = useMemo(() => {
    const program = Effect.gen(function* () {
      return yield* ImageTransformer;
    }).pipe(Effect.provide(ctx.layer));
    return Effect.runSync(program);
  }, [ctx.layer]);

  const descriptor = useMemo(
    () => transformer.buildView(input, model),
    [
      transformer,
      input.src,
      input.alt,
      input.cdnUrl,
      input.width,
      input.height,
      input.aspectRatio,
      input.layout,
      input.fit,
      input.quality,
      input.format,
      input.breakpoints,
      input.sizes,
      input.priority,
      input.placeholder,
      input.imageOpacity,
      model,
    ],
  );

  // Handle images that already finished loading during SSR before React hydration attached onLoad
  useEffect(() => {
    const el = imgRef.current;
    if (el && el.complete && el.naturalWidth > 0) {
      dispatch(ImageMessage.ImageLoaded());
      onMetrics?.({
        loaded: true,
        src: el.currentSrc || descriptor.imgAttrs.src,
        thumbhash: model.thumbhash,
      });
    }
  }, [descriptor.imgAttrs.src]);

  return (
    <span
      style={descriptor.wrapperStyle as CSSProperties}
      className={className}
      data-image-engine="effect"
      data-effect-status={model.status}
      data-loaded={model.loaded ? "true" : "false"}
    >
      <img
        ref={imgRef}
        {...rest}
        src={descriptor.imgAttrs.src}
        srcSet={descriptor.imgAttrs.srcSet}
        sizes={descriptor.imgAttrs.sizes}
        width={descriptor.imgAttrs.width}
        height={descriptor.imgAttrs.height}
        alt={descriptor.imgAttrs.alt}
        loading={descriptor.imgAttrs.loading}
        decoding={descriptor.imgAttrs.decoding}
        fetchPriority={descriptor.imgAttrs.fetchPriority}
        style={{ ...(descriptor.imgStyle as CSSProperties), ...style }}
        onLoad={(e) => {
          dispatch(ImageMessage.ImageLoaded());
          onMetrics?.({
            loaded: true,
            src: e.currentTarget.currentSrc || descriptor.imgAttrs.src,
            thumbhash: model.thumbhash,
          });
          onLoad?.(e);
        }}
        onError={(e) => {
          dispatch(ImageMessage.ImageFailed("Image element failed to load"));
          onError?.(e);
        }}
      />
    </span>
  );
}
