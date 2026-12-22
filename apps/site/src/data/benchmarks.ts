import bigNameReport from "../../../../benchmarks/big-name-targets.json";

export type BenchmarkCategory =
  | "All"
  | "Big Names"
  | "ML & AI"
  | "Media & Image"
  | "Databases & Runtimes"
  | "Compilers & Highlighters";

export interface BenchmarkRow {
  readonly id: string;
  readonly name: string;
  readonly lang: string;
  readonly category: Exclude<BenchmarkCategory, "All">;
  readonly workload: string;
  readonly origRawKb: number;
  readonly shakenRawKb: number;
  readonly origGzKb?: number;
  readonly shakenGzKb?: number;
  readonly shakenBrotliKb?: number;
  readonly savedPct: number;
  readonly funcsOrig: number;
  readonly funcsShaken: number;
  readonly startup?: string;
  readonly cfFreeTier: boolean;
  readonly lever: string;
  readonly isNewBigName?: boolean;
}

export const CORE_BENCHMARKS: readonly BenchmarkRow[] = [
  {
    id: "ffmpeg",
    name: "@ffmpeg/core",
    lang: "C / Emscripten",
    category: "Media & Image",
    workload: "WebP transcode ('only the good parts')",
    origRawKb: 31375.4,
    shakenRawKb: 996.5,
    origGzKb: 9984.0,
    shakenGzKb: 443.5,
    shakenBrotliKb: 369.6,
    savedPct: 96.82,
    funcsOrig: 22108,
    funcsShaken: 1028,
    startup: "273 ms shake",
    cfFreeTier: true,
    lever: "PGO + --opt --superopt",
  },
  {
    id: "onnx",
    name: "onnxruntime-web",
    lang: "C++ SIMD + Threads",
    category: "ML & AI",
    workload: "Vision CNN inference (Wizer Preinit)",
    origRawKb: 14500.0,
    shakenRawKb: 166.2,
    shakenBrotliKb: 54.1,
    savedPct: 98.85,
    funcsOrig: 17733,
    funcsShaken: 312,
    startup: "161.2 → 12.4 ms (13×)",
    cfFreeTier: true,
    lever: "WSS1 Preinit + PGO",
  },
  {
    id: "magick",
    name: "@imagemagick/magick-wasm",
    lang: "C++ Emscripten",
    category: "Media & Image",
    workload: "Resize + Grayscale (+ lazy split)",
    origRawKb: 15278.1,
    shakenRawKb: 214.6,
    shakenBrotliKb: 73.1,
    savedPct: 98.6,
    funcsOrig: 14216,
    funcsShaken: 362,
    startup: "56.7 → 22.9 ms",
    cfFreeTier: true,
    lever: "PGO + --gc-data-profile",
  },
  {
    id: "swc",
    name: "@swc/wasm-web",
    lang: "Rust wasm-bindgen",
    category: "Compilers & Highlighters",
    workload: "TypeScript → JS type stripping",
    origRawKb: 18155.5,
    shakenRawKb: 772.2,
    shakenBrotliKb: 202.3,
    savedPct: 95.75,
    funcsOrig: 17611,
    funcsShaken: 850,
    startup: "60.1 → 23.4 ms",
    cfFreeTier: true,
    lever: "PGO + --opt --icf=safe",
  },
  {
    id: "photon",
    name: "@silvia-odwyer/photon-node",
    lang: "Rust wasm-bindgen",
    category: "Media & Image",
    workload: "Resize + Grayscale (unseen pixels)",
    origRawKb: 1837.5,
    shakenRawKb: 16.2,
    shakenBrotliKb: 6.0,
    savedPct: 99.12,
    funcsOrig: 2283,
    funcsShaken: 101,
    startup: "4.2 → 1.9 ms",
    cfFreeTier: true,
    lever: "PGO + Class-Method AST",
  },
  {
    id: "tfjs",
    name: "@tensorflow/tfjs-backend-wasm",
    lang: "C++ SIMD",
    category: "ML & AI",
    workload: "Conv2D + ReLU (Wizer Preinit)",
    origRawKb: 414.6,
    shakenRawKb: 24.3,
    shakenBrotliKb: 10.7,
    savedPct: 94.15,
    funcsOrig: 598,
    funcsShaken: 54,
    startup: "16 MiB → 128 KiB RAM",
    cfFreeTier: true,
    lever: "Preinit + Defrag RAM",
  },
  {
    id: "libheif",
    name: "libheif-js (Apple HEIC)",
    lang: "C++ H.265",
    category: "Media & Image",
    workload: "Tiled 2048×1536 HEIC → RGBA",
    origRawKb: 1423.4,
    shakenRawKb: 244.4,
    shakenGzKb: 157.2,
    shakenBrotliKb: 77.1,
    savedPct: 82.82,
    funcsOrig: 1640,
    funcsShaken: 298,
    startup: "13.5 → 6.5 ms",
    cfFreeTier: true,
    lever: "C-API Preinit + PGO",
  },
  {
    id: "tinyquery",
    name: "TinyQuery SQL Engine",
    lang: "Odin js_wasm32",
    category: "Databases & Runtimes",
    workload: "SQL Transpile (zero-source)",
    origRawKb: 2181.1,
    shakenRawKb: 56.2,
    shakenBrotliKb: 23.4,
    savedPct: 97.42,
    funcsOrig: 1549,
    funcsShaken: 184,
    startup: "3.8 → 0.48 ms",
    cfFreeTier: true,
    lever: "3-Way --gc-relocs + PGO",
  },
  {
    id: "highlighter",
    name: "120-Lang Syntax Highlighter",
    lang: "Odin --emit-relocs",
    category: "Compilers & Highlighters",
    workload: "TypeScript + SQL (2/120 langs)",
    origRawKb: 442.0,
    shakenRawKb: 11.6,
    shakenGzKb: 4.7,
    shakenBrotliKb: 3.6,
    savedPct: 97.37,
    funcsOrig: 136,
    funcsShaken: 17,
    startup: "1.6 MiB → 256 KiB RAM",
    cfFreeTier: true,
    lever: "--gc-relocs + Defrag",
  },
  {
    id: "treesitter",
    name: "web-tree-sitter",
    lang: "C dylink.0",
    category: "Compilers & Highlighters",
    workload: "Parse + AST (static, no ts_query)",
    origRawKb: 207.8,
    shakenRawKb: 112.8,
    shakenGzKb: 46.3,
    shakenBrotliKb: 38.5,
    savedPct: 45.7,
    funcsOrig: 282,
    funcsShaken: 121,
    startup: "3.1 ms shake",
    cfFreeTier: true,
    lever: "Static Sig DCE",
  },
];

