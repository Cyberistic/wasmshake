export interface AvifEncodeOptions {
  quality: number;
  qualityAlpha: number;
  denoiseLevel: number;
  tileRowsLog2: number;
  tileColsLog2: number;
  speed: number;
  subsample: number;
  chromaDeltaQ: boolean;
  sharpness: number;
  enableSharpYUV: boolean;
  tune: number;
  bitDepth: number;
}

export interface AvifEncModule {
  encode(
    data: Uint8Array | Uint8ClampedArray,
    width: number,
    height: number,
    options: AvifEncodeOptions,
  ): Uint8Array | null;
}

export default function createAvifEnc(moduleArg?: {
  instantiateWasm?: (
    imports: WebAssembly.Imports,
    receiveInstance: (instance: WebAssembly.Instance, module?: WebAssembly.Module) => void,
  ) => Record<string, unknown>;
}): Promise<AvifEncModule>;
