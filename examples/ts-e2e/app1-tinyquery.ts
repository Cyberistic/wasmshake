// App 1: Real TypeScript app importing TinyQuery's real unmodified `tq.ts` wrapper,
// calling ONLY `transpile()`, alongside an unrelated `Fake` class with colliding method names
// (`build`, `queryParquet`, `schemaDiff`) to prove ZERO false positives!
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { loadTinyQuerySync } from '/Users/cyberistic/Documents/tinyquery/frontends/wasm/tq.ts';

class Fake {
  build() {
    return 'fake-build';
  }
  queryParquet() {
    return ['fake-parquet'];
  }
  schemaDiff() {
    return { fake: true };
  }
}

const here = dirname(fileURLToPath(import.meta.url));
const wasmPath = process.env.WASM_PATH || join(here, 'tq.shaken.wasm');
const wasmBytes = new Uint8Array(readFileSync(wasmPath));

const tq = loadTinyQuerySync(wasmBytes);
const pg = tq.transpile('SELECT name, age FROM users WHERE age > 30', 'postgres');
const sq = tq.transpile('SELECT name, age FROM users WHERE age > 30', 'sqlite');

const decoy = new Fake();
const output = {
  pg,
  sq,
  fakeBuild: decoy.build(),
  fakeParquet: decoy.queryParquet(),
  fakeDiff: decoy.schemaDiff(),
};
console.log(JSON.stringify(output));
