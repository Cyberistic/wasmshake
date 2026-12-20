export interface PrunedImport {
  module: string;
  name: string;
}

export interface WasmshakeReport {
  origBytes: number;
  outBytes: number;
  origFuncs: number;
  keptFuncs: number;
  origFuncImports: number;
  keptFuncImports: number;
  origTags: number;
  keptTags: number;
  origTypes: number;
  keptTypes: number;
  origGlobals: number;
  keptGlobals: number;
  origExports: number;
  keptExports: number;
  origTableSlots: number;
  liveTableSlots: number;
  prunedTableSlots: number;
  origDataBytes: number;
  keptDataBytes: number;
  dataZeroBytesTrimmed: number;
  devirtSigs: number;
  devirtSites: number;
  elapsedMs: number;
  prunedImports: PrunedImport[];
}

export interface AstExtractOptions {
  parse?: ((code: string) => unknown) | null;
  knownExports?: Iterable<string> | null;
}

export interface AstExtractResult {
  exports: string[] | null;
  failedOpen: boolean;
  reason: string | null;
  facadesAnalyzed: number;
  directExportRefs: number;
}

export interface ShakeWasmOptions {
  wasmPath: string;
  exportsList?: string[];
  binPath?: string;
  cacheDir?: string;
  pruneIndirectBySig?: boolean;
  closedTables?: boolean;
  trimDataZeros?: boolean;
  gcDataRelocs?: boolean;
  devirt?: boolean;
  devirtUnchecked?: boolean;
  trapStub?: boolean;
  stripCustom?: boolean;
  keepImports?: boolean;
}

export interface ShakeWasmResult {
  bytes: Buffer;
  report: WasmshakeReport;
  prunedImports: PrunedImport[];
  cacheKey: string;
  cacheHit: boolean;
}

export interface PluginReportEvent extends ShakeWasmResult {
  bundler: 'rollup' | 'esbuild';
  assetName: string;
  failedOpen: boolean;
  failReason: string | null;
  facadesAnalyzed: number;
  extractedExports: string[];
  strippedImportStubs: number;
}

export interface WasmshakePluginOptions extends Omit<ShakeWasmOptions, 'exportsList'> {
  assetName?: string;
  implicitExports?: string[];
  stripDeadImportStubs?: boolean;
  onReport?: ((event: PluginReportEvent) => void) | null;
}

export interface WasmshakeEsbuildOptions extends WasmshakePluginOptions {
  outWasmPath?: string | null;
}

export function extractWasmExportsFromAst(code: string, options?: AstExtractOptions): AstExtractResult;
export function getWasmModuleExports(wasmBytes: Uint8Array | Buffer): string[];
export function computeCacheKey(wasmBytes: Uint8Array | Buffer, exportsList?: string[], flags?: Record<string, unknown>): string;
export function shakeWasmCached(options: ShakeWasmOptions): ShakeWasmResult;
export function stripDeadWasmImportStubs(
  code: string,
  prunedImports: PrunedImport[],
  parse?: ((code: string) => unknown) | null,
): { code: string; strippedCount: number };
export function wasmshakeVitePlugin(options: WasmshakePluginOptions): {
  name: string;
  configResolved(config: { command: string }): void;
  generateBundle(outputOptions: unknown, bundle: Record<string, unknown>): void;
};
export function wasmshakeEsbuildPlugin(options: WasmshakeEsbuildOptions): {
  name: string;
  setup(build: unknown): void;
};
