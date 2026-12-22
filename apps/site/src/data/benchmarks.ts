import bigNameReport from "../../../../benchmarks/big-name-targets.json";

export type BenchmarkCategory =
  | "All"
  | "Big Names"
  | "ML & AI"
  | "Media"
  | "Databases"
  | "Toolchains";

export interface BenchmarkRow {
  readonly id: string;
  readonly name: string;
  readonly shortName: string;
  readonly lang: string;
  readonly category: Exclude<BenchmarkCategory, "All" | "Big Names">;
  readonly origRawKb: number;
  readonly shakenRawKb: number;
  readonly origGzKb?: number;
  readonly shakenGzKb?: number;
  readonly shakenBrotliKb?: number;
  readonly savedPct: number;
  readonly funcsOrig: number;
  readonly funcsShaken: number;
  readonly origCompileMs?: number;
  readonly shakenCompileMs?: number;
  readonly compileSpeedup?: number;
  readonly cfFreeTier: boolean;
  readonly isNewBigName?: boolean;
}

export const BIG_NAME_TOTALS = {
  origRawMiB: bigNameReport.totals.totalOrigRawBytes / (1024 * 1024),
  shakenRawMiB: bigNameReport.totals.totalTrapRawBytes / (1024 * 1024),
  savedRawPct:
    (1 - bigNameReport.totals.totalTrapRawBytes / bigNameReport.totals.totalOrigRawBytes) * 100,
  origGzMiB: bigNameReport.totals.totalOrigGzipBytes / (1024 * 1024),
  shakenGzMiB: bigNameReport.totals.totalTrapGzipBytes / (1024 * 1024),
  cfFreeTierCount: bigNameReport.totals.cfFreeTierUnlockedOrFittingTrap,
  targetCount: bigNameReport.totals.targetCount,
  funcsOrig: bigNameReport.targets.reduce((acc, t) => acc + t.original.funcs, 0),
  funcsShaken: bigNameReport.targets.reduce((acc, t) => acc + t.pgoTrap.funcs, 0),
  compileOrigMs: bigNameReport.targets.reduce((acc, t) => acc + t.original.v8CompileMs.medianMs, 0),
  compileShakenMs: bigNameReport.targets.reduce(
    (acc, t) => acc + t.pgoTrap.v8CompileMs.medianMs,
    0,
  ),
};

export const CORE_BENCHMARKS: readonly BenchmarkRow[] = [
  {
    id: "ffmpeg",
    name: "@ffmpeg/core",
    shortName: "@ffmpeg/core",
    lang: "C / Emscripten",
    category: "Media",
    origRawKb: 31375.4,
    shakenRawKb: 996.5,
    origGzKb: 9984.0,
    shakenGzKb: 443.5,
    shakenBrotliKb: 369.6,
    savedPct: 96.82,
    funcsOrig: 22108,
    funcsShaken: 1028,
    cfFreeTier: true,
  },
  {
    id: "onnx",
    name: "onnxruntime-web",
    shortName: "onnxruntime-web",
    lang: "C++ SIMD",
    category: "ML & AI",
    origRawKb: 14500.0,
    shakenRawKb: 166.2,
    shakenBrotliKb: 54.1,
    savedPct: 98.85,
    funcsOrig: 17733,
    funcsShaken: 312,
    origCompileMs: 161.2,
    shakenCompileMs: 12.4,
    compileSpeedup: 13.0,
    cfFreeTier: true,
  },
  {
    id: "magick",
    name: "@imagemagick/magick-wasm",
    shortName: "magick-wasm",
    lang: "C++ Emscripten",
    category: "Media",
    origRawKb: 15278.1,
    shakenRawKb: 214.6,
    shakenBrotliKb: 73.1,
    savedPct: 98.6,
    funcsOrig: 14216,
    funcsShaken: 362,
    origCompileMs: 56.7,
    shakenCompileMs: 22.9,
    compileSpeedup: 2.48,
    cfFreeTier: true,
  },
  {
    id: "swc",
    name: "@swc/wasm-web",
    shortName: "@swc/wasm-web",
    lang: "Rust",
    category: "Toolchains",
    origRawKb: 18155.5,
    shakenRawKb: 772.2,
    shakenBrotliKb: 202.3,
    savedPct: 95.75,
    funcsOrig: 17611,
    funcsShaken: 850,
    origCompileMs: 60.1,
    shakenCompileMs: 23.4,
    compileSpeedup: 2.57,
    cfFreeTier: true,
  },
  {
    id: "photon",
    name: "@silvia-odwyer/photon-node",
    shortName: "photon-node",
    lang: "Rust",
    category: "Media",
    origRawKb: 1837.5,
    shakenRawKb: 16.2,
    shakenBrotliKb: 6.0,
    savedPct: 99.12,
    funcsOrig: 2283,
    funcsShaken: 101,
    origCompileMs: 4.2,
    shakenCompileMs: 1.9,
    compileSpeedup: 2.21,
    cfFreeTier: true,
  },
  {
    id: "tfjs",
    name: "@tensorflow/tfjs-backend-wasm",
    shortName: "tfjs-wasm",
    lang: "C++ SIMD",
    category: "ML & AI",
    origRawKb: 414.6,
    shakenRawKb: 24.3,
    shakenBrotliKb: 10.7,
    savedPct: 94.15,
    funcsOrig: 598,
    funcsShaken: 54,
    cfFreeTier: true,
  },
  {
    id: "libheif",
    name: "libheif-js (HEIC)",
    shortName: "libheif-js",
    lang: "C++ H.265",
    category: "Media",
    origRawKb: 1423.4,
    shakenRawKb: 244.4,
    shakenGzKb: 157.2,
    shakenBrotliKb: 77.1,
    savedPct: 82.82,
    funcsOrig: 1640,
    funcsShaken: 298,
    origCompileMs: 13.5,
    shakenCompileMs: 6.5,
    compileSpeedup: 2.08,
    cfFreeTier: true,
  },
  {
    id: "tinyquery",
    name: "TinyQuery SQL",
    shortName: "TinyQuery",
    lang: "Odin",
    category: "Databases",
    origRawKb: 2181.1,
    shakenRawKb: 56.2,
    shakenBrotliKb: 23.4,
    savedPct: 97.42,
    funcsOrig: 1549,
    funcsShaken: 184,
    origCompileMs: 3.8,
    shakenCompileMs: 0.48,
    compileSpeedup: 7.92,
    cfFreeTier: true,
  },
  {
    id: "highlighter",
    name: "120-Lang Highlighter",
    shortName: "Highlighter",
    lang: "Odin",
    category: "Toolchains",
    origRawKb: 442.0,
    shakenRawKb: 11.6,
    shakenGzKb: 4.7,
    shakenBrotliKb: 3.6,
    savedPct: 97.37,
    funcsOrig: 136,
    funcsShaken: 17,
    cfFreeTier: true,
  },
  {
    id: "treesitter",
    name: "web-tree-sitter",
    shortName: "tree-sitter",
    lang: "C dylink.0",
    category: "Toolchains",
    origRawKb: 207.8,
    shakenRawKb: 112.8,
    shakenGzKb: 46.3,
    shakenBrotliKb: 38.5,
    savedPct: 45.7,
    funcsOrig: 282,
    funcsShaken: 121,
    cfFreeTier: true,
  },
];

