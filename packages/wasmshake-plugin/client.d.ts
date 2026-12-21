/// <reference types="vite/client" />

declare module "*.wasm?shake" {
  export interface ShakenWasmModule {
    readonly default: string;
    instantiate(
      imports?: WebAssembly.Imports | undefined,
    ): Promise<WebAssembly.WebAssemblyInstantiatedSource>;
  }
  const wasmUrl: string;
  export default wasmUrl;
  export function instantiate(
    imports?: WebAssembly.Imports | undefined,
  ): Promise<WebAssembly.WebAssemblyInstantiatedSource>;
}
