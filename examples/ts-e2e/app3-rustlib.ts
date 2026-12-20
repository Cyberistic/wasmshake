// App 3: TypeScript app using a Rust Wasm library (`rust_lib_stripped.wasm`),
// calling ONLY `rustScale` (pruning `core::fmt::flt2dec` dragon float formatter + `dlmalloc`!).
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadRustLib, rustScale } from './rust_wrapper.ts';

const here = dirname(fileURLToPath(import.meta.url));
const wasmPath = process.env.WASM_PATH || join(here, 'rust_lib.shaken.wasm');
const exp = loadRustLib(new Uint8Array(readFileSync(wasmPath)));

const result = {
  lin: rustScale(exp, 0, 10),
  quad: rustScale(exp, 1, 9),
};
console.log(JSON.stringify(result));
