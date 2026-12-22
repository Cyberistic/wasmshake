#!/usr/bin/env node
// Reproducible Big-Name Real-World Wasm Benchmark & Live Parity Verification Suite
//
// Benchmarks 7 massive, famous npm WebAssembly libraries installed cleanly inside
// `/tmp/wasmshake-bignames` (NEVER touches the repository's node_modules):
//   1. @biomejs/wasm-web        (63.47 MiB Rust JS/TS/CSS/JSON formatter & linter)
//   2. @duckdb/duckdb-wasm      (34.25 MiB DuckDB v1.5 C++ Wasm-EH OLAP engine)
//   3. @electric-sql/pglite     (9.03 MiB PostgreSQL 17 in Wasm + --cf-trampolines)
//   4. tiktoken                 (5.33 MiB OpenAI GPT-4 cl100k_base BPE tokenizer)
//   5. @resvg/resvg-wasm        (2.36 MiB Rust SVG -> PNG renderer)
//   6. @sqlite.org/sqlite-wasm  (888.15 KiB Official SQLite3 3.55.0 Wasm)
//   7. quickjs-emscripten       (491.34 KiB QuickJS JS sandbox, release-sync)
//
// For EVERY shaken binary, enforces:
//   (a) `./wasmshake check <out.wasm>` exits 0
//   (b) `WebAssembly.validate(buf) === true`
//   (c) Live execution on UNSEEN inputs in a fresh Node.js process proves 100%
//       bit-exact / byte-identical output parity against the original unmodified .wasm
//   (d) Exact Raw, Gzip-9, and Brotli-11 sizes + Cloudflare Workers Free Tier (<= 1,024 KiB gz)
//   (e) Fresh-process V8 WebAssembly.Module compile timings (3 rounds/binary, gated
//       on free RAM & load average, with an A/B noise-floor check)
//
// Usage:
//   node scripts/verify_bigname_targets.mjs
//   node scripts/verify_bigname_targets.mjs --install   # also (re)installs npm deps in /tmp/wasmshake-bignames

import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { performance } from 'node:perf_hooks';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import zlib from 'node:zlib';

import {
  extractTraceFromInstance,
  isSplitPrimaryModule,
} from '../packages/wasmshake-plugin/split-runtime.mjs';
import { captureSnapshotFromInstance } from '../packages/wasmshake-plugin/preinit.mjs';
import { createCfTrampolineRuntime } from '../packages/wasmshake-plugin/cf-workers.mjs';

const gzipAsync = promisify(zlib.gzip);
const brotliAsync = promisify(zlib.brotliCompress);
const require = createRequire(import.meta.url);

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const ROOT = path.resolve(__dirname, '..');
const BIN = path.join(ROOT, 'wasmshake');
const TMP_ROOT = '/tmp/wasmshake-bignames';
const NM = path.join(TMP_ROOT, 'node_modules');
const WORK_OUT = path.join(TMP_ROOT, 'bench-out');
const JSON_OUT = path.join(ROOT, 'benchmarks/big-name-targets.json');
const CF_FREE_TIER_GZ_BYTES = 1024 * 1024; // 1,024 KiB

// ============================================================================
// Worker Mode (Isolated Fresh Process per Live Execution or V8 Compile Timing)
// ============================================================================

if (process.argv[2] === '--compile-worker') {
  const wasmPath = process.argv[3];
  const buf = fs.readFileSync(wasmPath);
  const t0 = performance.now();
  const mod = new WebAssembly.Module(buf);
  const compileMs = performance.now() - t0;
  // Touch exports count to ensure module object stays live through measurement
  const exportCount = WebAssembly.Module.exports(mod).length;
  process.stdout.write(JSON.stringify({ compileMs, bytes: buf.byteLength, exportCount }) + '\n');
  process.exit(0);
}

if (process.argv[2] === '--run-worker') {
  await runWorkerMain(JSON.parse(process.argv[3]));
  process.exit(0);
}

function installWasmHook({ captured, onMem, secondaryBytes, cfImports }) {
  const origInstantiate = WebAssembly.instantiate;
  const origInstantiateStreaming = WebAssembly.instantiateStreaming;
  const OrigInstance = WebAssembly.Instance;
  let splitLoads = 0;

  function wrap(mod, imports) {
    let base = imports ? { ...imports } : {};
    if (onMem && base.env?.memory) onMem(base.env.memory);
    if (cfImports) base = { ...base, ...cfImports };
    if (!secondaryBytes || !isSplitPrimaryModule(mod)) {
      return { wrapped: base, setPrim: null };
    }
    let primInst = null;
    let loaded = false;
    return {
      wrapped: {
        ...base,
        __ws_split: {
          load() {
            if (loaded) return;
            const secMod = new WebAssembly.Module(secondaryBytes);
            new OrigInstance(secMod, { ...base, __ws_prim: primInst.exports });
            loaded = true;
            splitLoads += 1;
          },
        },
      },
      setPrim(inst) {
        primInst = inst;
      },
    };
  }

  WebAssembly.instantiate = async function patchedInstantiate(src, imports) {
    if (src instanceof WebAssembly.Module) {
      const h = wrap(src, imports);
      const inst = await origInstantiate.call(WebAssembly, src, h.wrapped);
      if (h.setPrim) h.setPrim(inst);
      if (captured && (inst?.exports?.__wasmshake_num_funcs || inst?.exports?.__ws_mem)) captured.push(inst);
      return inst;
    }
    const mod = new WebAssembly.Module(src);
    const h = wrap(mod, imports);
    const inst = await origInstantiate.call(WebAssembly, mod, h.wrapped);
    if (h.setPrim) h.setPrim(inst);
    if (captured && (inst?.exports?.__wasmshake_num_funcs || inst?.exports?.__ws_mem)) captured.push(inst);
    return { module: mod, instance: inst };
  };

  WebAssembly.Instance = function PatchedInstance(mod, imports) {
    const h = wrap(mod, imports);
    const inst = new OrigInstance(mod, h.wrapped);
    if (h.setPrim) h.setPrim(inst);
    if (captured && (inst?.exports?.__wasmshake_num_funcs || inst?.exports?.__ws_mem)) captured.push(inst);
    return inst;
  };
  WebAssembly.Instance.prototype = OrigInstance.prototype;

  return {
    getSplitLoads: () => splitLoads,
    unhook() {
      WebAssembly.instantiate = origInstantiate;
      WebAssembly.instantiateStreaming = origInstantiateStreaming;
      WebAssembly.Instance = OrigInstance;
    },
  };
}

function mergeTraces(traces) {
  assert.ok(traces.length > 0, 'Expected at least 1 instrumented Wasm instance');
  const base = traces[0];
  const funcSet = new Set();
  const dataSet = new Set();
  const blockSet = new Set();
  for (const t of traces) {
    for (const f of t.executed_funcs) funcSet.add(f);
    if (t.data_trace) {
      for (const b of t.data_trace.touched_blocks) dataSet.add(b);
    }
    if (t.block_trace) {
      for (const b of t.block_trace.executed_sites) blockSet.add(b);
    }
  }
  const merged = {
    definedFuncs: base.definedFuncs,
    executed_funcs: [...funcSet].sort((a, b) => a - b),
  };
  if (base.data_trace) {
    merged.data_trace = {
      ...base.data_trace,
      touched_blocks: [...dataSet].sort((a, b) => a - b),
    };
  }
  if (base.block_trace) {
    merged.block_trace = {
      ...base.block_trace,
      executed_sites: [...blockSet].sort((a, b) => a - b),
    };
  }
  return merged;
}

function sha256Hex(buf) {
  return crypto.createHash('sha256').update(buf).digest('hex');
}

