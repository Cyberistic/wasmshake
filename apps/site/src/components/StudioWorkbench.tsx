import { BarChart3, CheckCircle2, Cpu, Image as ImageIcon } from "lucide-react";
import { useEffect, useRef, useState } from "react";
import { BIG_NAME_BENCHMARKS, BIG_NAME_TOTALS } from "../data/benchmarks";
import { GPU_KERNELS } from "../data/gpuKernels";
import { thumbHashToDataURL } from "../lib/thumbhash";
import { ChartLegend, PairedBar } from "./PairedBar";

type StudioMode = "wall" | "gpu" | "edge";
type WallMetric = "gzip" | "raw" | "compile";
type EdgeFormat = "webp" | "avif" | "jpeg";
type EdgeWidth = 480 | 640 | 800;

const EDGE_WORKER = "https://wasmshake-edge-image-transform.cyb3ristic.workers.dev";
const DEMO_IMG_RAW =
  "https://raw.githubusercontent.com/Cyberistic/wasmshake/main/examples/masonry-start/public/gallery/04-shiba-vending.jpg";
const DEMO_IMG_THUMBHASH = "cxgKDYKfh5d+d3dKiYh3ej9XCVIY";
const DEMO_THUMBHASH_DATA_URL = thumbHashToDataURL(DEMO_IMG_THUMBHASH);

interface WallTarget {
  readonly id: string;
  readonly label: string;
  readonly origGzKiB: number;
  readonly shakenGzKiB: number;
  readonly shakenGzNote?: string;
  readonly origRawKiB: number;
  readonly shakenRawKiB: number;
  readonly origMs?: number;
  readonly shakenMs?: number;
  readonly speedup?: number;
  readonly passesWall: boolean;
}

const biome = BIG_NAME_BENCHMARKS.find((b) => b.id === "bn-biome");
const duckdb = BIG_NAME_BENCHMARKS.find((b) => b.id === "bn-duckdb");
const tiktoken = BIG_NAME_BENCHMARKS.find((b) => b.id === "bn-tiktoken");
const resvg = BIG_NAME_BENCHMARKS.find((b) => b.id === "bn-resvg");
const pglite = BIG_NAME_BENCHMARKS.find((b) => b.id === "bn-pglite");

const WALL_TARGETS: readonly WallTarget[] = [
  {
    id: "biome",
    label: "@biomejs/wasm-web",
    origGzKiB: biome?.origGzKb ?? 17963,
    shakenGzKiB: biome?.shakenGzKb ?? 414.9,
    origRawKiB: biome?.origRawKb ?? 64989,
    shakenRawKiB: biome?.shakenRawKb ?? 1325,
    origMs: biome?.origCompileMs ?? 44.25,
    shakenMs: biome?.shakenCompileMs ?? 2.39,
    speedup: biome?.compileSpeedup ?? 18.51,
    passesWall: true,
  },
  {
    id: "ffmpeg",
    label: "@ffmpeg/core",
    origGzKiB: 9984,
    shakenGzKiB: 443.5,
    origRawKiB: 31375.4,
    shakenRawKiB: 996.5,
    passesWall: true,
  },
  {
    id: "tiktoken",
    label: "tiktoken",
    origGzKiB: tiktoken?.origGzKb ?? 2446.9,
    shakenGzKiB: tiktoken?.shakenGzKb ?? 631.9,
    origRawKiB: tiktoken?.origRawKb ?? 5462.2,
    shakenRawKiB: tiktoken?.shakenRawKb ?? 1397.6,
    origMs: tiktoken?.origCompileMs ?? 1.47,
    shakenMs: tiktoken?.shakenCompileMs ?? 0.63,
    speedup: tiktoken?.compileSpeedup ?? 2.33,
    passesWall: true,
  },
  {
    id: "onnx",
    label: "onnxruntime-web",
    origGzKiB: 4915,
    shakenGzKiB: 54.1,
    shakenGzNote: "br",
    origRawKiB: 14500,
    shakenRawKiB: 166.2,
    origMs: 161.2,
    shakenMs: 12.4,
    speedup: 13.0,
    passesWall: true,
  },
  {
    id: "duckdb",
    label: "@duckdb/duckdb-wasm",
    origGzKiB: duckdb?.origGzKb ?? 7900.6,
    shakenGzKiB: duckdb?.shakenGzKb ?? 1888.3,
    origRawKiB: duckdb?.origRawKb ?? 35072,
    shakenRawKiB: duckdb?.shakenRawKb ?? 6362.2,
    origMs: duckdb?.origCompileMs ?? 57.99,
    shakenMs: duckdb?.shakenCompileMs ?? 4.54,
    speedup: duckdb?.compileSpeedup ?? 12.77,
    passesWall: (duckdb?.shakenGzKb ?? 1888.3) <= 1024,
  },
  {
    id: "edge-worker",
    label: "Edge Image Worker",
    origGzKiB: 7352,
    shakenGzKiB: 770.8,
    origRawKiB: 15600,
    shakenRawKiB: 1650,
    passesWall: true,
  },
];

