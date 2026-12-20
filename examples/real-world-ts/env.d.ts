// Minimal ambient declarations so `tsc --noEmit` succeeds cleanly across all 8 showcase scripts.
declare module 'node:fs' {
  export function readFileSync(path: string): Uint8Array;
  export function readFileSync(path: string, encoding: 'utf8'): string;
}
declare const process: { env: Record<string, string | undefined> };

export interface TinyQueryInstance {
  transpile(sql: string, dialect: 'postgres' | 'sqlite' | 'mysql' | 'duckdb'): string;
  schemaDiff?(spec: unknown, dialect: string): unknown;
  queryParquet?(bytes: Uint8Array, sql: string): unknown;
}

export interface PhotonImageLike {
  get_raw_pixels(): Uint8Array;
  free(): void;
}
export interface PhotonModule {
  PhotonImage: new (bytes: Uint8Array, width: number, height: number) => PhotonImageLike;
  resize(img: PhotonImageLike, width: number, height: number, samplingFilter: number): PhotonImageLike;
  grayscale(img: PhotonImageLike): void;
}

export interface HeifImage {
  get_width(): number;
  get_height(): number;
  display(
    out: { data: Uint8ClampedArray; width: number; height: number },
    cb: (displayData: { data: Uint8ClampedArray } | null) => void,
  ): void;
}
export interface LibHeifModule {
  HeifDecoder: new () => { decode(buffer: Uint8Array): HeifImage[] };
}

export interface OrtTensor {
  data: Float32Array;
}
export interface OrtSession {
  run(feeds: Record<string, OrtTensor>): Promise<Record<string, OrtTensor>>;
}
export interface OrtModule {
  env: { wasm: { numThreads: number; proxy: boolean; wasmBinary?: Uint8Array } };
  Tensor: new (type: 'float32', data: Float32Array, dims: readonly number[]) => OrtTensor;
  InferenceSession: {
    create(model: Uint8Array, opts: { executionProviders: string[] }): Promise<OrtSession>;
  };
}

export interface TfTensor {
  dataSync(): Float32Array;
}
export interface TfModule {
  setBackend(name: string): Promise<boolean>;
  ready(): Promise<void>;
  tidy<T>(fn: () => T): T;
  tensor4d(values: Float32Array, shape: [number, number, number, number]): TfTensor;
  conv2d(x: TfTensor, filter: TfTensor, strides: number, pad: 'same' | 'valid'): TfTensor;
  relu(x: TfTensor): TfTensor;
  maxPool(x: TfTensor, filterSize: number, strides: number, pad: 'same' | 'valid'): TfTensor;
}

export interface MagickImage {
  resize(width: number, height: number): void;
  grayscale(): void;
  write(format: string, cb: (data: Uint8Array) => void): void;
}
export interface MagickModule {
  initializeImageMagick(wasmBytes: Uint8Array): Promise<void>;
  MagickFormat: { Rgba: string };
  MagickReadSettings: new () => { width: number; height: number; format: string };
  ImageMagick: {
    read(data: Uint8Array, settings: unknown, cb: (img: MagickImage) => void): void;
  };
}

export interface SwcModule {
  initSync(opts: { module: WebAssembly.Module }): void;
  transformSync(
    code: string,
    opts: { jsc: { parser: { syntax: 'typescript' }; target: 'es2022' } },
  ): { code: string };
}

export interface HighlighterModule {
  initHighlighter(wasmBytes: Uint8Array): void;
  highlightTypeScript(src: string): string;
  highlightSQL(src: string): string;
}