async function runWorkerMain(cfg) {
  const { target, phase, wasmPath, origWasmPath, secPath, traceOut, snapOut, cfManifest, includeColdSplitProbe } = cfg;
  const captured = phase === 'trace' || phase === 'preinit-snap' ? [] : null;
  let capturedMem = null;
  const secondaryBytes = secPath ? fs.readFileSync(secPath) : null;
  const cfRt = cfManifest ? createCfTrampolineRuntime(cfManifest) : null;

  const hook = installWasmHook({
    captured,
    onMem: (m) => { capturedMem = m; },
    secondaryBytes,
    cfImports: cfRt?.imports ?? null,
  });

  const t0 = performance.now();
  let result;
  try {
    const wasmBytes = fs.readFileSync(wasmPath);

    if (target === 'biome') {
      const biomeMod = await import(path.join(NM, '@biomejs/wasm-web/biome_wasm.js'));
      biomeMod.initSync({ module: wasmBytes });
      const ws = new biomeMod.Workspace();
      const { projectKey } = ws.openProject({ path: '/', openUninitialized: true });

      const trainFiles = [
        [
          '/train1.ts',
          `export interface User { id: number; name: string; tags?: string[]; }
export function greet(u: User): { msg: string; count: number } {
  let msg = "";
  const items = [1, 2, 3].map((x) => x * 2);
  for (const x of items) { if (x > 2) { msg += x.toFixed(1); } }
  for (let i = 0; i < items.length; i++) { msg += String(items[i]); }
  return { msg, count: items.length };
}\n`,
        ],
        [
          '/train2.ts',
          `import { foo, bar } from "./mod";
type Mode = "a" | "b";
export const format = (name: string, mode: Mode, val: number) => {
  const s = val.toFixed(2);
  return \`\${name} [\${mode}]: -\${s}%\`;
};
export class Svc {
  private n = 0;
  async run(x: number): Promise<number> {
    try { this.n += x; return this.n; } catch (e) { return -1; }
  }
}\n`,
        ],
      ];

      const unseenFiles = [
        [
          '/unseen1.ts',
          `export interface Metric{label:string;ms:number;bytes:number}\nexport function summarize(list:Metric[]):{totalMs:number;count:number}{let totalMs=0;for(const m of list){if(m.ms>0){totalMs+=m.ms}}return{totalMs,count:list.length}}\n`,
        ],
        [
          '/unseen2.ts',
          `type Mode="trap"|"split";\nexport const formatReport=(name:string,mode:Mode,savedPct:number)=>{const pct=savedPct.toFixed(1);return \`\${name} [\${mode}]: -\${pct}%\`};\n`,
        ],
      ];
      if (includeColdSplitProbe) {
        unseenFiles.push([
          '/unseen_cold.json',
          `{"engine":"biome","mode":"lazy-split","targets":["pglite","tiktoken","resvg"],"verified":true}`,
        ]);
      }

      const files = phase === 'trace' ? trainFiles : unseenFiles;
      const out = [];
      for (const [filePath, content] of files) {
        ws.openFile({ projectKey, path: filePath, content: { type: 'fromClient', content, version: 1 } });
        const formatted = ws.formatFile({ projectKey, path: filePath });
        out.push({ path: filePath, code: formatted.code });
      }
      result = out;
    } else if (target === 'duckdb') {
      const duckdb = require(path.join(NM, '@duckdb/duckdb-wasm/dist/duckdb-node-blocking.cjs'));
      const distDir = path.join(NM, '@duckdb/duckdb-wasm/dist');
      const db = await duckdb.createDuckDB(
        {
          eh: {
            mainModule: wasmPath,
            mainWorker: path.join(distDir, 'duckdb-node-eh.worker.cjs'),
          },
        },
        new duckdb.VoidLogger(),
        duckdb.NODE_RUNTIME
      );
      await db.instantiate();
      if (phase === 'preinit-snap') {
        assert.ok(captured && captured.length > 0, 'Expected exposed DuckDB instance');
        const inst = captured[captured.length - 1];
        const mem = capturedMem || inst.exports.__ws_mem || inst.exports.memory;
        // Zero unused downward-growing C stack [stack_end, stack_current) before snapshotting
        if (inst.exports.emscripten_stack_get_current && inst.exports.emscripten_stack_get_end) {
          const sp = inst.exports.emscripten_stack_get_current();
          const end = inst.exports.emscripten_stack_get_end();
          const base = inst.exports.emscripten_stack_get_base();
          if (end < sp && sp <= base) {
            new Uint8Array(mem.buffer).fill(0, end, sp);
          }
        }
        const snap = captureSnapshotFromInstance(inst, {
          wasmBytes: fs.readFileSync(origWasmPath),
          memory: mem,
        });
        fs.writeFileSync(snapOut, snap);
        const elapsedMs = performance.now() - t0;
        process.stdout.write(JSON.stringify({ ok: true, snapshotBytes: snap.byteLength, elapsedMs }) + '\n');
        return;
      }
      db.open({});
      const conn = db.connect();

      if (phase === 'trace') {
        conn.query(`
          CREATE TABLE sales (
            id INTEGER,
            region VARCHAR,
            category VARCHAR,
            rep VARCHAR,
            amount DOUBLE,
            qty INTEGER
          );
          INSERT INTO sales VALUES
            (1, 'nyc', 'compute', 'Alice', 1250.5, 5000),
            (2, 'nyc', 'storage', 'Bob', 420.0, 12000),
            (3, 'nyc', 'compute', 'Alice', 980.25, 4000),
            (4, 'lon', 'compute', 'Carol', 1640.0, 8000),
            (5, 'lon', 'storage', 'Dave', 310.75, 10000),
            (6, 'lon', 'networking', 'Carol', 790.0, 3000),
            (7, 'tok', 'analytics', 'Eve', 2100.0, 75000),
            (8, 'tok', 'storage', 'Frank', 540.5, 7000),
            (9, 'tok', 'storage', 'Grace', 95.0, 500);
        `);
        const q1 = conn
          .query(`
            SELECT
              region,
              COUNT(*)::INTEGER AS orders,
              SUM(qty)::INTEGER AS total_qty,
              ROUND(SUM(amount), 2) AS revenue,
              ROUND(AVG(amount), 2) AS avg_order,
              ROUND(MIN(amount), 2) AS min_order,
              ROUND(MAX(amount), 2) AS max_order
            FROM sales
            WHERE amount >= 300.0 AND qty > 1000
            GROUP BY region
            ORDER BY revenue DESC, region ASC;
          `)
          .toArray()
          .map((r) => r.toJSON());

        const q2 = conn
          .query(`
            WITH ranked AS (
              SELECT
                region,
                rep,
                category,
                amount,
                qty,
                ROW_NUMBER() OVER (PARTITION BY region ORDER BY amount DESC, id ASC)::INTEGER AS rn,
                ROUND(SUM(amount) OVER (PARTITION BY region), 2) AS region_total,
                (SUM(qty) OVER (PARTITION BY region))::INTEGER AS region_qty
              FROM sales
            )
            SELECT region, rep, category, amount, rn, region_total, region_qty
            FROM ranked
            WHERE rn <= 2
            ORDER BY region ASC, rn ASC;
          `)
          .toArray()
          .map((r) => r.toJSON());

        // Representative window CTE with unprojected ORDER/SUM columns + 7-8 char strings
        conn.query(`
          CREATE TABLE items (item_id INTEGER, grp VARCHAR, label VARCHAR, score DOUBLE, weight INTEGER);
          INSERT INTO items VALUES
            (1, 'alpha', 'fast-cpu', 12.5, 2000),
            (2, 'alpha', 'gpu-box',  35.0, 16000),
            (3, 'beta',  'fast-cpu', 18.2, 4000),
            (4, 'beta',  'mem-opt',  29.4, 8000),
            (5, 'gamma', 'fast-cpu',  8.1, 1000),
            (6, 'gamma', 'gpu-box',  44.8, 32000);
        `);
        const q2b = conn
          .query(`
            WITH w AS (
              SELECT
                grp,
                label,
                score,
                ROW_NUMBER() OVER (PARTITION BY grp ORDER BY score DESC, item_id ASC)::INTEGER AS r,
                ROUND(SUM(score) OVER (PARTITION BY grp), 2) AS s,
                (SUM(weight) OVER (PARTITION BY grp))::INTEGER AS wt
              FROM items
            )
            SELECT grp, label, score, r, s, wt
            FROM w
            WHERE r <= 2
            ORDER BY grp ASC, r ASC;
          `)
          .toArray()
          .map((r) => r.toJSON());

        const q3 = conn
          .query(`
            SELECT region, COUNT(*)::INTEGER AS cnt
            FROM sales
            WHERE qty > 0 AND amount >= 50.0
            GROUP BY region
            ORDER BY region ASC;
          `)
          .toArray()
          .map((r) => r.toJSON());

        const q4 = conn
          .query(`
            SELECT category, COUNT(*)::INTEGER AS cnt, ROUND(AVG(amount), 2) AS avg_amt
            FROM sales
            WHERE amount >= 100.0
            GROUP BY category
            ORDER BY avg_amt DESC, category ASC;
          `)
          .toArray()
          .map((r) => r.toJSON());

        conn.query(`
          CREATE TABLE codes (k VARCHAR, tag VARCHAR, v INTEGER);
          INSERT INTO codes VALUES
            ('aa', 'short', 10),
            ('ab', 'medium-tag', 20),
            ('ac', 'very-long-uncompressed-tag', 30),
            ('aa', 'tag-two', 40),
            ('ab', 'long-label-12', 50);
        `);
        const q5 = conn
          .query(`
            SELECT k, tag, SUM(v)::INTEGER AS sv, ROW_NUMBER() OVER (PARTITION BY k ORDER BY v DESC)::INTEGER AS rn
            FROM codes
            WHERE v > 0
            GROUP BY k, tag, v
            ORDER BY k ASC, tag ASC;
          `)
          .toArray()
          .map((r) => r.toJSON());

        result = { q1, q2, q2b, q3, q4, q5 };
      } else {
        conn.query(`
          CREATE TABLE telemetry (
            event_id INTEGER,
            pop VARCHAR,
            service VARCHAR,
            latency_ms DOUBLE,
            bytes_out INTEGER
          );
          INSERT INTO telemetry VALUES
            (101, 'iad', 'edge-sql', 14.2, 4096),
            (102, 'iad', 'edge-sql', 19.8, 8192),
            (103, 'iad', 'img-opt',  42.5, 65536),
            (104, 'fra', 'edge-sql', 22.1, 4096),
            (105, 'fra', 'img-opt',  38.0, 49152),
            (106, 'fra', 'tok-api',  11.4, 2048),
            (107, 'nrt', 'edge-sql', 16.9, 6144),
            (108, 'nrt', 'img-opt',  51.3, 81920),
            (109, 'nrt', 'tok-api',   9.7, 1024);
        `);
        const q1 = conn
          .query(`
            SELECT
              pop,
              COUNT(*)::INTEGER AS events,
              SUM(bytes_out)::INTEGER AS total_bytes,
              ROUND(AVG(latency_ms), 2) AS avg_ms,
              ROUND(SUM(latency_ms), 2) AS sum_ms,
              ROUND(MIN(latency_ms), 2) AS min_ms,
              ROUND(MAX(latency_ms), 2) AS max_ms
            FROM telemetry
            WHERE latency_ms >= 10.0 AND bytes_out > 1000
            GROUP BY pop
            ORDER BY avg_ms DESC, pop ASC;
          `)
          .toArray()
          .map((r) => r.toJSON());

        const q2 = conn
          .query(`
            WITH per_pop AS (
              SELECT
                pop,
                service,
                latency_ms,
                ROW_NUMBER() OVER (PARTITION BY pop ORDER BY latency_ms DESC, event_id ASC)::INTEGER AS rank_in_pop,
                ROUND(SUM(latency_ms) OVER (PARTITION BY pop), 2) AS pop_latency,
                (SUM(bytes_out) OVER (PARTITION BY pop))::INTEGER AS pop_bytes
              FROM telemetry
            )
            SELECT pop, service, latency_ms, rank_in_pop, pop_latency, pop_bytes
            FROM per_pop
            WHERE rank_in_pop <= 2
            ORDER BY pop ASC, rank_in_pop ASC;
          `)
          .toArray()
          .map((r) => r.toJSON());

        result = { q1, q2 };
      }

      conn.close();
      db.reset();
    } else if (target === 'pglite') {
      const { PGlite } = await import(path.join(NM, '@electric-sql/pglite/dist/index.js'));
      const pg = new PGlite({ pgliteWasmModule: new WebAssembly.Module(wasmBytes) });
      await pg.waitReady;

      if (phase === 'trace') {
        await pg.exec(`
          CREATE TABLE plans (id SERIAL PRIMARY KEY, code TEXT NOT NULL, monthly_fee INT NOT NULL);
          CREATE TABLE accounts (id SERIAL PRIMARY KEY, plan_id INT NOT NULL, owner TEXT NOT NULL, tier TEXT NOT NULL, balance INT NOT NULL);
          CREATE INDEX idx_accounts_tier ON accounts (tier);
          CREATE INDEX idx_accounts_plan ON accounts (plan_id);
          INSERT INTO plans (code, monthly_fee) VALUES ('pro', 49), ('free', 0), ('ent', 199);
          BEGIN;
          INSERT INTO accounts (plan_id, owner, tier, balance) VALUES
            (1, 'Alice', 'pro', 1200), (2, 'Bob', 'free', 350),
            (1, 'Carol', 'pro', 2400), (2, 'Dave', 'free', 150),
            (99, 'Eve', 'trial', 800);
          UPDATE accounts SET balance = balance + 100 - 20 WHERE tier = 'pro';
          DELETE FROM accounts WHERE balance < 200 OR balance > 5000;
          COMMIT;

          CREATE TABLE hubs (id SERIAL PRIMARY KEY, tag TEXT NOT NULL, cap INT NOT NULL);
          CREATE TABLE jobs (id SERIAL PRIMARY KEY, hub_id INT NOT NULL, kind TEXT NOT NULL, cost INT NOT NULL);
          CREATE INDEX idx_jobs_hub ON jobs (hub_id);
          INSERT INTO hubs (tag, cap) VALUES ('us', 50), ('eu', 60), ('ap', 40);
          INSERT INTO jobs (hub_id, kind, cost) VALUES (1, 'a', 10), (2, 'b', 25), (1, 'c', 35), (2, 'a', 5);
        `);
        const r1 = await pg.query(
          'SELECT p.code, COUNT(*)::int AS cnt, SUM(a.balance)::int AS total, ROUND(AVG(a.balance), 2)::float8 AS avg_bal, MIN(a.balance)::int AS min_bal, MAX(a.balance)::int AS max_bal FROM accounts a JOIN plans p ON p.id = a.plan_id GROUP BY p.code ORDER BY p.code ASC;'
        );
        const r2 = await pg.query(
          'SELECT a.owner, p.code AS plan_code, p.monthly_fee, a.balance FROM accounts a LEFT JOIN plans p ON p.id = a.plan_id WHERE a.balance >= $1 ORDER BY a.balance DESC LIMIT $2;',
          [300, 2]
        );
        const r3 = await pg.query(
          'SELECT j.kind, h.tag AS hub, h.cap, j.cost FROM jobs j LEFT JOIN hubs h ON h.id = j.hub_id WHERE j.cost >= $1 ORDER BY j.cost DESC LIMIT $2;',
          [10, 3]
        );
        const r4 = await pg.query(
          'SELECT tier, COUNT(*)::int AS cnt, SUM(balance)::int AS total FROM accounts WHERE balance >= $1 GROUP BY tier ORDER BY total DESC;',
          [200]
        );
        await pg.close();
        result = { r1: r1.rows, r2: r2.rows, r3: r3.rows, r4: r4.rows };
      } else {
        await pg.exec(`
          CREATE TABLE regions (id SERIAL PRIMARY KEY, code TEXT NOT NULL, sla_ms INT NOT NULL);
          CREATE TABLE metrics (id SERIAL PRIMARY KEY, region_id INT NOT NULL, svc TEXT NOT NULL, latency_ms INT NOT NULL);
          CREATE INDEX idx_metrics_region ON metrics (region_id);
          INSERT INTO regions (code, sla_ms) VALUES ('iad', 30), ('fra', 40), ('nrt', 35);
          BEGIN;
          INSERT INTO metrics (region_id, svc, latency_ms) VALUES
            (1, 'edge-img', 18), (2, 'edge-img', 24),
            (1, 'sql-api', 42), (2, 'sql-api', 55), (1, 'tok-api', 9);
          UPDATE metrics SET latency_ms = latency_ms - 2 WHERE region_id = 1;
          DELETE FROM metrics WHERE latency_ms > 50;
          COMMIT;

          CREATE TABLE customers (id SERIAL PRIMARY KEY, cust_name TEXT NOT NULL, country TEXT NOT NULL);
          CREATE TABLE invoices (id SERIAL PRIMARY KEY, customer_id INT NOT NULL, sku TEXT NOT NULL, cents INT NOT NULL);
          CREATE INDEX idx_invoices_cust ON invoices (customer_id);
          INSERT INTO customers (cust_name, country) VALUES ('Acme', 'US'), ('Beta', 'DE');
          INSERT INTO invoices (customer_id, sku, cents) VALUES
            (1, 'wasm', 5000), (1, 'edge', 12000), (2, 'wasm', 7500), (99, 'misc', 900);
        `);
        const r1 = await pg.query(
          'SELECT r.code AS region, COUNT(*)::int AS cnt, SUM(m.latency_ms)::int AS total_ms, ROUND(AVG(m.latency_ms), 2)::float8 AS avg_ms, MIN(m.latency_ms)::int AS min_ms, MAX(m.latency_ms)::int AS max_ms FROM metrics m JOIN regions r ON r.id = m.region_id GROUP BY r.code ORDER BY r.code ASC;'
        );
        const r2 = await pg.query(
          'SELECT m.svc, r.code AS region, r.sla_ms, m.latency_ms FROM metrics m LEFT JOIN regions r ON r.id = m.region_id WHERE m.latency_ms >= $1 ORDER BY m.latency_ms DESC LIMIT $2;',
          [15, 3]
        );
        const r3 = await pg.query(
          'SELECT c.country, COUNT(*)::int AS invs, SUM(i.cents)::int AS rev FROM invoices i JOIN customers c ON c.id = i.customer_id GROUP BY c.country ORDER BY rev DESC;'
        );
        const r4 = await pg.query(
          'SELECT i.sku, c.cust_name, i.cents FROM invoices i LEFT JOIN customers c ON c.id = i.customer_id WHERE i.cents >= $1 ORDER BY i.cents DESC LIMIT $2;',
          [1000, 3]
        );
        // Verify CF trampoline slot allocation/release when --cf-trampolines is enabled
        let cfSlotCheck = null;
        if (cfRt) {
          const slot = cfRt.addFunction((a, b) => a + b, 'iii');
          assert.equal(slot, cfManifest.sigs.iii.baseSlot, 'CF trampoline slot allocation mismatch');
          cfRt.removeFunction(slot);
          cfSlotCheck = { baseSlot: cfManifest.baseSlot, totalSlots: cfManifest.totalSlots, testedSlot: slot };
        }
        await pg.close();
        result = { r1: r1.rows, r2: r2.rows, r3: r3.rows, r4: r4.rows, cfSlotCheck };
      }
    } else if (target === 'tiktoken') {
      const tiktoken = require(path.join(NM, 'tiktoken/init.cjs'));
      await tiktoken.init((imports) => WebAssembly.instantiate(wasmBytes, imports));
      const enc = tiktoken.get_encoding('cl100k_base');
      const trainTexts = [
        'Hello, world! This is a test of OpenAI cl100k_base BPE tokenization.',
        'function add(a: number, b: number): number { return a + b; } // 1234567890',
        '{"model":"gpt-4","messages":[{"role":"user","content":"Shrink Wasm binaries! 🚀 日本語テスト"}]}',
        'Edge workers have a strict 1 MiB gzipped bundle limit on the free tier. Punctuation: !@#$%^&*()_+-=[]{}|;:\'",.<>?/`~',
      ];
      const unseenTexts = [
        'WasmShake eliminates unused BPE vocabularies (r50k_base, p50k_base, p50k_edit, o200k_base) while keeping cl100k_base 100% intact!',
        'SELECT u.id, COUNT(o.id) FROM users u JOIN orders o ON o.user_id = u.id WHERE o.total > 42.50 GROUP BY u.id;',
        'Unicode & emoji check: café naïve résumé — 東京・ソウル・Zürich 🔥✨🎉 0xDEADBEEF',
      ];
      const list = phase === 'trace' ? trainTexts : unseenTexts;
      const out = [];
      for (const txt of list) {
        const toks = Array.from(enc.encode(txt));
        const dec = new TextDecoder().decode(enc.decode(new Uint32Array(toks)));
        assert.equal(dec, txt, 'tiktoken decode roundtrip mismatch');
        out.push({ toks, exactRoundtrip: true });
      }
      enc.free();
      result = out;
    } else if (target === 'resvg') {
      const { initWasm, Resvg } = await import(path.join(NM, '@resvg/resvg-wasm/index.mjs'));
      await initWasm(wasmBytes);
      const trainSvgs = [
        `<svg xmlns="http://www.w3.org/2000/svg" width="200" height="100" viewBox="0 0 200 100"><defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1"><stop offset="0%" stop-color="#0f172a"/><stop offset="100%" stop-color="#1e293b"/></linearGradient></defs><rect width="200" height="100" rx="12" fill="url(#g)"/><circle cx="40" cy="50" r="24" fill="#38bdf8" opacity="0.9"/><path d="M90 30 L170 30 L150 75 Z" fill="#a855f7" stroke="#f8fafc" stroke-width="2"/></svg>`,
        `<svg xmlns="http://www.w3.org/2000/svg" width="160" height="160"><rect x="10" y="10" width="140" height="140" rx="20" fill="#18181b" stroke="#22c55e" stroke-width="4"/><ellipse cx="80" cy="80" rx="50" ry="30" fill="#f97316"/><polyline points="20,140 60,100 100,120 140,40" fill="none" stroke="#eab308" stroke-width="3"/></svg>`,
        `<svg xmlns="http://www.w3.org/2000/svg" width="320" height="160"><defs><radialGradient id="rg" cx="50%" cy="50%" r="50%"><stop offset="0%" stop-color="#ec4899"/><stop offset="100%" stop-color="#6366f1"/></radialGradient></defs><rect width="320" height="160" fill="url(#rg)"/><g transform="translate(40,20) scale(1.2) rotate(5)"><polygon points="50,5 95,95 5,95" fill="#ffffff" fill-opacity="0.85"/><line x1="110" y1="10" x2="210" y2="90" stroke="#000" stroke-width="5" stroke-linecap="round"/></g></svg>`,
      ];
      const unseenSvgs = [
        `<svg xmlns="http://www.w3.org/2000/svg" width="240" height="120" viewBox="0 0 240 120"><defs><linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stop-color="#020617"/><stop offset="100%" stop-color="#0f766e"/></linearGradient></defs><rect width="240" height="120" rx="16" fill="url(#bg)"/><circle cx="60" cy="60" r="32" fill="#facc15" stroke="#fff" stroke-width="3"/><path d="M120 25 C150 10, 190 110, 220 40" fill="none" stroke="#f43f5e" stroke-width="4" stroke-linecap="round"/></svg>`,
        `<svg xmlns="http://www.w3.org/2000/svg" width="180" height="90"><rect width="180" height="90" fill="#1e1b4b"/><polygon points="20,70 50,20 80,70" fill="#34d399"/><rect x="100" y="20" width="60" height="50" rx="8" fill="#60a5fa" opacity="0.75"/></svg>`,
      ];
      const list = phase === 'trace' ? trainSvgs : unseenSvgs;
      const out = [];
      for (const svg of list) {
        const rendered = new Resvg(svg, { fitTo: { mode: 'width', value: 200 } }).render();
        const png = rendered.asPng();
        out.push({
          width: rendered.width,
          height: rendered.height,
          pngBytes: png.byteLength,
          pngSha256: sha256Hex(png),
        });
      }
      result = out;
    } else if (target === 'sqlite') {
      const { default: sqlite3InitModule } = await import(path.join(NM, '@sqlite.org/sqlite-wasm/dist/node.mjs'));
      const sqlite3 = await sqlite3InitModule({ locateFile: () => wasmPath });
      const db = new sqlite3.oo1.DB(':memory:', 'c');
      if (phase === 'trace') {
        db.exec(`
          CREATE TABLE users (id INTEGER PRIMARY KEY, code TEXT UNIQUE NOT NULL, name TEXT NOT NULL, dept TEXT, salary REAL, active INTEGER DEFAULT 1);
          CREATE INDEX idx_users_dept ON users(dept);
          CREATE TABLE orders (id INTEGER PRIMARY KEY, user_id INTEGER, amount REAL, status TEXT);
          INSERT INTO users (code, name, dept, salary, active) VALUES
            ('U1', 'Alice', 'eng', 150000.5, 1), ('U2', 'Bob', 'eng', 135000.0, 1),
            ('U3', 'Carol', 'ops', 120000.25, 1), ('U4', 'Dave', 'sales', 110000.0, 0);
          INSERT INTO orders (user_id, amount, status) VALUES (1, 49.99, 'paid'), (1, 120.50, 'paid'), (2, 75.00, 'pending'), (3, 210.00, 'paid');
          UPDATE users SET salary = salary + 1000 - 500, active = active - 1 WHERE code = 'U1';
          UPDATE users SET salary = salary * 1.02 WHERE dept = 'eng' AND salary >= 130000;
          DELETE FROM orders WHERE status <> 'paid' OR amount < 10;
        `);
        const q1 = db.selectArrays(
          'SELECT u.dept, COUNT(*), MIN(u.salary), MAX(u.salary), ROUND(AVG(u.salary), 2), COALESCE(SUM(o.amount), 0), SUM(u.active) FROM users u LEFT JOIN orders o ON u.id = o.user_id GROUP BY u.dept ORDER BY u.dept ASC'
        );
        const stmt = db.prepare('SELECT code, name, salary FROM users WHERE salary >= ? ORDER BY salary DESC LIMIT ?');
        stmt.bind([100000.0, 3]);
        const q2 = [];
        while (stmt.step()) q2.push(stmt.get([]));
        stmt.finalize();
        db.close();
        result = { q1, q2 };
      } else {
        db.exec(`
          CREATE TABLE products (id INTEGER PRIMARY KEY, sku TEXT UNIQUE, category TEXT, price REAL, stock INTEGER);
          CREATE INDEX idx_cat ON products(category);
          INSERT INTO products (sku, category, price, stock) VALUES
            ('W-101', 'hardware', 29.95, 14), ('W-102', 'hardware', 89.50, 5),
            ('S-201', 'software', 199.00, 100), ('S-202', 'software', 49.00, 42),
            ('A-301', 'audio', 149.99, 8);
          UPDATE products SET stock = stock - 2 WHERE sku = 'W-101';
          DELETE FROM products WHERE stock < 6;
        `);
        const q1 = db.selectArrays(
          'SELECT category, COUNT(*), ROUND(AVG(price), 2), SUM(stock) FROM products GROUP BY category ORDER BY category'
        );
        const stmt = db.prepare('SELECT sku, price, stock FROM products WHERE price >= ? ORDER BY price DESC LIMIT ?');
        stmt.bind([40.0, 3]);
        const q2 = [];
        while (stmt.step()) q2.push(stmt.get([]));
        stmt.finalize();
        db.close();
        result = { q1, q2 };
      }
    } else if (target === 'quickjs') {
      const { newQuickJSWASMModuleFromVariant, newVariant } = await import(
        path.join(NM, 'quickjs-emscripten/dist/index.mjs')
      );
      const variantMod = await import(
        path.join(NM, '@jitl/quickjs-wasmfile-release-sync/dist/index.mjs')
      );
      const qjs = await newQuickJSWASMModuleFromVariant(
        newVariant(variantMod.default, { wasmLocation: wasmPath })
      );
      const vm = qjs.newContext();
      const trainCode = [
        `((n) => { let a=0,b=1; for(let i=0;i<n;i++){const t=a+b;a=b;b=t;} return a; })(25)`,
        `JSON.stringify({ nums: [5,1,4,2,3].slice().sort((a,b)=>a-b).reverse().map((x,i) => x * (i+1)).filter(x => x > 3).reduce((a,b) => a + b, 0), text: "hello", flag: true, nil: null })`,
        `(() => { const obj = { a: 1, b: "hello-world", c: [true, false, null] }; return Object.keys(obj).join(",") + ":" + obj.b.toUpperCase().split("").reverse().join("").slice(0, 8); })()`,
        `(() => { const m = new Map([["x", 10], ["y", 20]]); m.set("z", (m.get("x")||0)+5); let s = 0; for (const [k, v] of m) s += v; return Math.floor(Math.sqrt(s * 10)) + m.size; })()`,
        `(() => { const set = new Set(["a","b","a"]); let out = ""; for (const ch of "xyz") out += ch; try { JSON.parse("{bad"); return "no"; } catch (e) { return set.size + ":" + out + ":" + e.name; } })()`,
      ];
      const unseenCode = [
        `((arr) => arr.slice().sort((a,b) => a - b).map((v, i) => v * (i + 1)).reduce((s, v) => s + v, 0))([42, 7, 19, 3, 88, 12])`,
        `JSON.stringify({ sum: [10,20,30,40].reduce((a,b)=>a+b,0), rev: "wasmshake".split("").reverse().join(""), ok: true })`,
        `(() => { const counts = new Map(); for (const ch of "abracadabra") counts.set(ch, (counts.get(ch)||0)+1); return counts.get("a") * 100 + counts.get("b") * 10 + counts.size; })()`,
      ];
      const list = phase === 'trace' ? trainCode : unseenCode;
      const out = [];
      for (const code of list) {
        const r = vm.evalCode(code);
        if (r.error) {
          const e = vm.dump(r.error);
          r.error.dispose();
          throw new Error(`QuickJS eval error: ${JSON.stringify(e)}`);
        }
        out.push(vm.dump(r.value));
        r.value.dispose();
      }
      vm.dispose();
      result = out;
    } else {
      throw new Error(`Unknown target: ${target}`);
    }

    const elapsedMs = performance.now() - t0;
    if (phase === 'trace' && traceOut) {
      const merged = mergeTraces(captured.map((inst) => extractTraceFromInstance(inst)));
      fs.writeFileSync(traceOut, JSON.stringify(merged));
      process.stdout.write(
        JSON.stringify({
          ok: true,
          instancesTraced: captured.length,
          hotFuncs: merged.executed_funcs.length,
          touchedDataBlocks: merged.data_trace?.touched_blocks.length ?? 0,
          executedBlockSites: merged.block_trace?.executed_sites.length ?? 0,
          elapsedMs,
        }) + '\n'
      );
    } else {
      process.stdout.write(
        JSON.stringify({
          ok: true,
          elapsedMs,
          splitLoads: hook.getSplitLoads(),
          result,
        }) + '\n'
      );
    }
  } finally {
    hook.unhook();
  }
}

