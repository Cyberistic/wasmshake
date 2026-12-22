export interface GpuKernelSpec {
  readonly id: "simd_saxpy" | "nn_relu_scale" | "rgba_grayscale";
  readonly name: string;
  readonly laneType: string;
  readonly wgslBytes: number;
  readonly stride: string;
  readonly elementsPerLane: number;
  readonly parity: string;
  readonly accent: string;
}

export const GPU_KERNELS: readonly GpuKernelSpec[] = [
  {
    id: "simd_saxpy",
    name: "simd_saxpy",
    laneType: "vec4<f32> · v128",
    wgslBytes: 636,
    stride: "16 B / lane",
    elementsPerLane: 4,
    parity: "64/64 Bit-Exact",
    accent: "#a855f7",
  },
  {
    id: "nn_relu_scale",
    name: "nn_relu_scale",
    laneType: "f32 · Scalar",
    wgslBytes: 546,
    stride: "4 B / lane",
    elementsPerLane: 1,
    parity: "64/64 Bit-Exact",
    accent: "#10b981",
  },
  {
    id: "rgba_grayscale",
    name: "rgba_grayscale",
    laneType: "u32 · Packed RGBA",
    wgslBytes: 1210,
    stride: "4 B / pixel",
    elementsPerLane: 4,
    parity: "64/64 Bit-Exact",
    accent: "#f59e0b",
  },
];

export interface RamCompactionRow {
  readonly id: string;
  readonly name: string;
  readonly origKiB: number;
  readonly afterKiB: number;
  readonly savedPct: number;
}

export const RAM_COMPACTION: readonly RamCompactionRow[] = [
  { id: "tfjs", name: "TFJS Backend", origKiB: 16384, afterKiB: 128, savedPct: 99.2 },
  { id: "highlighter", name: "Syntax Highlighter", origKiB: 1638.4, afterKiB: 256, savedPct: 84.0 },
  { id: "tinyquery", name: "TinyQuery SQL", origKiB: 1536, afterKiB: 512, savedPct: 66.7 },
];
