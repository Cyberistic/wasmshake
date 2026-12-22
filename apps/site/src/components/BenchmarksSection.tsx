import { CheckCircle2, Flame } from "lucide-react";
import { useMemo, useState } from "react";
import { type BenchmarkCategory, type BenchmarkRow } from "../data/benchmarks";

const CATEGORIES: readonly BenchmarkCategory[] = [
  "All",
  "Big Names",
  "ML & AI",
  "Media & Image",
  "Databases & Runtimes",
  "Compilers & Highlighters",
];

function fmtKb(kb: number): string {
  return kb >= 1024 ? `${(kb / 1024).toFixed(2)} MiB` : `${kb.toFixed(1)} KiB`;
}

export function BenchmarksSection({ rows }: { readonly rows: readonly BenchmarkRow[] }) {
  const [cat, setCat] = useState<BenchmarkCategory>("All");

  const filtered = useMemo(() => {
    if (cat === "All") return rows;
    if (cat === "Big Names") return rows.filter((r) => r.isNewBigName);
    return rows.filter((r) => r.category === cat);
  }, [cat, rows]);

  return (
    <section id="benchmarks" className="mx-auto max-w-[1160px] px-5 py-20 sm:px-8">
      <div className="flex flex-wrap items-end justify-between gap-6">
        <div className="max-w-2xl">
          <div className="font-mono-code inline-flex items-center gap-2 rounded-full border border-amber-500/30 bg-amber-500/10 px-3 py-1 text-xs font-semibold text-[var(--butter)]">
            <Flame className="h-3.5 w-3.5" />
            100% Live Differential Parity · Unseen Inputs
          </div>
          <h2 className="mt-4 text-3xl font-black tracking-tight text-[var(--ink)] sm:text-5xl">
            Every big name people called{" "}
            <span className="font-editorial italic font-normal text-[var(--butter)]">
              &ldquo;unshakable.&rdquo;
            </span>
          </h2>
          <p className="mt-3 text-base leading-relaxed text-[var(--ink-2)]">
            Every single row below passed <code className="font-mono-code text-sm">wasmshake check</code>,{" "}
            <code className="font-mono-code text-sm">WebAssembly.validate === true</code>, and live
            output parity on unseen inputs against the unmodified npm binary.
          </p>
        </div>

        <div className="flex flex-wrap gap-1.5">
          {CATEGORIES.map((c) => (
            <button
              key={c}
              type="button"
              onClick={() => setCat(c)}
              className={`cursor-pointer rounded-xl px-3 py-1.5 text-xs font-semibold transition ${
                cat === c
                  ? "bg-[var(--ink)] text-[var(--bg)]"
                  : "border border-[var(--line)] bg-[var(--surface)] text-[var(--ink-2)] hover:text-[var(--ink)]"
              }`}
            >
              {c}
            </button>
          ))}
        </div>
      </div>

      <div className="craft-card mt-8 overflow-hidden rounded-2xl">
        <div className="overflow-x-auto">
          <table className="w-full border-collapse text-left text-xs sm:text-sm">
            <thead>
              <tr className="border-b border-[var(--line)] bg-[var(--surface-2)]/70 font-mono-code text-[11px] uppercase tracking-wider text-[var(--ink-3)]">
                <th className="px-4 py-3">Library</th>
                <th className="px-4 py-3">Workload & Lever</th>
                <th className="px-4 py-3 text-right">Original</th>
                <th className="px-4 py-3 text-right">Shaken</th>
                <th className="px-4 py-3">Compression</th>
                <th className="px-4 py-3 text-right">Funcs</th>
                <th className="px-4 py-3 text-center">CF Free Tier</th>
              </tr>
            </thead>
            <tbody className="divide-y divide-[var(--line)]">
              {filtered.map((row) => (
                <tr key={row.id} className="transition hover:bg-[var(--surface-2)]/40">
                  <td className="px-4 py-3.5 align-top">
                    <div className="flex items-center gap-2 font-bold text-[var(--ink)]">
                      <span>{row.name}</span>
                      {row.isNewBigName && (
                        <span className="font-mono-code rounded-md bg-[var(--taro-soft)] px-1.5 py-0.5 text-[10px] font-bold text-[var(--taro)]">
                          NEW
                        </span>
                      )}
                    </div>
                    <div className="font-mono-code mt-0.5 text-[11px] text-[var(--ink-3)]">
                      {row.lang}
                    </div>
                  </td>
                  <td className="px-4 py-3.5 align-top">
                    <div className="text-[var(--ink)]">{row.workload}</div>
                    <div className="font-mono-code mt-0.5 text-[11px] text-[var(--taro)]">
                      {row.lever}
                      {row.startup ? ` · ${row.startup}` : ""}
                    </div>
                  </td>
                  <td className="font-mono-code px-4 py-3.5 text-right align-top text-[var(--ink-2)]">
                    {fmtKb(row.origRawKb)}
                  </td>
                  <td className="font-mono-code px-4 py-3.5 text-right align-top">
                    <div className="font-bold text-[var(--matcha)]">{fmtKb(row.shakenRawKb)}</div>
                    {row.shakenBrotliKb !== undefined && (
                      <div className="text-[10px] text-[var(--ink-3)]">
                        {fmtKb(row.shakenBrotliKb)} br11
                      </div>
                    )}
                    {row.shakenGzKb !== undefined && row.shakenBrotliKb === undefined && (
                      <div className="text-[10px] text-[var(--ink-3)]">
                        {fmtKb(row.shakenGzKb)} gz
                      </div>
                    )}
                  </td>
                  <td className="min-w-[160px] px-4 py-3.5 align-top">
                    <div className="font-mono-code flex items-center justify-between text-[11px] font-bold text-[var(--ink)]">
                      <span>-{row.savedPct.toFixed(1)}%</span>
                    </div>
                    <div className="mt-1.5 h-2 w-full overflow-hidden rounded-full bg-[var(--surface-2)]">
                      <div
                        className="h-full rounded-full bg-gradient-to-r from-violet-400 via-fuchsia-400 to-emerald-400"
                        style={{ width: `${Math.min(100, Math.max(4, row.savedPct))}%` }}
                      />
                    </div>
                  </td>
                  <td className="font-mono-code px-4 py-3.5 text-right align-top text-[11px] text-[var(--ink-2)]">
                    {row.funcsOrig.toLocaleString()} →{" "}
                    <strong className="text-[var(--ink)]">{row.funcsShaken.toLocaleString()}</strong>
                  </td>
                  <td className="whitespace-nowrap px-4 py-3.5 text-center align-top">
                    {row.cfFreeTier ? (
                      <span className="font-mono-code inline-flex items-center gap-1 whitespace-nowrap rounded-full bg-emerald-500/12 px-2.5 py-0.5 text-[11px] font-semibold text-[var(--matcha)]">
                        <CheckCircle2 className="h-3 w-3 shrink-0" />
                        &lt; 1 MB gz
                      </span>
                    ) : (
                      <span className="font-mono-code whitespace-nowrap rounded-full bg-[var(--surface-2)] px-2.5 py-0.5 text-[11px] text-[var(--ink-3)]">
                        Split
                      </span>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </div>
    </section>
  );
}
