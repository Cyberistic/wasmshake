import { ArrowRight, CheckCircle2, Cpu, Layers, Shield, Zap } from "lucide-react";
import { useState } from "react";
import { GPU_KERNELS, RAM_COMPACTION } from "../data/gpuKernels";
import { ChartLegend, PairedBar } from "./PairedBar";

function fmtRam(kib: number): string {
  return kib >= 1024 ? `${(kib / 1024).toFixed(kib >= 10240 ? 0 : 1)} MiB` : `${kib} KiB`;
}

export function GpuLifterSection({ onOpenWriteup }: { readonly onOpenWriteup: () => void }) {
  const [selectedId, setSelectedId] = useState<"simd_saxpy" | "nn_relu_scale" | "rgba_grayscale">(
    "simd_saxpy",
  );
  const activeKernel = GPU_KERNELS.find((k) => k.id === selectedId) ?? GPU_KERNELS[0]!;

  return (
    <section id="gpu-lifter" className="border-y border-[var(--line)] bg-[var(--surface)]/45 py-20">
      <div className="mx-auto max-w-[1120px] px-5 sm:px-8">
        <div className="flex flex-wrap items-end justify-between gap-4">
          <div>
            <h2 className="text-3xl font-black tracking-tight text-[var(--ink)] sm:text-5xl">
              Wasm SIMD →{" "}
              <span className="font-editorial italic font-normal text-[var(--taro)]">
                WebGPU Compute.
              </span>
            </h2>
          </div>

          <button
            type="button"
            onClick={onOpenWriteup}
            className="inline-flex cursor-pointer items-center gap-1.5 rounded-xl border border-[var(--line-strong)] bg-[var(--surface)] px-3.5 py-2 text-xs font-bold text-[var(--ink)] transition hover:border-[var(--taro)] hover:text-[var(--taro)]"
          >
            <span>Architecture Notes</span>
            <ArrowRight className="h-3.5 w-3.5" />
          </button>
        </div>

        {/* Visual 3-Stage Pipeline Flow */}
        <div className="mt-8 grid grid-cols-1 items-center gap-3 md:grid-cols-[minmax(0,1fr)_auto_minmax(0,1fr)_auto_minmax(0,1fr)]">
          <div className="craft-card flex items-center gap-3.5 rounded-2xl p-4">
            <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-[var(--surface-2)] text-[var(--ink)]">
              <Layers className="h-5 w-5" />
            </span>
            <div>
              <div className="text-sm font-extrabold text-[var(--ink)]">Raw .wasm v128</div>
              <div className="font-mono-code text-[11px] text-[var(--ink-3)]">0 source required</div>
            </div>
          </div>

          <ArrowRight className="mx-auto hidden h-5 w-5 text-[var(--ink-3)] md:block" />

          <div className="craft-card flex items-center gap-3.5 rounded-2xl border-[var(--taro)]/35 p-4">
            <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-[var(--taro-soft)] text-[var(--taro)]">
              <Cpu className="h-5 w-5" />
            </span>
            <div>
              <div className="text-sm font-extrabold text-[var(--ink)]">SIMD Loop Lifter</div>
              <div className="font-mono-code text-[11px] text-[var(--taro)]">
                Affine IV · Race-Free u32
              </div>
            </div>
          </div>

          <ArrowRight className="mx-auto hidden h-5 w-5 text-[var(--ink-3)] md:block" />

          <div className="craft-card flex items-center gap-3.5 rounded-2xl border-[var(--matcha)]/35 p-4">
            <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-xl bg-[var(--matcha-soft)] text-[var(--matcha)]">
              <Zap className="h-5 w-5" />
            </span>
            <div>
              <div className="text-sm font-extrabold text-[var(--ink)]">64-Lane WGSL</div>
              <div className="font-mono-code text-[11px] text-[var(--matcha)]">
                546–1,210 B · 64/64 Exact
              </div>
            </div>
          </div>
        </div>

        {/* Side-by-Side Visual Charts */}
        <div className="mt-6 grid grid-cols-1 gap-5 lg:grid-cols-2">
          {/* Chart 1: Lifted WGSL Kernel Footprint & Lane Geometry */}
          <div className="craft-card rounded-2xl p-5">
            <div className="flex items-center justify-between gap-2">
              <h3 className="text-sm font-extrabold text-[var(--ink)]">Lifted WGSL Kernel Size</h3>
              <span className="font-mono-code inline-flex items-center gap-1 text-[11px] font-semibold text-[var(--matcha)]">
                <CheckCircle2 className="h-3.5 w-3.5" />
                {activeKernel.parity}
              </span>
            </div>

            <div className="mt-4 space-y-3.5">
              {GPU_KERNELS.map((k) => {
                const active = k.id === selectedId;
                const pct = (k.wgslBytes / 1400) * 100;
                return (
                  <button
                    key={k.id}
                    type="button"
                    onClick={() => setSelectedId(k.id)}
                    className={`block w-full cursor-pointer rounded-xl p-2.5 text-left transition ${
                      active ? "bg-[var(--surface-2)]/85 ring-1 ring-[var(--taro)]/45" : "hover:bg-[var(--surface-2)]/40"
                    }`}
                  >
                    <div className="mb-1.5 flex items-baseline justify-between gap-2">
                      <span className="font-mono-code text-xs font-bold text-[var(--ink)]">
                        {k.name}
                      </span>
                      <span className="font-mono-code text-xs">
                        <span className="text-[var(--ink-3)]">{k.laneType}</span>
                        <span className="ml-2 font-extrabold text-[var(--ink)]">
                          {k.wgslBytes} B
                        </span>
                      </span>
                    </div>
                    <div className="h-3 w-full overflow-hidden rounded-full bg-[var(--surface-2)]">
                      <div
                        className="h-full rounded-full transition-all duration-500"
                        style={{ width: `${pct}%`, backgroundColor: k.accent }}
                      />
                    </div>
                  </button>
                );
              })}
            </div>

            {/* Active Kernel Mini-Wave Visual */}
            <div className="mt-4 flex items-center justify-between gap-3 rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/45 px-3.5 py-2.5">
              <div className="font-mono-code text-[11px] font-semibold text-[var(--ink-2)]">
                {activeKernel.stride}
              </div>
              <div className="flex flex-1 gap-1">
                {Array.from({ length: 16 }, (_, idx) => (
                  <span
                    key={idx}
                    className="gpu-lane-cell h-2.5 flex-1 rounded-xs"
                    style={{
                      backgroundColor: activeKernel.accent,
                      animationDelay: `${idx * 70}ms`,
                    }}
                  />
                ))}
              </div>
              <div className="font-mono-code text-[11px] font-bold text-[var(--taro)]">64×</div>
            </div>
          </div>

          {/* Chart 2: Linear-Memory RAM Compaction */}
          <div className="craft-card flex flex-col justify-between rounded-2xl p-5">
            <div>
              <div className="flex flex-wrap items-center justify-between gap-2">
                <h3 className="text-sm font-extrabold text-[var(--ink)]">
                  Linear-Memory RAM Compaction
                </h3>
                <ChartLegend />
              </div>

              <div className="mt-5 space-y-5">
                {RAM_COMPACTION.map((row) => {
                  const afterPct = Math.max(1.8, (row.afterKiB / row.origKiB) * 100);
                  return (
                    <div key={row.id}>
                      <div className="mb-1.5 flex items-baseline justify-between gap-2">
                        <span className="text-xs font-bold text-[var(--ink)]">{row.name}</span>
                        <span className="font-mono-code text-xs">
                          <span className="text-[#fb7185]">{fmtRam(row.origKiB)}</span>
                          <span className="mx-1 text-[var(--ink-3)]">→</span>
                          <span className="font-bold text-[var(--matcha)]">
                            {fmtRam(row.afterKiB)}
                          </span>
                          <span className="ml-2 rounded-full bg-[var(--matcha-soft)] px-1.5 py-0.5 text-[10px] font-extrabold text-[var(--matcha)]">
                            -{row.savedPct.toFixed(1)}%
                          </span>
                        </span>
                      </div>
                      <PairedBar originalPct={100} oursPct={afterPct} />
                    </div>
                  );
                })}
              </div>
            </div>

            {/* Compact 3-Tier Adaptive Ladder */}
            <div className="mt-6 grid grid-cols-3 gap-2 border-t border-[var(--line)] pt-4">
              {[
                { icon: Zap, label: "WebGPU", sub: "Tier 1", tone: "text-[var(--taro)]" },
                { icon: Cpu, label: "Shaken Wasm", sub: "Tier 2", tone: "text-[var(--matcha)]" },
                { icon: Shield, label: "Pure JS-CSP", sub: "Tier 3", tone: "text-[var(--butter)]" },
              ].map((t) => {
                const Icon = t.icon;
                return (
                  <div
                    key={t.label}
                    className="flex items-center gap-2 rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/40 px-2.5 py-2"
                  >
                    <Icon className={`h-3.5 w-3.5 shrink-0 ${t.tone}`} />
                    <div className="min-w-0">
                      <div className="truncate text-[11px] font-bold text-[var(--ink)]">
                        {t.label}
                      </div>
                      <div className="font-mono-code text-[10px] text-[var(--ink-3)]">{t.sub}</div>
                    </div>
                  </div>
                );
              })}
            </div>
          </div>
        </div>
      </div>
    </section>
  );
}
