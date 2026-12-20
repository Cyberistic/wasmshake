// Generic modular TypeScript wrapper for our Rust Wasm library (`corpus/rust_lib_stripped.wasm`).
export interface RustLibExports {
  memory: WebAssembly.Memory;
  rust_scale(mode: number, x: number): number;
  rust_format_hash(mode: number, val: number): number;
  rust_sort_checksum(n: number): number;
  rust_check_sparse(): number;
}

export function loadRustLib(wasmBytes: Uint8Array): RustLibExports {
  const mod = new WebAssembly.Module(wasmBytes as BufferSource);
  const inst = new WebAssembly.Instance(mod);
  return inst.exports as unknown as RustLibExports;
}

export function rustScale(exp: RustLibExports, mode: number, x: number): number {
  return exp.rust_scale(mode, x);
}

export function rustFormatHash(exp: RustLibExports, mode: number, val: number): number {
  return exp.rust_format_hash(mode, val);
}

export function rustSortChecksum(exp: RustLibExports, n: number): number {
  return exp.rust_sort_checksum(n);
}