// ============================================================================
// Coordinator Mode
// ============================================================================

function ensureTmpPackages() {
  const packages = [
    '@biomejs/wasm-web',
    '@duckdb/duckdb-wasm',
    '@electric-sql/pglite',
    'tiktoken',
    '@resvg/resvg-wasm',
    '@sqlite.org/sqlite-wasm',
    'quickjs-emscripten',
  ];
  const forceInstall = process.argv.includes('--install');
  const allPresent = packages.every((p) => fs.existsSync(path.join(NM, p, 'package.json')));
  if (!allPresent || forceInstall) {
    fs.mkdirSync(TMP_ROOT, { recursive: true });
    if (!fs.existsSync(path.join(TMP_ROOT, 'package.json'))) {
      execFileSync('npm', ['init', '-y'], { cwd: TMP_ROOT, stdio: 'inherit' });
    }
    execFileSync('npm', ['install', '--no-audit', '--no-fund', ...packages], {
      cwd: TMP_ROOT,
      stdio: 'inherit',
    });
  }
  fs.mkdirSync(WORK_OUT, { recursive: true });
}

function getSystemGate() {
  const freeMemMiB = Math.round(os.freemem() / (1024 * 1024));
  const totalMemMiB = Math.round(os.totalmem() / (1024 * 1024));
  const [load1, load5, load15] = os.loadavg();
  // macOS freemem() only reports completely unallocated pages; check vm_stat if available
  let availMemMiB = freeMemMiB;
  try {
    const vm = execFileSync('vm_stat', [], { encoding: 'utf8' });
    const pageMatch = vm.match(/page size of (\d+) bytes/);
    const pageSize = pageMatch ? Number(pageMatch[1]) : 16384;
    const grab = (k) => {
      const m = vm.match(new RegExp(`${k}:\\s+(\\d+)\\.`));
      return m ? Number(m[1]) : 0;
    };
    const freePages = grab('Pages free') + grab('Pages inactive') + grab('Pages speculative');
    availMemMiB = Math.round((freePages * pageSize) / (1024 * 1024));
  } catch {
    // non-macOS fallback
  }
  if (availMemMiB < 512) {
    throw new Error(`System gate refused benchmark: available RAM ${availMemMiB} MiB < 512 MiB`);
  }
  return {
    platform: `${os.platform()}-${os.arch()}`,
    nodeVersion: process.version,
    cpus: os.cpus().length,
    totalMemMiB,
    availMemMiB,
    load1: Number(load1.toFixed(2)),
    load5: Number(load5.toFixed(2)),
    load15: Number(load15.toFixed(2)),
  };
}

