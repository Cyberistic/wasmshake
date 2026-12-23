// Type declarations for `wasmshake/bisect` (`bisect.mjs`).
import type { ShakeWasmInProcessOptions, WasmshakeTrace } from './index.js';

export type {
  ShakeWasmInProcessOptions,
  WasmshakeIcfMode,
  WasmshakeTrace,
} from './index.js';

export interface BisectOptions extends Omit<ShakeWasmInProcessOptions, 'profile' | 'cfTrampolines'> {
  wasm: string;
  profile: string;
  test: string;
  mode?: 'funcs' | 'blocks' | 'data';
  out?: string;
  bin?: string | null;
  extraFlags?: string[];
  cfTrampolines?: boolean | string;
  timeoutMs?: number;
  verbose?: boolean;
}

export interface BisectResult {
  mode: 'funcs' | 'blocks' | 'data';
  culprits: number[];
  steps: number;
  coldPoolSize: number;
  keepFuncsFlag: string;
  patchedTrace: WasmshakeTrace;
  outPath?: string | null;
  verifiedPass: boolean;
  alreadyPassing: boolean;
  elapsedMs: number;
}

export function runBisect(options: BisectOptions): BisectResult;
