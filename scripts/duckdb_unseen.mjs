#!/usr/bin/env node
// Run SQL the DuckDB profile never saw against the original duckdb-eh.wasm and shaken builds, and
// compare results. Each query runs in a fresh process with a fresh database.
//   node scripts/duckdb_unseen.mjs name=path.wasm [name=path.wasm ...]
// Outcomes per query: same (identical rows, or the identical error), trap (wasm trap / RuntimeError),
// WRONG (different rows or a different error). Uses the DuckDB install from
// scripts/verify_bigname_targets.mjs (/tmp/wasmshake-bignames).
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const NM = '/tmp/wasmshake-bignames/node_modules';
const DIST = path.join(NM, '@duckdb/duckdb-wasm/dist');

const SETUP = `CREATE TABLE sales (id INTEGER, region VARCHAR, category VARCHAR, rep VARCHAR, amount DOUBLE, qty INTEGER);
INSERT INTO sales VALUES (1,'nyc','compute','Alice',1250.5,5000),(2,'nyc','storage','Bob',420.0,12000),
(3,'nyc','compute','Alice',980.25,4000),(4,'lon','compute','Carol',1640.0,8000),(5,'lon','storage','Dave',310.75,10000),
(6,'lon','networking','Carol',790.0,3000),(7,'tok','analytics','Eve',2100.0,75000),(8,'tok','storage','Frank',540.5,7000),
(9,'tok','storage','Grace',95.0,500);`;

export const QUERIES = [
  `SELECT 42 AS answer`,
  `SELECT upper(rep) || '-' || lower(region) AS k, length(rep) FROM sales ORDER BY id`,
  `SELECT regexp_extract(rep, '([aeiou])', 1) AS v, regexp_replace(category, 'o', '0', 'g') FROM sales ORDER BY id`,
  `SELECT rep FROM sales WHERE rep ILIKE '%a%' ORDER BY rep`,
  `SELECT DATE '2024-02-28' + INTERVAL 2 DAY AS d, date_diff('day', DATE '2024-01-01', DATE '2024-12-25') AS n`,
  `SELECT strftime(TIMESTAMP '2024-07-04 13:45:00', '%A %d %B %Y %H:%M') AS s`,
  `SELECT date_trunc('month', TIMESTAMP '2024-07-04 13:45:00') AS m, extract(dow FROM DATE '2024-07-04') AS dow`,
  `SELECT CAST(1234.5678 AS DECIMAL(10,2)) * 3 AS dec, 170141183460469231731687303715884105727::HUGEINT AS big`,
  `SELECT sqrt(2) AS r, ln(10) AS l, round(pi(), 5) AS p, 7 // 2 AS idiv, 7 % 3 AS m`,
  `SELECT [1,2,3] AS l, list_transform([1,2,3], x -> x * 10) AS t, list_sum([1,2,3]) AS s`,
  `SELECT {'a': 1, 'b': 'two'} AS st, map(['k1','k2'], [1,2]) AS mp`,
  `SELECT unnest([10,20,30]) AS u`,
  `SELECT * FROM generate_series(1, 5) t(x)`,
  `WITH RECURSIVE fib(n, a, b) AS (SELECT 1, 0, 1 UNION ALL SELECT n+1, b, a+b FROM fib WHERE n < 15) SELECT max(b) FROM fib`,
  `SELECT region, string_agg(rep, ',' ORDER BY rep) AS reps FROM sales GROUP BY region ORDER BY region`,
  `SELECT quantile_cont(amount, 0.5) AS med, stddev_samp(amount) AS sd, approx_count_distinct(rep) AS acd FROM sales`,
  `SELECT region, category, sum(amount) FROM sales GROUP BY ROLLUP (region, category) ORDER BY ALL NULLS LAST`,
  `PIVOT sales ON region USING sum(amount) GROUP BY category ORDER BY category`,
  `SELECT a.rep, b.rep FROM sales a JOIN sales b ON a.region = b.region AND a.id < b.id ORDER BY a.id, b.id`,
  `SELECT region, count(*) FILTER (WHERE amount > 500) AS big FROM sales GROUP BY region HAVING count(*) > 1 ORDER BY region`,
  `SELECT id, lag(amount) OVER (ORDER BY id) AS prev, rank() OVER (PARTITION BY region ORDER BY amount DESC) AS rk FROM sales ORDER BY id`,
  `SELECT CASE WHEN qty > 9000 THEN 'bulk' WHEN qty > 4000 THEN 'mid' ELSE 'small' END AS tier, count(*) FROM sales GROUP BY 1 ORDER BY 1`,
  `SELECT md5('wasmshake') AS h, sha256('wasmshake') AS s, hash(42) AS x`,
  `SELECT '{"a": {"b": [1, 2, 3]}}'::JSON -> '$.a.b' AS j, json_extract_string('{"k": "v"}', '$.k') AS v`,
  `SELECT * FROM read_csv_auto('data:text/csv,a,b\\n1,x\\n2,y')`,
  `COPY (SELECT * FROM sales) TO '/tmp/ws_sales.parquet' (FORMAT PARQUET); SELECT count(*), sum(amount) FROM read_parquet('/tmp/ws_sales.parquet')`,
  `SELECT table_name, column_name, data_type FROM information_schema.columns ORDER BY table_name, ordinal_position`,
  `SELECT * FROM duckdb_functions() WHERE function_name = 'list_sum' LIMIT 1`,
  `SELECT 1 / 0 AS inf, CAST('abc' AS INTEGER) AS bad`,
  `SELECT * FROM nonexistent_table`,
  `UPDATE sales SET amount = amount * 1.1 WHERE region = 'tok'; DELETE FROM sales WHERE qty < 1000; SELECT count(*), round(sum(amount), 2) FROM sales`,
  `CREATE TABLE t2 AS SELECT range AS i, i * i AS sq FROM range(100000); SELECT sum(sq), avg(i) FROM t2`,
];

