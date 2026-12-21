export interface MozJpegDecModule {
  decode(
    data: Uint8Array,
    preserveOrientation: boolean,
  ): { readonly data: Uint8ClampedArray; readonly width: number; readonly height: number } | null;
}

export default function createMozJpegDec(moduleArg?: {
  instantiateWasm?: (
    imports: WebAssembly.Imports,
    receiveInstance: (instance: WebAssembly.Instance, module?: WebAssembly.Module) => void,
  ) => Record<string, unknown>;
}): Promise<MozJpegDecModule>;
