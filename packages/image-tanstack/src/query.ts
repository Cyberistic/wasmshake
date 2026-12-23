import { queryOptions, useQuery, type QueryClient } from "@tanstack/react-query";
import { thumbHashToDataURL } from "./thumbhash";
import {
  buildEdgeMetaUrl,
  DEFAULT_CDN_URL,
  DEFAULT_META_QUALITY,
  DEFAULT_META_WIDTH,
  type ImageFormat,
} from "./url";

export interface EdgeImageMeta {
  readonly width: number;
  readonly height: number;
  readonly originalWidth: number;
  readonly originalHeight: number;
  readonly format: string;
  readonly bytes: number;
  readonly thumbhash: string;
  readonly placeholderDataUrl: string;
  readonly cacheStatus: string | null;
  readonly cfCacheStatus: string | null;
}

export interface ImageMetaQueryParams {
  readonly src: string;
  readonly cdnUrl?: string | undefined;
  readonly width?: number | undefined;
  readonly quality?: number | undefined;
  readonly format?: ImageFormat | undefined;
  /** Optional browser Fetch API cache mode (e.g. `"no-cache"` to probe Cloudflare Edge CDN directly). */
  readonly fetchCache?: RequestCache | undefined;
}

/**
 * First-class TanStack Query `queryOptions` for edge-computed ThumbHash + image dimensions.
 * Works seamlessly in TanStack Router `loader` (`queryClient.ensureQueryData`) and React `useQuery`.
 * Cached permanently (`staleTime: Infinity`) because edge image URLs are immutable & CDN-cached.
 */
export function imageMetaQueryOptions(params: ImageMetaQueryParams) {
  const cdnUrl = params.cdnUrl ?? DEFAULT_CDN_URL;
  const metaWidth = params.width ?? DEFAULT_META_WIDTH;
  const metaQuality = params.quality ?? DEFAULT_META_QUALITY;
  const metaUrl = buildEdgeMetaUrl(params.src, {
    cdnUrl,
    width: metaWidth,
    quality: metaQuality,
    format: params.format,
  });

  return queryOptions<EdgeImageMeta>({
    queryKey: ["wasmshake-image-meta", cdnUrl, params.src, metaWidth, metaQuality, params.format ?? "auto"],
    staleTime: Number.POSITIVE_INFINITY,
    gcTime: 1000 * 60 * 60,
    retry: 1,
    queryFn: async ({ signal }) => {
      const res = await fetch(metaUrl, {
        signal,
        ...(params.fetchCache !== undefined ? { cache: params.fetchCache } : {}),
        headers: { accept: "image/avif,image/webp,*/*" },
      });
      if (!res.ok) {
        throw new Error(`Edge image meta failed (${res.status}) for ${params.src}`);
      }
      const raw = (await res.json()) as {
        width: number;
        height: number;
        originalWidth: number;
        originalHeight: number;
        format: string;
        bytes: number;
        thumbhash: string;
      };
      return {
        ...raw,
        placeholderDataUrl: raw.thumbhash ? thumbHashToDataURL(raw.thumbhash) : "",
        cacheStatus: res.headers.get("x-cache"),
        cfCacheStatus: res.headers.get("cf-cache-status"),
      };
    },
  });
}

/** Prefetch a single image's ThumbHash & dimensions inside a TanStack Start route loader. */
export function prefetchImageMeta(queryClient: QueryClient, params: ImageMetaQueryParams) {
  return queryClient.ensureQueryData(imageMetaQueryOptions(params));
}

/** Prefetch a batch of masonry images concurrently with TanStack Query deduplication. */
export function prefetchImageBatch(
  queryClient: QueryClient,
  items: readonly ImageMetaQueryParams[],
) {
  return Promise.allSettled(items.map((item) => queryClient.ensureQueryData(imageMetaQueryOptions(item))));
}

/** React hook consuming cached edge image metadata + decoded ThumbHash data URI. */
export function useImageMeta(params: ImageMetaQueryParams, enabled = true) {
  return useQuery({
    ...imageMetaQueryOptions(params),
    enabled,
  });
}