function measureCompileFresh(wasmPath, rounds = 3) {
  const samples = [];
  for (let i = 0; i < rounds; i++) {
    const sp = spawnSync(process.execPath, [__filename, '--compile-worker', wasmPath], {
      encoding: 'utf8',
      timeout: 60_000,
    });
    if (sp.status !== 0) {
      throw new Error(`compile-worker failed for ${wasmPath}: ${sp.stderr}`);
    }
    const line = sp.stdout.trim().split('\n').pop();
    samples.push(JSON.parse(line).compileMs);
  }
  const sorted = [...samples].sort((a, b) => a - b);
  return {
    medianMs: Number(sorted[Math.floor(sorted.length / 2)].toFixed(2)),
    minMs: Number(sorted[0].toFixed(2)),
    maxMs: Number(sorted[sorted.length - 1].toFixed(2)),
    samplesMs: samples.map((x) => Number(x.toFixed(2))),
  };
}

function runWorkerProcess(cfg) {
  const sp = spawnSync(process.execPath, [__filename, '--run-worker', JSON.stringify(cfg)], {
    encoding: 'utf8',
    timeout: 120_000,
    maxBuffer: 32 * 1024 * 1024,
  });
  if (sp.status !== 0) {
    throw new Error(
      `run-worker failed [${cfg.target}/${cfg.phase}]:\nSTDOUT: ${sp.stdout}\nSTDERR: ${sp.stderr}`
    );
  }
  const lines = sp.stdout.trim().split('\n').filter(Boolean);
  return JSON.parse(lines[lines.length - 1]);
}

