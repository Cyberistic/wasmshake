// Type declarations for `wasmshake/auto` (`auto.mjs`).
import type { WasmshakeTrace } from './index.js';

export type {
  WasmshakeTrace,
  WasmshakeDataTrace,
  WasmshakeBlockTrace,
  WasmshakeMemHwmTrace,
} from './index.js';

export interface AutoOptions {
  wasm: string;
  run: string | string[];
  out: string;
  check?: string | string[];
  hostTableCalls?: boolean;
  split?: boolean;
  preinit?: boolean;
  binPath?: string;
}

export interface AutoReorderReport {
  kept: boolean;
  gzip: [number, number];
  brotli: [number, number];
}

export interface AutoCheckResult {
  workload: string;
  outcome: 'identical' | 'trap' | 'wrong' | 'skipped';
  trapAt: string[];
}

export interface AutoSplitReport {
  primaryPath: string;
  secondaryPath: string;
  primaryBytes: number;
  secondaryBytes: number;
}

export interface AutoReport {
  version: string;
  engine: 'native' | 'wasm';
  wasmInput: string;
  workload: string;
  outDir: string;
  preinitRequested: boolean;
  origBytes: number;
  shakenBytes: number;
  origBrotli: number;
  shakenBrotli: number;
  origFuncs: number;
  keptFuncs: number;
  hotFuncs: number;
  origMemPages: number;
  shakenMemPages: number;
  memHwmBytes: number;
  profileDataZeroedBytes: number;
  profilePrunedBlocks: number;
  icfFoldedFuncs: number;
  reorder: AutoReorderReport;
  dtsBytes: number;
  split: AutoSplitReport | null;
  parityPassed: boolean;
  verified: boolean;
  hostTableCalls: boolean;
  checks: AutoCheckResult[];
  origRunMs: number;
  shakenRunMs: number;
  origStdoutHash: string;
  shakenStdoutHash: string;
  elapsedMs: number;
}

export function mergeTraces(traces: readonly WasmshakeTrace[]): WasmshakeTrace;
export function formatAutoMarkdown(report: AutoReport): string;
export function runAuto(options: AutoOptions): { report: AutoReport; markdown: string };
