import md01 from "../../../../docs/writeups/01-gpu-lifting-wasm-to-wgsl.md?raw";
import md02 from "../../../../docs/writeups/02-cracking-monolithic-wasm.md?raw";
import md03 from "../../../../docs/writeups/03-cloudflare-workers-edge-image.md?raw";
import md05 from "../../../../docs/writeups/05-tanstack-and-effect-ui-architecture.md?raw";

export interface WriteupEntry {
  readonly slug: string;
  readonly shortLabel: string;
  readonly title: string;
  readonly readingTime: string;
  readonly tag: string;
  readonly accent: string;
  readonly markdown: string;
}

export const WRITEUPS: readonly WriteupEntry[] = [
  {
    slug: "gpu-lifting-wasm-to-wgsl",
    shortLabel: "GPU Lifting",
    title: "Lifting Raw WebAssembly SIMD Loops to WebGPU WGSL Compute Shaders",
    readingTime: "11 min read",
    tag: "GPU Lifting",
    accent: "#c084fc",
    markdown: md01,
  },
  {
    slug: "cracking-monolithic-wasm",
    shortLabel: "Shrinking Monoliths",
    title: "Shrinking ONNX Runtime, FFmpeg, and ImageMagick Without Recompiling",
    readingTime: "12 min read",
    tag: "Binary Shrinking",
    accent: "#f472b6",
    markdown: md02,
  },
  {
    slug: "cloudflare-workers-edge-image",
    shortLabel: "Edge Image Engine",
    title: "Replacing a 200 MB Image Server with a 770.8 KiB Cloudflare Worker",
    readingTime: "10 min read",
    tag: "Edge Runtime",
    accent: "#fb923c",
    markdown: md03,
  },
  {
    slug: "tanstack-and-effect-ui-architecture",
    shortLabel: "TanStack & Effect UI",
    title: "Edge Images & ThumbHash for TanStack Query and Effect UI",
    readingTime: "9 min read",
    tag: "UI Architecture",
    accent: "#38bdf8",
    markdown: md05,
  },
];