const COMPILE_TARGETS = [
  {
    id: "biome",
    label: "@biomejs/wasm-web",
    origMs: biome?.origCompileMs ?? 44.25,
    shakenMs: biome?.shakenCompileMs ?? 2.39,
    speedup: biome?.compileSpeedup ?? 18.51,
  },
  { id: "onnx", label: "onnxruntime-web", origMs: 161.2, shakenMs: 12.4, speedup: 13.0 },
  {
    id: "duckdb",
    label: "@duckdb/duckdb-wasm",
    origMs: duckdb?.origCompileMs ?? 57.99,
    shakenMs: duckdb?.shakenCompileMs ?? 4.54,
    speedup: duckdb?.compileSpeedup ?? 12.77,
  },
  {
    id: "resvg",
    label: "@resvg/resvg-wasm",
    origMs: resvg?.origCompileMs ?? 2.17,
    shakenMs: resvg?.shakenCompileMs ?? 0.56,
    speedup: resvg?.compileSpeedup ?? 3.87,
  },
  {
    id: "pglite",
    label: "@electric-sql/pglite",
    origMs: pglite?.origCompileMs ?? 8.68,
    shakenMs: pglite?.shakenCompileMs ?? 3.32,
    speedup: pglite?.compileSpeedup ?? 2.61,
  },
  {
    id: "tiktoken",
    label: "tiktoken",
    origMs: tiktoken?.origCompileMs ?? 1.47,
    shakenMs: tiktoken?.shakenCompileMs ?? 0.63,
    speedup: tiktoken?.compileSpeedup ?? 2.33,
  },
];

const EDGE_LATENCY = [
  { label: "12 MP + TH", beforeMs: 203, afterMs: 43.3, speedup: "4.7×" },
  { label: "720p WebP", beforeMs: 64, afterMs: 18.0, speedup: "3.6×" },
  { label: "12-Img Batch", beforeMs: 1730, afterMs: 110.0, speedup: "15.7×" },
] as const;

const LANE_INDICES = Array.from({ length: 64 }, (_, i) => i);

function fmtSize(kib: number): string {
  if (kib >= 1024) return `${(kib / 1024).toFixed(kib >= 10240 ? 1 : 2)} MiB`;
  return `${Math.round(kib)} KiB`;
}

/** Log2 position from 32 KiB (0%) to 32,768 KiB (100%). 1,024 KiB sits at exactly 50%. */
function logWallPct(kib: number): number {
  const clamped = Math.min(32768, Math.max(32, kib));
  return ((Math.log2(clamped) - 5) / 10) * 100;
}

function resolveEdgeRequest(
  format: EdgeFormat,
  width: EdgeWidth,
  fallbackStep: number,
): { readonly format: EdgeFormat; readonly width: number; readonly url: string | null } {
  const cappedWidth = format === "avif" ? Math.min(width, 480) : width;

  if (fallbackStep === 0) {
    return {
      format,
      width: cappedWidth,
      url: `${EDGE_WORKER}/image/${DEMO_IMG_RAW}?width=${cappedWidth}&format=${format}&quality=82`,
    };
  }
  if (fallbackStep === 1 && cappedWidth > 480) {
    return {
      format,
      width: 480,
      url: `${EDGE_WORKER}/image/${DEMO_IMG_RAW}?width=480&format=${format}&quality=82`,
    };
  }
  if (fallbackStep <= 2) {
    return {
      format: "webp",
      width: 480,
      url: `${EDGE_WORKER}/image/${DEMO_IMG_RAW}?width=480&format=webp&quality=82`,
    };
  }
  return { format, width: cappedWidth, url: null };
}

