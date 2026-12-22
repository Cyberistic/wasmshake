const clampPct = (pct: number, min = 1.2): number => Math.min(100, Math.max(min, pct));

export function ChartLegend({
  originalLabel = "Original",
  oursLabel = "WasmShake",
}: {
  readonly originalLabel?: string;
  readonly oursLabel?: string;
}) {
  return (
    <div className="font-mono-code inline-flex flex-wrap items-center gap-3 text-[11px] font-semibold text-[var(--ink-2)]">
      <span className="inline-flex items-center gap-1.5">
        <span className="h-2.5 w-2.5 rounded-full bg-[#fb7185] shadow-[0_0_8px_rgba(244,63,94,0.45)]" />
        <span>{originalLabel}</span>
      </span>
      <span className="text-[var(--ink-3)]">·</span>
      <span className="inline-flex items-center gap-1.5">
        <span
          className="h-2.5 w-4 rounded-full shadow-[0_0_8px_rgba(134,239,172,0.35)]"
          style={{ background: "linear-gradient(90deg, #c9a7f5 0%, #86efac 100%)" }}
        />
        <span>{oursLabel}</span>
      </span>
    </div>
  );
}

export function PairedBar({
  originalPct,
  oursPct,
  compact = false,
}: {
  readonly originalPct: number;
  readonly oursPct: number;
  readonly compact?: boolean;
}) {
  const topHeight = compact ? "h-2" : "h-2.5";
  const bottomHeight = compact ? "h-2.5" : "h-3";

  return (
    <div className="space-y-1">
      <div className={`${topHeight} w-full overflow-hidden rounded-full bg-[var(--surface-2)]/85`}>
        <div
          className="h-full rounded-full transition-all duration-500"
          style={{
            width: `${clampPct(originalPct, 2)}%`,
            background: "linear-gradient(90deg, #fb7185 0%, #f43f5e 100%)",
          }}
        />
      </div>
      <div
        className={`${bottomHeight} w-full overflow-hidden rounded-full bg-[var(--surface-2)]/85`}
      >
        <div
          className="h-full rounded-full transition-all duration-500"
          style={{
            width: `${clampPct(oursPct, 1.2)}%`,
            background: "linear-gradient(90deg, #c9a7f5 0%, #86efac 100%)",
          }}
        />
      </div>
    </div>
  );
}
