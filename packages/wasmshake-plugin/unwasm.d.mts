// Type declarations for `wasmshake/unwasm` (`unwasm.mjs`).
import type { WasmshakeReport } from './index.js';

export interface PrunedWasmImport {
  module: string;
  name: string;
}

export interface FixedPointChunk {
  fileName?: string;
  code: string;
}

export interface FixedPointShakeResult {
  bytes: Uint8Array;
  report?: WasmshakeReport | Record<string, unknown> | null;
  prunedImports?: PrunedWasmImport[];
}

export interface FixedPointDceOptions {
  chunks: Array<FixedPointChunk | string>;
  wasmBytes: Uint8Array | ArrayBuffer | ArrayBufferView;
  shakeFn?: ((wasmBytes: Uint8Array, exportsList: string[]) => FixedPointShakeResult) | null;
  parseFn?: ((code: string) => unknown) | null;
  implicitExports?: string[];
  maxIterations?: number;
  stripDeadImportStubs?: boolean;
  pruneLocalHelpers?: boolean;
}

export interface FixedPointIterationLog {
  iteration: number;
  exports: string[];
  exportsCount: number;
  prunedImportsCount: number;
  newPrunedImportsCount: number;
  strippedStubs: number;
  prunedHelpers: number;
}

export interface FixedPointDceResult {
  bytes: Uint8Array;
  report: WasmshakeReport | Record<string, unknown> | null;
  prunedImports: PrunedWasmImport[];
  extractedExports: string[];
  failedOpen: boolean;
  failReason: string | null;
  facadesAnalyzed: number;
  iterations: number;
  converged: boolean;
  history: FixedPointIterationLog[];
  strippedImportStubs: number;
  prunedHelperCount: number;
  prunedHelpers: string[];
  chunks: Array<FixedPointChunk | string>;
}

export interface WasmshakeUnwasmReport extends FixedPointDceResult {
  bundler: 'unwasm';
  fileName: string;
  originalBytes: number;
  shakenBytes: number;
  dtsEmitted: boolean;
  dtsFileName: string | null;
}

export interface WasmshakeUnwasmOptions {
  include?: RegExp | ((fileName: string) => boolean) | null;
  exclude?: RegExp | ((fileName: string) => boolean) | null;
  implicitExports?: string[];
  fixedPoint?: boolean;
  maxIterations?: number;
  stripDeadImportStubs?: boolean;
  pruneLocalHelpers?: boolean;
  emitDts?: boolean | ((fileName: string) => string);
  shakeFn?: ((wasmBytes: Uint8Array, exportsList: string[]) => FixedPointShakeResult) | null;
  generateDtsFn?: ((wasmBytes: Uint8Array) => string) | null;
  pruneIndirectBySig?: boolean;
  closedTables?: boolean;
  trimDataZeros?: boolean;
  gcDataRelocs?: boolean;
  icf?: boolean | 'safe' | 'all';
  devirt?: boolean;
  devirtUnchecked?: boolean;
  trapStub?: boolean;
  stripCustom?: boolean;
  keepImports?: boolean;
  strictExports?: boolean;
  profile?: string | Record<string, unknown>;
  gcDataProfile?: boolean;
  pruneColdBlocks?: boolean;
  opt?: boolean;
  superopt?: boolean;
  inlineImports?: boolean;
  cfTrampolines?: boolean;
  reorderFuncs?: boolean;
  onReport?: ((report: WasmshakeUnwasmReport) => void) | null;
}

export interface WasmshakeUnwasmPlugin {
  name: string;
  configResolved(config: { command?: string }): void;
  generateBundle(
    this: { parse?: (code: string) => unknown; emitFile?: (file: { type: 'asset'; fileName: string; source: string | Uint8Array }) => void },
    outputOptions: unknown,
    bundle: Record<string, { type: string; fileName: string; code?: string; source?: Uint8Array | string }>,
  ): void;
}

export interface NitroLike {
  hooks: {
    hook(
      name: 'rollup:before',
      cb: (nitro: unknown, rollupConfig: { plugins?: unknown[] }) => void,
    ): void;
  };
}

export interface WasmshakeNitroModule {
  name: string;
  setup(nitro: NitroLike): void;
}

export function pruneDeadLocalHelpers(
  code: string,
  seedNames: Iterable<string>,
  parseFn?: ((code: string) => unknown) | null,
): { code: string; prunedHelpers: string[] };

export function runFixedPointDce(options: FixedPointDceOptions): FixedPointDceResult;

export function wasmshakeUnwasmPlugin(options?: WasmshakeUnwasmOptions): WasmshakeUnwasmPlugin;

export function wasmshakeNitroModule(options?: WasmshakeUnwasmOptions): WasmshakeNitroModule;

export default wasmshakeUnwasmPlugin;
