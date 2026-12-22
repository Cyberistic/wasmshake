import { ArrowRight, CheckCircle2, Cloud, Cpu, FileCheck2, ShieldAlert, XCircle } from "lucide-react";

export function TypeSafetyEdgeStrip() {
  return (
    <section
      id="typesafety-edge"
      className="mx-auto max-w-[1120px] px-5 pt-2 pb-16 sm:px-8"
      aria-label="TypeScript Typesafety and Edge Runtime Compatibility"
    >
      <div className="grid grid-cols-1 gap-5 lg:grid-cols-2">
        {/* Left Card — Full TypeScript Typesafety From Raw .wasm */}
        <div className="craft-card flex flex-col justify-between rounded-2xl p-5 sm:p-6">
          <div>
            <div className="flex items-center justify-between gap-2">
              <span className="inline-flex items-center gap-2 text-sm font-extrabold text-[var(--ink)] sm:text-base">
                <FileCheck2 className="h-4 w-4 text-[var(--taro)]" />
                Full TypeScript Typesafety From Raw .wasm
              </span>
              <span className="font-mono-code rounded-full bg-[var(--taro-soft)] px-2.5 py-0.5 text-[10px] font-bold text-[var(--taro)]">
                STRICT .d.ts
              </span>
            </div>

            {/* Visual Diagram — Pure Pills, Zero Code Blocks */}
            <div className="mt-5 space-y-2.5">
              {/* Red Crossed-Out Pill -> TS2339 Compile Error */}
              <div className="flex flex-wrap items-center justify-between gap-2 rounded-xl border border-[#fb7185]/35 bg-[#f43f5e]/10 px-3.5 py-2.5">
                <span className="font-mono-code inline-flex items-center gap-2 text-xs font-bold text-[#fb7185] line-through decoration-[#f43f5e] decoration-2">
                  <XCircle className="h-4 w-4 shrink-0 no-underline" />
                  prunedExport()
                </span>
                <span className="inline-flex items-center gap-1.5 text-xs font-extrabold text-[#fb7185]">
                  <ArrowRight className="h-3.5 w-3.5 opacity-70" />
                  <ShieldAlert className="h-3.5 w-3.5 shrink-0" />
                  <span>TS2339 Compile Error</span>
                </span>
              </div>

              {/* Purple->Green Check Pill -> Typed .d.ts Generated */}
              <div
                className="flex flex-wrap items-center justify-between gap-2 rounded-xl border px-3.5 py-2.5"
                style={{
                  borderColor: "rgba(134, 239, 172, 0.4)",
                  background:
                    "linear-gradient(90deg, rgba(201, 167, 245, 0.14) 0%, rgba(134, 239, 172, 0.14) 100%)",
                }}
              >
                <span className="font-mono-code inline-flex items-center gap-2 text-xs font-bold text-[var(--ink)]">
                  <CheckCircle2 className="h-4 w-4 shrink-0 text-[var(--matcha)]" />
                  usedExport(ptr, len)
                </span>
                <span className="inline-flex items-center gap-1.5 text-xs font-extrabold text-[var(--matcha)]">
                  <ArrowRight className="h-3.5 w-3.5 opacity-70" />
                  <span>Typed .d.ts Generated</span>
                </span>
              </div>
            </div>
          </div>

          <p className="mt-4 text-xs font-medium text-[var(--ink-2)]">
            Strict .d.ts emitted directly from surviving Wasm exports — dead calls fail at
            typecheck.
          </p>
        </div>

        {/* Right Card — Cloudflare Workers & Rivet Actors Ready */}
        <div className="craft-card flex flex-col justify-between rounded-2xl p-5 sm:p-6">
          <div>
            <div className="flex items-center justify-between gap-2">
              <span className="inline-flex items-center gap-2 text-sm font-extrabold text-[var(--ink)] sm:text-base">
                <Cloud className="h-4 w-4 text-[var(--matcha)]" />
                Cloudflare Workers &amp; Rivet Actors Ready
              </span>
              <span className="font-mono-code rounded-full bg-[var(--matcha-soft)] px-2.5 py-0.5 text-[10px] font-bold text-[var(--matcha)]">
                EDGE ISOLATES
              </span>
            </div>

            {/* Visual Runtime Compatibility Pills */}
            <div className="mt-5 space-y-2.5">
              <div className="flex items-center justify-between gap-3 rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/55 px-3.5 py-2.5">
                <span className="inline-flex shrink-0 items-center gap-2 text-xs font-extrabold text-[var(--ink)]">
                  <span
                    className="h-2.5 w-2.5 rounded-full"
                    style={{ background: "linear-gradient(90deg, #c9a7f5, #86efac)" }}
                  />
                  Cloudflare Workers
                </span>
                <span className="font-mono-code truncate text-[11px] font-semibold text-[var(--matcha)]">
                  &lt; 1 MiB Free Tier · Zero compile()
                </span>
              </div>

              <div className="flex items-center justify-between gap-3 rounded-xl border border-[var(--line)] bg-[var(--surface-2)]/55 px-3.5 py-2.5">
                <span className="inline-flex shrink-0 items-center gap-2 text-xs font-extrabold text-[var(--ink)]">
                  <Cpu className="h-3.5 w-3.5 text-[var(--taro)]" />
                  Rivet / RivetKit
                </span>
                <span className="font-mono-code truncate text-[11px] font-semibold text-[var(--taro)]">
                  Cloudflare Workers &amp; AgentOS actors
                </span>
              </div>
            </div>
          </div>

          <p className="mt-4 text-xs font-medium text-[var(--ink-2)]">
            Pre-compiled callback trampolines eliminate runtime WebAssembly.Module() traps on edge
            isolates.
          </p>
        </div>
      </div>
    </section>
  );
}