function mapBigNameCategory(cat: string): Exclude<BenchmarkCategory, "All" | "Big Names"> {
  const lower = cat.toLowerCase();
  if (lower.includes("tokenizer") || lower.includes("ml") || lower.includes("ai")) return "ML & AI";
  if (lower.includes("svg") || lower.includes("png") || lower.includes("image")) return "Media";
  if (
    lower.includes("database") ||
    lower.includes("postgres") ||
    lower.includes("sqlite") ||
    lower.includes("duckdb") ||
    lower.includes("quickjs") ||
    lower.includes("javascript")
  ) {
    return "Databases";
  }
  return "Toolchains";
}

function shortBigName(id: string, pkg: string): string {
  switch (id) {
    case "biome":
      return "@biomejs/wasm-web";
    case "duckdb":
      return "@duckdb/duckdb-wasm";
    case "pglite":
      return "@electric-sql/pglite";
    case "tiktoken":
      return "tiktoken";
    case "resvg":
      return "@resvg/resvg-wasm";
    case "sqlite":
      return "@sqlite.org/sqlite-wasm";
    case "quickjs":
      return "quickjs-emscripten";
    default:
      return pkg;
  }
}

export const BIG_NAME_BENCHMARKS: readonly BenchmarkRow[] = bigNameReport.targets.map((t) => ({
  id: `bn-${t.id}`,
  name: `${t.package}@${t.version}`,
  shortName: shortBigName(t.id, t.package),
  lang: t.id === "biome" || t.id === "tiktoken" || t.id === "resvg" ? "Rust" : "C / C++",
  category: mapBigNameCategory(t.category),
  origRawKb: t.original.rawBytes / 1024,
  shakenRawKb: t.pgoTrap.rawBytes / 1024,
  origGzKb: t.original.gzipBytes / 1024,
  shakenGzKb: t.pgoTrap.gzipBytes / 1024,
  shakenBrotliKb: t.pgoTrap.brotliBytes / 1024,
  savedPct: Math.abs(t.pgoTrap.rawDeltaPct),
  funcsOrig: t.original.funcs,
  funcsShaken: t.pgoTrap.funcs,
  origCompileMs: t.original.v8CompileMs.medianMs,
  shakenCompileMs: t.pgoTrap.v8CompileMs.medianMs,
  compileSpeedup: t.pgoTrap.v8CompileSpeedup,
  cfFreeTier: t.pgoTrap.fitsCfFreeTier,
  isNewBigName: true,
}));

export const ALL_BENCHMARKS: readonly BenchmarkRow[] = [...BIG_NAME_BENCHMARKS, ...CORE_BENCHMARKS];
