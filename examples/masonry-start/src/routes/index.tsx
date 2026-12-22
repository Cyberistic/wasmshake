import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Effect } from "effect";
import {
  ImageTransformer,
  makeImageTransformerLayer,
  type EdgeImageMeta as EffectEdgeMeta,
} from "@wasmshake/image-effect";
import { EffectImage } from "@wasmshake/image-effect/react";
import {
  Image as TanStackImage,
  prefetchImageBatch,
  type ImageFormat,
} from "@wasmshake/image-tanstack";
import { useCallback, useState } from "react";
import { EDGE_CDN_URL, MASONRY_PHOTOS, type MasonryPhoto } from "../lib/photos";

export const Route = createFileRoute("/")({
  component: MasonryGalleryPage,
});

type EngineMode = "tanstack" | "effect";

interface BatchTelemetry {
  readonly engine: EngineMode;
  readonly wallMs: number;
  readonly hits: number;
  readonly cfHits: number;
  readonly total: number;
  readonly totalBytes: number;
  readonly runId: number;
}

function MasonryGalleryPage() {
  const queryClient = useQueryClient();
  const [engine, setEngine] = useState<EngineMode>("tanstack");
  const [format, setFormat] = useState<ImageFormat>("auto");
  const [useThumbhash, setUseThumbhash] = useState(true);
  const [loadedMap, setLoadedMap] = useState<Record<string, { src: string; thumbhash?: string | null }>>({});
  const [batchStats, setBatchStats] = useState<BatchTelemetry | null>(null);
  const [probing, setProbing] = useState(false);

  const probeBatch = useCallback(async () => {
    setProbing(true);
    const t0 = performance.now();
    try {
      if (engine === "tanstack") {
        // Invalidate local Query cache so we measure real Cloudflare CDN edge hits!
        await queryClient.invalidateQueries({ queryKey: ["wasmshake-image-meta"] });
        const settled = await prefetchImageBatch(
          queryClient,
          MASONRY_PHOTOS.map((p) => ({
            src: p.src,
            cdnUrl: EDGE_CDN_URL,
            width: 120,
            quality: 70,
            format,
          })),
        );
        const metas = settled
          .filter((r): r is PromiseFulfilledResult<Awaited<ReturnType<typeof prefetchImageBatch>>[number] extends PromiseSettledResult<infer T> ? T : never> => r.status === "fulfilled")
          .map((r) => r.value);
        setBatchStats({
          engine: "tanstack",
          wallMs: Math.round(performance.now() - t0),
          hits: metas.filter((m) => m.cacheStatus === "HIT").length,
          cfHits: metas.filter((m) => m.cfCacheStatus === "HIT").length,
          total: MASONRY_PHOTOS.length,
          totalBytes: metas.reduce((acc, m) => acc + m.bytes, 0),
          runId: Date.now(),
        });
      } else {
        // Fresh Effect Layer (no local memo) so we measure real Cloudflare CDN edge hits!
        const freshLayer = makeImageTransformerLayer({
          cdnUrl: EDGE_CDN_URL,
          defaultConcurrency: 6,
        });
        const metas: readonly EffectEdgeMeta[] = await Effect.runPromise(
          Effect.gen(function* () {
            const svc = yield* ImageTransformer;
            return yield* svc.prefetchBatch(
              MASONRY_PHOTOS.map((p) => p.src),
              { width: 120, quality: 70, format, concurrency: 6 },
            );
          }).pipe(Effect.provide(freshLayer)),
        );
        setBatchStats({
          engine: "effect",
          wallMs: Math.round(performance.now() - t0),
          hits: metas.filter((m) => m.cacheStatus === "HIT").length,
          cfHits: metas.filter((m) => m.cfCacheStatus === "HIT").length,
          total: MASONRY_PHOTOS.length,
          totalBytes: metas.reduce((acc, m) => acc + m.bytes, 0),
          runId: Date.now(),
        });
      }
    } finally {
      setProbing(false);
    }
  }, [engine, format, queryClient]);

  const loadedCount = Object.keys(loadedMap).length;

  return (
    <div className="min-h-screen px-4 py-8 sm:px-8 lg:px-12">
      {/* Archival Contact-Sheet Masthead */}
      <header className="mx-auto max-w-[1440px] border-b border-[var(--border-hair)] pb-8">
        <div className="flex flex-wrap items-baseline justify-between gap-4">
          <div>
            <p className="font-mono-tech text-[11px] uppercase tracking-[0.24em] text-[var(--safelight)]">
              WasmShake v0.10.0 · Cloudflare Workers Free Tier · 770.8 KiB gz
            </p>
            <h1 className="font-editorial mt-2 text-5xl italic tracking-tight text-[var(--ink-silver)] sm:text-7xl">
              Darkroom <span className="not-italic text-[var(--ink-muted)]">/</span> Edge
            </h1>
          </div>
          <div className="font-mono-tech flex flex-col items-end gap-1 text-right text-xs text-[var(--ink-muted)]">
            <span>
              LIVE EDGE:{" "}
              <a
                href={`${EDGE_CDN_URL}/healthz`}
                target="_blank"
                rel="noreferrer"
                className="text-[var(--ink-silver)] underline decoration-[var(--safelight)] underline-offset-4"
              >
                wasmshake-edge-image-transform.workers.dev
              </a>
            </span>
            <span>
              CODECS: ODIN SIMD128 DCT-JPEG · MOZJPEG · SIMD128 WEBP · LIBAOM AVIF · HEIC
            </span>
          </div>
        </div>

        {/* Control Deck: Package Switcher + Format + ThumbHash + Live Batch CDN Probe */}
        <div className="mt-7 flex flex-wrap items-center justify-between gap-4 rounded-sm border border-[var(--border-hair)] bg-[var(--bg-plate)] px-4 py-3">
          <div className="flex flex-wrap items-center gap-3">
            {/* Engine Toggle: Strictly separate packages! */}
            <div className="inline-flex rounded-sm border border-[var(--border-hair)] p-0.5 font-mono-tech text-xs">
              <button
                type="button"
                onClick={() => {
                  setEngine("tanstack");
                  setLoadedMap({});
                }}
                className={`cursor-pointer px-3 py-1.5 transition-colors ${
                  engine === "tanstack"
                    ? "bg-[var(--safelight)] text-[#0c0b0a] font-medium"
                    : "text-[var(--ink-muted)] hover:text-[var(--ink-silver)]"
                }`}
              >
                @wasmshake/image-tanstack
              </button>
              <button
                type="button"
                onClick={() => {
                  setEngine("effect");
                  setLoadedMap({});
                }}
                className={`cursor-pointer px-3 py-1.5 transition-colors ${
                  engine === "effect"
                    ? "bg-[var(--safelight)] text-[#0c0b0a] font-medium"
                    : "text-[var(--ink-muted)] hover:text-[var(--ink-silver)]"
                }`}
              >
                @wasmshake/image-effect
              </button>
            </div>

            {/* Format Selector */}
            <div className="inline-flex items-center gap-1.5 font-mono-tech text-xs text-[var(--ink-muted)]">
              <span>FMT</span>
              {(["auto", "webp", "avif", "jpeg"] as const).map((f) => (
                <button
                  key={f}
                  type="button"
                  onClick={() => {
                    setFormat(f);
                    setLoadedMap({});
                  }}
                  className={`cursor-pointer border px-2 py-1 uppercase transition-colors ${
                    format === f
                      ? "border-[var(--ink-silver)] text-[var(--ink-silver)]"
                      : "border-[var(--border-hair)] text-[var(--ink-muted)] hover:border-[var(--ink-muted)]"
                  }`}
                >
                  {f}
                </button>
              ))}
            </div>

            {/* ThumbHash Toggle */}
            <label className="font-mono-tech inline-flex cursor-pointer items-center gap-2 text-xs text-[var(--ink-muted)]">
              <input
                type="checkbox"
                checked={useThumbhash}
                onChange={(e) => setUseThumbhash(e.target.checked)}
                className="accent-[var(--safelight)]"
              />
              <span>THUMBHASH BLUR-UP</span>
            </label>
          </div>

          <div className="flex items-center gap-4">
            <span className="font-mono-tech text-xs text-[var(--ink-muted)]">
              FRAMES{" "}
              <strong className="text-[var(--ink-silver)]">
                {loadedCount}/{MASONRY_PHOTOS.length}
              </strong>
            </span>
            <button
              type="button"
              onClick={probeBatch}
              disabled={probing}
              className="font-mono-tech cursor-pointer border border-[var(--safelight)] bg-[var(--safelight-soft)] px-3 py-1.5 text-xs uppercase tracking-wider text-[var(--ink-silver)] transition-colors hover:bg-[var(--safelight)] hover:text-[#0c0b0a] disabled:opacity-50"
            >
              {probing ? "Probing 12 Edge Frames…" : "Probe 12-Image CDN Batch"}
            </button>
          </div>
        </div>

        {/* Live Cloudflare CDN Batch Telemetry Strip */}
        {batchStats && (
          <div className="font-mono-tech mt-3 flex flex-wrap items-center justify-between gap-3 border border-[var(--border-hair)] bg-[#101410] px-4 py-2 text-xs">
            <span className="text-[var(--emerald-hit)]">
              ● CLOUDFLARE CDN BATCH ({batchStats.engine.toUpperCase()})
            </span>
            <span className="text-[var(--ink-silver)]">
              WALL: <strong>{batchStats.wallMs} ms</strong> · CF-CDN HIT:{" "}
              <strong className="text-[var(--emerald-hit)]">
                {batchStats.cfHits}/{batchStats.total}
              </strong>{" "}
              · WORKER CACHE HIT:{" "}
              <strong>
                {batchStats.hits}/{batchStats.total}
              </strong>{" "}
              · META PAYLOAD: {(batchStats.totalBytes / 1024).toFixed(1)} KB
            </span>
          </div>
        )}
      </header>

      {/* Responsive Masonry Contact Sheet */}
      <main className="mx-auto mt-8 max-w-[1440px]">
        <div className="masonry-grid">
          {MASONRY_PHOTOS.map((photo, idx) => (
            <MasonryFrame
              key={`${engine}-${format}-${photo.id}`}
              photo={photo}
              index={idx}
              engine={engine}
              format={format}
              useThumbhash={useThumbhash}
              metrics={loadedMap[photo.id]}
              onLoaded={(info) =>
                setLoadedMap((prev) => ({
                  ...prev,
                  [photo.id]: info,
                }))
              }
            />
          ))}
        </div>
      </main>
    </div>
  );
}

