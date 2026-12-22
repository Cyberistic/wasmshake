import { CheckCircle2, Cpu, ShieldAlert, Zap } from "lucide-react";
import { useState } from "react";
import { GPU_KERNELS } from "../data/gpuKernels";

export function GpuLifterSection({ onOpenWriteup }: { readonly onOpenWriteup: () => void }) {
  const [selectedId, setSelectedId] = useState<"simd_saxpy" | "nn_relu_scale" | "rgba_grayscale">(
    "simd_saxpy",
  );
  const [rightView, setRightView] = useState<"wgsl" | "ts">("wgsl");
  const kernel = GPU_KERNELS.find((k) => k.id === selectedId) ?? GPU_KERNELS[0]!;

  return (
    <section id="gpu-lifter" className="mx-auto max-w-[1160px] px-5 py-20 sm:px-8">
      <div className="flex flex-wrap items-end justify-between gap-6">
        <div className="max-w-2xl">
          <div className="font-mono-code inline-flex items-center gap-2 rounded-full border border-violet-500/30 bg-violet-500/10 px-3 py-1 text-xs font-semibold text-[var(--taro)]">
            <Cpu className="h-3.5 w-3.5" />
            wasmshake gpu-lift + wasmshake tier
          </div>
          <h2 className="mt-4 text-3xl font-black tracking-tight text-[var(--ink)] sm:text-5xl">
            Lift raw Wasm SIMD loops straight to{" "}
            <span className="font-editorial italic font-normal text-[var(--taro)]">WebGPU WGSL.</span>
          </h2>
          <p className="mt-3 text-base leading-relaxed text-[var(--ink-2)]">
            No source code. No hand-ported shaders that drift from CPU rounding.{" "}
            <code className="font-mono-code text-sm text-[var(--ink)]">gpu_lift.odin</code> recovers
            affine induction variables, maps <code className="font-mono-code text-sm">v128 f32x4</code>{" "}
            to <code className="font-mono-code text-sm">array&lt;vec4&lt;f32&gt;&gt;</code>, and
            coalesces byte-level RGBA kernels into race-free{" "}
            <code className="font-mono-code text-sm">array&lt;u32&gt;</code> — with automatic 3-tier
            fallback.
          </p>
        </div>

        <button
          type="button"
          onClick={onOpenWriteup}
          className="cursor-pointer rounded-xl border border-[var(--line-strong)] bg-[var(--surface)] px-4 py-2.5 text-sm font-semibold text-[var(--ink)] transition hover:border-[var(--taro)] hover:text-[var(--taro)]"
        >
          Read GPU Lifter Deep-Dive →
        </button>
      </div>

      {/* Kernel Picker + Code Diff */}
      <div className="craft-card mt-8 overflow-hidden rounded-2xl">
        <div className="flex flex-wrap items-center justify-between gap-3 border-b border-[var(--line)] bg-[var(--surface-2)]/50 px-4 py-3">
          <div className="flex flex-wrap gap-2">
            {GPU_KERNELS.map((k) => (
              <button
                key={k.id}
                type="button"
                onClick={() => setSelectedId(k.id)}
                className={`cursor-pointer rounded-xl px-3.5 py-1.5 text-xs font-semibold transition ${
                  selectedId === k.id
                    ? "bg-[var(--taro)] text-[#101018]"
                    : "border border-[var(--line)] bg-[var(--surface)] text-[var(--ink-2)] hover:text-[var(--ink)]"
                }`}
              >
                <span className="font-mono-code">{k.name}</span>
                <span className="ml-2 opacity-75">· {k.wgslBytes} B</span>
              </button>
            ))}
          </div>

          <div className="inline-flex rounded-lg border border-[var(--line)] bg-[var(--surface)] p-0.5 text-xs">
            <button
              type="button"
              onClick={() => setRightView("wgsl")}
              className={`font-mono-code cursor-pointer rounded-md px-2.5 py-1 font-semibold ${
                rightView === "wgsl" ? "bg-[var(--taro-soft)] text-[var(--taro)]" : "text-[var(--ink-3)]"
              }`}
            >
              shader.wgsl
            </button>
            <button
              type="button"
              onClick={() => setRightView("ts")}
              className={`font-mono-code cursor-pointer rounded-md px-2.5 py-1 font-semibold ${
                rightView === "ts" ? "bg-[var(--taro-soft)] text-[var(--taro)]" : "text-[var(--ink-3)]"
              }`}
            >
              launcher.ts
            </button>
          </div>
        </div>

        <div className="grid grid-cols-1 lg:grid-cols-2">
          <div className="border-b border-[var(--line)] bg-[#0c0e17] p-5 text-[#d7d5e8] lg:border-r lg:border-b-0">
            <div className="font-mono-code mb-2 flex items-center justify-between text-[11px] text-white/50">
              <span>RAW WEBASSEMBLY LOOP ({kernel.category})</span>
              <span>{kernel.stride}</span>
            </div>
            <pre className="font-mono-code overflow-x-auto text-[12px] leading-relaxed">
              <code>{kernel.wat}</code>
            </pre>
          </div>

          <div className="bg-[#0f101d] p-5 text-[#ece7ff]">
            <div className="font-mono-code mb-2 flex items-center justify-between text-[11px] text-violet-300">
              <span>{rightView === "wgsl" ? "LIFTED WEBGPU COMPUTE SHADER" : "STRICT TYPESCRIPT ADAPTIVE LAUNCHER"}</span>
              <span className="text-emerald-300">{kernel.parity}</span>
            </div>
            <pre className="font-mono-code overflow-x-auto text-[12px] leading-relaxed">
              <code>{rightView === "wgsl" ? kernel.wgsl : kernel.tsLauncher}</code>
            </pre>
          </div>
        </div>
      </div>

      {/* 3-Tier Adaptive Ladder + Fail-Closed Guarantee */}
      <div className="mt-6 grid grid-cols-1 gap-4 md:grid-cols-3">
        <div className="craft-card rounded-2xl p-5">
          <div className="flex items-center justify-between">
            <span className="font-mono-code rounded-md bg-[var(--taro-soft)] px-2 py-0.5 text-xs font-bold text-[var(--taro)]">
              TIER 1 · WEBGPU
            </span>
            <Zap className="h-4 w-4 text-[var(--taro)]" />
          </div>
          <h3 className="mt-3 text-base font-bold text-[var(--ink)]">Lifted WGSL Compute</h3>
          <p className="mt-1.5 text-sm leading-relaxed text-[var(--ink-2)]">
            Automatically selected when <code className="font-mono-code text-xs">navigator.gpu</code>{" "}
            is present. Packs scalar args into 16-byte aligned uniforms and dispatches{" "}
            <code className="font-mono-code text-xs">ceil(len / div / 64)</code> workgroups.
          </p>
        </div>

        <div className="craft-card rounded-2xl p-5">
          <div className="flex items-center justify-between">
            <span className="font-mono-code rounded-md bg-[var(--matcha-soft)] px-2 py-0.5 text-xs font-bold text-[var(--matcha)]">
              TIER 2 · SHAKEN WASM
            </span>
            <CheckCircle2 className="h-4 w-4 text-[var(--matcha)]" />
          </div>
          <h3 className="mt-3 text-base font-bold text-[var(--ink)]">Superoptimized CPU Wasm</h3>
          <p className="mt-1.5 text-sm leading-relaxed text-[var(--ink-2)]">
            Headless CI, older browsers, or virtualized GPUs fall back seamlessly to the shaken,
            defragmented <code className="font-mono-code text-xs">.wasm</code> binary with 100%
            bit-identical IEEE-754 output.
          </p>
        </div>

        <div className="craft-card rounded-2xl p-5">
          <div className="flex items-center justify-between">
            <span className="font-mono-code rounded-md bg-[var(--butter-soft)] px-2 py-0.5 text-xs font-bold text-[var(--butter)]">
              TIER 3 · ZERO-WASM CSP
            </span>
            <ShieldAlert className="h-4 w-4 text-[var(--butter)]" />
          </div>
          <h3 className="mt-3 text-base font-bold text-[var(--ink)]">
            Synchronous Pure JS (<code className="font-mono-code text-xs">to-js</code>)
          </h3>
          <p className="mt-1.5 text-sm leading-relaxed text-[var(--ink-2)]">
            Even with <code className="font-mono-code text-xs">WebAssembly = undefined</code> under
            strict enterprise CSP, <code className="font-mono-code text-xs">app.csp.mjs</code> runs
            synchronously with tight <code className="font-mono-code text-xs">4 KB</code> buffers.
          </p>
        </div>
      </div>
    </section>
  );
}
