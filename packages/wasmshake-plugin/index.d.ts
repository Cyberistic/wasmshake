export interface PrunedImport {
  module: string;
  name: string;
}

export type WasmshakeEngine = 'auto' | 'native' | 'wasm';
export type WasmshakeIcfMode = boolean | 'none' | 'safe' | 'all';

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
  relocTableApplied?: boolean;
  relocDeadDataSyms?: number;
  relocZeroedDataBytes?: number;
  icfFoldedFuncs?: number;
  icfSavedCodeBytes?: number;
  devirtSigs: number;
  devirtSites: number;
  profileApplied?: boolean;
  profileHotFuncs?: number;
  profileColdFuncs?: number;
  profileColdStubs?: number;
  profileDataZeroedBytes?: number;
  profilePrunedBlocks?: number;
  profileFoldedColdCalls?: number;
  profileTruncatedTails?: number;
  compactNopsStripped?: number;
  compactLocalsRemoved?: number;
  optPeepholeEdits?: number;
  optDaeFuncs?: number;
  optDaeParams?: number;
  optInlinedFuncs?: number;
  optInlinedSites?: number;
  optBytesSaved?: number;
  superoptRuns?: number;
  superoptBytesSaved?: number;
  inlinedMathImports?: number;
  trampolines?: CfTrampolineManifest;
  reorderedFuncs?: boolean;
  elapsedMs: number;
  engine?: 'native' | 'wasm';
  prunedImports: PrunedImport[];
}

export interface WasmshakeDataTrace {
  min: number;
  max: number;
  block_size: number;
  num_blocks: number;
  touched_blocks: number[];
}

export interface WasmshakeBlockTrace {
  min_func: number;
  min_arm: number;
  num_sites: number;
  executed_sites: number[];
}

export interface WasmshakeMemHwmTrace {
  max_addr: number;
  mem_pages: number;
}

export interface WasmshakeTrace {
  definedFuncs: number;
  executed_funcs: number[];
  data_trace?: WasmshakeDataTrace;
  block_trace?: WasmshakeBlockTrace;
  mem_hwm?: WasmshakeMemHwmTrace;
}

export interface InstrumentWasmOptions {
  traceData?: boolean;
  dataBlockSize?: number;
  traceBlocks?: boolean;
  minBlockFunc?: number;
  minBlockArm?: number;
  traceMemHwm?: boolean;
}

export interface InstrumentReport {
  origBytes: number;
  outBytes: number;
  numFuncs: number;
  maskWords: number;
  dataMin?: number;
  dataMax?: number;
  dataBlockSize?: number;
  dataNumBlocks?: number;
  dataMaskWords?: number;
  blockSites?: number;
  blockMaskWords?: number;
  memHwmEnabled?: boolean;
  elapsedMs: number;
  engine: 'wasm';
}

export interface SplitReport {
  origBytes: number;
  primaryBytes: number;
  secondaryBytes: number;
  origFuncs: number;
  hotFuncs: number;
  entryColdFuncs: number;
  secColdFuncs: number;
  deadFuncs: number;
  hotExportsForSecondary: number;
  coldDataMovedBytes?: number;
  elapsedMs: number;
  engine: 'wasm';
}

export interface SplitRuntimeStats {
  secondaryLoaded: boolean;
  loadCount: number;
  secondaryCompileMs: number;
  hasSecondaryInstance: boolean;
}

export interface SplitInstanceResult {
  module: WebAssembly.Module;
  instance: WebAssembly.Instance;
  getStats(): SplitRuntimeStats;
}

export interface MultiSplitChunkMeta {
  id: number;
  name: string;
  file: string;
  bytes: number;
  funcCount: number;
  trampolineCount: number;
  slotBase: number;
  exports: string[];
  prefetchHints: string[];
}

export interface MultiSplitManifest {
  version: number;
  primary: string;
  origBytes: number;
  primaryBytes: number;
  hotFuncs: number;
  deadFuncs: number;
  trampolines: number;
  hotExports: string[];
  chunks: MultiSplitChunkMeta[];
  funcToChunk: Record<string, string>;
}

export interface MultiSplitRuntimeStats {
  loadedChunks: string[];
  loadCount: number;
  totalCompileMs: number;
  prefetchedChunks: string[];
}

export interface MultiSplitInstanceResult<TExports = WebAssembly.Exports> {
  readonly module: WebAssembly.Module;
  readonly instance: WebAssembly.Instance & { readonly exports: TExports };
  readonly exports: TExports;
  loadedChunks(): readonly string[];
  prefetchChunk(chunkName: string): Promise<void>;
  getStats(): MultiSplitRuntimeStats;
}

