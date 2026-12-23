import type { CSSProperties } from "react";

export type ImageLayout = "constrained" | "fixed" | "fullWidth";
export type ImageFit = "cover" | "contain" | "scale-down";
export type ImageFormat = "auto" | "avif" | "webp" | "png" | "jpeg";

export const DEFAULT_CDN_URL = "https://wasmshake-img.sudokw.com";
export const DEFAULT_META_WIDTH = 120;
export const DEFAULT_META_QUALITY = 70;
export const DEFAULT_BREAKPOINTS: readonly number[] = [320, 480, 640, 750, 828, 960, 1080, 1280, 1600, 1920];

export interface EdgeImageUrlOptions {
  readonly cdnUrl?: string | undefined;
  readonly width?: number | undefined;
  readonly height?: number | undefined;
  readonly fit?: ImageFit | undefined;
  readonly quality?: number | undefined;
  readonly format?: ImageFormat | undefined;
  readonly thumbhash?: boolean | undefined;
  readonly meta?: boolean | undefined;
}

export interface ResponsiveImageInput {
  readonly src: string;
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
  readonly background?: string | undefined;
}

export interface ResolvedImageAttrs {
  readonly src: string;
  readonly srcSet?: string | undefined;
  readonly sizes?: string | undefined;
  readonly width?: number | undefined;
  readonly height?: number | undefined;
  readonly loading: "eager" | "lazy";
  readonly decoding: "sync" | "async" | "auto";
  readonly fetchPriority?: "high" | "auto" | undefined;
  readonly style: CSSProperties;
}

export function buildEdgeImageUrl(remoteSrc: string, opts: EdgeImageUrlOptions = {}): string {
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
  opts: Omit<EdgeImageUrlOptions, "meta" | "thumbhash"> = {},
): string {
  return buildEdgeImageUrl(remoteSrc, {
    ...opts,
    width: opts.width ?? DEFAULT_META_WIDTH,
    quality: opts.quality ?? DEFAULT_META_QUALITY,
    meta: true,
  });
}

function computeBreakpoints(
  width: number | undefined,
  layout: ImageLayout,
  custom?: readonly number[],
): number[] {
  if (layout === "fixed" && width !== undefined) {
    return [width, width * 2];
  }
  const source = custom && custom.length > 0 ? custom : DEFAULT_BREAKPOINTS;
  if (layout === "fullWidth" || width === undefined) {
    return [...source].sort((a, b) => a - b);
  }
  const maxW = width * 2;
  const filtered = source.filter((bp) => bp <= maxW);
  if (!filtered.includes(width)) filtered.push(width);
  if (!filtered.includes(maxW) && maxW <= 3840) filtered.push(maxW);
  return filtered.sort((a, b) => a - b);
}

/**
 * Unpic + next/image responsive image attribute & zero-CLS style resolver.
 * Preserves aspect ratio across `constrained`, `fixed`, and `fullWidth` layouts.
 */
export function resolveResponsiveImage(input: ResponsiveImageInput): ResolvedImageAttrs {
  const layout: ImageLayout = input.layout ?? "constrained";
  const fit: ImageFit = input.fit ?? (input.width && input.height ? "cover" : "scale-down");
  const ratio =
    input.aspectRatio ??
    (input.width && input.height ? input.width / input.height : undefined);

  const w = input.width ?? (input.height && ratio ? Math.round(input.height * ratio) : undefined);
  const h = input.height ?? (w && ratio ? Math.round(w / ratio) : undefined);

  const bps = computeBreakpoints(w, layout, input.breakpoints);
  const srcSetEntries = bps.map((bp) => {
    const bpH = fit === "cover" && ratio ? Math.round(bp / ratio) : undefined;
    const url = buildEdgeImageUrl(input.src, {
      cdnUrl: input.cdnUrl,
      width: bp,
      height: bpH,
      fit,
      quality: input.quality,
      format: input.format,
    });
    return `${url} ${bp}w`;
  });

  const primaryWidth = w ?? bps[Math.min(3, bps.length - 1)] ?? 640;
  const primaryHeight = fit === "cover" && ratio ? Math.round(primaryWidth / ratio) : undefined;
  const src = buildEdgeImageUrl(input.src, {
    cdnUrl: input.cdnUrl,
    width: primaryWidth,
    height: primaryHeight,
    fit,
    quality: input.quality,
    format: input.format,
  });

  const sizes =
    input.sizes ??
    (layout === "fullWidth"
      ? "100vw"
      : layout === "constrained" && w !== undefined
        ? `(min-width: ${w}px) ${w}px, 100vw`
        : undefined);

  const style: CSSProperties = {
    objectFit: fit === "scale-down" ? "cover" : fit,
    ...(ratio !== undefined ? { aspectRatio: `${ratio}` } : {}),
    ...(layout === "fixed" && w !== undefined && h !== undefined
      ? { width: w, height: h }
      : layout === "fullWidth"
        ? { width: "100%", height: "auto" }
        : {
            width: "100%",
            height: "auto",
            ...(w !== undefined ? { maxWidth: w } : {}),
            ...(h !== undefined ? { maxHeight: h } : {}),
          }),
    ...(input.background
      ? {
          backgroundImage: input.background.startsWith("data:")
            ? `url(${input.background})`
            : input.background,
          backgroundSize: "cover",
          backgroundPosition: "center",
        }
      : {}),
  };

  return {
    src,
    srcSet: srcSetEntries.length > 0 ? srcSetEntries.join(", ") : undefined,
    sizes,
    width: w,
    height: h,
    loading: input.priority ? "eager" : "lazy",
    decoding: input.priority ? "auto" : "async",
    fetchPriority: input.priority ? "high" : "auto",
    style,
  };
}

/** The remote URL rides in the path, so its own `?`/`#`/`%` must be escaped (the worker decodeURIComponent()s it). */
function encodeRemoteSrc(src: string): string {
  return src.replace(/%/g, "%25").replace(/\?/g, "%3F").replace(/#/g, "%23");
}
