// Example browser/edge app that imports TinyQuery's wrapper and only uses
// `ping`, `transpile`, and `schemaDiff` (no Parquet, no WCOJ tables, no query builder).
import { loadTinyQuery } from '/Users/cyberistic/Documents/tinyquery/frontends/wasm/tq.js';

export async function runDemo(wasmBytes) {
  const tq = await loadTinyQuery(wasmBytes);
  // Note: queryParquet in a comment must NOT be pulled in!
  const note = "queryTables in a string literal must NOT be pulled in!";
  const pong = tq.ping();
  const pg = tq.transpile('SELECT name, age FROM users WHERE age > 30', 'postgres');
  const diff = tq.schemaDiff(
    {
      from: { tables: [{ table: 'users', cols: [{ name: 'id', type: 'INT', nullable: false }], keys: [{ kind: 'primary', cols: ['id'] }] }] },
      to: { tables: [{ table: 'users', cols: [{ name: 'id', type: 'INT', nullable: false }, { name: 'bio', type: 'TEXT', nullable: true }], keys: [{ kind: 'primary', cols: ['id'] }] }] },
    },
    'postgres',
  );
  return { pong, pg, diff, note };
}
