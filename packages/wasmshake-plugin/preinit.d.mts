// Type declarations for `wasmshake/preinit` (`preinit.mjs`).
import type {
  CaptureSnapshotOptions,
  PreinitInitCallbackResult,
  PreinitOptions,
  PreinitWasmResult,
} from './index.js';

export {
  exposeGlobalsInProcess,
  preinitWasmInProcess,
  type ExposeGlobalsReport,
  type PreinitOptions,
  type PreinitReport,
  type CaptureSnapshotOptions,
  type PreinitInitCallbackResult,
  type PreinitWasmResult,
} from './index.js';

export interface PreinitWasmOptions extends PreinitOptions {
  /** Freeze `Date.now`, `performance.now`, `Math.random`, and `crypto.getRandomValues` during `runInit` (default: `true`). */
  deterministicHost?: boolean;
  /** Opt-out shorthand for `deterministicHost: false`. */
  allowNondeterministic?: boolean;
}

export function parseGlobalValtypes(wasmBytes: Uint8Array): Map<number, number>;

export function captureSnapshotFromInstance(
  instance: WebAssembly.Instance,
  options?: CaptureSnapshotOptions,
): Uint8Array;

export function preinitWasm<T = unknown>(
  wasmBytes: Uint8Array,
  runInit: (exposedBytes: Uint8Array) => Promise<PreinitInitCallbackResult<T>> | PreinitInitCallbackResult<T>,
  options?: PreinitWasmOptions,
): Promise<PreinitWasmResult<T>>;
