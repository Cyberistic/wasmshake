// Generic modular TypeScript wrapper for our C Wasm library (`corpus/c_lib.wasm`).
export interface CLibExports {
  memory: WebAssembly.Memory;
  c_math_square(x: number): number;
  c_binop(which: number, a: number, b: number): number;
  c_hash_sparse(algo: number): bigint;
  c_simd_dot4(a0: number, a1: number, a2: number, a3: number, b0: number, b1: number, b2: number, b3: number): number;
  c_check_sparse(): number;
}

export function loadCLib(wasmBytes: Uint8Array): CLibExports {
  const mod = new WebAssembly.Module(wasmBytes as BufferSource);
  const inst = new WebAssembly.Instance(mod);
  return inst.exports as unknown as CLibExports;
}

export function mathSquare(exp: CLibExports, x: number): number {
  return exp.c_math_square(x);
}

export function binop(exp: CLibExports, which: number, a: number, b: number): number {
  return exp.c_binop(which, a, b);
}

export function hashSparse(exp: CLibExports, algo: number): bigint {
  return exp.c_hash_sparse(algo);
}

export function simdDot4(
  exp: CLibExports,
  a: [number, number, number, number],
  b: [number, number, number, number],
): number {
  return exp.c_simd_dot4(a[0], a[1], a[2], a[3], b[0], b[1], b[2], b[3]);
}
