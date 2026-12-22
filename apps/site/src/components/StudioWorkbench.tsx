import { Check, Copy, Cpu, Flame, Image as ImageIcon, Layers, ShieldCheck, Sparkles } from "lucide-react";
import { useState } from "react";
import { GPU_KERNELS } from "../data/gpuKernels";

type StudioTabId = "gpu" | "biome" | "onnx" | "ffmpeg" | "edge-image";

const EDGE_WORKER = "https://wasmshake-edge-image-transform.cyb3ristic.workers.dev";
const DEMO_IMG_RAW =
  "https://raw.githubusercontent.com/Cyberistic/wasmshake/main/examples/masonry-start/public/gallery/04-shiba-vending.jpg";

interface ShakeStage {
  readonly id: string;
  readonly label: string;
  readonly flag: string;
  readonly biomeKb: number;
  readonly onnxKb: number;
  readonly ffmpegKb: number;
}

const SHAKE_STAGES: readonly ShakeStage[] = [
  { id: "orig", label: "Original Binary", flag: "(unmodified npm .wasm)", biomeKb: 64989.1, onnxKb: 14500, ffmpegKb: 31375 },
  { id: "static", label: "Static + ICF + Superopt", flag: "--opt --superopt --icf=safe --strip-custom", biomeKb: 54611.3, onnxKb: 4188, ffmpegKb: 3180 },
  { id: "split", label: "Lazy Multi-Split Primary", flag: "--profile=trace.json --on-cold=split --gc-data-profile", biomeKb: 1978.9, onnxKb: 3020, ffmpegKb: 1640 },
  { id: "final", label: "Full PGO / Preinit + Superopt", flag: "--profile=trace.json --on-cold=trap --gc-data-profile --opt --superopt", biomeKb: 1325.1, onnxKb: 166.2, ffmpegKb: 996.5 },
];

