import { ArrowRight, ArrowUpRight, Cloud, Globe, Layers } from "lucide-react";
import { useState } from "react";
import { ChartLegend, PairedBar } from "./PairedBar";

interface CodecSlice {
  readonly id: string;
  readonly label: string;
  readonly kib: number;
  readonly color: string;
}

const CAP_KIB = 1024;
const TOTAL_USED_KIB = 770.8;
const HEADROOM_KIB = 253.2;

const CODEC_SLICES: readonly CodecSlice[] = [
  { id: "avif", label: "AVIF", kib: 291.4, color: "#8b5cf6" },
  { id: "heic", label: "HEIC", kib: 157.2, color: "#ec4899" },
  { id: "photon", label: "Photon", kib: 109.6, color: "#f59e0b" },
  { id: "webp", label: "WebP SIMD", kib: 88.2, color: "#10b981" },
  { id: "mozjpeg", label: "MozJPEG", kib: 62.5, color: "#3b82f6" },
  { id: "js", label: "Worker JS", kib: 57.3, color: "#64748b" },
  { id: "dct", label: "Odin DCT", kib: 4.7, color: "#facc15" },
];

interface EdgeComparisonRow {
  readonly id: string;
  readonly label: string;
  readonly beforeText: string;
  readonly afterText: string;
  readonly badge: string;
  readonly oursPct: number;
}

const DOCKER_VS_WORKER_ROWS: readonly EdgeComparisonRow[] = [
  {
    id: "bundle",
    label: "Bundle Size",
    beforeText: "200+ MB Docker (sharp/libvips)",
    afterText: "770.8 KiB Cloudflare Free Tier",
    badge: "-99.6%",
    oursPct: 1.5,
  },
  {
    id: "12mp",
    label: "12 MP JPEG → 800w + ThumbHash",
    beforeText: "203 ms",
    afterText: "43.3 ms",
    badge: "4.7×",
    oursPct: (43.3 / 203) * 100,
  },
  {
    id: "720p",
    label: "720p → 640w WebP",
    beforeText: "64 ms",
    afterText: "18.0 ms",
    badge: "3.6×",
    oursPct: (18.0 / 64) * 100,
  },
  {
    id: "batch",
    label: "12-Image Masonry Batch",
    beforeText: "1,730 ms",
    afterText: "110 ms",
    badge: "15.7× · 12/12 CF HIT",
    oursPct: (110 / 1730) * 100,
  },
];