export interface GenerateDtsOptions {
  moduleName?: string;
  splitManifest?: MultiSplitManifest | string | null;
}

export interface DefragInProcessOptions {
  defragRelocs?: boolean;
  shrinkMemoryMin?: number | 'auto' | null;
  stackSize?: number;
  profile?: WasmshakeTrace | string | null;
  exportsList?: string[];
  pruneIndirectBySig?: boolean;
  closedTables?: boolean;
  trimDataZeros?: boolean;
  opt?: boolean;
  stripCustom?: boolean;
}

export interface DefragReport {
  origBytes: number;
  outBytes: number;
  origMemMin: number;
  outMemMin: number;
  origMemBytes: number;
  outMemBytes: number;
  origDataSpan: number;
  outDataSpan: number;
  liveDataSyms: number;
  deadDataSyms: number;
  clustersPacked: number;
  codeRelocsFixed: number;
  dataRelocsFixed: number;
  globalRelocsFixed: number;
  globalsUpdated: number;
  relocsDefragged: boolean;
  memMinShrunk: boolean;
  elapsedMs: number;
  engine: 'wasm';
}

export interface ToJsOptions {
  tightMemory?: boolean;
}

export interface ToJsReport {
  origBytes: number;
  outJsBytes: number;
  outDtsBytes: number;
  funcCount: number;
  importCount: number;
  exportCount: number;
  wasmMinBytes: number;
  jsInitialBytes: number;
  usesMemPages: boolean;
  elapsedMs: number;
  engine: 'wasm';
}

export interface BridgeOptions {
  wasmPath?: string;
}

export interface BridgeReport {
  origBytes: number;
  outMjsBytes: number;
  outDtsBytes: number;
  hasMemory: boolean;
  memoryExport: string;
  allocExport: string;
  freeExport: string;
  ptrExports: number;
  funcPassthroughs: number;
  elapsedMs: number;
  engine: 'wasm';
}

export interface GpuLiftReport {
  funcName: string;
  funcIdx: number;
  isSimd: boolean;
  elemStride: number;
  workgroupSize: number;
  bufferCount: number;
  uniformCount: number;
  lenParamIdx: number;
  lenDivFactor: number;
  outWgslBytes: number;
  outTsBytes: number;
  elapsedMs: number;
  engine: 'wasm';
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
  classesAnalyzed?: number;
  classMethodsPruned?: number;
  directExportRefs: number;
}

export interface ShakeWasmInProcessOptions {
  exportsList?: string[];
  pruneIndirectBySig?: boolean;
  closedTables?: boolean;
  trimDataZeros?: boolean;
  gcDataRelocs?: boolean;
  icf?: WasmshakeIcfMode;
  devirt?: boolean;
  devirtUnchecked?: boolean;
  trapStub?: boolean;
  stripCustom?: boolean;
  keepImports?: boolean;
  strictExports?: boolean;
  profile?: WasmshakeTrace | number[] | string;
  gcDataProfile?: boolean;
  pruneColdBlocks?: boolean;
  opt?: boolean;
  superopt?: boolean;
  inlineImports?: boolean;
  cfTrampolines?: boolean;
  reorderFuncs?: boolean;
}

export interface ExposeGlobalsReport {
  origBytes: number;
  outBytes: number;
  exposedGlobals: number;
  exposedMemory: boolean;
  elapsedMs: number;
  engine: 'wasm';
}

export interface PreinitOptions {
  noopFuncs?: string[];
  dropStart?: boolean;
}

export interface PreinitReport {
  origBytes: number;
  outBytes: number;
  memPages: number;
  patchedGlobals: number;
  noopedFuncs: number;
  droppedStart: boolean;
  dataSegments: number;
  dataBytes: number;
  elapsedMs: number;
  engine: 'wasm';
}

export interface CaptureSnapshotOptions {
  wasmBytes?: Uint8Array;
  memory?: WebAssembly.Memory;
}

export interface PreinitInitCallbackResult<T = unknown> {
  instance: WebAssembly.Instance;
  memory?: WebAssembly.Memory;
  result?: T;
}

export interface PreinitWasmResult<T = unknown> {
  bytes: Uint8Array;
  snapshotBytes: Uint8Array;
  report: PreinitReport;
  initResult: T;
}

