export interface HeifImageHandle {
  get_width(): number;
  get_height(): number;
  display(
    imageData: { data: Uint8ClampedArray; width: number; height: number },
    callback: (displayData: { data: Uint8ClampedArray; width: number; height: number } | null) => void,
  ): void;
  free?(): void;
}

export interface LibHeifModule {
  HeifDecoder: new () => {
    decode(buffer: Uint8Array): HeifImageHandle[];
  };
  HEAPU8?: Uint8Array;
}

export default function createLibHeif(moduleArg?: {
  instantiateWasm?: (
    imports: WebAssembly.Imports,
    receiveInstance: (instance: WebAssembly.Instance, module?: WebAssembly.Module) => void,
  ) => Record<string, unknown>;
}): LibHeifModule;
