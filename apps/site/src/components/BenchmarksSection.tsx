import { CheckCircle2 } from "lucide-react";
import { useMemo, useState } from "react";
import {
  BIG_NAME_TOTALS,
  type BenchmarkCategory,
  type BenchmarkRow,
} from "../data/benchmarks";
import { ChartLegend, PairedBar } from "./PairedBar";

type MetricTab = "saved" | "raw" | "compile" | "funcs";

const METRIC_TABS: readonly { readonly id: MetricTab; readonly label: string }[] = [
  { id: "saved", label: "Size Saved (%)" },
  { id: "raw", label: "Raw MiB" },
  { id: "compile", label: "V8 Compile (×)" },
  { id: "funcs", label: "Funcs Pruned" },
];

const CATEGORIES: readonly BenchmarkCategory[] = [
  "All",
  "Big Names",
  "ML & AI",
  "Media",
  "Databases",
  "Toolchains",
];

function fmtKb(kb: number): string {
  return kb >= 1024 ? `${(kb / 1024).toFixed(kb >= 10240 ? 1 : 2)} MiB` : `${kb.toFixed(0)} KiB`;
}

export function BenchmarksSection({ rows }: { readonly rows: readonly BenchmarkRow[] }) {
  const [metric, setMetric] = useState<MetricTab>("saved");
  const [cat, setCat] = useState<BenchmarkCategory>("All");
  const [hoveredId, setHoveredId] = useState<string | null>(null);

  const visibleRows = useMemo(() => {
    const byCat =
      cat === "All"
        ? rows
        : cat === "Big Names"
          ? rows.filter((r) => r.isNewBigName)
          : rows.filter((r) => r.category === cat);

    if (metric === "compile") {
      return [...byCat]
        .filter((r) => r.compileSpeedup !== undefined)
        .sort((a, b) => (b.compileSpeedup ?? 0) - (a.compileSpeedup ?? 0));
    }
    if (metric === "raw") {
      return [...byCat].sort((a, b) => b.origRawKb - a.origRawKb);
    }
    if (metric === "funcs") {
      return [...byCat].sort((a, b) => b.funcsOrig - a.funcsOrig);
    }
    return [...byCat].sort((a, b) => b.savedPct - a.savedPct);
  }, [cat, metric, rows]);

  const maxRawKb = useMemo(
    () => Math.max(1024, ...visibleRows.map((r) => r.origRawKb)),
    [visibleRows],
  );
  const maxCompileMs = useMemo(
    () => Math.max(1, ...visibleRows.map((r) => r.origCompileMs ?? 0)),
    [visibleRows],
  );
  const maxFuncs = useMemo(
    () => Math.max(1000, ...visibleRows.map((r) => r.funcsOrig)),
    [visibleRows],
  );

  return (
    <section id="benchmarks" className="mx-auto max-w-[1120px] px-5 pt-20 pb-12 sm:px-8">
      <div>
        <h2 className="text-3xl font-black tracking-tight text-[var(--ink)] sm:text-5xl">
          Don&apos;t believe us?{" "}
          <span className="font-editorial italic font-normal text-[var(--taro)]">
            here are the results:
          </span>
        </h2>
        <p className="mt-2 text-sm font-medium text-[var(--ink-2)] sm:text-base">
          Measured live against unmodified npm builds on unseen inputs.
        </p>
      </div>

      {/* Aligned Toolbar: Category Pills (Left) + Metric Switcher (Right) */}
      <div className="mt-6 flex flex-wrap items-center justify-between gap-3">
        <div className="flex flex-wrap items-center gap-1.5">
          {CATEGORIES.map((c) => (
            <button
              key={c}
              type="button"
              onClick={() => setCat(c)}
              className={`cursor-pointer rounded-full px-3 py-1 text-xs font-semibold transition ${
                cat === c
                  ? "bg-[var(--taro)] text-[#101018]"
                  : "border border-[var(--line)] bg-[var(--surface)] text-[var(--ink-2)] hover:text-[var(--ink)]"
              }`}
            >
              {c}
            </button>
          ))}
        </div>

        <div className="inline-flex flex-wrap rounded-xl border border-[var(--line)] bg-[var(--surface)] p-1">
          {METRIC_TABS.map((m) => (
            <button
              key={m.id}
              type="button"
              onClick={() => setMetric(m.id)}
              className={`cursor-pointer rounded-lg px-3 py-1.5 text-xs font-bold transition ${
                metric === m.id
                  ? "bg-[var(--ink)] text-[var(--bg)] shadow-sm"
                  : "text-[var(--ink-2)] hover:text-[var(--ink)]"
              }`}
            >
              {m.label}
            </button>
          ))}
        </div>
      </div>

      {/* Interactive Paired Double-Bar Chart Panel (locked min-h prevents layout shifts on filter/tab clicks) */}
      <div className="craft-card mt-4 overflow-hidden rounded-2xl p-4 sm:min-h-[1044px] sm:p-6">
        <div className="mb-4 flex flex-wrap items-center justify-between gap-2 border-b border-[var(--line)] pb-3">
          <div className="flex flex-wrap items-center gap-3">
            <span className="font-mono-code text-xs font-bold text-[var(--ink-2)]">
              {metric === "saved" && `Relative Size (100% = ${fmtKb(maxRawKb)} max)`}
              {metric === "raw" && `Raw Binary Size (100% = ${fmtKb(maxRawKb)} max)`}
              {metric === "compile" &&
                `V8 Compile Time (100% = ${maxCompileMs.toFixed(1)} ms max)`}
              {metric === "funcs" &&
                `Defined Wasm Functions (100% = ${maxFuncs.toLocaleString()} max)`}
            </span>
            <span className="font-mono-code inline-flex items-center gap-1 text-[11px] font-semibold text-[var(--matcha)]">
              <CheckCircle2 className="h-3.5 w-3.5" />
              &lt; 1 MiB CF Free Tier
            </span>
          </div>
          <ChartLegend />
        </div>

        <div className="space-y-2.5">
          {visibleRows.map((row) => {
            const isHovered = hoveredId === row.id;
            const prunedPct = ((1 - row.funcsShaken / row.funcsOrig) * 100).toFixed(0);

            const originalPct =
              metric === "saved" || metric === "raw"
                ? (row.origRawKb / maxRawKb) * 100
                : metric === "compile"
                  ? ((row.origCompileMs ?? 0) / maxCompileMs) * 100
                  : (row.funcsOrig / maxFuncs) * 100;

            const oursPct =
              metric === "saved" || metric === "raw"
                ? Math.max(1.0, (row.shakenRawKb / maxRawKb) * 100)
                : metric === "compile"
                  ? Math.max(1.2, ((row.shakenCompileMs ?? 0) / maxCompileMs) * 100)
                  : Math.max(1.2, (row.funcsShaken / maxFuncs) * 100);

            return (
              <div
                key={row.id}
                onMouseEnter={() => setHoveredId(row.id)}
                onMouseLeave={() => setHoveredId(null)}
                className={`grid grid-cols-1 items-center gap-3 rounded-xl px-2.5 py-2 transition sm:grid-cols-[185px_minmax(0,1fr)_225px] ${
                  isHovered ? "bg-[var(--surface-2)]/75" : ""
                }`}
              >
                {/* Library Name */}
                <div className="flex items-center justify-between gap-2 sm:justify-start">
                  <span className="font-mono-code truncate text-xs font-bold text-[var(--ink)]">
                    {row.shortName}
                  </span>
                  {row.cfFreeTier && (
                    <CheckCircle2
                      className="h-3.5 w-3.5 shrink-0 text-[var(--matcha)]"
                      aria-label="Fits Cloudflare Free Tier"
                    />
                  )}
                </div>

                {/* Paired Double-Bar */}
                <div className="chart-grid-bg relative rounded-lg py-1">
                  <PairedBar originalPct={originalPct} oursPct={oursPct} compact />
                </div>

                {/* Exact Numeric Readout */}
                <div className="font-mono-code flex items-center justify-between text-[11px] tabular-nums sm:justify-end sm:gap-2">
                  {metric === "saved" && (
                    <>
                      <span className="text-[var(--ink-3)]">
                        {fmtKb(row.origRawKb)} → {fmtKb(row.shakenRawKb)}
                      </span>
                      <span className="rounded-full bg-[var(--matcha-soft)] px-2 py-0.5 text-[10px] font-extrabold text-[var(--matcha)]">
                        -{row.savedPct.toFixed(1)}%
                      </span>
                    </>
                  )}

                  {metric === "raw" && (
                    <>
                      <span className="text-[#fb7185]">{fmtKb(row.origRawKb)}</span>
                      <span className="text-[var(--ink-3)]">→</span>
                      <span className="font-extrabold text-[var(--matcha)]">
                        {fmtKb(row.shakenRawKb)}
                      </span>
                    </>
                  )}

                  {metric === "compile" && (
                    <>
                      <span className="text-[var(--ink-3)]">
                        {row.origCompileMs?.toFixed(1)} → {row.shakenCompileMs?.toFixed(2)} ms
                      </span>
                      <span className="rounded-full bg-[var(--butter-soft)] px-2 py-0.5 text-[10px] font-extrabold text-[var(--butter)]">
                        {row.compileSpeedup?.toFixed(1)}×
                      </span>
                    </>
                  )}

                  {metric === "funcs" && (
                    <>
                      <span className="text-[var(--ink-3)]">
                        {row.funcsOrig.toLocaleString()} → {row.funcsShaken.toLocaleString()}
                      </span>
                      <span className="rounded-full bg-[var(--taro-soft)] px-2 py-0.5 text-[10px] font-extrabold text-[var(--taro)]">
                        -{prunedPct}%
                      </span>
                    </>
                  )}
                </div>
              </div>
            );
          })}
        </div>
      </div>

      {/* Compact 7-Monolith Summary KPI Strip */}
      <div className="mt-4 grid grid-cols-2 gap-3 sm:grid-cols-4">
        {[
          {
            value: `${BIG_NAME_TOTALS.origRawMiB.toFixed(1)} → ${BIG_NAME_TOTALS.shakenRawMiB.toFixed(1)} MiB`,
            label: "7-Monolith Raw",
            tone: "text-[var(--matcha)]",
          },
          {
            value: `${BIG_NAME_TOTALS.funcsOrig.toLocaleString()} → ${BIG_NAME_TOTALS.funcsShaken.toLocaleString()}`,
            label: "Functions Kept",
            tone: "text-[var(--taro)]",
          },
          {
            value: `${BIG_NAME_TOTALS.compileOrigMs.toFixed(1)} → ${BIG_NAME_TOTALS.compileShakenMs.toFixed(1)} ms`,
            label: "V8 Compile Total",
            tone: "text-[var(--butter)]",
          },
          {
            value: "7 / 7",
            label: "Unseen Input Parity",
            tone: "text-[var(--ink)]",
          },
        ].map((kpi) => (
          <div key={kpi.label} className="craft-card rounded-2xl px-4 py-3.5">
            <div className={`font-mono-code text-base font-black sm:text-lg ${kpi.tone}`}>
              {kpi.value}
            </div>
            <div className="mt-0.5 text-xs font-medium text-[var(--ink-3)]">{kpi.label}</div>
          </div>
        ))}
      </div>
    </section>
  );
}