export interface ShakeWasmInProcessResult {
  bytes: Uint8Array;
  report: WasmshakeReport;
  prunedImports: PrunedImport[];
  engine: 'wasm';
}

export interface ShakeWasmOptions extends ShakeWasmInProcessOptions {
  wasmPath: string;
  binPath?: string | null;
  engine?: WasmshakeEngine;
  cacheDir?: string;
}

export interface ShakeWasmResult {
  bytes: Uint8Array;
  report: WasmshakeReport;
  prunedImports: PrunedImport[];
  cacheKey: string;
  cacheHit: boolean;
  engine: string;
}

export interface PluginReportEvent extends ShakeWasmResult {
  bundler: 'rollup' | 'esbuild';
  assetName: string;
  failedOpen: boolean;
  failReason: string | null;
  facadesAnalyzed: number;
  extractedExports: string[];
  strippedImportStubs: number;
  dtsEmitted?: boolean;
}

export interface WasmshakePluginOptions extends Omit<ShakeWasmOptions, 'exportsList'> {
  assetName?: string;
  implicitExports?: string[];
  stripDeadImportStubs?: boolean;
  emitDts?: boolean | string;
  onReport?: ((event: PluginReportEvent) => void) | null;
}

export interface WasmshakeEsbuildOptions extends WasmshakePluginOptions {
  outWasmPath?: string | null;
}

export function extractWasmExportsFromAst(code: string, options?: AstExtractOptions): AstExtractResult;
export function getWasmModuleExports(wasmBytes: Uint8Array): string[];
export function computeCacheKey(wasmBytes: Uint8Array, exportsList?: string[], flags?: Record<string, unknown>): string;
export function shakeWasmInProcess(wasmBytes: Uint8Array, options?: ShakeWasmInProcessOptions): ShakeWasmInProcessResult;
/** Check that `shakenBytes` returns the original's result or traps, never a different answer (same as `wasmshake verify-shake`). */
export function verifyShakeInProcess(
  origBytes: Uint8Array,
  shakenBytes: Uint8Array,
  options?: { hostTableCalls?: boolean },
): { ok: true } | { ok: false; reason: string };
export function instrumentWasmInProcess(
  wasmBytes: Uint8Array,
  options?: InstrumentWasmOptions,
): { bytes: Uint8Array; report: InstrumentReport; engine: 'wasm' };
export function splitWasmInProcess(
  wasmBytes: Uint8Array,
  profile: WasmshakeTrace | number[] | string,
  options?: Omit<ShakeWasmInProcessOptions, 'profile' | 'icf' | 'devirt' | 'devirtUnchecked' | 'trapStub' | 'pruneColdBlocks' | 'opt' | 'reorderFuncs'>,
): { primaryBytes: Uint8Array; secondaryBytes: Uint8Array; report: SplitReport; engine: 'wasm' };
export function exposeGlobalsInProcess(
  wasmBytes: Uint8Array,
): { bytes: Uint8Array; report: ExposeGlobalsReport; engine: 'wasm' };
export function preinitWasmInProcess(
  wasmBytes: Uint8Array,
  snapshotBytes: Uint8Array,
  options?: PreinitOptions,
): { bytes: Uint8Array; report: PreinitReport; engine: 'wasm' };
export function generateDtsInProcess(
  wasmBytes: Uint8Array,
  options?: GenerateDtsOptions,
): string;
export function defragInProcess(
  wasmBytes: Uint8Array,
  options?: DefragInProcessOptions,
): { bytes: Uint8Array; report: DefragReport; engine: 'wasm' };
export function toJsInProcess(
  wasmBytes: Uint8Array,
  options?: ToJsOptions,
): { js: string; dts: string; report: ToJsReport; engine: 'wasm' };
export function bridgeInProcess(
  wasmBytes: Uint8Array,
  options?: BridgeOptions,
): { mjs: string; dts: string; report: BridgeReport; engine: 'wasm' };
export function gpuLiftInProcess(
  wasmBytes: Uint8Array,
  funcName: string,
): { wgsl: string; ts: string; report: GpuLiftReport; engine: 'wasm' };
export function parseGlobalValtypes(wasmBytes: Uint8Array): Map<number, number>;
export function captureSnapshotFromInstance(
  instance: WebAssembly.Instance,
  options?: CaptureSnapshotOptions,
): Uint8Array;
export function preinitWasm<T = unknown>(
  wasmBytes: Uint8Array,
  runInit: (exposedBytes: Uint8Array) => Promise<PreinitInitCallbackResult<T>> | PreinitInitCallbackResult<T>,
  options?: PreinitOptions,
): Promise<PreinitWasmResult<T>>;
export function extractTraceFromInstance(instance: WebAssembly.Instance): WasmshakeTrace;
export function resetTraceOnInstance(instance: WebAssembly.Instance): void;
export function isSplitPrimaryModule(mod: WebAssembly.Module): boolean;
/** `onColdLoad(stack)` runs once when the secondary loads; the stack names the trampoline (`wasmshake heal --secondary`). */
export interface SplitInstanceOptions {
  onColdLoad?: (stack: string | undefined) => void;
}
/** Split pair from precompiled modules only (no runtime compilation; Cloudflare Workers). */
export function instantiateSplitModulesSync(
  primaryModule: WebAssembly.Module,
  secondaryModule: WebAssembly.Module,
  baseImports?: WebAssembly.Imports,
  options?: SplitInstanceOptions,
): { instance: WebAssembly.Instance };
export function instantiateSplitWasmSync(
  primarySource: BufferSource | WebAssembly.Module,
  loadSecondarySource: () => BufferSource | WebAssembly.Module,
  baseImports?: WebAssembly.Imports,
  options?: SplitInstanceOptions,
): SplitInstanceResult;
export function instantiateSplitWasm(
  primarySource: BufferSource | WebAssembly.Module,
  loadSecondarySource: () => BufferSource | WebAssembly.Module,
  baseImports?: WebAssembly.Imports,
  options?: SplitInstanceOptions,
): Promise<SplitInstanceResult>;
export function instantiateMultiSplitWasmSync<TExports = WebAssembly.Exports>(
  primarySource: BufferSource | WebAssembly.Module,
  manifest: MultiSplitManifest,
  loadChunkBytes: (chunk: MultiSplitChunkMeta) => BufferSource | WebAssembly.Module,
  baseImports?: WebAssembly.Imports,
): MultiSplitInstanceResult<TExports>;
export function instantiateMultiSplitWasm<TExports = WebAssembly.Exports>(
  primarySource: BufferSource | WebAssembly.Module,
  manifest: MultiSplitManifest,
  loadChunkBytes: (chunk: MultiSplitChunkMeta) => BufferSource | WebAssembly.Module,
  baseImports?: WebAssembly.Imports,
): Promise<MultiSplitInstanceResult<TExports>>;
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
export interface AutoOptions {
  wasm: string;
  run: string;
  out: string;
  split?: boolean;
  preinit?: boolean;
  binPath?: string;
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
  dtsBytes: number;
  split: {
    primaryPath: string;
    secondaryPath: string;
    primaryBytes: number;
    secondaryBytes: number;
  } | null;
  parityPassed: boolean;
  origRunMs: number;
  shakenRunMs: number;
  origStdoutHash: string;
  shakenStdoutHash: string;
  elapsedMs: number;
}