function mapBigNameCategory(cat: string): Exclude<BenchmarkCategory, "All"> {
  const lower = cat.toLowerCase();
  if (lower.includes("tokenizer") || lower.includes("ml") || lower.includes("ai")) return "ML & AI";
  if (lower.includes("svg") || lower.includes("png") || lower.includes("image")) return "Media & Image";
  if (lower.includes("database") || lower.includes("postgres") || lower.includes("sqlite") || lower.includes("duckdb") || lower.includes("quickjs") || lower.includes("javascript")) {
    return "Databases & Runtimes";
  }
  return "Compilers & Highlighters";
}

export const BIG_NAME_BENCHMARKS: readonly BenchmarkRow[] = bigNameReport.targets.map((t) => {
  const origRawKb = t.original.rawBytes / 1024;
  const shakenRawKb = t.pgoTrap.rawBytes / 1024;
  const origGzKb = t.original.gzipBytes / 1024;
  const shakenGzKb = t.pgoTrap.gzipBytes / 1024;
  const shakenBrotliKb = t.pgoTrap.brotliBytes / 1024;
  const savedPct = Math.abs(t.pgoTrap.rawDeltaPct);
  const speedup = t.pgoTrap.v8CompileSpeedup;
  const hasCfTrampolines = Boolean(t.pgoTrap.cfTrampolines);
  const lever = hasCfTrampolines
    ? "PGO + --opt --superopt + --cf-trampolines"
    : t.pgoTrap.profileDataZeroedBytes > 0
      ? "PGO + --gc-data-profile + --superopt"
      : "PGO + --opt --superopt";

  return {
    id: `bn-${t.id}`,
    name: `${t.package}@${t.version}`,
    lang: t.category,
    category: mapBigNameCategory(t.category),
    workload: t.workload,
    origRawKb,
    shakenRawKb,
    origGzKb,
    shakenGzKb,
    shakenBrotliKb,
    savedPct,
    funcsOrig: t.original.funcs,
    funcsShaken: t.pgoTrap.funcs,
    startup: `V8 compile ${speedup.toFixed(1)}× faster (${t.original.v8CompileMs.medianMs.toFixed(1)} → ${t.pgoTrap.v8CompileMs.medianMs.toFixed(2)} ms)`,
    cfFreeTier: t.pgoTrap.fitsCfFreeTier,
    lever,
    isNewBigName: true,
  };
});