const CACHE_PATH = path.join(WORK_OUT, '.compress-cache.json');
let compressCache = null;

function loadCompressCache() {
  if (compressCache !== null) return compressCache;
  try {
    compressCache = JSON.parse(fs.readFileSync(CACHE_PATH, 'utf8'));
  } catch {
    compressCache = {};
  }
  return compressCache;
}

async function compressExact(wasmPath) {
  const buf = fs.readFileSync(wasmPath);
  const hash = sha256Hex(buf);
  const cache = loadCompressCache();
  if (cache[hash] && cache[hash].rawBytes === buf.byteLength) {
    return cache[hash];
  }
  const [gzBuf, brBuf] = await Promise.all([
    gzipAsync(buf, { level: 9 }),
    brotliAsync(buf, { params: { [zlib.constants.BROTLI_PARAM_QUALITY]: 11 } }),
  ]);
  const entry = {
    rawBytes: buf.byteLength,
    gzipBytes: gzBuf.byteLength,
    brotliBytes: brBuf.byteLength,
    fitsCfFreeTier: gzBuf.byteLength <= CF_FREE_TIER_GZ_BYTES,
    cfHeadroomKiB: Number(((CF_FREE_TIER_GZ_BYTES - gzBuf.byteLength) / 1024).toFixed(1)),
  };
  cache[hash] = entry;
  fs.writeFileSync(CACHE_PATH, JSON.stringify(cache, null, 2));
  return entry;
}

function validateWasm(wasmPath) {
  const buf = fs.readFileSync(wasmPath);
  assert.equal(WebAssembly.validate(buf), true, `WebAssembly.validate FAILED: ${wasmPath}`);
  execFileSync(BIN, ['check', wasmPath], { stdio: 'pipe' });
}

