#!/usr/bin/env node
// Profile-guided shake of TypeScript 7 (typescript-go) compiled to js/wasm, with a held-out check.
//
//   node scripts/tsgo/shake_tsgo.mjs
//
// Expects corpus/tsgo.wasm (GOOS=js GOARCH=wasm go build ./cmd/tsgo), corpus/tsgo.goroot (the
// GOROOT of the toolchain that built it) and corpus/tsgo-src (the typescript-go checkout).
// Trains on half of tsgo's compiler test cases plus two real projects, shakes with
// --profile --on-cold=trap, proves the result fail-stop with verify-shake, then runs the original
// and the shaken build on every workload (train + held-out) and compares stdout, stderr, exit
// code and every emitted file. Allowed outcomes on held-out workloads: identical, or a trap.

import { execFileSync, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { brotliCompressSync, constants as zc, gzipSync } from 'node:zlib';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const BIN = path.join(ROOT, 'wasmshake');
// TARGET=tsgo (Go js/wasm build of typescript-go) or TARGET=tsrs (@tsrs/wasm, the Rust port).
const TARGET = process.env.TARGET || 'tsgo';
const C = path.join(ROOT, 'corpus');
const ORIG = path.join(C, TARGET === 'tsgo' ? 'tsgo.wasm' : 'tsrs/package/tsrs.wasm');
const runnerArgs = TARGET === 'tsgo'
  ? [path.join(ROOT, 'scripts/tsgo/run.cjs'), fs.readFileSync(path.join(C, 'tsgo.goroot'), 'utf8').trim()]
  : [path.join(ROOT, 'scripts/tsgo/run_tsrs.mjs')];
const WORK = fs.mkdtempSync(path.join(os.tmpdir(), 'tsgo-shake-'));
const JOBS = Number(process.env.JOBS || 2);

// --- workloads -------------------------------------------------------------------------------
function walk(dir) {
  return fs.readdirSync(dir, { withFileTypes: true }).flatMap((e) =>
    e.isDirectory() ? walk(path.join(dir, e.name)) : [path.join(dir, e.name)]);
}
// TypeScript's compiler + conformance suite (sparse clone of microsoft/TypeScript tests/cases).
const CASES_DIR = path.join(C, process.env.TSGO_CASES || 'ts-tests/tests/cases');
// Relative paths from CASES_DIR: Go's js/wasm caps the total argv + env size at a few KB.
const cases = walk(CASES_DIR).filter((f) => /\.tsx?$/.test(f)).map((f) => path.relative(CASES_DIR, f)).sort();
const chunk = (xs, n) => Array.from({ length: Math.ceil(xs.length / n) }, (_, i) => xs.slice(i * n, i * n + n));
const caseWorkloads = (files, tag) => chunk(files, 40).flatMap((fs_, i) => [
  { name: `${tag}-check-${i}`, cwd: CASES_DIR, args: ['--noEmit', '--pretty', 'false', '--moduleDetection', 'force', ...fs_] },
  { name: `${tag}-emit-${i}`, cwd: CASES_DIR, emit: true, args: ['--pretty', 'false', '--moduleDetection', 'force', '--declaration', '--target', 'es2020', ...fs_] },
]);
const project = (dir, tag) => ({ name: `${tag}-${path.basename(dir)}`, cwd: path.join(ROOT, dir), args: ['-p', 'tsconfig.json', '--noEmit', '--pretty', 'false'] });

const train = [
  ...caseWorkloads(cases.filter((_, i) => i % 10 !== 9), 'train'), // 90% train
  project('examples/edge-image-transform', 'train'),
  project('packages/image-tanstack', 'train'),
];
const heldOut = [
  ...caseWorkloads(cases.filter((_, i) => i % 10 === 9), 'unseen'), // 10% held out
  project('apps/site', 'unseen'),
  project('examples/masonry-start', 'unseen'),
  project('examples/effect-ui-showcase', 'unseen'),
  project('packages/image-effect', 'unseen'),
];

// --- running ---------------------------------------------------------------------------------
function run(wasm, w, variant, traceOut = '-') {
  const outDir = path.join(WORK, 'out', variant, w.name);
  fs.rmSync(outDir, { recursive: true, force: true });
  const args = w.emit ? [...w.args, '--outDir', outDir] : w.args;
  execFileSync('memgate', ['--wait'], { stdio: 'ignore' });
  return new Promise((resolve) => {
    const p = spawn(process.execPath, ['--stack-size=6000', ...runnerArgs, wasm, traceOut, w.cwd, ...args], { stdio: ['ignore', 'pipe', 'pipe'] });
    const timer = setTimeout(() => p.kill('SIGKILL'), 120_000);
    let stdout = '', stderr = '';
    p.stdout.on('data', (d) => { stdout += d; });
    p.stderr.on('data', (d) => { stderr += d; });
    p.on('close', (code, signal) => {
      clearTimeout(timer);
      if (signal === 'SIGKILL') code = 'timeout';
      const files = {};
      if (fs.existsSync(outDir)) {
        for (const f of walk(outDir)) files[path.relative(outDir, f)] = crypto.createHash('sha256').update(fs.readFileSync(f)).digest('hex');
      }
      resolve({ code, stdout, stderr, files });
    });
  });
}

async function pool(items, fn) {
  const results = new Array(items.length);
  let next = 0;
  await Promise.all(Array.from({ length: JOBS }, async () => {
    while (next < items.length) { const i = next++; results[i] = await fn(items[i], i); }
  }));
  return results;
}

// Defined-function index -> name, from the wasm "name" custom section.
function funcNames(buf) {
  let p = 8;
  const u = () => { let r = 0, sh = 0, b; do { b = buf[p++]; r += (b & 0x7f) * 2 ** sh; sh += 7; } while (b & 0x80); return r; };
  let nImports = 0;
  const names = new Map();
  while (p < buf.length) {
    const id = buf[p++], len = u(), end = p + len;
    if (id === 2) {
      for (let n = u(); n > 0; n--) {
        for (let k = 0; k < 2; k++) { const l = u(); p += l; } // module, field (u() moves p first)
        const kind = buf[p++];
        if (kind === 0) { u(); nImports++; } else if (kind === 1) { p++; const f = u(); u(); if (f & 1) u(); }
        else if (kind === 2) { const f = u(); u(); if (f & 1) u(); } else if (kind === 3) { p += 2; } else { p++; u(); }
      }
    } else if (id === 0) {
      const nl = u(); const nm = buf.toString('utf8', p, p + nl); p += nl;
      if (nm === 'name') {
        while (p < end) {
          const sid = buf[p++], slen = u(), send = p + slen;
          if (sid === 1) for (let n = u(); n > 0; n--) { const idx = u(), l = u(); names.set(idx - nImports, buf.toString('utf8', p, p + l)); p += l; }
          p = send;
        }
      }
    }
    p = end;
  }
  return names;
}
const union = (a, b) => [...new Set([...a, ...b])].sort((x, y) => x - y);
const size = (f) => {
  const b = fs.readFileSync(f);
  return { raw: b.length, gz: gzipSync(b, { level: 9 }).length, br: brotliCompressSync(b, { params: { [zc.BROTLI_PARAM_QUALITY]: 9 } }).length };
};
const mib = (n) => `${(n / 1048576).toFixed(2)} MiB`;

// --- pipeline --------------------------------------------------------------------------------
console.log(`${cases.length} test cases -> ${train.length} train / ${heldOut.length} held-out workloads, ${JOBS} jobs`);
const INST = path.join(WORK, `${TARGET}.inst.wasm`);
execFileSync(BIN, ['instrument', ORIG, '-o', INST, '--quiet']);

let skippedTrain = 0;
// REUSE_TRACE=1 skips training and reuses corpus/<target>.trace.raw.json (the union before keeps).
const RAW = path.join(C, `${TARGET}.trace.raw.json`);
const traces = process.env.REUSE_TRACE && fs.existsSync(RAW) ? [JSON.parse(fs.readFileSync(RAW, 'utf8'))] : await pool(train, async (w, i) => {
  const t = path.join(WORK, `trace_${i}.json`);
  const r = await run(INST, w, 'inst', t);
  if (r.code === 'timeout' || r.code === 98) { skippedTrain++; return { executed_funcs: [] }; }
  if (r.code === 99 || !fs.existsSync(t)) throw new Error(`instrumented run failed on ${w.name}: ${r.stderr.slice(0, 400)}`);
  return JSON.parse(fs.readFileSync(t, 'utf8'));
});
const trace = traces.reduce((a, t) => ({ ...a, executed_funcs: union(a.executed_funcs, t.executed_funcs) }));
fs.writeFileSync(RAW, JSON.stringify(trace));
const profiled = trace.executed_funcs.length;
// Go's runtime runs timing-dependent paths (GC pacing, scheduler, timers, lock slow paths) that
// a profile can't pin down, so the runtime and OS layers are always kept; only application code
// (the TypeScript compiler itself) is profile-shaken.
const RUNTIME = /^(runtime|sync|internal_|syscall|time\.|time_|os\.|os_|type_\.|memcmp|memchr|memeq|cmpbody|callRet|gcWriteBarrier|wasm|_rt0)/; // the name section writes "/" as "_"
const kept = TARGET !== 'tsgo' ? [] : [...funcNames(fs.readFileSync(ORIG))].filter(([i]) => i >= 0).filter(([, n]) => RUNTIME.test(n)).map(([i]) => i);
trace.executed_funcs = union(trace.executed_funcs, kept);
const TRACE = path.join(C, `${TARGET}.trace.json`);
fs.writeFileSync(TRACE, JSON.stringify(trace));
console.log(`training runs skipped (timeout or stack overflow): ${skippedTrain}`);
console.log(`trace: ${profiled} / ${trace.definedFuncs} functions executed during training, ${trace.executed_funcs.length} kept${kept.length ? " incl. the Go runtime" : ""}`);

const PGO = path.join(C, `${TARGET}.pgo.wasm`);
execFileSync(BIN, ['shake', ORIG, '-o', PGO, `--profile=${TRACE}`, '--on-cold=trap', '--prune-indirect-by-sig', '--reorder-funcs', '--strip-custom', '--quiet']);
console.log(execFileSync(BIN, ['verify-shake', ORIG, PGO, ...(TARGET === 'tsrs' ? ['--host-table-calls'] : [])], { encoding: 'utf8' }).trim().replace(ROOT + '/', ''));

// Every held-out workload, plus every 10th training workload (catches run-to-run variation).
const all = [...train.filter((_, i) => i % 10 === 0).map((w) => [w, true]), ...heldOut.map((w) => [w, false])];
const tally = { train: { same: 0, trap: 0, wrong: 0, skipped: 0 }, unseen: { same: 0, trap: 0, wrong: 0, skipped: 0 } };
const wrong = [];
await pool(all, async ([w, trained]) => {
  const a = await run(ORIG, w, 'orig');
  const b = await run(PGO, w, 'pgo');
  const t = tally[trained ? 'train' : 'unseen'];
  if (a.code === 'timeout' || a.code === 98) { t.skipped++; return; }
  if (b.code === 99 && a.code !== 99) { t.trap++; if (trained) wrong.push(`${w.name}: trapped on a TRAINING workload`); return; }
  const same = a.code === b.code && a.stdout === b.stdout && a.stderr === b.stderr && JSON.stringify(a.files) === JSON.stringify(b.files);
  if (same) t.same++; else { t.wrong++; wrong.push(`${w.name}: output differs (exit ${a.code} vs ${b.code})`); }
});

const so = size(ORIG), sp = size(PGO);
console.log(`\nsizes      raw          gzip         brotli`);
console.log(`original   ${mib(so.raw).padEnd(12)} ${mib(so.gz).padEnd(12)} ${mib(so.br)}`);
console.log(`shaken     ${mib(sp.raw).padEnd(12)} ${mib(sp.gz).padEnd(12)} ${mib(sp.br)}   (${(100 - (100 * sp.raw) / so.raw).toFixed(1)}% smaller raw)`);
console.log(`\nworkloads  identical  trap  WRONG  skipped`);
for (const [k, v] of Object.entries(tally)) console.log(`${k.padEnd(10)} ${String(v.same).padEnd(10)} ${String(v.trap).padEnd(5)} ${String(v.wrong).padEnd(6)} ${v.skipped}`);
for (const w of wrong) console.log(`  ! ${w}`);
fs.rmSync(WORK, { recursive: true, force: true });
process.exit(wrong.length ? 1 : 0);