export function runAuto(options: AutoOptions): { report: AutoReport; markdown: string };
export function formatAutoMarkdown(report: AutoReport): string;

export interface BisectOptions {
  wasm: string;
  profile: string;
  test: string;
  mode?: 'funcs' | 'blocks' | 'data';
  out?: string;
  bin?: string;
  extraFlags?: string[];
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

export interface CfTrampolineSigRange {
  readonly baseSlot: number;
  readonly count: number;
}

export interface CfTrampolineManifest {
  readonly baseSlot: number;
  readonly totalSlots: number;
  readonly createdTable?: boolean | undefined;
  readonly sigs: Readonly<Record<string, CfTrampolineSigRange>>;
}

export type CfTrampolineManifestInput =
  | CfTrampolineManifest
  | { readonly trampolines: CfTrampolineManifest }
  | Readonly<Record<string, CfTrampolineSigRange>>;

export interface CfTrampolineRuntime {
  readonly imports: {
    readonly __ws_cb: Readonly<Record<string, (slot: number, ...args: never[]) => unknown>>;
  };
  addFunction(fn: (...args: any[]) => unknown, sig: string): number;
  removeFunction(slot: number): void;
  activeSlots(): number[];
}

export function createCfTrampolineRuntime(manifest: CfTrampolineManifestInput): CfTrampolineRuntime;
export function patchEmscriptenForWorkers(jsSource: string): string;

export function wasmshakeEsbuildPlugin(options: WasmshakeEsbuildOptions): {
  name: string;
  setup(build: unknown): void;
};
