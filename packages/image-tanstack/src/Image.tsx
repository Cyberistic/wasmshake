import { useState, type CSSProperties, type ImgHTMLAttributes } from "react";
import { useImageMeta } from "./query";
import { thumbHashToDataURL } from "./thumbhash";
import {
  resolveResponsiveImage,
  type ImageFit,
  type ImageFormat,
  type ImageLayout,
} from "./url";

export interface ImageProps
  extends Omit<ImgHTMLAttributes<HTMLImageElement>, "src" | "width" | "height" | "placeholder"> {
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
  /** `"thumbhash"` fetches & decodes a crisp blur-up via TanStack Query; `"empty"` skips it. */
  readonly placeholder?: "thumbhash" | "empty" | undefined;
  /** Optional pre-computed Base64 ThumbHash for instant zero-network SSR blur-up. */
  readonly thumbhash?: string | undefined;
  /** Optional callback fired once the full CDN image finishes decoding. */
  readonly onMetrics?: ((info: { readonly loaded: boolean; readonly src: string; readonly thumbhash?: string | undefined }) => void) | undefined;
}

/**
 * Drop-in `<Image>` component combining `next/image` + `@unpic/react` responsive ergonomics
 * with TanStack Query ThumbHash blur-up and Cloudflare CDN immutable caching.
 */
export function Image({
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
  thumbhash: precomputedThumbhash,
  onMetrics,
  className,
  style,
  onLoad,
  onError,
  ...rest
}: ImageProps) {
  const [loaded, setLoaded] = useState(false);

  const shouldFetchMeta = placeholder === "thumbhash" && !precomputedThumbhash;
  const metaQuery = useImageMeta(
    { src, cdnUrl, width: 120, quality: 70, format },
    shouldFetchMeta,
  );

  const resolvedThumbhash = precomputedThumbhash ?? metaQuery.data?.thumbhash;
  const placeholderUrl = precomputedThumbhash
    ? thumbHashToDataURL(precomputedThumbhash)
    : metaQuery.data?.placeholderDataUrl;

  const inferredRatio =
    aspectRatio ??
    (width && height
      ? width / height
      : metaQuery.data
        ? metaQuery.data.originalWidth / Math.max(1, metaQuery.data.originalHeight)
        : undefined);

  const attrs = resolveResponsiveImage({
    src,
    cdnUrl,
    width,
    height,
    aspectRatio: inferredRatio,
    layout,
    fit,
    quality,
    format,
    breakpoints,
    sizes,
    priority,
  });

  const wrapperStyle: CSSProperties = {
    position: "relative",
    overflow: "hidden",
    display: "block",
    width: layout === "fixed" && attrs.width ? attrs.width : "100%",
    ...(inferredRatio !== undefined ? { aspectRatio: `${inferredRatio}` } : {}),
    ...(layout === "constrained" && attrs.width ? { maxWidth: attrs.width } : {}),
    ...(placeholderUrl
      ? {
          backgroundImage: `url(${placeholderUrl})`,
          backgroundSize: "cover",
          backgroundPosition: "center",
        }
      : { backgroundColor: "rgba(128,128,128,0.12)" }),
  };

  const imgStyle: CSSProperties = {
    ...attrs.style,
    display: "block",
    width: "100%",
    height: "100%",
    opacity: loaded || placeholder === "empty" ? 1 : 0,
    transition: "opacity 280ms cubic-bezier(0.22, 1, 0.36, 1)",
    ...style,
  };

  return (
    <span style={wrapperStyle} className={className} data-image-engine="tanstack" data-loaded={loaded ? "true" : "false"}>
      <img
        {...rest}
        src={attrs.src}
        srcSet={attrs.srcSet}
        sizes={attrs.sizes}
        width={attrs.width}
        height={attrs.height}
        alt={alt}
        loading={attrs.loading}
        decoding={attrs.decoding}
        fetchPriority={attrs.fetchPriority}
        style={imgStyle}
        onLoad={(e) => {
          setLoaded(true);
          onMetrics?.({ loaded: true, src: e.currentTarget.currentSrc || attrs.src, thumbhash: resolvedThumbhash });
          onLoad?.(e);
        }}
        onError={(e) => {
          setLoaded(true);
          onError?.(e);
        }}
      />
    </span>
  );
}
