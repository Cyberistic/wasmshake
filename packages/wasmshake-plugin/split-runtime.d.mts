// Types for `split-runtime.mjs` when imported by path (the package export `wasmshake/split` uses index.d.ts).
export {
  extractTraceFromInstance,
  resetTraceOnInstance,
  isSplitPrimaryModule,
  instantiateSplitModulesSync,
  instantiateSplitWasmSync,
  instantiateSplitWasm,
  instantiateMultiSplitWasmSync,
  instantiateMultiSplitWasm,
  type SplitInstanceOptions,
} from './index.js';