export const ALL_BENCHMARKS: readonly BenchmarkRow[] = [...BIG_NAME_BENCHMARKS, ...CORE_BENCHMARKS];

export interface EcosystemTile {
  readonly name: string;
  readonly badge: string;
  readonly enamel: string;
  readonly role: string;
}

export const ECOSYSTEM_TILES: readonly EcosystemTile[] = [
  { name: "Odin", badge: "Od", enamel: "#2e6fd8", role: "Pure Engine" },
  { name: "Rust", badge: "Rs", enamel: "#d95b26", role: "wasm-bindgen" },
  { name: "C / C++", badge: "C+", enamel: "#4a63d6", role: "Emscripten" },
  { name: "Zig", badge: "Zg", enamel: "#d98d1a", role: "freestanding" },
  { name: "WebGPU", badge: "GPU", enamel: "#8b5cf6", role: "WGSL Lifter" },
  { name: "Cloudflare", badge: "CF", enamel: "#f0681e", role: "Free Tier Edge" },
  { name: "TanStack", badge: "TS", enamel: "#0d9488", role: "Query + Start" },
  { name: "Effect UI", badge: "Ef", enamel: "#5b4fe9", role: "effect@4.2.1" },
  { name: "Vite", badge: "Vi", enamel: "#6d4aff", role: "AST Plugin" },
  { name: "Rolldown", badge: "Rd", enamel: "#e04868", role: "Post-DCE" },
  { name: "esbuild", badge: "es", enamel: "#d49b12", role: "Metafile" },
  { name: "Lean 4", badge: "L4", enamel: "#16a34a", role: "36 Theorems" },
];

export interface FeatureCardItem {
  readonly title: string;
  readonly command: string;
  readonly metric: string;
  readonly desc: string;
  readonly accent: string;
}

