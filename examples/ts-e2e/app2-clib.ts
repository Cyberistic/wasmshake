// App 2: TypeScript app using a C Wasm library (`c_lib.wasm`), calling ONLY `mathSquare` & `simdDot4`,
// plus an unrelated decoy object with colliding `c_hash_sparse` / `c_binop` properties!
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadCLib, mathSquare, simdDot4 } from './c_wrapper.ts';

const decoy = {
  c_hash_sparse: () => 999,
  c_binop: () => 888,
};

const here = dirname(fileURLToPath(import.meta.url));
const wasmPath = process.env.WASM_PATH || join(here, 'c_lib.shaken.wasm');
const exp = loadCLib(new Uint8Array(readFileSync(wasmPath)));

const result = {
  sq7: mathSquare(exp, 7),
  dot: simdDot4(exp, [1, 2, 3, 4], [10, 20, 30, 40]),
  decoyHash: decoy.c_hash_sparse(),
  decoyBinop: decoy.c_binop(),
};
console.log(JSON.stringify(result));
