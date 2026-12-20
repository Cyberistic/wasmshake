#!/usr/bin/env node
// Differential verification & benchmark suite for `wasmshake` against TinyQuery's real Odin Wasm binaries.
// Strictly READ-ONLY on /Users/cyberistic/Documents/tinyquery/.

import { execFileSync } from 'node:child_process';
import { mkdirSync, readFileSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { performance } from 'node:perf_hooks';
import { brotliCompressSync, constants as zconst, gzipSync } from 'node:zlib';

import { DIALECTS, loadTinyQuerySync } from '/Users/cyberistic/Documents/tinyquery/frontends/wasm/tq.js';
import { shakeWasmCached } from '../packages/wasmshake-plugin/index.mjs';

const ROOT = resolve(new URL('..', import.meta.url).pathname);
const BIN = join(ROOT, 'wasmshake');
const OUT_DIR = join(ROOT, 'out');
mkdirSync(OUT_DIR, { recursive: true });

const TQ_FULL = '/Users/cyberistic/Documents/tinyquery/frontends/wasm/tq.wasm';
const TQ_COMP = '/Users/cyberistic/Documents/tinyquery/frontends/wasm/tq-compiler.wasm';
const PARQUET_FIXTURE = '/Users/cyberistic/Documents/tinyquery/tests/fixtures/tq-wasm.parquet';
const EXAMPLE_JS = join(ROOT, 'examples/app_transpile_diff.js');

const origFullBytes = readFileSync(TQ_FULL);
const origCompBytes = readFileSync(TQ_COMP);
const parquetFixture = readFileSync(PARQUET_FIXTURE);

function sizes(buf) {
  const raw = buf.byteLength;
  const gz = gzipSync(buf, { level: 9 }).byteLength;
  const br = brotliCompressSync(buf, { params: { [zconst.BROTLI_PARAM_QUALITY]: 11 } }).byteLength;
  return { raw, gz, br };
}

function assertEq(label, got, expected) {
  const a = JSON.stringify(got);
  const b = JSON.stringify(expected);
  if (a !== b) {
    throw new Error(`DIFFERENTIAL MISMATCH [${label}]:\n  got:      ${a}\n  expected: ${b}`);
  }
}

// --- Workload runners (executed identically on original and shaken instances!) ---

function runPing(tq) {
  return { ping: tq.ping() };
}

function runTranspile(tq) {
  const out = {};
  const sql = 'SELECT name, age FROM users WHERE age > 30';
  for (const d of DIALECTS) out[d] = tq.transpile(sql, d);
  let errMsg = '';
  try { tq.transpile('SELECT', 'postgres'); } catch (e) { errMsg = e.message; }
  out.parseErr = errMsg.length > 0;
  return out;
}

function runSchemaDiff(tq) {
  const add = tq.schemaDiff({
    from: { tables: [{ table: 'users', cols: [{ name: 'id', type: 'INT', nullable: false }], keys: [{ kind: 'primary', cols: ['id'] }] }] },
    to: {
      tables: [{
        table: 'users',
        cols: [{ name: 'id', type: 'INT', nullable: false }, { name: 'bio', type: 'TEXT', nullable: true }],
        keys: [{ kind: 'primary', cols: ['id'] }],
      }],
    },
  }, 'postgres');
  const refused = tq.schemaDiff({
    from: { tables: [{ table: 'users', cols: [{ name: 'id', type: 'INT', nullable: false }, { name: 'bio', type: 'TEXT', nullable: true }], keys: [] }] },
    to: { tables: [{ table: 'users', cols: [{ name: 'id', type: 'INT', nullable: false }], keys: [] }] },
  }, 'postgres');
  const nullRefused = tq.schemaDiff({
    from: { tables: [{ table: 'users', cols: [{ name: 'id', type: 'INT', nullable: false }, { name: 'bio', type: 'TEXT', nullable: true }], keys: [] }] },
    to: { tables: [{ table: 'users', cols: [{ name: 'id', type: 'INT', nullable: false }, { name: 'bio', type: 'TEXT', nullable: false }], keys: [] }] },
    stats: { users: { rows: 100, colNulls: { bio: 7 } } },
  }, 'postgres');
  return { add, refused, nullRefused };
}

function runCompiler(tq) {
  tq.registerSchema({
    tables: [
      { table: 'users', cols: [{ name: 'id', type: 'INT', nullable: false }, { name: 'name', type: 'TEXT', nullable: false }], keys: [{ kind: 'primary', cols: ['id'] }] },
      { table: 'orders', cols: [{ name: 'id', type: 'INT', nullable: false }, { name: 'user_id', type: 'INT', nullable: false }], keys: [{ kind: 'primary', cols: ['id'] }] },
    ],
  });
  const elim = tq.buildPrepared({
    from: { table: 'orders' },
    joins: [{ table: 'users', kind: 'left', on: { op: 'eq', left: { column: 'orders.user_id' }, right: { column: 'users.id' } } }],
    columns: ['orders.id'],
  }, 'postgres');
  const ddl = tq.schemaDDL({
    tables: [{ table: 'users', cols: [{ name: 'id', type: 'INT', nullable: false }], keys: [{ kind: 'primary', cols: ['id'] }] }],
  }, 'postgres');
  tq.clearSchema();
  const built = tq.build({ from: { table: 'users' }, columns: ['id'] }, 'sqlite');
  return { ping: tq.ping(), elim, ddl, built, diff: runSchemaDiff(tq) };
}

function runMissBatch(tq) {
  const fused = tq.planMissBatch({
    dialect: 'postgres',
    rtt_ms: 4,
    locked_tables: ['payments'],
    roots: [
      { id: 'total', sql: 'SELECT COUNT(*) FROM posts', scope: 'public', policy: 'auto', ttl_ms: 60000 },
      { id: 'viral', sql: 'SELECT COUNT(*) FROM posts WHERE likes >= 400', scope: 'public', policy: 'auto', ttl_ms: 60000 },
    ],
  });
  const bounded = tq.planMissBatch({
    dialect: 'postgres',
    rtt_ms: 4,
    locked_tables: ['payments'],
    hints: [{ root_idx: 1, max_rows: 50000, missing_fk_index: true }],
    roots: [
      { id: 'pay', sql: 'SELECT id FROM payments', scope: 'user', policy: 'auto', ttl_ms: 60000 },
      { id: 'posts', sql: 'SELECT id FROM posts', scope: 'user', policy: 'auto', ttl_ms: 60000 },
    ],
  });
  return { fused, bounded };
}

function runFullSuite(tq) {
  const parquetRows = tq.queryParquet(parquetFixture, "SELECT id, name FROM read_parquet('mem') AS t(id INT, name TEXT)");
  const parquetCnt = tq.queryParquet(parquetFixture, "SELECT COUNT(*) AS c FROM read_parquet('mem') AS t(id INT, name TEXT)");
  tq.clearTables();
  const regUsers = tq.registerTable({
    table: 'users',
    cols: ['id', 'name', 'score', 'active'],
    kinds: ['int', 'string', 'float', 'bool'],
    rows: [[1, 'ann', 9.5, true], [2, null, null, false], [3, 'carl', 4.25, true]],
  });
  const tblRows = tq.queryTables('SELECT id, name, score, active FROM users ORDER BY id');
  tq.registerTable({
    table: 'edges',
    cols: ['src', 'dst'],
    kinds: ['int', 'int'],
    rows: [[1, 2], [2, 3], [3, 1], [3, 4]],
  });
  const triRows = tq.queryTables(
    'SELECT COUNT(*) FROM edges AS a INNER JOIN edges AS b ON a.dst = b.src INNER JOIN edges AS c ON b.dst = c.src AND c.dst = a.src',
  );
  tq.clearTables();
  return {
    compiler: runCompiler(tq),
    transpile: runTranspile(tq),
    missBatch: runMissBatch(tq),
    parquetRows,
    parquetCnt,
    regUsers,
    tblRows,
    triRows,
  };
}

// Compute ground-truth baselines directly on unmodified originals.
const baseFullSizes = sizes(origFullBytes);
const baseCompSizes = sizes(origCompBytes);

const baselineFull = {
  full: runFullSuite(loadTinyQuerySync(origFullBytes)),
  compiler: runCompiler(loadTinyQuerySync(origFullBytes)),
  transpile: runTranspile(loadTinyQuerySync(origFullBytes)),
  schemaDiff: runSchemaDiff(loadTinyQuerySync(origFullBytes)),
  missBatch: runMissBatch(loadTinyQuerySync(origFullBytes)),
  ping: runPing(loadTinyQuerySync(origFullBytes)),
};
const baselineComp = {
  compiler: runCompiler(loadTinyQuerySync(origCompBytes)),
  schemaDiff: runSchemaDiff(loadTinyQuerySync(origCompBytes)),
  buildOnly: (() => {
    const tq = loadTinyQuerySync(origCompBytes);
    return { ping: tq.ping(), sql: tq.build({ from: { table: 'users' }, columns: ['id'] }, 'postgres') };
  })(),
  ping: runPing(loadTinyQuerySync(origCompBytes)),
};

const COMPILER_EXPORTS = [
  'tq_ping', 'tq_input_ptr', 'tq_alloc_input', 'tq_build', 'tq_build_prepared',
  'tq_build_write', 'tq_build_write_prepared', 'tq_register_schema', 'tq_clear_schema',
  'tq_schema_ddl', 'tq_schema_diff',
];

const scenarios = [
  {
    name: 'tq.wasm: all exports (round-trip, sig)',
    input: TQ_FULL,
    base: baseFullSizes,
    outFile: 'tq.all.sig.wasm',
    args: ['--prune-indirect-by-sig'],
    verify: (tq) => assertEq('full-all', runFullSuite(tq), baselineFull.full),
  },
  {
    name: 'tq.wasm: compiler subset (conservative)',
    input: TQ_FULL,
    base: baseFullSizes,
    outFile: 'tq.compiler.cons.wasm',
    args: [`--exports=${COMPILER_EXPORTS.join(',')}`],
    verify: (tq) => assertEq('full-compiler-cons', runCompiler(tq), baselineFull.compiler),
  },
  {
    name: 'tq.wasm: compiler subset (sig + sparse-elem)',
    input: TQ_FULL,
    base: baseFullSizes,
    outFile: 'tq.compiler.sig.wasm',
    args: [`--exports=${COMPILER_EXPORTS.join(',')}`, '--prune-indirect-by-sig'],
    verify: (tq) => assertEq('full-compiler-sig', runCompiler(tq), baselineFull.compiler),
  },
  {
    name: 'tq.wasm: compiler subset (sig + trap-stub)',
    input: TQ_FULL,
    base: baseFullSizes,
    outFile: 'tq.compiler.stub.wasm',
    args: [`--exports=${COMPILER_EXPORTS.join(',')}`, '--prune-indirect-by-sig', '--trap-stub'],
    verify: (tq) => assertEq('full-compiler-stub', runCompiler(tq), baselineFull.compiler),
  },
  {
    name: 'tq.wasm: transpile only (conservative)',
    input: TQ_FULL,
    base: baseFullSizes,
    outFile: 'tq.transpile.cons.wasm',
    args: ['--exports=tq_ping,tq_input_ptr,tq_alloc_input,tq_transpile'],
    verify: (tq) => assertEq('full-transpile-cons', runTranspile(tq), baselineFull.transpile),
  },
  {
    name: 'tq.wasm: transpile only (sig + sparse-elem)',
    input: TQ_FULL,
    base: baseFullSizes,
    outFile: 'tq.transpile.sig.wasm',
    args: ['--exports=tq_ping,tq_input_ptr,tq_alloc_input,tq_transpile', '--prune-indirect-by-sig'],
    verify: (tq) => assertEq('full-transpile-sig', runTranspile(tq), baselineFull.transpile),
  },
  {
    name: 'tq.wasm: schemaDiff only (sig + sparse-elem)',
    input: TQ_FULL,
    base: baseFullSizes,
    outFile: 'tq.schemadiff.sig.wasm',
    args: ['--exports=tq_ping,tq_input_ptr,tq_alloc_input,tq_schema_diff', '--prune-indirect-by-sig'],
    verify: (tq) => assertEq('full-diff-sig', runSchemaDiff(tq), baselineFull.schemaDiff),
  },
  {
    name: 'tq.wasm: planMissBatch only (sig + sparse-elem)',
    input: TQ_FULL,
    base: baseFullSizes,
    outFile: 'tq.missbatch.sig.wasm',
    args: ['--exports=tq_ping,tq_input_ptr,tq_alloc_input,tq_plan_miss_batch', '--prune-indirect-by-sig'],
    verify: (tq) => assertEq('full-missbatch-sig', runMissBatch(tq), baselineFull.missBatch),
  },
  {
    name: 'tq.wasm: --from-js (transpile+diff, sig)',
    input: TQ_FULL,
    base: baseFullSizes,
    outFile: 'tq.fromjs.sig.wasm',
    args: [`--from-js=${EXAMPLE_JS}`, '--prune-indirect-by-sig', '--strip-custom'],
    verify: (tq) => {
      assertEq('fromjs-ping', runPing(tq), baselineFull.ping);
      assertEq('fromjs-transpile', runTranspile(tq), baselineFull.transpile);
      assertEq('fromjs-diff', runSchemaDiff(tq), baselineFull.schemaDiff);
    },
  },
  {
    name: 'tq.wasm: tq_ping only (sig + sparse-elem)',
    input: TQ_FULL,
    base: baseFullSizes,
    outFile: 'tq.ping.sig.wasm',
    args: ['--exports=tq_ping', '--prune-indirect-by-sig'],
    verify: (tq) => assertEq('full-ping-sig', runPing(tq), baselineFull.ping),
  },
  {
    name: 'tq-compiler.wasm: all exports (round-trip)',
    input: TQ_COMP,
    base: baseCompSizes,
    outFile: 'tqc.all.sig.wasm',
    args: ['--prune-indirect-by-sig'],
    verify: (tq) => assertEq('comp-all', runCompiler(tq), baselineComp.compiler),
  },
  {
    name: 'tq-compiler.wasm: schemaDiff only (sig)',
    input: TQ_COMP,
    base: baseCompSizes,
    outFile: 'tqc.schemadiff.sig.wasm',
    args: ['--exports=tq_ping,tq_input_ptr,tq_alloc_input,tq_schema_diff', '--prune-indirect-by-sig'],
    verify: (tq) => assertEq('comp-diff-sig', runSchemaDiff(tq), baselineComp.schemaDiff),
  },
  {
    name: 'tq-compiler.wasm: build only (sig)',
    input: TQ_COMP,
    base: baseCompSizes,
    outFile: 'tqc.build.sig.wasm',
    args: ['--exports=tq_ping,tq_input_ptr,tq_alloc_input,tq_build', '--prune-indirect-by-sig'],
    verify: (tq) => assertEq('comp-build-sig', {
      ping: tq.ping(),
      sql: tq.build({ from: { table: 'users' }, columns: ['id'] }, 'postgres'),
    }, baselineComp.buildOnly),
  },
  {
    name: 'tq-compiler.wasm: tq_ping only (sig)',
    input: TQ_COMP,
    base: baseCompSizes,
    outFile: 'tqc.ping.sig.wasm',
    args: ['--exports=tq_ping', '--prune-indirect-by-sig'],
    verify: (tq) => assertEq('comp-ping-sig', runPing(tq), baselineComp.ping),
  },
];

console.log('=== Baselines ===');
console.log(`tq.wasm          : raw=${baseFullSizes.raw.toLocaleString()} B | gzip-9=${baseFullSizes.gz.toLocaleString()} B | brotli-11=${baseFullSizes.br.toLocaleString()} B`);
console.log(`tq-compiler.wasm : raw=${baseCompSizes.raw.toLocaleString()} B | gzip-9=${baseCompSizes.gz.toLocaleString()} B | brotli-11=${baseCompSizes.br.toLocaleString()} B`);
console.log('');

const rows = [];

for (const sc of scenarios) {
  const outPath = join(OUT_DIR, sc.outFile);
  const t0 = performance.now();
  const stdout = execFileSync(BIN, ['shake', sc.input, '-o', outPath, ...sc.args], { encoding: 'utf8' });
  const shakeMs = performance.now() - t0;

  const outBytes = readFileSync(outPath);
  const valid = WebAssembly.validate(outBytes);
  if (!valid) {
    throw new Error(`WebAssembly.validate FAILED on ${sc.name} (${outPath})`);
  }

  // Re-check with wasmshake check as well.
  execFileSync(BIN, ['check', outPath], { stdio: 'pipe' });

  // Measure instantiation + run live differential verification!
  const tInst0 = performance.now();
  const tq = loadTinyQuerySync(outBytes);
  const instMs = performance.now() - tInst0;
  sc.verify(tq);

  // Extract func count from stdout ("Funcs:      1544 -> 423 defined")
  const fm = stdout.match(/Funcs:\s+(\d+)\s+->\s+(\d+)/);
  const tm = stdout.match(/Table:\s+(\d+)\s+slots\s+->\s+(\d+)\s+live,\s+(\d+)\s+pruned/);
  const sz = sizes(outBytes);
  const rawPct = 100 * (1 - sz.raw / sc.base.raw);
  const gzPct = 100 * (1 - sz.gz / sc.base.gz);
  const brPct = 100 * (1 - sz.br / sc.base.br);

  rows.push({
    name: sc.name,
    raw: sz.raw,
    rawPct,
    gz: sz.gz,
    gzPct,
    br: sz.br,
    brPct,
    funcs: fm ? `${fm[1]}->${fm[2]}` : '-',
    table: tm ? `${tm[2]}/${tm[1]}` : '-',
    shakeMs,
    instMs,
  });
}

// Verify Vite/Rollup plugin content-addressable cache (miss -> hit)!
const testCacheDir = join(OUT_DIR, '.cache-test');
rmSync(testCacheDir, { recursive: true, force: true });
const c1 = shakeWasmCached({
  wasmPath: TQ_COMP,
  exportsList: ['tq_ping', 'tq_input_ptr', 'tq_alloc_input', 'tq_schema_diff'],
  binPath: BIN,
  cacheDir: testCacheDir,
  pruneIndirectBySig: true,
});
const c2 = shakeWasmCached({
  wasmPath: TQ_COMP,
  exportsList: ['tq_schema_diff', 'tq_alloc_input', 'tq_input_ptr', 'tq_ping'], // reordered -> SAME cache key!
  binPath: BIN,
  cacheDir: testCacheDir,
  pruneIndirectBySig: true,
});
if (c1.cacheHit !== false || c2.cacheHit !== true || c1.cacheKey !== c2.cacheKey) {
  throw new Error(`Cache test failed: c1=${JSON.stringify({ hit: c1.cacheHit, k: c1.cacheKey })} c2=${JSON.stringify({ hit: c2.cacheHit, k: c2.cacheKey })}`);
}
if (!WebAssembly.validate(c2.bytes)) throw new Error('Cached wasm invalid!');
assertEq('cached-plugin-diff', runSchemaDiff(loadTinyQuerySync(c2.bytes)), baselineComp.schemaDiff);

console.log('| Scenario | Raw B (Delta) | Gzip-9 B (Delta) | Brotli-11 B (Delta) | Funcs | Table Live | Shake ms | Inst ms | Valid + Diff |');
console.log('|---|---:|---:|---:|---:|---:|---:|---:|:---:|');
for (const r of rows) {
  console.log(
    `| ${r.name} | ${r.raw.toLocaleString()} (-${r.rawPct.toFixed(1)}%) | ${r.gz.toLocaleString()} (-${r.gzPct.toFixed(1)}%) | ${r.br.toLocaleString()} (-${r.brPct.toFixed(1)}%) | ${r.funcs} | ${r.table} | ${r.shakeMs.toFixed(1)} | ${r.instMs.toFixed(1)} | PASS |`
  );
}
console.log(`\nPlugin cache check: PASS (key=${c1.cacheKey.slice(0, 16)}..., miss -> hit on reordered exports)`);
console.log(`ALL ${rows.length}/${rows.length} SCENARIOS PASSED WebAssembly.validate + LIVE DIFFERENTIAL EXECUTION!`);