export function StudioWorkbench() {
  const [mode, setMode] = useState<StudioMode>("wall");
  const [wallMetric, setWallMetric] = useState<WallMetric>("gzip");
  const [gpuId, setGpuId] = useState<"simd_saxpy" | "nn_relu_scale" | "rgba_grayscale">(
    "simd_saxpy",
  );
  const [edgeFormat, setEdgeFormat] = useState<EdgeFormat>("webp");
  const [edgeWidth, setEdgeWidth] = useState<EdgeWidth>(640);
  const [edgeFallbackStep, setEdgeFallbackStep] = useState(0);
  const [edgeLoaded, setEdgeLoaded] = useState(false);
  const [edgeOpacity, setEdgeOpacity] = useState(100);
  const edgeImgRef = useRef<HTMLImageElement | null>(null);

  const edgeReq = resolveEdgeRequest(edgeFormat, edgeWidth, edgeFallbackStep);

  useEffect(() => {
    setEdgeFallbackStep(0);
    setEdgeLoaded(false);
  }, [edgeFormat, edgeWidth]);

  useEffect(() => {
    const img = edgeImgRef.current;
    if (img && img.complete && img.naturalWidth > 0) {
      setEdgeLoaded(true);
    }
  }, [edgeReq.url, mode]);

  const kernel = GPU_KERNELS.find((k) => k.id === gpuId) ?? GPU_KERNELS[0]!;
  const avgCompileSpeedup = BIG_NAME_TOTALS.compileOrigMs / BIG_NAME_TOTALS.compileShakenMs;

  const kpis =
    mode === "wall"
      ? [
          {
            value: `-${BIG_NAME_TOTALS.savedRawPct.toFixed(1)}%`,
            label: "7-Monolith Raw",
            tone: "text-[var(--matcha)]",
          },
          {
            value: `${avgCompileSpeedup.toFixed(1)}×`,
            label: "Avg V8 Compile",
            tone: "text-[var(--taro)]",
          },
          {
            value: `${BIG_NAME_TOTALS.cfFreeTierCount}/${BIG_NAME_TOTALS.targetCount}`,
            label: "Under 1 MiB Wall",
            tone: "text-[var(--butter)]",
          },
          { value: "100%", label: "Output Parity", tone: "text-[var(--ink)]" },
        ]
      : mode === "gpu"
        ? [
            { value: `${kernel.wgslBytes} B`, label: "Emitted WGSL", tone: "text-[var(--taro)]" },
            { value: "64×", label: "Parallel Lanes", tone: "text-[var(--matcha)]" },
            { value: kernel.stride, label: "Memory Stride", tone: "text-[var(--butter)]" },
            { value: "64/64", label: "Bit-Exact Parity", tone: "text-[var(--ink)]" },
          ]
        : [
            { value: "770.8 KiB", label: "Worker Bundle", tone: "text-[var(--matcha)]" },
            { value: "4.7 KiB", label: "Odin DCT JPEG", tone: "text-[var(--taro)]" },
            { value: "43.3 ms", label: "12 MP + TH", tone: "text-[var(--butter)]" },
            { value: "12 / 12", label: "CF CDN Cache Hit", tone: "text-[var(--ink)]" },
          ];

  return (
    <div
      id="studio"
      className="studio-window mx-auto mt-10 max-w-[1120px] overflow-hidden rounded-2xl text-left"
    >
      {/* Minimal macOS Titlebar */}
      <div className="flex items-center justify-between gap-3 border-b border-[var(--line)] px-4 py-2.5">
        <div className="flex items-center gap-2">
          <span className="h-3 w-3 rounded-full bg-[#ff5f57]" />
          <span className="h-3 w-3 rounded-full bg-[#febc2e]" />
          <span className="h-3 w-3 rounded-full bg-[#28c840]" />
          <span className="font-mono-code ml-2 text-[11px] font-medium text-[var(--ink-3)]">
            wasmshake · live telemetry
          </span>
        </div>

        <span className="font-mono-code inline-flex items-center gap-1.5 rounded-full bg-[var(--matcha-soft)] px-2.5 py-0.5 text-[11px] font-semibold text-[var(--matcha)]">
          <CheckCircle2 className="h-3 w-3" />
          17 Benchmarks
        </span>
      </div>

      {/* 3-Pane Chart Workbench (fixed min-h prevents vertical layout shift across tab switches) */}
      <div className="grid grid-cols-1 lg:min-h-[448px] lg:grid-cols-[190px_minmax(0,1fr)_205px]">
        {/* Left Mode Rail */}
        <aside className="border-b border-[var(--line)] p-3 lg:border-r lg:border-b-0">
          <div className="grid grid-cols-3 gap-1.5 lg:grid-cols-1">
            {[
              { id: "wall" as const, icon: BarChart3, label: "1 MiB Wall", sub: "CF Free Tier" },
              { id: "gpu" as const, icon: Cpu, label: "WebGPU Lanes", sub: "64-Wide WGSL" },
              { id: "edge" as const, icon: ImageIcon, label: "Edge Image", sub: "Live Worker" },
            ].map((item) => {
              const Icon = item.icon;
              const active = mode === item.id;
              return (
                <button
                  key={item.id}
                  type="button"
                  onClick={() => setMode(item.id)}
                  className={`flex cursor-pointer items-center gap-2.5 rounded-xl px-2.5 py-2.5 text-left transition ${
                    active
                      ? "border border-[var(--taro)]/50 bg-[var(--taro-soft)] text-[var(--ink)]"
                      : "border border-transparent text-[var(--ink-2)] hover:bg-[var(--surface-2)]/60"
                  }`}
                >
                  <Icon
                    className={`h-4 w-4 shrink-0 ${active ? "text-[var(--taro)]" : "text-[var(--ink-3)]"}`}
                  />
                  <div className="min-w-0">
                    <div className="truncate text-xs font-bold">{item.label}</div>
                    <div className="font-mono-code hidden truncate text-[10px] text-[var(--ink-3)] sm:block">
                      {item.sub}
                    </div>
                  </div>
                </button>
              );
            })}
          </div>
        </aside>

        {/* Center Interactive Chart Canvas */}
        <div className="min-w-0 p-4 sm:p-5">
          {mode === "wall" && (
            <div>
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="inline-flex rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/60 p-0.5">
                  {[
                    { id: "gzip" as const, label: "Gzip (CF 1 MiB Wall)" },
                    { id: "raw" as const, label: "Raw MiB" },
                    { id: "compile" as const, label: "V8 Compile (×)" },
                  ].map((m) => (
                    <button
                      key={m.id}
                      type="button"
                      onClick={() => setWallMetric(m.id)}
                      className={`cursor-pointer rounded-lg px-2.5 py-1 text-[11px] font-semibold transition ${
                        wallMetric === m.id
                          ? "bg-[var(--ink)] text-[var(--bg)] shadow-sm"
                          : "text-[var(--ink-2)] hover:text-[var(--ink)]"
                      }`}
                    >
                      {m.label}
                    </button>
                  ))}
                </div>

                <ChartLegend />
              </div>

              {wallMetric === "gzip" && (
                <div className="relative mt-4 pt-5">
                  {/* Glowing 1,024 KiB Free Tier Wall Reference Line */}
                  <div
                    className="pointer-events-none absolute top-0 bottom-5 z-10 border-l-2 border-dashed border-[#fb7185]/80"
                    style={{ left: "50%" }}
                  >
                    <span className="font-mono-code absolute -top-0.5 -translate-x-1/2 whitespace-nowrap rounded-full bg-[#f43f5e]/15 px-2 py-0.5 text-[10px] font-bold text-[#fb7185] ring-1 ring-[#fb7185]/40">
                      1,024 KiB Free Tier Wall
                    </span>
                  </div>

                  <div className="space-y-3">
                    {WALL_TARGETS.map((t) => (
                      <div key={t.id}>
                        <div className="mb-1 flex items-baseline justify-between gap-2 text-xs">
                          <span className="font-mono-code font-semibold text-[var(--ink)]">
                            {t.label}
                          </span>
                          <span className="font-mono-code text-[11px]">
                            <span className="text-[#fb7185]">{fmtSize(t.origGzKiB)}</span>
                            <span className="mx-1.5 text-[var(--ink-3)]">→</span>
                            <span
                              className={`font-bold ${
                                t.passesWall ? "text-[var(--matcha)]" : "text-[var(--taro)]"
                              }`}
                            >
                              {fmtSize(t.shakenGzKiB)}
                              {t.shakenGzNote ? ` ${t.shakenGzNote}` : " gz"}
                            </span>
                          </span>
                        </div>
                        <PairedBar
                          originalPct={logWallPct(t.origGzKiB)}
                          oursPct={logWallPct(t.shakenGzKiB)}
                          compact
                        />
                      </div>
                    ))}
                  </div>

                  {/* Log Axis Ticks */}
                  <div className="font-mono-code mt-2 flex justify-between text-[10px] text-[var(--ink-3)]">
                    <span>32 KiB</span>
                    <span>128 KiB</span>
                    <span>512 KiB</span>
                    <span className="font-bold text-[#fb7185]">1 MiB</span>
                    <span>4 MiB</span>
                    <span>16 MiB</span>
                    <span>32 MiB</span>
                  </div>
                </div>
              )}

              {wallMetric === "raw" && (
                <div className="mt-4 space-y-3">
                  {WALL_TARGETS.map((t) => {
                    const maxKiB = 65536;
                    return (
                      <div key={t.id}>
                        <div className="mb-1 flex items-baseline justify-between gap-2 text-xs">
                          <span className="font-mono-code font-semibold text-[var(--ink)]">
                            {t.label}
                          </span>
                          <span className="font-mono-code text-[11px]">
                            <span className="text-[#fb7185]">{fmtSize(t.origRawKiB)}</span>
                            <span className="mx-1.5 text-[var(--ink-3)]">→</span>
                            <span className="font-bold text-[var(--matcha)]">
                              {fmtSize(t.shakenRawKiB)}
                            </span>
                          </span>
                        </div>
                        <PairedBar
                          originalPct={(t.origRawKiB / maxKiB) * 100}
                          oursPct={(t.shakenRawKiB / maxKiB) * 100}
                          compact
                        />
                      </div>
                    );
                  })}
                  <div className="font-mono-code flex justify-between pt-1 text-[10px] text-[var(--ink-3)]">
                    <span>0 MiB</span>
                    <span>16 MiB</span>
                    <span>32 MiB</span>
                    <span>48 MiB</span>
                    <span>64 MiB</span>
                  </div>
                </div>
              )}

              {wallMetric === "compile" && (
                <div className="mt-4 space-y-3">
                  {COMPILE_TARGETS.map((t) => (
                    <div key={t.id}>
                      <div className="mb-1 flex items-baseline justify-between gap-2 text-xs">
                        <span className="font-mono-code font-semibold text-[var(--ink)]">
                          {t.label}
                        </span>
                        <span className="font-mono-code text-[11px]">
                          <span className="text-[#fb7185]">{t.origMs.toFixed(1)} ms</span>
                          <span className="mx-1.5 text-[var(--ink-3)]">→</span>
                          <span className="font-bold text-[var(--matcha)]">
                            {t.shakenMs.toFixed(2)} ms
                          </span>
                          <span className="ml-2 rounded-full bg-[var(--butter-soft)] px-1.5 py-0.5 text-[10px] font-extrabold text-[var(--butter)]">
                            {t.speedup.toFixed(1)}×
                          </span>
                        </span>
                      </div>
                      <PairedBar
                        originalPct={100}
                        oursPct={Math.max(2, (t.shakenMs / t.origMs) * 100)}
                        compact
                      />
                    </div>
                  ))}
                  <div className="font-mono-code flex justify-between pt-1 text-[10px] text-[var(--ink-3)]">
                    <span>0% (Faster)</span>
                    <span>25%</span>
                    <span>50%</span>
                    <span>75%</span>
                    <span>100% Original</span>
                  </div>
                </div>
              )}
            </div>
          )}

          {mode === "gpu" && (
            <div className="space-y-4">
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="flex flex-wrap gap-1.5">
                  {GPU_KERNELS.map((k) => (
                    <button
                      key={k.id}
                      type="button"
                      onClick={() => setGpuId(k.id)}
                      className={`font-mono-code cursor-pointer rounded-lg px-2.5 py-1 text-[11px] font-semibold transition ${
                        gpuId === k.id
                          ? "bg-[var(--taro)] text-[#101018]"
                          : "border border-[var(--line)] bg-[var(--surface-2)]/60 text-[var(--ink-2)] hover:text-[var(--ink)]"
                      }`}
                    >
                      {k.name} · {k.wgslBytes} B
                    </button>
                  ))}
                </div>
                <span className="font-mono-code text-[11px] font-semibold text-[var(--matcha)]">
                  {kernel.laneType}
                </span>
              </div>

              {/* 64-Lane Parallel WebGPU Grid vs 1-Lane CPU */}
              <div className="rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/45 p-3.5">
                <div className="font-mono-code mb-2 flex items-center justify-between text-[11px]">
                  <span className="font-bold text-[var(--taro)]">
                    WebGPU · 64 Parallel Lanes (1 Wave)
                  </span>
                  <span className="text-[var(--matcha)]">64× dispatch</span>
                </div>
                <div className="grid grid-cols-16 gap-1">
                  {LANE_INDICES.map((i) => (
                    <span
                      key={i}
                      className="gpu-lane-cell h-3.5 rounded-[4px]"
                      style={{
                        backgroundColor: kernel.accent,
                        animationDelay: `${(i % 16) * 65}ms`,
                      }}
                    />
                  ))}
                </div>

                <div className="font-mono-code mt-3.5 mb-1.5 flex items-center justify-between text-[11px]">
                  <span className="text-[var(--ink-3)]">CPU Scalar Loop · 1 Lane</span>
                  <span className="text-[var(--ink-3)]">64 sequential cycles</span>
                </div>
                <div className="relative h-3.5 w-full overflow-hidden rounded-md bg-[var(--surface-2)]">
                  <span className="cpu-lane-sweep absolute inset-y-0 left-0 w-[6.25%] rounded-md bg-[#fb7185]" />
                </div>
              </div>

              {/* 3-Tier Adaptive Fallback Gauge */}
              <div className="grid grid-cols-3 gap-2">
                {[
                  {
                    tier: "Tier 1",
                    label: "WebGPU",
                    meta: `${kernel.wgslBytes} B WGSL`,
                    active: true,
                  },
                  { tier: "Tier 2", label: "Shaken Wasm", meta: "CPU SIMD", active: false },
                  { tier: "Tier 3", label: "Zero-Wasm CSP", meta: "Pure JS", active: false },
                ].map((t) => (
                  <div
                    key={t.tier}
                    className={`rounded-xl border px-3 py-2 ${
                      t.active
                        ? "border-[var(--taro)]/50 bg-[var(--taro-soft)]"
                        : "border-[var(--line)] bg-[var(--surface-2)]/40"
                    }`}
                  >
                    <div className="font-mono-code text-[10px] font-bold uppercase text-[var(--ink-3)]">
                      {t.tier}
                    </div>
                    <div className="text-xs font-extrabold text-[var(--ink)]">{t.label}</div>
                    <div className="font-mono-code text-[10px] text-[var(--ink-2)]">{t.meta}</div>
                  </div>
                ))}
              </div>
            </div>
          )}

          {mode === "edge" && (
            <div className="grid grid-cols-1 items-center gap-4 sm:grid-cols-[230px_minmax(0,1fr)]">
              <div className="space-y-2">
                {/* Instant 0ms ThumbHash Blur-Up Backdrop + Seamless Live Edge Image Crossfade */}
                <div
                  className="relative aspect-[4/3] w-full overflow-hidden rounded-xl border border-[var(--line)]"
                  style={{
                    backgroundImage: `url("${DEMO_THUMBHASH_DATA_URL}")`,
                    backgroundSize: "cover",
                    backgroundPosition: "center",
                  }}
                >
                  {edgeReq.url !== null && (
                    <img
                      ref={edgeImgRef}
                      key={edgeReq.url}
                      src={edgeReq.url}
                      alt=""
                      onLoad={() => setEdgeLoaded(true)}
                      onError={() => {
                        setEdgeLoaded(false);
                        setEdgeFallbackStep((prev) => prev + 1);
                      }}
                      style={{ opacity: edgeLoaded ? edgeOpacity / 100 : 0 }}
                      className="h-full w-full object-cover transition-opacity duration-150"
                    />
                  )}

                  <span className="font-mono-code pointer-events-none absolute right-2 bottom-2 left-2 truncate rounded-lg bg-black/65 px-2 py-1 text-[10px] font-semibold text-white backdrop-blur-sm">
                    {edgeLoaded
                      ? edgeOpacity === 0
                        ? "Pure ThumbHash (0ms blur-up)"
                        : edgeOpacity < 100
                          ? `ThumbHash ↔ Edge ${edgeReq.format.toUpperCase()} (${edgeOpacity}%)`
                          : `TH Blur-Up → Live Edge ${edgeReq.format.toUpperCase()} ${edgeReq.width}w`
                      : `TH Blur-Up → ${edgeReq.url ? `Fetching ${edgeReq.format.toUpperCase()}…` : "0ms Placeholder"}`}
                  </span>
                </div>

                <div className="flex items-center gap-2 rounded-lg border border-[var(--line)] bg-[var(--surface-2)]/60 px-2 py-1">
                  <span className="font-mono-code text-[9px] font-bold text-[var(--taro)]">TH</span>
                  <input
                    type="range"
                    min={0}
                    max={100}
                    value={edgeOpacity}
                    onChange={(e) => setEdgeOpacity(Number(e.target.value))}
                    aria-label="Blend between ThumbHash and edge image"
                    data-testid="edge-opacity-slider"
                    className="h-1.5 flex-1 cursor-pointer accent-[var(--taro)]"
                  />
                  <span className="font-mono-code w-8 text-right text-[9px] font-bold text-[var(--matcha)]">
                    {edgeOpacity}%
                  </span>
                </div>

                <div className="flex gap-1">
                  {(["webp", "avif", "jpeg"] as const).map((f) => (
                    <button
                      key={f}
                      type="button"
                      onClick={() => setEdgeFormat(f)}
                      className={`font-mono-code flex-1 cursor-pointer rounded-md py-1 text-[10px] font-bold uppercase transition ${
                        edgeFormat === f
                          ? "bg-[var(--taro)] text-[#101018]"
                          : "border border-[var(--line)] bg-[var(--surface-2)] text-[var(--ink-2)] hover:text-[var(--ink)]"
                      }`}
                    >
                      {f}
                    </button>
                  ))}
                </div>
                <div className="flex gap-1">
                  {([480, 640, 800] as const).map((w) => (
                    <button
                      key={w}
                      type="button"
                      onClick={() => setEdgeWidth(w)}
                      className={`font-mono-code flex-1 cursor-pointer rounded-md py-1 text-[10px] font-bold transition ${
                        edgeWidth === w
                          ? "bg-[var(--matcha)] text-[#0c1410]"
                          : "border border-[var(--line)] bg-[var(--surface-2)] text-[var(--ink-2)] hover:text-[var(--ink)]"
                      }`}
                    >
                      {w}w
                    </button>
                  ))}
                </div>
              </div>

              {/* Paired Double-Bar Latency Comparison */}
              <div className="space-y-3.5 rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/40 p-4">
                <div className="flex flex-wrap items-center justify-between gap-2">
                  <span className="font-mono-code text-[10px] font-bold uppercase tracking-wider text-[var(--ink-2)]">
                    Live Worker Latency
                  </span>
                  <ChartLegend />
                </div>
                {EDGE_LATENCY.map((row) => (
                  <div key={row.label}>
                    <div className="mb-1 flex items-baseline justify-between text-xs">
                      <span className="font-bold text-[var(--ink)]">{row.label}</span>
                      <span className="font-mono-code text-[11px]">
                        <span className="text-[#fb7185]">{row.beforeMs} ms</span>
                        <span className="mx-1 text-[var(--ink-3)]">→</span>
                        <span className="font-bold text-[var(--matcha)]">{row.afterMs} ms</span>
                        <span className="ml-1.5 font-bold text-[var(--butter)]">{row.speedup}</span>
                      </span>
                    </div>
                    <PairedBar
                      originalPct={100}
                      oursPct={(row.afterMs / row.beforeMs) * 100}
                      compact
                    />
                  </div>
                ))}
              </div>
            </div>
          )}
        </div>

        {/* Right Big-KPI Inspector */}
        <aside className="border-t border-[var(--line)] p-4 lg:border-t-0 lg:border-l">
          <div className="grid grid-cols-2 gap-3 lg:grid-cols-1">
            {kpis.map((item) => (
              <div
                key={item.label}
                className="rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/40 px-3.5 py-2.5"
              >
                <div className={`font-mono-code text-xl font-black tracking-tight ${item.tone}`}>
                  {item.value}
                </div>
                <div className="mt-0.5 text-[11px] font-medium text-[var(--ink-3)]">
                  {item.label}
                </div>
              </div>
            ))}
          </div>
        </aside>
      </div>
    </div>
  );
}