export function StudioWorkbench() {
  const [activeTab, setActiveTab] = useState<StudioTabId>("gpu");
  const [gpuId, setGpuId] = useState<"simd_saxpy" | "nn_relu_scale" | "rgba_grayscale">("simd_saxpy");
  const [stageIdx, setStageIdx] = useState(3);
  const [edgeFormat, setEdgeFormat] = useState<"webp" | "avif" | "jpeg">("webp");
  const [edgeWidth, setEdgeWidth] = useState<480 | 640 | 800>(640);
  const [copiedCmd, setCopiedCmd] = useState(false);

  const kernel = GPU_KERNELS.find((k) => k.id === gpuId) ?? GPU_KERNELS[0]!;
  const stage = SHAKE_STAGES[stageIdx] ?? SHAKE_STAGES[3]!;

  const activeCli =
    activeTab === "gpu"
      ? kernel.cli
      : activeTab === "biome"
        ? "wasmshake shake biome_wasm_bg.wasm --profile=ts_fmt.json --on-cold=trap --gc-data-profile --opt --superopt --reorder-funcs"
        : activeTab === "onnx"
          ? "wasmshake preinit ort.wasm --snapshot=ort.snap.bin && wasmshake shake ort.preinit.wasm --profile=infer.json --opt --superopt"
          : activeTab === "ffmpeg"
            ? "wasmshake shake ffmpeg-core.wasm --profile=webp.json --on-cold=trap --gc-data-profile --opt --superopt --reorder-funcs"
            : `${EDGE_WORKER}/image/${DEMO_IMG_RAW}?width=${edgeWidth}&format=${edgeFormat}&thumbhash=1`;

  const inspectorRows =
    activeTab === "gpu"
      ? [
          { k: "Lifted Export", v: kernel.name, tone: "text-[var(--taro)]" },
          { k: "WGSL Size", v: `${kernel.wgslBytes} B`, tone: "text-[var(--matcha)]" },
          { k: "Lane Stride", v: kernel.stride, tone: "" },
          { k: "Output Parity", v: kernel.parity, tone: "text-[var(--matcha)]" },
          { k: "Fallback Tiers", v: "WebGPU → Wasm → JS-CSP", tone: "" },
          { k: "Source Needed", v: "0 lines (raw .wasm)", tone: "text-[var(--butter)]" },
        ]
      : activeTab === "biome"
        ? [
            { k: "Original Raw", v: "63.47 MiB (17.5 MiB gz)", tone: "" },
            { k: "Current Stage", v: `${stage.biomeKb >= 1024 ? `${(stage.biomeKb / 1024).toFixed(2)} MiB` : `${stage.biomeKb.toFixed(1)} KiB`}`, tone: "text-[var(--matcha)]" },
            { k: "Final Gzip-9", v: "414.9 KiB (-97.7%)", tone: "text-[var(--taro)]" },
            { k: "Final Brotli-11", v: "301.4 KiB (-97.0%)", tone: "text-[var(--matcha)]" },
            { k: "V8 Compile", v: "46.2 → 1.49 ms (31.0×)", tone: "text-[var(--butter)]" },
            { k: "CF Free Tier", v: "UNLOCKED (+609 KiB)", tone: "text-[var(--matcha)]" },
          ]
        : activeTab === "onnx"
        ? [
            { k: "Original Raw", v: "14.16 MiB", tone: "" },
            { k: "Current Stage", v: `${stage.onnxKb >= 1024 ? `${(stage.onnxKb / 1024).toFixed(2)} MiB` : `${stage.onnxKb.toFixed(1)} KiB`}`, tone: "text-[var(--matcha)]" },
            { k: "Total Reduction", v: `-${((1 - stage.onnxKb / 14500) * 100).toFixed(2)}%`, tone: "text-[var(--taro)]" },
            { k: "Brotli-11 Final", v: "54.1 KiB", tone: "text-[var(--matcha)]" },
            { k: "Cold Startup", v: "161.2 ms → 12.4 ms", tone: "text-[var(--butter)]" },
            { k: "CF Free Tier", v: "PASS (< 1,024 KiB gz)", tone: "text-[var(--matcha)]" },
          ]
        : activeTab === "ffmpeg"
          ? [
              { k: "Original Raw", v: "30.64 MiB (9.75 MiB gz)", tone: "" },
              { k: "Current Stage", v: `${stage.ffmpegKb >= 1024 ? `${(stage.ffmpegKb / 1024).toFixed(2)} MiB` : `${stage.ffmpegKb.toFixed(1)} KiB`}`, tone: "text-[var(--matcha)]" },
              { k: "Final Gzip-9", v: "443.5 KiB (-95.56%)", tone: "text-[var(--taro)]" },
              { k: "Final Brotli-11", v: "369.6 KiB (-95.46%)", tone: "text-[var(--matcha)]" },
              { k: "Functions", v: "22,108 → 1,028", tone: "" },
              { k: "CF Free Tier", v: "PASS (43.3% of cap)", tone: "text-[var(--matcha)]" },
            ]
          : [
              { k: "Worker Bundle", v: "770.8 KiB / 1,024 KiB gz", tone: "text-[var(--matcha)]" },
              { k: "Odin DCT JPEG", v: "4.7 KiB gz · 0 imports", tone: "text-[var(--taro)]" },
              { k: "12 MP → 800w", v: "43.3 ms (+ThumbHash)", tone: "text-[var(--butter)]" },
              { k: "12-Img Batch", v: "110 ms (12/12 CF HIT)", tone: "text-[var(--matcha)]" },
              { k: "Peak Worker RAM", v: "76.8 MiB / 128 MiB", tone: "" },
              { k: "CF Trampolines", v: "+227 B gz · 0 compile()", tone: "" },
            ];

  return (
    <div id="studio" className="studio-window mx-auto mt-10 max-w-[1160px] overflow-hidden rounded-2xl text-left">
      {/* macOS Titlebar */}
      <div className="flex flex-wrap items-center justify-between gap-3 border-b border-[var(--line)] px-4 py-2.5">
        <div className="flex items-center gap-2">
          <span className="h-3 w-3 rounded-full bg-[#ff5f57]" />
          <span className="h-3 w-3 rounded-full bg-[#febc2e]" />
          <span className="h-3 w-3 rounded-full bg-[#28c840]" />
          <span className="font-mono-code ml-2 rounded-md border border-[var(--line)] bg-[var(--surface-2)]/70 px-2.5 py-0.5 text-[11px] font-medium text-[var(--ink-2)]">
            wasmshake studio · v0.10.0
          </span>
        </div>

        <div className="flex items-center gap-2 text-[11px] font-medium text-[var(--ink-2)]">
          <span className="inline-flex items-center gap-1 rounded-full border border-emerald-500/30 bg-emerald-500/10 px-2.5 py-0.5 text-emerald-400">
            <ShieldCheck className="h-3 w-3" />
            Lean 4 Verified · 11/11 Closed
          </span>
          <span className="hidden rounded-full border border-violet-400/30 bg-violet-500/10 px-2.5 py-0.5 text-violet-300 sm:inline-flex">
            Zero-Dep Pure Odin
          </span>
        </div>
      </div>

      {/* 3-Pane IDE Workbench Layout */}
      <div className="grid grid-cols-1 lg:grid-cols-[225px_minmax(0,1fr)_250px]">
        {/* Left Sidebar: Targets */}
        <aside className="border-b border-[var(--line)] p-3 lg:border-r lg:border-b-0">
          <div className="font-mono-code mb-2 px-2 text-[10px] font-semibold uppercase tracking-widest text-[var(--ink-3)]">
            Targets
          </div>
          <nav className="grid grid-cols-2 gap-1.5 lg:grid-cols-1">
            {[
              { id: "gpu" as const, icon: Cpu, label: "WebGPU Lifter", sub: "v128 → WGSL" },
              { id: "biome" as const, icon: Flame, label: "@biomejs/wasm", sub: "63.5M → 415K gz" },
              { id: "onnx" as const, icon: Sparkles, label: "onnxruntime-web", sub: "14.16M → 166K" },
              { id: "ffmpeg" as const, icon: Flame, label: "@ffmpeg/core", sub: "30.6M → 443K gz" },
              { id: "edge-image" as const, icon: ImageIcon, label: "Edge Image Live", sub: "770.8K CF Worker" },
            ].map((item) => {
              const Icon = item.icon;
              const active = activeTab === item.id;
              return (
                <button
                  key={item.id}
                  type="button"
                  onClick={() => setActiveTab(item.id)}
                  className={`flex cursor-pointer items-center gap-2.5 rounded-xl px-2.5 py-2 text-left transition ${
                    active
                      ? "border border-[var(--taro)]/45 bg-[var(--taro-soft)] text-[var(--ink)]"
                      : "border border-transparent text-[var(--ink-2)] hover:bg-[var(--surface-2)]/60"
                  }`}
                >
                  <Icon className={`h-4 w-4 shrink-0 ${active ? "text-[var(--taro)]" : "text-[var(--ink-3)]"}`} />
                  <div className="min-w-0">
                    <div className="truncate text-xs font-semibold">{item.label}</div>
                    <div className="font-mono-code truncate text-[10px] text-[var(--ink-3)]">{item.sub}</div>
                  </div>
                </button>
              );
            })}
          </nav>

          <div className="mt-4 hidden rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/50 p-2.5 lg:block">
            <div className="font-mono-code flex items-center gap-1.5 text-[10px] font-semibold text-[var(--ink-2)]">
              <Layers className="h-3.5 w-3.5 text-[var(--taro)]" />
              SELF-HOSTED ENGINE
            </div>
            <p className="mt-1 text-[11px] leading-relaxed text-[var(--ink-3)]">
              <code className="text-[var(--ink-2)]">wasmshake.wasm</code> shakes itself to{" "}
              <strong className="text-[var(--ink)]">50.2 KiB gz</strong> with byte-for-byte CLI parity.
            </p>
          </div>
        </aside>

        {/* Center Canvas */}
        <div className="min-w-0 p-4 sm:p-5">
          {activeTab === "gpu" && (
            <div>
              <div className="flex flex-wrap items-center justify-between gap-2">
                <div className="flex flex-wrap gap-1.5">
                  {GPU_KERNELS.map((k) => (
                    <button
                      key={k.id}
                      type="button"
                      onClick={() => setGpuId(k.id)}
                      className={`font-mono-code cursor-pointer rounded-lg px-2.5 py-1 text-xs font-medium transition ${
                        gpuId === k.id
                          ? "bg-[var(--taro)] text-[#101018] font-bold"
                          : "border border-[var(--line)] bg-[var(--surface-2)]/60 text-[var(--ink-2)] hover:text-[var(--ink)]"
                      }`}
                    >
                      {k.name}
                    </button>
                  ))}
                </div>
                <span className="font-mono-code text-[11px] text-[var(--matcha)]">
                  @compute @workgroup_size(64)
                </span>
              </div>

              <div className="mt-3 flex flex-wrap gap-1.5">
                {kernel.passes.map((p) => (
                  <span
                    key={p}
                    className="font-mono-code rounded-md border border-[var(--line)] bg-[var(--surface-2)]/60 px-2 py-0.5 text-[10px] text-[var(--ink-2)]"
                  >
                    ✓ {p}
                  </span>
                ))}
              </div>

              <div className="mt-3 grid grid-cols-1 gap-3 xl:grid-cols-2">
                <div className="overflow-hidden rounded-xl border border-[var(--line)] bg-[#0b0d15] text-[#d9d7e8]">
                  <div className="font-mono-code border-b border-white/10 px-3 py-1.5 text-[10px] uppercase tracking-wider text-white/50">
                    Input Raw Wasm Bytecode
                  </div>
                  <pre className="font-mono-code max-h-[250px] overflow-auto p-3 text-[11px] leading-relaxed">
                    <code>{kernel.wat}</code>
                  </pre>
                </div>
                <div className="overflow-hidden rounded-xl border border-violet-400/30 bg-[#0d0e1a] text-[#e7e2ff]">
                  <div className="font-mono-code flex items-center justify-between border-b border-violet-400/20 px-3 py-1.5 text-[10px] uppercase tracking-wider text-violet-300">
                    <span>Emitted WebGPU WGSL</span>
                    <span>{kernel.wgslBytes} B</span>
                  </div>
                  <pre className="font-mono-code max-h-[250px] overflow-auto p-3 text-[11px] leading-relaxed">
                    <code>{kernel.wgsl}</code>
                  </pre>
                </div>
              </div>
            </div>
          )}

          {(activeTab === "biome" || activeTab === "onnx" || activeTab === "ffmpeg") && (
            <div>
              <div className="flex flex-wrap items-center justify-between gap-2">
                <h3 className="text-sm font-bold text-[var(--ink)]">
                  Interactive Pipeline Scrub —{" "}
                  <span className="font-mono-code text-[var(--taro)]">
                    {activeTab === "biome"
                      ? "@biomejs/wasm-web (63.47 MiB)"
                      : activeTab === "onnx"
                        ? "onnxruntime-web (14.16 MiB)"
                        : "@ffmpeg/core (30.64 MiB)"}
                  </span>
                </h3>
                <span className="font-mono-code text-[11px] text-[var(--ink-3)]">
                  Click any stage to compare real measured sizes
                </span>
              </div>

              <div className="mt-3 grid grid-cols-2 gap-2 sm:grid-cols-4">
                {SHAKE_STAGES.map((st, idx) => (
                  <button
                    key={st.id}
                    type="button"
                    onClick={() => setStageIdx(idx)}
                    className={`cursor-pointer rounded-xl border p-2.5 text-left transition ${
                      stageIdx === idx
                        ? "border-[var(--taro)] bg-[var(--taro-soft)]"
                        : "border-[var(--line)] bg-[var(--surface-2)]/40 hover:border-[var(--line-strong)]"
                    }`}
                  >
                    <div className="font-mono-code text-[10px] text-[var(--ink-3)]">STAGE {idx}</div>
                    <div className="mt-0.5 text-xs font-bold text-[var(--ink)]">{st.label}</div>
                    <div className="font-mono-code mt-1 text-[11px] font-semibold text-[var(--matcha)]">
                      {(() => {
                        const kb =
                          activeTab === "biome"
                            ? st.biomeKb
                            : activeTab === "onnx"
                              ? st.onnxKb
                              : st.ffmpegKb;
                        return kb >= 1024 ? `${(kb / 1024).toFixed(2)} MiB` : `${kb.toFixed(1)} KiB`;
                      })()}
                    </div>
                  </button>
                ))}
              </div>

              {/* Animated Visual Bar Comparison */}
              <div className="mt-5 space-y-4 rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/40 p-4">
                <div>
                  <div className="font-mono-code mb-1.5 flex justify-between text-xs">
                    <span className="text-[var(--ink-2)]">Original npm .wasm</span>
                    <span className="font-semibold text-[var(--ink)]">
                      {activeTab === "biome"
                        ? "63.47 MiB (45,956 funcs)"
                        : activeTab === "onnx"
                          ? "14.16 MiB (17,733 funcs)"
                          : "30.64 MiB (22,108 funcs)"}
                    </span>
                  </div>
                  <div className="h-3.5 w-full overflow-hidden rounded-full bg-white/10">
                    <div className="h-full w-full rounded-full bg-gradient-to-r from-rose-400/70 to-amber-400/70" />
                  </div>
                </div>

                <div>
                  <div className="font-mono-code mb-1.5 flex justify-between text-xs">
                    <span className="text-[var(--taro)]">After {stage.label}</span>
                    <span className="font-bold text-[var(--matcha)]">
                      {(() => {
                        const orig =
                          activeTab === "biome" ? 64989.1 : activeTab === "onnx" ? 14500 : 31375;
                        const cur =
                          activeTab === "biome"
                            ? stage.biomeKb
                            : activeTab === "onnx"
                              ? stage.onnxKb
                              : stage.ffmpegKb;
                        const pct = ((1 - cur / orig) * 100).toFixed(2);
                        const label = cur >= 1024 ? `${(cur / 1024).toFixed(2)} MiB` : `${cur.toFixed(1)} KiB`;
                        return `${label} (-${pct}%)`;
                      })()}
                    </span>
                  </div>
                  <div className="h-3.5 w-full overflow-hidden rounded-full bg-white/10">
                    <div
                      className="h-full rounded-full bg-gradient-to-r from-violet-400 to-emerald-400 transition-all duration-500"
                      style={{
                        width: `${Math.max(
                          2.2,
                          ((activeTab === "biome"
                            ? stage.biomeKb
                            : activeTab === "onnx"
                              ? stage.onnxKb
                              : stage.ffmpegKb) /
                            (activeTab === "biome"
                              ? 64989.1
                              : activeTab === "onnx"
                                ? 14500
                                : 31375)) *
                            100,
                        )}%`,
                      }}
                    />
                  </div>
                </div>

                <div className="font-mono-code rounded-lg border border-[var(--line)] bg-[#0b0d15] px-3 py-2 text-[11px] text-emerald-300">
                  $ {stage.flag}
                </div>
              </div>
            </div>
          )}

          {activeTab === "edge-image" && (
            <div className="grid grid-cols-1 items-center gap-4 sm:grid-cols-[minmax(0,1fr)_220px]">
              <div className="overflow-hidden rounded-xl border border-[var(--line)] bg-[var(--surface-2)]">
                <img
                  src={`${EDGE_WORKER}/image/${DEMO_IMG_RAW}?width=${edgeWidth}&format=${edgeFormat}&quality=82&thumbhash=1`}
                  alt="Live Cloudflare Workers Edge Image Transform preview"
                  className="aspect-[4/3] w-full object-cover"
                />
              </div>
              <div className="space-y-3">
                <div className="font-mono-code text-[10px] font-semibold uppercase tracking-wider text-[var(--matcha)]">
                  ● LIVE CLOUDFLARE WORKER
                </div>
                <p className="text-xs leading-relaxed text-[var(--ink-2)]">
                  Decoded live on the edge via our <strong className="text-[var(--ink)]">4.7 KiB pure-Odin SIMD128 DCT</strong> JPEG decoder and cached immutably at Cloudflare&apos;s PoP.
                </p>
                <div className="space-y-2">
                  <div className="flex gap-1.5">
                    {(["webp", "avif", "jpeg"] as const).map((f) => (
                      <button
                        key={f}
                        type="button"
                        onClick={() => setEdgeFormat(f)}
                        className={`font-mono-code flex-1 cursor-pointer rounded-lg py-1 text-[11px] font-semibold uppercase ${
                          edgeFormat === f
                            ? "bg-[var(--taro)] text-[#101018]"
                            : "border border-[var(--line)] bg-[var(--surface-2)] text-[var(--ink-2)]"
                        }`}
                      >
                        {f}
                      </button>
                    ))}
                  </div>
                  <div className="flex gap-1.5">
                    {([480, 640, 800] as const).map((w) => (
                      <button
                        key={w}
                        type="button"
                        onClick={() => setEdgeWidth(w)}
                        className={`font-mono-code flex-1 cursor-pointer rounded-lg py-1 text-[11px] font-semibold ${
                          edgeWidth === w
                            ? "bg-[var(--matcha)] text-[#0c1410]"
                            : "border border-[var(--line)] bg-[var(--surface-2)] text-[var(--ink-2)]"
                        }`}
                      >
                        {w}w
                      </button>
                    ))}
                  </div>
                </div>
              </div>
            </div>
          )}

          {/* Bottom Command Strip */}
          <div className="mt-4 flex items-center justify-between gap-2 rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/60 px-3 py-2">
            <code className="font-mono-code truncate text-[11px] text-[var(--ink-2)]">{activeCli}</code>
            <button
              type="button"
              onClick={() => {
                navigator.clipboard?.writeText(activeCli);
                setCopiedCmd(true);
                setTimeout(() => setCopiedCmd(false), 1500);
              }}
              className="inline-flex shrink-0 cursor-pointer items-center gap-1 rounded-lg border border-[var(--line)] px-2 py-1 text-[11px] font-medium text-[var(--ink)] transition hover:bg-[var(--surface-2)]"
            >
              {copiedCmd ? <Check className="h-3 w-3 text-emerald-400" /> : <Copy className="h-3 w-3" />}
              <span>{copiedCmd ? "Copied" : "Copy"}</span>
            </button>
          </div>
        </div>

        {/* Right Inspector Panel */}
        <aside className="border-t border-[var(--line)] p-4 lg:border-t-0 lg:border-l">
          <div className="font-mono-code mb-3 text-[10px] font-semibold uppercase tracking-widest text-[var(--ink-3)]">
            Inspector
          </div>
          <dl className="space-y-2.5 text-xs">
            {inspectorRows.map((row) => (
              <div
                key={row.k}
                className="flex items-baseline justify-between gap-2 border-b border-[var(--line)] pb-2 last:border-b-0"
              >
                <dt className="text-[var(--ink-3)]">{row.k}</dt>
                <dd className={`font-mono-code text-right font-semibold ${row.tone || "text-[var(--ink)]"}`}>
                  {row.v}
                </dd>
              </div>
            ))}
          </dl>
        </aside>
      </div>
    </div>
  );
}