export const ALL_FEATURES: readonly FeatureCardItem[] = [
  {
    title: "WebGPU WGSL Compute Lifter",
    command: "wasmshake gpu-lift",
    metric: "546 B WGSL · 64/64 bit-exact",
    desc: "Recovers affine induction variables from raw .wasm loops, maps v128 f32x4 to vec4<f32>, coalesces RGBA byte stores into race-free array<u32>, and emits strict TS launchers.",
    accent: "var(--taro)",
  },
  {
    title: "3-Tier Adaptive Runtime",
    command: "wasmshake tier",
    metric: "WebGPU → Wasm → JS-CSP",
    desc: "Emits one < 2 KB typed loader that runs lifted WebGPU shaders when navigator.gpu exists, falls back to shaken Wasm, and still runs with WebAssembly = undefined under strict CSP.",
    accent: "var(--matcha)",
  },
  {
    title: "Wizer-Style .wasm → .wasm Preinit",
    command: "wasmshake preinit",
    metric: "ONNX 161 → 12.4 ms (-98.85%)",
    desc: "Snapshots post-init globals and sparse linear memory into WSS1 format, neutralizes one-shot init functions, and eliminates 17,400+ unused startup registration functions.",
    accent: "var(--butter)",
  },
  {
    title: "3-Way CODE ↔ DATA ↔ TABLE GC",
    command: "wasmshake shake --gc-relocs",
    metric: "Rust dyn Trait -97.2%",
    desc: "Cracks uniform-signature Rust dyn Trait and C++ virtual method tables via wasm-ld --emit-relocs, eliminating dead vtables and .rodata tables without shifting addresses.",
    accent: "var(--coral)",
  },
  {
    title: "Multi-Chunk Lazy Splitting",
    command: "wasmshake split --clusters=K",
    metric: "Magick 14.9 MiB → 706 KiB",
    desc: "Zero-risk synchronous on-demand lazy chunk loading with automatic cold .data restoration. Unused features stay off the wire until actually called.",
    accent: "var(--taro)",
  },
  {
    title: "Pure-Odin E-Graph Superoptimizer",
    command: "wasmshake shake --superopt",
    metric: "1,200/1,200 fuzz parity",
    desc: "Union-find equality saturation over pure basic-block expressions: synthesizes i32.rotl/rotr, strength-reduces powers of 2, folds select, and extracts minimum-LEB128 bytecode.",
    accent: "var(--matcha)",
  },
  {
    title: "Cloudflare Workers Trampolines",
    command: "wasmshake edge",
    metric: "+227 B gz · 0 runtime compile",
    desc: "Auto-injects a pre-compiled callback trampoline pool at the end of table 0 (0 slot shifts), defeating workerd's WebAssembly.Module() ban with zero C/C++ source forks.",
    accent: "var(--butter)",
  },
  {
    title: "Binary Supercompilation",
    command: "wasmshake specialize",
    metric: "Odin ML -92.2% · 0 imports",
    desc: "Futamura projection #1 directly on raw .wasm: specializes constant args through RO .data loads and br_table switch ladders, narrowing exported TypeScript signatures.",
    accent: "var(--coral)",
  },
  {
    title: "Polyglot Multi-Memory Fusion",
    command: "wasmshake fuse",
    metric: "Odin + Rust + C → 66.6 KiB",
    desc: "Links multiple languages into ONE WebAssembly Multi-Memory + Multi-Table binary with cross-language ICF, deduplicated imports, and unified strict .d.ts.",
    accent: "var(--taro)",
  },
  {
    title: "Linear-Memory RAM Defrag",
    command: "wasmshake defrag",
    metric: "TFJS 16 MiB → 128 KiB RAM",
    desc: "Relocation-exact .data packing and dynamic HWM memory.min tightening slashes V8 initial heap allocations by 50–99.2% without breaking memory.grow.",
    accent: "var(--matcha)",
  },
  {
    title: "O(log N) PGO Binary Bisector",
    command: "npx wasmshake bisect",
    metric: "10 steps on 127 cold funcs",
    desc: "Delta-debugs cold function, block, or .data traps against your test script automatically, emitting ready-to-use --keep-funcs and patched trace JSON.",
    accent: "var(--butter)",
  },
  {
    title: "Lean 4 Proofs & SHA-256 Attest",
    command: "wasmshake verify-attest",
    metric: "36 theorems · 11/11 bugs closed",
    desc: "Dual-kernel Lean 4 + odin-kernel formal verification (0 sorry, 0 native_decide) paired with deterministic SHA-256 subset-proof attestation manifests.",
    accent: "var(--coral)",
  },
];