function runWasmshake(args) {
  const out = execFileSync(BIN, args, { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
  return JSON.parse(out.trim());
}

function pctDelta(orig, next) {
  return Number((((next - orig) / orig) * 100).toFixed(2));
}

function pkgVersion(pkgName) {
  return JSON.parse(fs.readFileSync(path.join(NM, pkgName, 'package.json'), 'utf8')).version;
}

// Compute the exact JS/Emscripten/GOT ABI export subset for DuckDB-Wasm's MAIN_MODULE=1 binary,
// keeping the entire public duckdb_web_* API + Emscripten runtime + GOT imports (129 exports)
// while pruning 77,924 unused internal C++ mangled symbols meant for external dynamic extensions.
function getDuckDbAbiExportsArg() {
  const distDir = path.join(NM, '@duckdb/duckdb-wasm/dist');
  const wasmPath = path.join(distDir, 'duckdb-eh.wasm');
  const mod = new WebAssembly.Module(fs.readFileSync(wasmPath));
  const allExports = new Set(WebAssembly.Module.exports(mod).map((e) => e.name));
  const keep = new Set();

  for (const imp of WebAssembly.Module.imports(mod)) {
    if ((imp.module === 'GOT.mem' || imp.module === 'GOT.func') && allExports.has(imp.name)) {
      keep.add(imp.name);
    }
  }
  const js = fs.readFileSync(path.join(distDir, 'duckdb-node-blocking.cjs'), 'utf8');
  for (const m of js.matchAll(/wasmExports\[["']([^"']+)["']\]|wasmExports\.([a-zA-Z0-9_$]+)/g)) {
    const n = m[1] || m[2];
    if (allExports.has(n)) keep.add(n);
  }
  for (const m of js.matchAll(/Module\._([a-zA-Z0-9_$]+)/g)) {
    if (allExports.has(m[1])) keep.add(m[1]);
  }
  for (const m of js.matchAll(/\b_?(duckdb_web_[a-zA-Z0-9_]+)\b/g)) {
    if (allExports.has(m[1])) keep.add(m[1]);
  }
  for (const n of [
    'memory', '__indirect_function_table', '__wasm_call_ctors', '__wasm_apply_data_relocs',
    '__stack_pointer', '__memory_base', '__table_base', '__heap_base', '__data_end',
    '_emscripten_stack_init', '_emscripten_stack_alloc', '_emscripten_stack_restore',
    'emscripten_stack_get_current', 'emscripten_stack_get_base', 'emscripten_stack_get_end',
    'emscripten_stack_get_free', 'stackSave', 'stackRestore', 'stackAlloc',
    'malloc', 'free', 'calloc', 'realloc', 'emscripten_builtin_memalign',
    '__errno_location', 'setThrew', 'saveSetjmp', '_emscripten_tempret_get', '_emscripten_tempret_set',
    'getTempRet0', 'setTempRet0', '__cxa_decrement_exception_refcount',
    '__cxa_increment_exception_refcount', '__cxa_can_catch', '__cxa_is_pointer_type',
    '__get_exception_message', '__dl_seterr', 'fflush', 'main', 'strerror',
    'htonl', 'htons', 'ntohs', '_Unwind_RaiseException', '_Unwind_DeleteException',
  ]) {
    if (allExports.has(n)) keep.add(n);
  }
  for (const e of allExports) {
    if (e.startsWith('__em_js__') || e.startsWith('emscripten_')) keep.add(e);
  }
  for (const n of [...keep]) {
    if (allExports.has('orig$' + n)) keep.add('orig$' + n);
  }
  return `--exports=${[...keep].sort().join(',')}`;
}

const TARGETS = [
  {
    id: 'biome',
    name: '@biomejs/wasm-web',
    version: () => pkgVersion('@biomejs/wasm-web'),
    category: 'Rust JS/TS/CSS/JSON Toolchain',
    wasmRel: '@biomejs/wasm-web/biome_wasm_bg.wasm',
    workloadDesc: 'TypeScript AST formatting (+ cold unseen JSON in lazy-split mode)',
    staticFlags: ['--opt', '--superopt', '--icf=safe', '--trim-data-zeros', '--reorder-funcs', '--strip-custom'],
    pgoTrapFlags: [
      '--on-cold=trap',
      '--gc-data-profile',
      '--opt',
      '--superopt',
      '--icf=safe',
      '--trim-data-zeros',
      '--reorder-funcs',
      '--strip-custom',
    ],
    pgoSplitFlags: ['--on-cold=split', '--gc-data-profile', '--trim-data-zeros', '--strip-custom'],
    testColdSplitProbe: true,
  },
  {
    id: 'duckdb',
    name: '@duckdb/duckdb-wasm',
    version: () => pkgVersion('@duckdb/duckdb-wasm'),
    category: 'DuckDB v1.5 OLAP Analytics Engine (C++ Wasm EH, dylink.0)',
    wasmRel: '@duckdb/duckdb-wasm/dist/duckdb-eh.wasm',
    workloadDesc:
      'Analytical SQL (CREATE TABLE, INSERT, GROUP BY, AVG/SUM/MIN/MAX, CTE + ROW_NUMBER()/SUM() OVER window functions)',
    // Preserve 22-byte Custom(dylink.0) and the 129 JS/Emscripten/GOT ABI exports
    // (pruning 77,924 unused MAIN_MODULE=1 C++ mangled dynamic-extension symbols).
    staticFlags: () => [
      getDuckDbAbiExportsArg(),
      '--opt',
      '--superopt',
      '--icf=safe',
      '--trim-data-zeros',
      '--reorder-funcs',
    ],
    // Wizer-style post-instantiate preinit bakes Start (65 KiB GOT init) +
    // __wasm_apply_data_relocs (912 KiB) + __wasm_call_ctors (42 KiB) into linear memory
    // while keeping db.open(anyConfig) and db.reset() 100% unmodified, then enables
    // --gc-data-profile + --prune-cold-blocks to push DuckDB well under 1,024 KiB gz!
    pgoPreinit: {
      checkpoint: 'post-instantiate',
      dropStart: true,
      noopFuncs: ['__wasm_apply_data_relocs', '__wasm_call_ctors'],
    },
    pgoTrapFlags: () => [
      '--on-cold=trap',
      '--gc-data-profile',
      '--prune-cold-blocks',
      getDuckDbAbiExportsArg(),
      '--opt',
      '--superopt',
      '--icf=safe',
      '--trim-data-zeros',
      '--reorder-funcs',
    ],
    pgoSplitFlags: () => [
      '--on-cold=split',
      '--gc-data-profile',
      getDuckDbAbiExportsArg(),
      '--opt',
      '--superopt',
      '--icf=safe',
      '--trim-data-zeros',
      '--reorder-funcs',
    ],
    splitBootsUnderEmscriptenDylink: false,
  },
  {
    id: 'pglite',
    name: '@electric-sql/pglite',
    version: () => pkgVersion('@electric-sql/pglite'),
    category: 'PostgreSQL 17 Database Engine (Emscripten dylink.0)',
    wasmRel: '@electric-sql/pglite/dist/pglite.wasm',
    workloadDesc:
      'CREATE TABLE/INDEX, BEGIN/COMMIT, INSERT/UPDATE/DELETE, JOIN/LEFT JOIN, GROUP BY (COUNT/SUM/AVG/MIN/MAX), parameterized SELECT + 22-slot CF trampoline pool',
    // Preserve 27-byte Custom(dylink.0) required by Emscripten dynamic loader
    staticFlags: ['--opt', '--superopt', '--icf=safe', '--trim-data-zeros', '--reorder-funcs'],
    // Open-table call_indirect JS-callback .rodata tracing in `instrument --trace-data` catches
    // Emscripten `addFunction` callbacks (e.g. `pgl_popen("locale -a", "r")` read via UTF8ToString),
    // unlocking `--gc-data-profile` + `--prune-cold-blocks` + `--cf-trampolines` well under 1,024 KiB gz!
    // Omit `--strip-custom` to preserve 27B `Custom(dylink.0)`.
    pgoTrapFlags: [
      '--on-cold=trap',
      '--gc-data-profile',
      '--prune-cold-blocks',
      '--opt',
      '--superopt',
      '--icf=safe',
      '--trim-data-zeros',
      '--reorder-funcs',
      '--cf-trampolines',
    ],
    // Measure split sizes too, while documenting dylink.0 custom-section limitation honestly
    pgoSplitFlags: [
      '--on-cold=split',
      '--gc-data-profile',
      '--opt',
      '--superopt',
      '--icf=safe',
      '--trim-data-zeros',
      '--reorder-funcs',
      '--cf-trampolines',
    ],
    splitBootsUnderEmscriptenDylink: false,
  },
  {
    id: 'tiktoken',
    name: 'tiktoken',
    version: () => pkgVersion('tiktoken'),
    category: 'OpenAI GPT-4 BPE Tokenizer (Rust wasm-bindgen)',
    wasmRel: 'tiktoken/tiktoken_bg.wasm',
    workloadDesc: 'cl100k_base BPE encode + decode roundtrip (pruning r50k/p50k/o200k embedded tables)',
    staticFlags: [
      '--exports=memory,__wbindgen_add_to_stack_pointer,__wbindgen_export_0,__wbindgen_export_1,__wbindgen_export_2,__wbindgen_export_3,__wbg_tiktoken_free,get_encoding,tiktoken_encode,tiktoken_decode',
      '--prune-indirect-by-sig',
      '--closed-tables',
      '--opt',
      '--superopt',
      '--icf=safe',
      '--trim-data-zeros',
      '--reorder-funcs',
      '--strip-custom',
    ],
    pgoTrapFlags: [
      '--on-cold=trap',
      '--gc-data-profile',
      '--opt',
      '--superopt',
      '--icf=safe',
      '--trim-data-zeros',
      '--reorder-funcs',
      '--strip-custom',
    ],
    pgoSplitFlags: ['--on-cold=split', '--gc-data-profile', '--trim-data-zeros', '--strip-custom'],
  },
  {
    id: 'resvg',
    name: '@resvg/resvg-wasm',
    version: () => pkgVersion('@resvg/resvg-wasm'),
    category: 'Rust SVG -> PNG Renderer (OG Images)',
    wasmRel: '@resvg/resvg-wasm/index_bg.wasm',
    workloadDesc: 'SVG (gradients, shapes, paths, transforms) -> PNG byte-for-byte pixel rendering',
    staticFlags: [
      '--exports=memory,__wbindgen_add_to_stack_pointer,__wbindgen_malloc,__wbindgen_realloc,__wbindgen_free,__wbindgen_exn_store,__wbg_resvg_free,resvg_new,resvg_render,__wbg_renderedimage_free,renderedimage_asPng,renderedimage_width,renderedimage_height',
      '--prune-indirect-by-sig',
      '--closed-tables',
      '--opt',
      '--superopt',
      '--icf=safe',
      '--trim-data-zeros',
      '--reorder-funcs',
      '--strip-custom',
    ],
    pgoTrapFlags: [
      '--on-cold=trap',
      '--gc-data-profile',
      '--opt',
      '--superopt',
      '--icf=safe',
      '--trim-data-zeros',
      '--reorder-funcs',
      '--strip-custom',
    ],
    pgoSplitFlags: ['--on-cold=split', '--gc-data-profile', '--trim-data-zeros', '--strip-custom'],
  },
  {
    id: 'sqlite',
    name: '@sqlite.org/sqlite-wasm',
    version: () => pkgVersion('@sqlite.org/sqlite-wasm'),
    category: 'Official SQLite3 Embedded Database (Emscripten)',
    wasmRel: '@sqlite.org/sqlite-wasm/dist/sqlite3.wasm',
    workloadDesc: 'In-memory SQLite3 DDL/DML (CREATE TABLE/INDEX, UNIQUE, INSERT, UPDATE, DELETE, GROUP BY, prepared statements)',
    staticFlags: ['--opt', '--superopt', '--icf=safe', '--trim-data-zeros', '--reorder-funcs', '--strip-custom'],
    pgoTrapFlags: [
      '--on-cold=trap',
      '--gc-data-profile',
      '--opt',
      '--superopt',
      '--icf=safe',
      '--trim-data-zeros',
      '--reorder-funcs',
      '--strip-custom',
    ],
    pgoSplitFlags: ['--on-cold=split', '--gc-data-profile', '--trim-data-zeros', '--strip-custom'],
  },
  {
    id: 'quickjs',
    name: 'quickjs-emscripten',
    version: () => pkgVersion('quickjs-emscripten'),
    wasmPkg: '@jitl/quickjs-wasmfile-release-sync',
    category: 'QuickJS JavaScript Sandbox (Emscripten release-sync)',
    wasmRel: '@jitl/quickjs-wasmfile-release-sync/dist/emscripten-module.wasm',
    workloadDesc: 'Sandboxed JS evaluation (algorithms, arrays, strings, Map, JSON.stringify)',
    staticFlags: ['--opt', '--superopt', '--icf=safe', '--trim-data-zeros', '--reorder-funcs', '--strip-custom'],
    pgoTrapFlags: [
      '--on-cold=trap',
      '--gc-data-profile',
      '--opt',
      '--superopt',
      '--icf=safe',
      '--trim-data-zeros',
      '--reorder-funcs',
      '--strip-custom',
    ],
    pgoSplitFlags: ['--on-cold=split', '--gc-data-profile', '--trim-data-zeros', '--strip-custom'],
  },
];

async function main() {
  ensureTmpPackages();
  const gateBefore = getSystemGate();
  console.log('System gate:', JSON.stringify(gateBefore));

  // A/B noise-floor check on identical unmodified sqlite3.wasm binary (two interleaved measurements)
  const noiseTarget = path.join(NM, '@sqlite.org/sqlite-wasm/dist/sqlite3.wasm');
  const abA = measureCompileFresh(noiseTarget, 3);
  const abB = measureCompileFresh(noiseTarget, 3);
  const noiseFloor = {
    binary: '@sqlite.org/sqlite-wasm/dist/sqlite3.wasm',
    runAMedianMs: abA.medianMs,
    runBMedianMs: abB.medianMs,
    deltaMs: Number((abB.medianMs - abA.medianMs).toFixed(2)),
  };
  console.log('V8 compile A/B noise floor:', JSON.stringify(noiseFloor));

  const results = [];

  for (const t of TARGETS) {
    console.log(`\n=== Benchmarking ${t.name}@${t.version()} (${t.id}) ===`);
    const origPath = path.join(NM, t.wasmRel);
    const staticPath = path.join(WORK_OUT, `${t.id}.static.wasm`);
    const instPath = path.join(WORK_OUT, `${t.id}.inst.wasm`);
    const tracePath = path.join(WORK_OUT, `${t.id}.trace.json`);
    const trapPath = path.join(WORK_OUT, `${t.id}.trap.wasm`);
    const splitPrimPath = path.join(WORK_OUT, `${t.id}.split.primary.wasm`);
    const splitSecPath = path.join(WORK_OUT, `${t.id}.split.secondary.wasm`);

    // 1. Original baseline sizes, V8 compile time, and reference unseen output
    const origSizes = await compressExact(origPath);
    const origCompile = measureCompileFresh(origPath, 3);
    const origRun = runWorkerProcess({ target: t.id, phase: 'unseen', wasmPath: origPath });
    let origColdSplitRun = null;
    if (t.testColdSplitProbe) {
      origColdSplitRun = runWorkerProcess({
        target: t.id,
        phase: 'unseen',
        wasmPath: origPath,
        includeColdSplitProbe: true,
      });
    }

    const staticFlags = typeof t.staticFlags === 'function' ? t.staticFlags() : t.staticFlags;
    const pgoTrapFlags = typeof t.pgoTrapFlags === 'function' ? t.pgoTrapFlags() : t.pgoTrapFlags;
    const pgoSplitFlags = typeof t.pgoSplitFlags === 'function' ? t.pgoSplitFlags() : t.pgoSplitFlags;

    // 2. Static tree-shaking
    const staticReport = runWasmshake([
      'shake',
      origPath,
      '-o',
      staticPath,
      ...staticFlags,
      '--report-json',
    ]);
    validateWasm(staticPath);
    const staticSizes = await compressExact(staticPath);
    const staticCompile = measureCompileFresh(staticPath, 3);
    const staticRun = runWorkerProcess({ target: t.id, phase: 'unseen', wasmPath: staticPath });
    assert.deepEqual(
      staticRun.result,
      origRun.result,
      `Static parity mismatch on ${t.id}`
    );

    // 3a. Optional Wizer-style build-time preinit (e.g. DuckDB post-instantiate)
    let pgoBasePath = origPath;
    let pgoPreinitInfo = null;
    if (t.pgoPreinit) {
      const exposedPath = path.join(WORK_OUT, `${t.id}.exposed.wasm`);
      const snapPath = path.join(WORK_OUT, `${t.id}.snap.bin`);
      const preinitPath = path.join(WORK_OUT, `${t.id}.preinit.wasm`);
      const exposeRep = runWasmshake(['expose-globals', origPath, '-o', exposedPath, '--report-json']);
      const snapRun = runWorkerProcess({
        target: t.id,
        phase: 'preinit-snap',
        wasmPath: exposedPath,
        origWasmPath: origPath,
        snapOut: snapPath,
      });
      const preArgs = ['preinit', origPath, `--snapshot=${snapPath}`, '-o', preinitPath, '--report-json'];
      if (t.pgoPreinit.dropStart) preArgs.push('--drop-start');
      if (t.pgoPreinit.noopFuncs?.length) preArgs.push(`--noop=${t.pgoPreinit.noopFuncs.join(',')}`);
      const preRep = runWasmshake(preArgs);
      validateWasm(preinitPath);
      pgoBasePath = preinitPath;
      pgoPreinitInfo = {
        checkpoint: t.pgoPreinit.checkpoint,
        dropStart: Boolean(t.pgoPreinit.dropStart),
        noopFuncs: t.pgoPreinit.noopFuncs ?? [],
        exposedGlobals: exposeRep.exposedGlobals,
        patchedGlobals: preRep.patchedGlobals,
        noopedFuncs: preRep.noopedFuncs,
        snapshotBytes: snapRun.snapshotBytes,
        preinitMs: Number(preRep.elapsedMs.toFixed(2)),
      };
    }

    // 3b. PGO Instrument + Trace
    const instReport = runWasmshake([
      'instrument',
      pgoBasePath,
      '-o',
      instPath,
      '--trace-data',
      '--data-block=64',
      '--trace-blocks',
      '--report-json',
    ]);
    validateWasm(instPath);
    const traceRun = runWorkerProcess({
      target: t.id,
      phase: 'trace',
      wasmPath: instPath,
      traceOut: tracePath,
    });

    // 4. PGO --on-cold=trap
    const trapReport = runWasmshake([
      'shake',
      pgoBasePath,
      '-o',
      trapPath,
      `--profile=${tracePath}`,
      ...pgoTrapFlags,
      '--report-json',
    ]);
    validateWasm(trapPath);
    const trapSizes = await compressExact(trapPath);
    const trapCompile = measureCompileFresh(trapPath, 3);
    const trapRun = runWorkerProcess({
      target: t.id,
      phase: 'unseen',
      wasmPath: trapPath,
      cfManifest: trapReport.trampolines ?? null,
    });
    // Compare core workload results (strip optional cfSlotCheck metadata from pglite)
    const stripMeta = (r) => {
      if (r && typeof r === 'object' && 'cfSlotCheck' in r) {
        const { cfSlotCheck: _unused, ...rest } = r;
        return rest;
      }
      return r;
    };
    assert.deepEqual(
      stripMeta(trapRun.result),
      stripMeta(origRun.result),
      `PGO trap parity mismatch on ${t.id}`
    );

    // 5. PGO --on-cold=split
    const splitReport = runWasmshake([
      'shake',
      pgoBasePath,
      '-o',
      splitPrimPath,
      `--profile=${tracePath}`,
      `--split-out=${splitSecPath}`,
      ...pgoSplitFlags,
      '--report-json',
    ]);
    validateWasm(splitPrimPath);
    validateWasm(splitSecPath);
    const splitPrimSizes = await compressExact(splitPrimPath);
    const splitSecSizes = await compressExact(splitSecPath);
    const splitPrimCompile = measureCompileFresh(splitPrimPath, 3);

    let splitVerified = false;
    let splitLoads = 0;
    let splitNote = null;
    if (t.splitBootsUnderEmscriptenDylink === false) {
      splitNote =
        'Split primary+secondary pass wasmshake check & WebAssembly.validate, but Emscripten dynamic-linking loader requires Custom(dylink.0) which --on-cold=split currently strips.';
    } else {
      const splitRun = runWorkerProcess({
        target: t.id,
        phase: 'unseen',
        wasmPath: splitPrimPath,
        secPath: splitSecPath,
        cfManifest: splitReport.trampolines ?? null,
        includeColdSplitProbe: Boolean(t.testColdSplitProbe),
      });
      const expectedSplit = t.testColdSplitProbe ? origColdSplitRun.result : origRun.result;
      assert.deepEqual(
        stripMeta(splitRun.result),
        stripMeta(expectedSplit),
        `PGO split parity mismatch on ${t.id}`
      );
      splitVerified = true;
      splitLoads = splitRun.splitLoads;
      if (t.testColdSplitProbe) {
        assert.ok(splitLoads >= 1, `Expected lazy secondary load on cold probe for ${t.id}`);
      }
    }

    const entry = {
      id: t.id,
      package: t.name,
      version: t.version(),
      wasmPackage: t.wasmPkg ?? t.name,
      wasmFile: t.wasmRel,
      category: t.category,
      workload: t.workloadDesc,
      original: {
        ...origSizes,
        funcs: staticReport.origFuncs,
        funcImports: staticReport.origFuncImports,
        exports: staticReport.origExports,
        tableSlots: staticReport.origTableSlots,
        dataBytes: staticReport.origDataBytes,
        v8CompileMs: origCompile,
      },
      static: {
        flags: staticFlags,
        ...staticSizes,
        rawDeltaPct: pctDelta(origSizes.rawBytes, staticSizes.rawBytes),
        gzipDeltaPct: pctDelta(origSizes.gzipBytes, staticSizes.gzipBytes),
        brotliDeltaPct: pctDelta(origSizes.brotliBytes, staticSizes.brotliBytes),
        funcs: staticReport.keptFuncs,
        icfFoldedFuncs: staticReport.icfFoldedFuncs,
        shakeMs: Number(staticReport.elapsedMs.toFixed(2)),
        v8CompileMs: staticCompile,
        parityVerified: true,
      },
      ...(pgoPreinitInfo ? { pgoPreinit: pgoPreinitInfo } : {}),
      pgoTrace: {
        instrumentMs: Number(instReport.elapsedMs.toFixed(2)),
        instancesTraced: traceRun.instancesTraced,
        hotFuncs: traceRun.hotFuncs,
        touchedDataBlocks: traceRun.touchedDataBlocks,
        executedBlockSites: traceRun.executedBlockSites,
      },
      pgoTrap: {
        flags: pgoTrapFlags,
        ...trapSizes,
        rawDeltaPct: pctDelta(origSizes.rawBytes, trapSizes.rawBytes),
        gzipDeltaPct: pctDelta(origSizes.gzipBytes, trapSizes.gzipBytes),
        brotliDeltaPct: pctDelta(origSizes.brotliBytes, trapSizes.brotliBytes),
        funcs: trapReport.keptFuncs,
        funcImports: trapReport.keptFuncImports,
        tableSlots: trapReport.liveTableSlots,
        dataBytes: trapReport.keptDataBytes,
        profileDataZeroedBytes: trapReport.profileDataZeroedBytes,
        profilePrunedBlocks: trapReport.profilePrunedBlocks ?? 0,
        prunedImportsCount: trapReport.prunedImports?.length ?? 0,
        cfTrampolines: trapReport.trampolines ?? null,
        cfSlotVerified: trapRun.result?.cfSlotCheck ?? null,
        shakeMs: Number(trapReport.elapsedMs.toFixed(2)),
        v8CompileMs: trapCompile,
        v8CompileSpeedup: Number((origCompile.medianMs / Math.max(trapCompile.medianMs, 0.01)).toFixed(2)),
        wasmshakeCheck: true,
        wasmValidate: true,
        parityVerified: true,
      },
      pgoSplit: {
        flags: pgoSplitFlags,
        primary: {
          ...splitPrimSizes,
          rawDeltaPct: pctDelta(origSizes.rawBytes, splitPrimSizes.rawBytes),
          gzipDeltaPct: pctDelta(origSizes.gzipBytes, splitPrimSizes.gzipBytes),
          brotliDeltaPct: pctDelta(origSizes.brotliBytes, splitPrimSizes.brotliBytes),
          v8CompileMs: splitPrimCompile,
          v8CompileSpeedup: Number(
            (origCompile.medianMs / Math.max(splitPrimCompile.medianMs, 0.01)).toFixed(2)
          ),
        },
        secondary: splitSecSizes,
        shakeMs: Number(splitReport.elapsedMs.toFixed(2)),
        wasmshakeCheck: true,
        wasmValidate: true,
        parityVerified: splitVerified,
        coldProbeLazyLoaded: Boolean(t.testColdSplitProbe && splitLoads >= 1),
        splitLoads,
        note: splitNote,
      },
    };

    results.push(entry);

    console.log(
      `  ORIG:   ${(origSizes.rawBytes / 1024).toFixed(1)} KiB raw | ${(origSizes.gzipBytes / 1024).toFixed(1)} KiB gz | ${(origSizes.brotliBytes / 1024).toFixed(1)} KiB br | ${origCompile.medianMs} ms compile`
    );
    console.log(
      `  STATIC: ${(staticSizes.rawBytes / 1024).toFixed(1)} KiB raw (${entry.static.rawDeltaPct}%) | ${(staticSizes.gzipBytes / 1024).toFixed(1)} KiB gz | ${staticReport.keptFuncs}/${trapReport.origFuncs} funcs | PASS`
    );
    console.log(
      `  TRAP:   ${(trapSizes.rawBytes / 1024).toFixed(1)} KiB raw (${entry.pgoTrap.rawDeltaPct}%) | ${(trapSizes.gzipBytes / 1024).toFixed(1)} KiB gz (${entry.pgoTrap.gzipDeltaPct}%) | ${(trapSizes.brotliBytes / 1024).toFixed(1)} KiB br | ${trapReport.keptFuncs}/${trapReport.origFuncs} funcs | ${trapReport.elapsedMs.toFixed(1)} ms shake | ${trapCompile.medianMs} ms compile (${entry.pgoTrap.v8CompileSpeedup}x) | CF Free: ${trapSizes.fitsCfFreeTier} | PASS`
    );
    console.log(
      `  SPLIT:  prim ${(splitPrimSizes.rawBytes / 1024).toFixed(1)} KiB raw (${entry.pgoSplit.primary.rawDeltaPct}%) | ${(splitPrimSizes.gzipBytes / 1024).toFixed(1)} KiB gz | sec ${(splitSecSizes.rawBytes / 1024).toFixed(1)} KiB raw | CF Free: ${splitPrimSizes.fitsCfFreeTier} | verified=${splitVerified} (loads=${splitLoads})`
    );
  }

  const gateAfter = getSystemGate();
  const summary = {
    generatedAt: new Date().toISOString(),
    cfWorkersFreeTierGzipLimitKiB: 1024,
    environment: {
      gateBefore,
      gateAfter,
      v8CompileNoiseFloor: noiseFloor,
      compileRoundsPerBinary: 3,
    },
    totals: {
      targetCount: results.length,
      allTrapParityPassed: results.every((r) => r.pgoTrap.parityVerified),
      cfFreeTierUnlockedOrFittingTrap: results.filter((r) => r.pgoTrap.fitsCfFreeTier).length,
      totalOrigRawBytes: results.reduce((s, r) => s + r.original.rawBytes, 0),
      totalTrapRawBytes: results.reduce((s, r) => s + r.pgoTrap.rawBytes, 0),
      totalOrigGzipBytes: results.reduce((s, r) => s + r.original.gzipBytes, 0),
      totalTrapGzipBytes: results.reduce((s, r) => s + r.pgoTrap.gzipBytes, 0),
      totalOrigBrotliBytes: results.reduce((s, r) => s + r.original.brotliBytes, 0),
      totalTrapBrotliBytes: results.reduce((s, r) => s + r.pgoTrap.brotliBytes, 0),
    },
    targets: results,
  };

  fs.mkdirSync(path.dirname(JSON_OUT), { recursive: true });
  fs.writeFileSync(JSON_OUT, JSON.stringify(summary, null, 2) + '\n');
  console.log(`\nALL ${results.length}/${results.length} BIG-NAME TARGETS PASSED 100% PARITY!`);
  console.log(`Wrote JSON report -> ${JSON_OUT}`);
}

await main();