function jsonSafe(v) {
  return JSON.stringify(v, (k, x) => (typeof x === 'bigint' ? x.toString() + 'n' : x instanceof Uint8Array ? Array.from(x) : x));
}

if (process.argv[2] === '--child') {
  const [, , , wasmPath, qi] = process.argv;
  const duckdb = (await import('node:module')).createRequire(import.meta.url)(path.join(DIST, 'duckdb-node-blocking.cjs'));
  let out;
  try {
    const db = await duckdb.createDuckDB({ eh: { mainModule: wasmPath, mainWorker: path.join(DIST, 'duckdb-node-eh.worker.cjs') } },
      new duckdb.VoidLogger(), duckdb.NODE_RUNTIME);
    await db.instantiate();
    db.open({});
    const conn = db.connect();
    conn.query(SETUP);
    const rows = conn.query(QUERIES[Number(qi)]).toArray().map((r) => r.toJSON());
    out = { rows: jsonSafe(rows) };
  } catch (e) {
    out = { error: String(e?.message ?? e).slice(0, 300), trap: e instanceof WebAssembly.RuntimeError || /unreachable|RuntimeError/.test(String(e?.stack ?? e)) };
  }
  process.stdout.write(JSON.stringify(out));
  process.exit(0);
}

const SELF = fileURLToPath(import.meta.url);
const run = (wasm, qi) => {
  const r = spawnSync(process.execPath, ['--stack-size=4000', SELF, '--child', wasm, String(qi)], { encoding: 'utf8', timeout: 120_000, maxBuffer: 64 << 20 });
  try { return JSON.parse(r.stdout); } catch { return { error: `process failed: ${(r.stderr || '').split('\n').find((l) => /Error/.test(l)) ?? r.status}`, trap: /RuntimeError|unreachable/.test(r.stderr || '') }; }
};

const builds = [['original', path.join(DIST, 'duckdb-eh.wasm')], ...process.argv.slice(2).map((s) => s.split('='))];
const tally = Object.fromEntries(builds.slice(1).map(([n]) => [n, { same: 0, trap: 0, WRONG: 0 }]));
for (let qi = 0; qi < QUERIES.length; qi++) {
  const base = run(builds[0][1], qi);
  const cells = [];
  for (const [name, p] of builds.slice(1)) {
    const r = run(p, qi);
    let o;
    if (base.rows !== undefined && r.rows === base.rows) o = 'same';
    else if (base.error !== undefined && r.error === base.error) o = 'same';
    else if (r.trap) o = 'trap';
    else o = 'WRONG';
    tally[name][o]++;
    cells.push(`${name}=${o}${o === 'same' ? '' : ` (${(r.error ?? 'rows differ').slice(0, 80)})`}`);
  }
  console.log(`q${String(qi).padStart(2, '0')} ${base.error ? '[orig error] ' : ''}${QUERIES[qi].slice(0, 60).replace(/\s+/g, ' ')}\n     ${cells.join('\n     ')}`);
}
console.log('\n' + Object.entries(tally).map(([n, t]) => `${n}: ${t.same} same, ${t.trap} trap, ${t.WRONG} WRONG (of ${QUERIES.length})`).join('\n'));
