// Type declarations for `wasmshake/split` (`split-runtime.mjs`).
import type { SplitInstanceOptions } from './index.js';

export {
  extractTraceFromInstance,
  resetTraceOnInstance,
  isSplitPrimaryModule,
  instantiateSplitWasmSync,
  instantiateSplitWasm,
  instantiateMultiSplitWasmSync,
  instantiateMultiSplitWasm,
  type SplitInstanceOptions,
  type SplitInstanceResult,
  type SplitRuntimeStats,
  type MultiSplitChunkMeta,
  type MultiSplitManifest,
  type MultiSplitRuntimeStats,
  type MultiSplitInstanceResult,
  type WasmshakeTrace,
  type WasmshakeDataTrace,
  type WasmshakeBlockTrace,
  type WasmshakeMemHwmTrace,
} from './index.js';

/** Split pair from precompiled modules only (no runtime compilation; Cloudflare Workers). */
export function instantiateSplitModulesSync(
  primaryModule: WebAssembly.Module,
  secondaryModule: WebAssembly.Module,
  baseImports?: WebAssembly.Imports,
  options?: SplitInstanceOptions,
): { instance: WebAssembly.Instance };

export type WasmSplitSource =
  | WebAssembly.Module
  | BufferSource
  | Response
  | string
  | URL;

export interface SplitJspiOptions extends SplitInstanceOptions {
  forceSync?: boolean;
  requireJspi?: boolean;
  syncSecondarySource?: BufferSource | WebAssembly.Module | (() => BufferSource | WebAssembly.Module);
  retries?: number;
  retryDelayMs?: number;
  fetchImpl?: typeof fetch;
  wasmApi?: typeof WebAssembly;
}

export interface SplitJspiStats {
  mode: 'jspi' | 'sync';
  secondaryLoaded: boolean;
  loadCount: number;
  retryCount: number;
  usedStreaming: boolean;
  secondaryCompileMs: number;
  hasSecondaryInstance: boolean;
}

export interface SplitJspiResult {
  module: WebAssembly.Module;
  instance: WebAssembly.Instance;
  exports: Record<string, unknown>;
  mode: 'jspi' | 'sync';
  getStats(): SplitJspiStats;
}

export interface SplitEsmOptions extends SplitInstanceOptions {
  importModule?: (specifier: string) => Promise<unknown>;
  useJspi?: boolean;
  preloadSecondary?: boolean;
  wasmApi?: typeof WebAssembly;
}

export interface SplitEsmStats {
  mode: 'esm-jspi' | 'esm-sync';
  secondaryLoaded: boolean;
  loadCount: number;
  secondaryInstantiateMs: number;
  hasSecondaryInstance: boolean;
}

export interface SplitEsmResult {
  module: WebAssembly.Module;
  instance: WebAssembly.Instance;
  exports: Record<string, unknown>;
  mode: 'esm-jspi' | 'esm-sync';
  getStats(): SplitEsmStats;
}

export interface MarkovPrefetcherStorage {
  getItem(key: string): string | null;
  setItem(key: string, val: string): void;
}

export interface MarkovPrefetcherOptions {
  orders?: number[];
  minConfidence?: number;
  minHits?: number;
  maxInFlight?: number;
  topK?: number;
  idle?: boolean;
  autoPrefetch?: boolean;
  shouldPrefetch?: (chunkName: string) => boolean;
  storage?: MarkovPrefetcherStorage;
  storageKey?: string;
}

export interface MarkovPrediction {
  chunk: string;
  order: number;
  count: number;
  total: number;
  confidence: number;
  source: 'markov' | 'static';
}

export interface MarkovPrefetcherStats {
  orders: number[];
  history: string[];
  inFlightCount: number;
  inFlight: string[];
  maxInFlight: number;
  dispatches: number;
  hitsByOrder: Record<number, number>;
  staticFallbacks: number;
  tableSizes: Record<number, number>;
}

export interface MarkovPrefetcherState {
  orders: number[];
  tables: Record<number, Record<string, Record<string, number>>>;
}

export interface MarkovPrefetcher {
  record(chunkName: string): MarkovPrediction[];
  onChunkLoaded(chunkName: string): MarkovPrediction[];
  predict(opts?: { exclude?: Iterable<string>; limit?: number }): MarkovPrediction[];
  dispatchPrefetch(chunkName: string): boolean;
  getInFlightCount(): number;
  getInFlight(): string[];
  getHistory(): string[];
  exportState(): MarkovPrefetcherState;
  importState(snapshot: MarkovPrefetcherState): void;
  reset(): void;
  getStats(): MarkovPrefetcherStats;
}

/** Returns true when WebAssembly JSPI (`Suspending` + `promising`) is available. */
export function isJspiSupported(wasmApi?: typeof WebAssembly): boolean;

/** Instantiate a lazy-split module using WebAssembly JSPI with optional sync fallback. */
export function instantiateSplitWasmJSPI(
  primarySource: WasmSplitSource | Promise<WasmSplitSource>,
  loadSecondaryAsync: () => WasmSplitSource | Promise<WasmSplitSource>,
  userImports?: WebAssembly.Imports,
  options?: SplitJspiOptions,
): Promise<SplitJspiResult>;

/** Instantiate a split pair via precompiled ESM Wasm modules (zero runtime compilation). */
export function instantiateSplitWasmESM(
  primaryModuleOrUrl: WebAssembly.Module | { default: WebAssembly.Module } | string | URL | Promise<unknown>,
  loadSecondaryModuleOrUrl:
    | WebAssembly.Module
    | { default: WebAssembly.Module }
    | string
    | URL
    | (() => unknown),
  userImports?: WebAssembly.Imports,
  options?: SplitEsmOptions,
): Promise<SplitEsmResult>;

/** TAGE-inspired geometric-history-length Markov chunk prefetcher (`order 1, 2, 3`). */
export function createMarkovPrefetcher(
  staticPrefetchHints: Record<string, string[]> | Map<string, string[]> | null | undefined,
  prefetchFn?: (chunkName: string) => Promise<void> | void,
  options?: MarkovPrefetcherOptions,
): MarkovPrefetcher;
