import { useQueryClient } from "@tanstack/react-query";
import { createFileRoute } from "@tanstack/react-router";
import { Effect } from "effect";
import {
  ImageTransformer,
  makeImageTransformerLayer,
  type EdgeImageMeta as EffectEdgeMeta,
} from "@wasmshake/image-transform-effect";
import { EffectImage } from "@wasmshake/image-transform-effect/react";
import {
  Image as TanStackImage,
  prefetchImageBatch,
  type ImageFormat,
} from "@wasmshake/image-transform-tanstack";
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
}

const ACCENT_BG = [
  "bg-[#C9A7F5]",
  "bg-[#A8E6A3]",
  "bg-[#FFE169]",
  "bg-[#FF8FAB]",
  "bg-[#9BD6FF]",
] as const;

function MasonryGalleryPage() {
  const queryClient = useQueryClient();
  const [engine, setEngine] = useState<EngineMode>("tanstack");
  const [format, setFormat] = useState<ImageFormat>("auto");
  const [useThumbhash, setUseThumbhash] = useState(true);
  const [imageOpacity, setImageOpacity] = useState(1);
  const [loadedMap, setLoadedMap] = useState<
    Record<string, { src: string; thumbhash?: string | null }>
  >({});
  const [batchStats, setBatchStats] = useState<BatchTelemetry | null>(null);
  const [probing, setProbing] = useState(false);

  const probeBatch = useCallback(async () => {
    setProbing(true);
    const t0 = performance.now();
    try {
      if (engine === "tanstack") {
        await queryClient.invalidateQueries({ queryKey: ["wasmshake-image-meta"] });
        const settled = await prefetchImageBatch(
          queryClient,
          MASONRY_PHOTOS.map((p) => ({
            src: p.src,
            cdnUrl: EDGE_CDN_URL,
            width: 120,
            quality: 70,
            format,
            fetchCache: "no-store" as const,
          })),
        );
        const metas = settled
          .filter(
            (
              r,
            ): r is PromiseFulfilledResult<
              Awaited<ReturnType<typeof prefetchImageBatch>>[number] extends PromiseSettledResult<
                infer T
              >
                ? T
                : never
            > => r.status === "fulfilled",
          )
          .map((r) => r.value);
        setBatchStats({
          engine: "tanstack",
          wallMs: Math.round(performance.now() - t0),
          hits: metas.filter((m) => m.cacheStatus === "HIT").length,
          cfHits: metas.filter((m) => m.cfCacheStatus === "HIT").length,
          total: MASONRY_PHOTOS.length,
          totalBytes: metas.reduce((acc, m) => acc + m.bytes, 0),
        });
      } else {
        const freshLayer = makeImageTransformerLayer({
          cdnUrl: EDGE_CDN_URL,
          defaultConcurrency: 6,
        });
        const metas: readonly EffectEdgeMeta[] = await Effect.runPromise(
          Effect.gen(function* () {
            const svc = yield* ImageTransformer;
            return yield* svc.prefetchBatch(
              MASONRY_PHOTOS.map((p) => p.src),
              { width: 120, quality: 70, format, concurrency: 6, fetchCache: "no-store" },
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
        });
      }
    } finally {
      setProbing(false);
    }
  }, [engine, format, queryClient]);

  const loadedCount = Object.keys(loadedMap).length;

  return (
    <div className="min-h-screen px-4 py-8 sm:px-8 lg:px-12">
      <header className="mx-auto max-w-[1440px]">
        {/* Hero Neubrutalist Card with Kawaii Boba Taro Mascot */}
        <div className="nb-box rounded-2xl bg-[#FFF7EB] p-5 sm:p-7">
          <div className="flex flex-wrap items-center justify-between gap-6">
            <div className="flex items-center gap-4 sm:gap-5">
              <div className="nb-box-sm h-20 w-20 shrink-0 overflow-hidden rounded-2xl bg-[#FFF7EB] sm:h-24 sm:w-24">
                <img
                  src="/wasmshake-taro-logo.jpg"
                  alt="WasmShake Boba Taro Mascot"
                  width={96}
                  height={96}
                  className="h-full w-full object-cover"
                />
              </div>
              <div>
                <div className="flex flex-wrap items-center gap-2">
                  <span className="nb-box-sm font-mono-tech rounded-full bg-[#A8E6A3] px-3 py-0.5 text-[11px] font-semibold">
                    7.18 MB → 770.8 KiB gz
                  </span>
                  <span className="nb-box-sm font-mono-tech rounded-full bg-[#FFE169] px-3 py-0.5 text-[11px] font-semibold">
                    Cloudflare Workers Free Tier
                  </span>
                </div>
                <h1 className="mt-2 text-4xl font-extrabold tracking-tight text-[#121212] sm:text-5xl">
                  WasmShake{" "}
                  <span className="inline-block rounded-lg border-2 border-[#121212] bg-[#C9A7F5] px-2.5 py-0.5 text-2xl align-middle sm:text-3xl">
                    Edge Image
                  </span>
                </h1>
                <p className="mt-1.5 max-w-2xl text-sm font-medium text-[#4A453F] sm:text-base">
                  5 tree-shaken Wasm codecs + a{" "}
                  <strong className="text-[#121212]">4.7 KiB pure-Odin SIMD128 DCT JPEG</strong>{" "}
                  decoder, served through Cloudflare CDN with instant ThumbHash blur-up.
                </p>
              </div>
            </div>

            <div className="flex flex-wrap gap-2">
              <a
                href="https://github.com/sudo-kw/wasmshake"
                target="_blank"
                rel="noreferrer"
                className="nb-btn font-mono-tech rounded-xl bg-[#121212] px-4 py-2 text-xs font-semibold text-[#FFF7EB]"
              >
                GitHub ↗
              </a>
              <a
                href={`${EDGE_CDN_URL}/healthz`}
                target="_blank"
                rel="noreferrer"
                className="nb-btn font-mono-tech rounded-xl bg-[#FF8FAB] px-4 py-2 text-xs font-semibold text-[#121212]"
              >
                Worker /healthz ↗
              </a>
            </div>
          </div>

          {/* 4 Cute Neubrutalist Benchmark Pills */}
          <div className="mt-6 grid grid-cols-2 gap-3 lg:grid-cols-4">
            <div className="nb-box-sm rounded-xl bg-[#A8E6A3] p-3">
              <div className="font-mono-tech text-xs font-semibold uppercase">HD 720p → WebP</div>
              <div className="mt-0.5 text-2xl font-extrabold">18.0 ms</div>
              <div className="font-mono-tech text-[11px] text-[#121212]/80">3.6× faster · Odin DCT</div>
            </div>
            <div className="nb-box-sm rounded-xl bg-[#FFE169] p-3">
              <div className="font-mono-tech text-xs font-semibold uppercase">12 MP → 800w + TH</div>
              <div className="mt-0.5 text-2xl font-extrabold">43.3 ms</div>
              <div className="font-mono-tech text-[11px] text-[#121212]/80">4.7× faster · beats libvips</div>
            </div>
            <div className="nb-box-sm rounded-xl bg-[#C9A7F5] p-3">
              <div className="font-mono-tech text-xs font-semibold uppercase">12-Image CDN Batch</div>
              <div className="mt-0.5 text-2xl font-extrabold">110 ms</div>
              <div className="font-mono-tech text-[11px] text-[#121212]/80">12/12 cf-cache-status: HIT</div>
            </div>
            <div className="nb-box-sm rounded-xl bg-[#FF8FAB] p-3">
              <div className="font-mono-tech text-xs font-semibold uppercase">Zero Docker RAM</div>
              <div className="mt-0.5 text-2xl font-extrabold">76.8 MiB</div>
              <div className="font-mono-tech text-[11px] text-[#121212]/80">of 128 MiB Workers cap</div>
            </div>
          </div>
        </div>

        {/* Control Deck: Separate TanStack vs Effect Package Switcher */}
        <div className="nb-box mt-5 flex flex-wrap items-center justify-between gap-4 rounded-2xl bg-white px-4 py-3.5">
          <div className="flex flex-wrap items-center gap-3">
            <div className="inline-flex gap-2 font-mono-tech text-xs font-semibold">
              <button
                type="button"
                data-testid="engine-tanstack"
                onClick={() => {
                  setEngine("tanstack");
                  setLoadedMap({});
                }}
                className={`nb-btn cursor-pointer rounded-xl px-3.5 py-2 ${
                  engine === "tanstack" ? "bg-[#FFE169] text-[#121212]" : "bg-[#FFF7EB] text-[#4A453F]"
                }`}
              >
                @wasmshake/image-transform-tanstack
              </button>
              <button
                type="button"
                data-testid="engine-effect"
                onClick={() => {
                  setEngine("effect");
                  setLoadedMap({});
                }}
                className={`nb-btn cursor-pointer rounded-xl px-3.5 py-2 ${
                  engine === "effect" ? "bg-[#C9A7F5] text-[#121212]" : "bg-[#FFF7EB] text-[#4A453F]"
                }`}
              >
                @wasmshake/image-transform-effect
              </button>
            </div>

            <div className="inline-flex items-center gap-1.5 font-mono-tech text-xs font-semibold">
              <span className="text-[#4A453F]">FMT:</span>
              {(["auto", "webp", "avif", "jpeg"] as const).map((f) => (
                <button
                  key={f}
                  type="button"
                  onClick={() => {
                    setFormat(f);
                    setLoadedMap({});
                  }}
                  className={`nb-btn cursor-pointer rounded-lg px-2.5 py-1 uppercase ${
                    format === f ? "bg-[#A8E6A3] text-[#121212]" : "bg-[#FFF7EB] text-[#4A453F]"
                  }`}
                >
                  {f}
                </button>
              ))}
            </div>

            <label className="font-mono-tech nb-box-sm inline-flex cursor-pointer items-center gap-2 rounded-lg bg-[#FFF7EB] px-3 py-1.5 text-xs font-semibold">
              <input
                type="checkbox"
                checked={useThumbhash}
                onChange={(e) => setUseThumbhash(e.target.checked)}
                className="h-3.5 w-3.5 accent-[#121212]"
              />
              <span>ThumbHash</span>
            </label>

            <label className="font-mono-tech nb-box-sm inline-flex items-center gap-2 rounded-lg bg-[#C9A7F5]/35 px-3 py-1.5 text-xs font-semibold text-[#121212]">
              <span>TH</span>
              <input
                type="range"
                min={0}
                max={100}
                value={Math.round(imageOpacity * 100)}
                onChange={(e) => {
                  const pct = Number(e.target.value);
                  setImageOpacity(pct / 100);
                  if (pct < 100 && !useThumbhash) setUseThumbhash(true);
                }}
                aria-label="Opacity between ThumbHash and image"
                data-testid="opacity-slider"
                className="w-24 cursor-pointer accent-[#121212]"
              />
              <span className="inline-block w-[5.2em] whitespace-nowrap text-right tabular-nums">IMG {Math.round(imageOpacity * 100)}%</span>
            </label>
          </div>

          <div className="flex items-center gap-3">
            <span className="font-mono-tech inline-block w-[96px] text-xs font-semibold tabular-nums text-[#4A453F]">
              LOADED{" "}
              <strong className="text-[#121212]">
                {loadedCount}/{MASONRY_PHOTOS.length}
              </strong>
            </span>
            <button
              type="button"
              data-testid="probe-batch-btn"
              onClick={probeBatch}
              disabled={probing}
              className="nb-btn font-mono-tech w-[236px] cursor-pointer rounded-xl bg-[#FF8FAB] px-4 py-2 text-center text-xs font-semibold text-[#121212] disabled:opacity-60"
            >
              {probing ? "Shaking CDN Batch…" : "Probe Cloudflare CDN Batch"}
            </button>
          </div>
        </div>

        {/* Live Cloudflare CDN Telemetry Banner: always rendered (fixed height) so probing never shifts the page */}
        <div
          data-testid="cdn-batch-telemetry"
          className={`nb-box-sm font-mono-tech mt-3 flex h-10 items-center justify-between gap-3 overflow-hidden whitespace-nowrap rounded-xl px-4 text-xs font-semibold text-[#121212] ${batchStats ? "bg-[#A8E6A3]" : "bg-[#FFF7EB] text-[#4A453F]"}`}
        >
          {batchStats ? (
            <>
              <span>● LIVE CLOUDFLARE CDN BATCH ({batchStats.engine.toUpperCase()})</span>
              <span>
                WALL: {batchStats.wallMs} ms · CF-CDN HIT: {batchStats.cfHits}/{batchStats.total} ·
                WORKER CACHE HIT: {batchStats.hits}/{batchStats.total} · META:{" "}
                {(batchStats.totalBytes / 1024).toFixed(1)} KB
              </span>
            </>
          ) : (
            <span>CLOUDFLARE CDN BATCH · press probe to fetch all {MASONRY_PHOTOS.length} images at once</span>
          )}
        </div>
      </header>

      {/* Cute Neubrutalist Responsive Masonry Grid */}
      <main className="mx-auto mt-7 max-w-[1440px]">
        <div className="masonry-grid">
          {MASONRY_PHOTOS.map((photo, idx) => (
            <MasonryFrame
              key={`${engine}-${format}-${photo.id}`}
              photo={photo}
              index={idx}
              engine={engine}
              format={format}
              useThumbhash={useThumbhash}
              imageOpacity={imageOpacity}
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
  imageOpacity,
  metrics,
  onLoaded,
}: {
  readonly photo: MasonryPhoto;
  readonly index: number;
  readonly engine: EngineMode;
  readonly format: ImageFormat;
  readonly useThumbhash: boolean;
  readonly imageOpacity: number;
  readonly metrics?: { readonly src: string; readonly thumbhash?: string | null };
  readonly onLoaded: (info: { src: string; thumbhash?: string | null }) => void;
}) {
  const accent = ACCENT_BG[index % ACCENT_BG.length]!;
  const sharedProps = {
    src: photo.src,
    alt: photo.title,
    cdnUrl: EDGE_CDN_URL,
    width: photo.width,
    height: photo.height,
    layout: "fullWidth" as const,
    fit: "scale-down" as const,
    quality: 82,
    format,
    breakpoints: [320, 480, 640, 960] as const,
    sizes: "(min-width: 1400px) 24vw, (min-width: 1024px) 32vw, (min-width: 640px) 48vw, 96vw",
    priority: index < 4,
    placeholder: useThumbhash ? ("thumbhash" as const) : ("empty" as const),
    // stored with the photo record, so the blur is in the first render (no request needed)
    thumbhash: useThumbhash ? photo.thumbhash : undefined,
    imageOpacity,
    onMetrics: (info: {
      readonly src: string;
      readonly thumbhash?: string | null | undefined;
    }) => onLoaded({ src: info.src, thumbhash: info.thumbhash }),
  };

  return (
    <figure
      className="masonry-card nb-box overflow-hidden rounded-2xl bg-white"
      style={{ animationDelay: `${Math.min(index * 40, 380)}ms` }}
    >
      <div className="relative overflow-hidden bg-[#FFF7EB]">
        {engine === "tanstack" ? (
          <TanStackImage {...sharedProps} />
        ) : (
          <EffectImage {...sharedProps} />
        )}
        <span
          className={`nb-box-sm font-mono-tech pointer-events-none absolute top-3 left-3 rounded-full px-2.5 py-0.5 text-[10px] font-semibold uppercase ${accent}`}
        >
          {photo.frame} · {engine}
        </span>
      </div>
      <figcaption className="flex items-center justify-between gap-2 border-t-[2.5px] border-[#121212] bg-white px-3.5 py-2.5">
        <div>
          <div className="text-sm font-bold text-[#121212]">{photo.title}</div>
          <div className="font-mono-tech text-[10px] font-medium text-[#4A453F]">
            {photo.location}
          </div>
        </div>
        <div className="font-mono-tech text-right text-[10px] font-semibold">
          {metrics?.thumbhash ? (
            <span
              className="rounded-md border border-[#121212] bg-[#A8E6A3] px-1.5 py-0.5 text-[#121212]"
              title={metrics.thumbhash}
            >
              TH:{metrics.thumbhash.slice(0, 7)}
            </span>
          ) : (
            <span className="rounded-md border border-[#121212] bg-[#FFE169] px-1.5 py-0.5 text-[#121212]">
              {metrics ? "READY" : "EDGE…"}
            </span>
          )}
        </div>
      </figcaption>
    </figure>
  );
}
