// Type declarations for `wasmshake/parse-wasm` (`parse-wasm.mjs`).

export type WasmExternalKind = 'function' | 'table' | 'memory' | 'global' | 'tag';

export interface WasmImportDescriptor {
  module: string;
  name: string;
  kind: WasmExternalKind;
  typeIndex: number | null;
}

export interface WasmExportDescriptor {
  name: string;
  kind: WasmExternalKind;
  index: number;
}

export type WasmParsedType =
  | { kind: 'func'; params: string[]; results: string[] }
  | { kind: 'struct' | 'array' };

export interface WasmInterface {
  imports: WasmImportDescriptor[];
  exports: WasmExportDescriptor[];
  funcNames: Map<number, string>;
  types: WasmParsedType[];
}

/**
 * Pure-JS zero-dependency WebAssembly binary interface parser.
 * Reads magic/version, Type, Import, Export, and Custom `name` sections with strict
 * LEB128 and section bounds checking.
 */
export function parseWasmInterface(bytes: Uint8Array | ArrayBuffer | ArrayBufferView): WasmInterface;

export default parseWasmInterface;