function MasonryFrame({
  photo,
  index,
  engine,
  format,
  useThumbhash,
  metrics,
  onLoaded,
}: {
  readonly photo: MasonryPhoto;
  readonly index: number;
  readonly engine: EngineMode;
  readonly format: ImageFormat;
  readonly useThumbhash: boolean;
  readonly metrics?: { readonly src: string; readonly thumbhash?: string | null };
  readonly onLoaded: (info: { src: string; thumbhash?: string | null }) => void;
}) {
  const sharedProps = {
    src: photo.src,
    alt: photo.title,
    cdnUrl: EDGE_CDN_URL,
    width: photo.width,
    height: photo.height,
    layout: "fullWidth" as const,
    fit: "scale-down" as const,
    quality: 80,
    format,
    breakpoints: [320, 480, 640, 960] as const,
    sizes: "(min-width: 1400px) 24vw, (min-width: 1024px) 32vw, (min-width: 640px) 48vw, 96vw",
    priority: index < 4,
    placeholder: useThumbhash ? ("thumbhash" as const) : ("empty" as const),
    onMetrics: (info: { readonly src: string; readonly thumbhash?: string | null | undefined }) =>
      onLoaded({ src: info.src, thumbhash: info.thumbhash }),
  };

  return (
    <figure
      className="masonry-card group overflow-hidden border border-[var(--border-hair)] bg-[var(--bg-plate)]"
      style={{ animationDelay: `${Math.min(index * 45, 420)}ms` }}
    >
      <div className="relative overflow-hidden">
        {engine === "tanstack" ? (
          <TanStackImage {...sharedProps} />
        ) : (
          <EffectImage {...sharedProps} />
        )}
        <span className="font-mono-tech pointer-events-none absolute top-2.5 left-2.5 bg-[#0c0b0a]/80 px-2 py-0.5 text-[10px] tracking-widest text-[var(--ink-silver)] backdrop-blur-xs">
          {photo.frame} · {engine === "tanstack" ? "TANSTACK" : "EFFECT"}
        </span>
      </div>
      <figcaption className="flex items-center justify-between gap-2 border-t border-[var(--border-hair)] px-3 py-2.5">
        <div>
          <div className="text-sm font-medium text-[var(--ink-silver)]">{photo.title}</div>
          <div className="font-mono-tech text-[10px] text-[var(--ink-muted)]">
            {photo.location}
          </div>
        </div>
        <div className="font-mono-tech text-right text-[10px] text-[var(--ink-muted)]">
          {metrics?.thumbhash ? (
            <span className="text-[var(--emerald-hit)]" title={metrics.thumbhash}>
              TH:{metrics.thumbhash.slice(0, 8)}…
            </span>
          ) : (
            <span>{metrics ? "READY" : "LOADING"}</span>
          )}
        </div>
      </figcaption>
    </figure>
  );
}