export function EdgeDemosSection() {
  const [hoveredSlice, setHoveredSlice] = useState<string | null>(null);

  return (
    <section id="edge-demos" className="mx-auto max-w-[1120px] px-5 py-20 sm:px-8">
      <div>
        <h2 className="text-3xl font-black tracking-tight text-[var(--ink)] sm:text-5xl">
          Image Optimization for{" "}
          <span className="font-editorial italic font-normal text-[var(--matcha)]">
            React, Effect UI &amp; Anywhere
          </span>{" "}
          on Cloudflare.
        </h2>
        <p className="mt-2 text-sm font-medium text-[var(--ink-2)] sm:text-base">
          Drop-in edge image optimization — zero Docker, instant ThumbHash blur-up, Free-Tier
          Cloudflare CDN.
        </p>
      </div>

      {/* Visual 3-Step Flow Diagram (strict minmax(0,1fr) so all 3 cards stay flush with container) */}
      <div className="mt-8 grid grid-cols-1 items-center gap-3 md:grid-cols-[minmax(0,1fr)_auto_minmax(0,1fr)_auto_minmax(0,1fr)]">
        <div className="craft-card flex items-center gap-3.5 rounded-2xl border-[var(--taro)]/35 p-4">
          <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-[var(--taro-soft)] text-[var(--taro)]">
            <Layers className="h-5 w-5" />
          </span>
          <div className="min-w-0">
            <div className="font-mono-code text-[10px] font-bold uppercase text-[var(--ink-3)]">
              Step 1 · Drop-In UI
            </div>
            <div className="truncate text-sm font-extrabold text-[var(--ink)]">
              React · Effect UI · Any App
            </div>
            <div className="font-mono-code truncate text-[11px] text-[var(--taro)]">
              TanStack Start · Effect · Plain &lt;img&gt;
            </div>
          </div>
        </div>

        <ArrowRight className="mx-auto hidden h-5 w-5 text-[var(--ink-3)] md:block" />

        <div className="craft-card flex items-center gap-3.5 rounded-2xl border-[var(--butter)]/35 p-4">
          <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-[var(--butter-soft)] text-[var(--butter)]">
            <Cloud className="h-5 w-5" />
          </span>
          <div className="min-w-0">
            <div className="font-mono-code text-[10px] font-bold uppercase text-[var(--ink-3)]">
              Step 2 · Edge Wasm Transform
            </div>
            <div className="truncate text-sm font-extrabold text-[var(--ink)]">
              770.8 KiB Cloudflare Worker
            </div>
            <div className="font-mono-code truncate text-[11px] text-[var(--butter)]">
              Resize · AVIF · WebP · HEIC · ThumbHash
            </div>
          </div>
        </div>

        <ArrowRight className="mx-auto hidden h-5 w-5 text-[var(--ink-3)] md:block" />

        <div className="craft-card flex items-center gap-3.5 rounded-2xl border-[var(--matcha)]/35 p-4">
          <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-[var(--matcha-soft)] text-[var(--matcha)]">
            <Globe className="h-5 w-5" />
          </span>
          <div className="min-w-0">
            <div className="font-mono-code text-[10px] font-bold uppercase text-[var(--ink-3)]">
              Step 3 · Global Edge Cache
            </div>
            <div className="truncate text-sm font-extrabold text-[var(--ink)]">
              Cloudflare Global CDN
            </div>
            <div className="font-mono-code truncate text-[11px] text-[var(--matcha)]">
              110 ms 12-Img Batch · 12/12 Cache HIT
            </div>
          </div>
        </div>
      </div>

      {/* Double-Bar Comparison Card: Docker Image Server vs WasmShake Edge */}
      <div className="craft-card mt-5 rounded-2xl p-5 sm:p-6">
        <div className="mb-5 flex flex-wrap items-center justify-between gap-2 border-b border-[var(--line)] pb-3">
          <div>
            <h3 className="text-sm font-extrabold text-[var(--ink)] sm:text-base">
              Docker Image Server vs WasmShake Edge
            </h3>
            <p className="text-xs text-[var(--ink-3)]">
              Bundle footprint &amp; transform latency compared head-to-head.
            </p>
          </div>
          <ChartLegend originalLabel="Docker / Original" oursLabel="WasmShake" />
        </div>

        <div className="space-y-4">
          {DOCKER_VS_WORKER_ROWS.map((row) => (
            <div key={row.id}>
              <div className="mb-1.5 flex flex-wrap items-baseline justify-between gap-2">
                <span className="text-xs font-extrabold text-[var(--ink)] sm:text-sm">
                  {row.label}
                </span>
                <div className="font-mono-code flex flex-wrap items-center gap-2 text-[11px]">
                  <span className="text-[#fb7185]">{row.beforeText}</span>
                  <span className="text-[var(--ink-3)]">→</span>
                  <span className="font-bold text-[var(--matcha)]">{row.afterText}</span>
                  <span className="rounded-full bg-[var(--matcha-soft)] px-2 py-0.5 text-[10px] font-extrabold text-[var(--matcha)]">
                    {row.badge}
                  </span>
                </div>
              </div>
              <PairedBar originalPct={100} oursPct={row.oursPct} />
            </div>
          ))}
        </div>
      </div>

      {/* Proportional 1,024 KiB Stacked Codec Budget Breakdown */}
      <div className="craft-card mt-5 rounded-2xl p-5">
        <div className="font-mono-code mb-3 flex flex-wrap items-center justify-between gap-2 text-xs">
          <span className="font-bold text-[var(--ink)]">
            All 5 Codecs + 4.7 KiB Odin DCT Inside One Free-Tier Worker
          </span>
          <span className="text-[var(--ink-3)]">Cloudflare Cap: 1,024 KiB gz</span>
        </div>

        <div className="flex h-11 w-full overflow-hidden rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/60">
          {CODEC_SLICES.map((s) => {
            const pct = (s.kib / CAP_KIB) * 100;
            const dimmed = hoveredSlice !== null && hoveredSlice !== s.id;
            return (
              <div
                key={s.id}
                onMouseEnter={() => setHoveredSlice(s.id)}
                onMouseLeave={() => setHoveredSlice(null)}
                title={`${s.label}: ${s.kib} KiB`}
                className="relative flex h-full cursor-pointer items-center justify-center overflow-hidden border-r border-black/15 transition-opacity duration-200"
                style={{
                  width: `${Math.max(1.2, pct)}%`,
                  backgroundColor: s.color,
                  opacity: dimmed ? 0.35 : 1,
                }}
              >
                {pct >= 7 && (
                  <span className="font-mono-code truncate px-1 text-[10px] font-extrabold text-white drop-shadow">
                    {s.label}
                  </span>
                )}
              </div>
            );
          })}

          {/* Open Free Headroom Segment */}
          <div
            onMouseEnter={() => setHoveredSlice("headroom")}
            onMouseLeave={() => setHoveredSlice(null)}
            className="flex h-full flex-1 items-center justify-center bg-[repeating-linear-gradient(-45deg,transparent,transparent_6px,var(--line)_6px,var(--line)_12px)] px-2 transition-opacity duration-200"
            style={{
              opacity: hoveredSlice !== null && hoveredSlice !== "headroom" ? 0.4 : 1,
            }}
          >
            <span className="font-mono-code truncate text-[11px] font-bold text-[var(--matcha)]">
              +{HEADROOM_KIB} KiB Free
            </span>
          </div>
        </div>

        {/* Interactive Legend Chips */}
        <div className="mt-3.5 flex flex-wrap items-center gap-2">
          {CODEC_SLICES.map((s) => {
            const active = hoveredSlice === s.id;
            return (
              <button
                key={s.id}
                type="button"
                onMouseEnter={() => setHoveredSlice(s.id)}
                onMouseLeave={() => setHoveredSlice(null)}
                className={`font-mono-code inline-flex cursor-pointer items-center gap-1.5 rounded-lg border px-2.5 py-1 text-[11px] transition ${
                  active
                    ? "border-[var(--ink)] bg-[var(--surface-2)] text-[var(--ink)]"
                    : "border-[var(--line)] bg-[var(--surface)] text-[var(--ink-2)]"
                }`}
              >
                <span className="h-2.5 w-2.5 rounded-xs" style={{ backgroundColor: s.color }} />
                <span className="font-bold">{s.label}</span>
                <span className="text-[var(--ink-3)]">{s.kib}K</span>
              </button>
            );
          })}
          <span className="font-mono-code ml-auto text-xs font-extrabold text-[var(--ink)]">
            = {TOTAL_USED_KIB} KiB gz
          </span>
        </div>
      </div>

      {/* Unified Live Demos Card: React (TanStack Start), Effect UI, or Anywhere Else */}
      <div className="craft-card mt-5 rounded-2xl p-5 sm:p-6">
        <div className="flex flex-wrap items-center justify-between gap-3 border-b border-[var(--line)] pb-4">
          <div>
            <h3 className="text-base font-black text-[var(--ink)] sm:text-lg">
              Use in React, Effect UI, or Anywhere Else
            </h3>
            <p className="mt-0.5 text-xs font-medium text-[var(--ink-2)]">
              One Cloudflare Worker endpoint — drop into TanStack Start (&amp; Query), zero-React
              Effect UI, or any plain &lt;img&gt; tag.
            </p>
          </div>
          <span className="font-mono-code rounded-full bg-[var(--matcha-soft)] px-3 py-1 text-[11px] font-bold text-[var(--matcha)]">
            Live on Cloudflare Edge
          </span>
        </div>

        <div className="mt-4 grid grid-cols-1 gap-3 md:grid-cols-3">
          <a
            href="https://wasmshake-masonry-demo.cyb3ristic.workers.dev"
            target="_blank"
            rel="noreferrer"
            className="group flex flex-col justify-between gap-3 rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/45 p-4 transition hover:border-[var(--butter)]/60 hover:bg-[var(--surface-2)]/80"
          >
            <div>
              <div className="flex items-center justify-between gap-2">
                <span className="font-mono-code rounded-full bg-[var(--butter-soft)] px-2.5 py-0.5 text-[10px] font-bold text-[var(--butter)]">
                  REACT · TANSTACK START
                </span>
                <ArrowUpRight className="h-4 w-4 text-[var(--ink-3)] transition group-hover:translate-x-0.5 group-hover:-translate-y-0.5 group-hover:text-[var(--butter)]" />
              </div>
              <div className="mt-2.5 text-sm font-extrabold text-[var(--ink)]">
                React (Works on TanStack Start)
              </div>
              <p className="mt-1 text-xs text-[var(--ink-2)]">
                TanStack Query prefetch + ThumbHash opacity blend + Cloudflare CDN.
              </p>
            </div>
            <span className="font-mono-code text-[11px] font-bold text-[var(--butter)]">
              Open Live Demo ↗
            </span>
          </a>

          <a
            href="https://wasmshake-effect-ui-demo.cyb3ristic.workers.dev"
            target="_blank"
            rel="noreferrer"
            className="group flex flex-col justify-between gap-3 rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/45 p-4 transition hover:border-[var(--taro)]/60 hover:bg-[var(--surface-2)]/80"
          >
            <div>
              <div className="flex items-center justify-between gap-2">
                <span className="font-mono-code rounded-full bg-[var(--taro-soft)] px-2.5 py-0.5 text-[10px] font-bold text-[var(--taro)]">
                  EFFECT UI · 0 KB REACT
                </span>
                <ArrowUpRight className="h-4 w-4 text-[var(--ink-3)] transition group-hover:translate-x-0.5 group-hover:-translate-y-0.5 group-hover:text-[var(--taro)]" />
              </div>
              <div className="mt-2.5 text-sm font-extrabold text-[var(--ink)]">Effect UI</div>
              <p className="mt-1 text-xs text-[var(--ink-2)]">
                Native effect@4.2.1 Html.component + live TEA timeline, zero React runtime.
              </p>
            </div>
            <span className="font-mono-code text-[11px] font-bold text-[var(--taro)]">
              Open Live Demo ↗
            </span>
          </a>

          <a
            href="https://wasmshake-edge-image-transform.cyb3ristic.workers.dev/healthz"
            target="_blank"
            rel="noreferrer"
            className="group flex flex-col justify-between gap-3 rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/45 p-4 transition hover:border-[var(--matcha)]/60 hover:bg-[var(--surface-2)]/80"
          >
            <div>
              <div className="flex items-center justify-between gap-2">
                <span className="font-mono-code rounded-full bg-[var(--matcha-soft)] px-2.5 py-0.5 text-[10px] font-bold text-[var(--matcha)]">
                  ANY FRAMEWORK
                </span>
                <ArrowUpRight className="h-4 w-4 text-[var(--ink-3)] transition group-hover:translate-x-0.5 group-hover:-translate-y-0.5 group-hover:text-[var(--matcha)]" />
              </div>
              <div className="mt-2.5 text-sm font-extrabold text-[var(--ink)]">
                Anywhere Else (URL API)
              </div>
              <p className="mt-1 text-xs text-[var(--ink-2)]">
                Standard HTTP endpoint for Vue, Svelte, Solid, Astro, or plain HTML &lt;img&gt;.
              </p>
            </div>
            <span className="font-mono-code text-[11px] font-bold text-[var(--matcha)]">
              Inspect Edge Worker ↗
            </span>
          </a>
        </div>
      </div>
    </section>
  );
}
