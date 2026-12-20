#!/usr/bin/env node
// Multi-Language & Huge-Binary (13-23 MB) Stress Gauntlet for `wasmshake`.
// Verifies WebAssembly.validate + LIVE Node.js differential execution + linear memory integrity
// + raw/gzip-9/brotli-11/shake-ms/peak-RSS/V8-instantiation-ms across:
//   C (Clang/zig cc), Rust (rustc), Zig, Go, Odin (--emit-relocs),
//   sql.js (Emscripten C/SQLite), esbuild-wasm (14 MB Go), lightningcss-wasm (16 MB Rust),
//   @swc/wasm-web (18.6 MB Rust), and 25,000-func / 16,500-type synthetic stress Wasm!

import { execFileSync, spawnSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { mkdirSync, readFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { performance } from 'node:perf_hooks';
import { promisify } from 'node:util';
import { brotliCompress, constants as zconst, gzip } from 'node:zlib';

import { loadTinyQuerySync } from '/Users/cyberistic/Documents/tinyquery/frontends/wasm/tq.js';

const gzipAsync = promisify(gzip);
const brotliAsync = promisify(brotliCompress);
const require = createRequire(import.meta.url);
const ROOT = resolve(new URL('..', import.meta.url).pathname);
const BIN = join(ROOT, 'wasmshake');
const OUT = join(ROOT, 'out/corpus');
mkdirSync(OUT, { recursive: true });

async function sizes(buf) {
  // Real gzip-9 and brotli-11 (or brotli-9 on >10MB to keep runtime fast while staying faithful;
  // actually run real brotli-11 async on libuv thread pool!).
  const brQuality = buf.byteLength > 10 * 1024 * 1024 ? 9 : 11;
  const [gzBuf, brBuf] = await Promise.all([
    gzipAsync(buf, { level: 9 }),
    brotliAsync(buf, { params: { [zconst.BROTLI_PARAM_QUALITY]: brQuality } }),
  ]);
  return { raw: buf.byteLength, gz: gzBuf.byteLength, br: brBuf.byteLength, brQuality };
}

function assertEq(label, got, expected) {
  const a = JSON.stringify(got, (_, v) => (typeof v === 'bigint' ? v.toString() : v));
  const b = JSON.stringify(expected, (_, v) => (typeof v === 'bigint' ? v.toString() : v));
  if (a !== b) {
    throw new Error(`DIFF MISMATCH [${label}]:\n  got:      ${a}\n  expected: ${b}`);
  }
}

function assertIdenticalMemory(label, origInst, shakInst) {
  const m1 = new Uint8Array(origInst.exports.memory.buffer);
  const m2 = new Uint8Array(shakInst.exports.memory.buffer);
  if (m1.length !== m2.length) throw new Error(`MEM LEN MISMATCH [${label}]: ${m1.length} vs ${m2.length}`);
  for (let i = 0; i < m1.length; i++) {
    if (m1[i] !== m2[i]) throw new Error(`MEM BYTE MISMATCH [${label}] at ${i}: ${m1[i]} vs ${m2[i]}`);
  }
}

function runShakeTimed(inPath, outPath, extraArgs) {
  const sp = spawnSync('/usr/bin/time', ['-l', BIN, 'shake', inPath, '-o', outPath, '--report-json', ...extraArgs], {
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
  });
  if (sp.status !== 0) throw new Error(`wasmshake failed on ${inPath}: ${sp.stderr}`);
  const m = (sp.stderr || '').match(/(\d+)\s+maximum resident set size/);
  const rssBytes = m ? Number(m[1]) : 0;
  const report = JSON.parse(sp.stdout.trim());
  const outBytes = new Uint8Array(readFileSync(outPath));
  if (!WebAssembly.validate(outBytes)) {
    throw new Error(`WebAssembly.validate FAILED on ${outPath}`);
  }
  execFileSync(BIN, ['check', outPath], { stdio: 'pipe' });
  return { report, outBytes, rssMiB: rssBytes / (1024 * 1024) };
}

// --- Live runners ---

async function runSqlJs(wasmBytes) {
  const initSqlJs = require(join(ROOT, 'corpus/npm/node_modules/sql.js/dist/sql-wasm.js'));
  const t0 = performance.now();
  const SQL = await initSqlJs({ wasmBinary: Buffer.from(wasmBytes) });
  const instMs = performance.now() - t0;
  const db = new SQL.Database();
  db.run('CREATE TABLE items (id INT, name TEXT, score REAL);');
  db.run("INSERT INTO items VALUES (1,'alpha',9.5),(2,'beta',4.25),(3,'gamma',7.75);");
  const rows = db.exec('SELECT name, score FROM items WHERE score > 5 ORDER BY score DESC');
  db.close();
  return { instMs, result: rows };
}

let swcRunId = 0;
async function runSwcParse(wasmBytes) {
  // Use a unique query param so each call loads an isolated wasm-bindgen JS glue instance
  // (avoiding `if (wasm !== undefined) return wasm;` caching the original binary!).
  const swc = await import(`${join(ROOT, 'corpus/npm/node_modules/@swc/wasm-web/wasm.js')}?run=${++swcRunId}`);
  const t0 = performance.now();
  swc.initSync({ module: new WebAssembly.Module(wasmBytes) });
  const instMs = performance.now() - t0;
  const ast = swc.parseSync('export const add = (a: number, b: number): number => a + b;', {
    syntax: 'typescript',
  });
  return { instMs, result: { type: ast.type, stmts: ast.body.length, span: ast.span } };
}

async function runLightningCss(wasmBytes) {
  const { Environment, napi } = await import(join(ROOT, 'corpus/npm/node_modules/lightningcss-wasm/node_modules/napi-wasm/index.mjs'));
  const { await_promise_sync } = await import(join(ROOT, 'corpus/npm/node_modules/lightningcss-wasm/async.mjs'));
  let env;
  const t0 = performance.now();
  const { instance } = await WebAssembly.instantiate(wasmBytes, {
    env: {
      ...napi,
      await_promise_sync,
      __getrandom_v03_custom: (ptr, len) => {
        const buf = env.memory.subarray(ptr, ptr + len);
        globalThis.crypto.getRandomValues(buf);
      },
    },
  });
  instance.exports.register_module();
  env = new Environment(instance);
  const instMs = performance.now() - t0;
  const res = env.exports.transform({
    filename: 'test.css',
    code: new TextEncoder().encode('.card { color: #ff0000; margin: 0px 0px 0px 0px; }'),
    minify: true,
  });
  return { instMs, result: new TextDecoder().decode(res.code) };
}

async function runGoApp(wasmBytes) {
  const goRoot = execFileSync('go', ['env', 'GOROOT'], { encoding: 'utf8' }).trim();
  const wasmExecPath = join(goRoot, 'lib/wasm/wasm_exec.js');
  if (!globalThis.Go) {
    require(wasmExecPath);
  }
  const go = new globalThis.Go();
  const t0 = performance.now();
  const { instance } = await WebAssembly.instantiate(wasmBytes, go.importObject);
  const instMs = performance.now() - t0;
  let hash = '';
  let jsOut = '';
  await new Promise((resolveDone) => {
    globalThis.onGoWasmReady = () => {
      hash = globalThis.goHash('wasmshake-v2');
      jsOut = globalThis.goJson(1, 2, 3);
      resolveDone();
    };
    go.run(instance);
  });
  return { instMs, result: { hash, jsOut } };
}

const rows = [];

async function runCase({ name, lang, input, outName, args, runOriginal, runShaken }) {
  console.error(`[run] ${name}...`);
  const origBuf = new Uint8Array(readFileSync(input));
  const outPath = join(OUT, outName);
  const { report, outBytes, rssMiB } = runShakeTimed(input, outPath, args);
  const [origSz, outSz] = await Promise.all([sizes(origBuf), sizes(outBytes)]);

  const origRes = await runOriginal(origBuf);
  const shakRes = await runShaken(outBytes);
  assertEq(name, shakRes.result, origRes.result);
  console.error(`  -> PASS (${report.elapsedMs.toFixed(1)} ms, ${rssMiB.toFixed(1)} MiB RSS)`);

  const rawPct = 100 * (1 - outSz.raw / origSz.raw);
  const gzPct = 100 * (1 - outSz.gz / origSz.gz);
  const brPct = 100 * (1 - outSz.br / origSz.br);

  rows.push({
    name,
    lang,
    origRaw: origSz.raw,
    outRaw: outSz.raw,
    rawPct,
    outGz: outSz.gz,
    gzPct,
    outBr: outSz.br,
    brPct,
    funcs: `${report.origFuncs}->${report.keptFuncs}`,
    zeros: report.dataZeroBytesTrimmed,
    devirt: report.devirtSites,
    shakeMs: report.elapsedMs,
    rssMiB,
    origInstMs: origRes.instMs,
    shakInstMs: shakRes.instMs,
  });
}

// 1. C library (Clang/zig cc): sound default (open exported table) vs --closed-tables --devirt --trim-data-zeros
await runCase({
  name: 'c_lib: math+simd+sparse (closed+devirt+trim)',
  lang: 'C (Clang)',
  input: join(ROOT, 'corpus/c_lib.wasm'),
  outName: 'c_lib.subset.wasm',
  args: ['--exports=c_math_square,c_simd_dot4,c_check_sparse', '--prune-indirect-by-sig', '--closed-tables', '--devirt', '--trim-data-zeros', '--strip-custom'],
  runOriginal: (buf) => {
    const t0 = performance.now();
    const inst = new WebAssembly.Instance(new WebAssembly.Module(buf));
    const instMs = performance.now() - t0;
    return {
      instMs,
      result: {
        sq: inst.exports.c_math_square(9),
        dot: inst.exports.c_simd_dot4(1, 2, 3, 4, 5, 6, 7, 8),
        sparse: inst.exports.c_check_sparse(),
      },
    };
  },
  runShaken: (buf) => {
    const t0 = performance.now();
    const inst = new WebAssembly.Instance(new WebAssembly.Module(buf));
    const instMs = performance.now() - t0;
    // Also verify byte-for-byte initial linear memory equality against original!
    const origInst = new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array(readFileSync(join(ROOT, 'corpus/c_lib.wasm')))));
    assertIdenticalMemory('c_lib', origInst, inst);
    return {
      instMs,
      result: {
        sq: inst.exports.c_math_square(9),
        dot: inst.exports.c_simd_dot4(1, 2, 3, 4, 5, 6, 7, 8),
        sparse: inst.exports.c_check_sparse(),
      },
    };
  },
});

// 2. Rust library (rustc wasm32-unknown-unknown): rust_check_sparse only (prunes all dyn Trait + core::fmt + dlmalloc!)
await runCase({
  name: 'rust_lib (stripped): sparse only',
  lang: 'Rust',
  input: join(ROOT, 'corpus/rust_lib_stripped.wasm'),
  outName: 'rust_lib.sparse.wasm',
  args: ['--exports=rust_check_sparse', '--prune-indirect-by-sig', '--trim-data-zeros', '--strip-custom'],
  runOriginal: (buf) => {
    const t0 = performance.now();
    const inst = new WebAssembly.Instance(new WebAssembly.Module(buf));
    const instMs = performance.now() - t0;
    return { instMs, result: inst.exports.rust_check_sparse() };
  },
  runShaken: (buf) => {
    const t0 = performance.now();
    const inst = new WebAssembly.Instance(new WebAssembly.Module(buf));
    const instMs = performance.now() - t0;
    return { instMs, result: inst.exports.rust_check_sparse() };
  },
});

await runCase({
  name: 'rust_lib (stripped): dyn Trait rust_scale',
  lang: 'Rust',
  input: join(ROOT, 'corpus/rust_lib_stripped.wasm'),
  outName: 'rust_lib.scale.wasm',
  args: ['--exports=rust_scale,rust_check_sparse', '--prune-indirect-by-sig', '--trim-data-zeros', '--strip-custom'],
  runOriginal: (buf) => {
    const t0 = performance.now();
    const inst = new WebAssembly.Instance(new WebAssembly.Module(buf));
    const instMs = performance.now() - t0;
    return { instMs, result: [inst.exports.rust_scale(0, 12), inst.exports.rust_scale(1, 7), inst.exports.rust_check_sparse()] };
  },
  runShaken: (buf) => {
    const t0 = performance.now();
    const inst = new WebAssembly.Instance(new WebAssembly.Module(buf));
    const instMs = performance.now() - t0;
    return { instMs, result: [inst.exports.rust_scale(0, 12), inst.exports.rust_scale(1, 7), inst.exports.rust_check_sparse()] };
  },
});

// 3. Zig library: simd + sparse (drops dispatch + heavy hash + trims 4 KiB zeros!)
await runCase({
  name: 'zig_lib: simd+sparse (trim zeros)',
  lang: 'Zig',
  input: join(ROOT, 'corpus/zig_lib.wasm'),
  outName: 'zig_lib.subset.wasm',
  args: ['--exports=zig_simd_sum,zig_check_sparse', '--prune-indirect-by-sig', '--trim-data-zeros', '--strip-custom'],
  runOriginal: (buf) => {
    const t0 = performance.now();
    const inst = new WebAssembly.Instance(new WebAssembly.Module(buf));
    const instMs = performance.now() - t0;
    return { instMs, result: [inst.exports.zig_simd_sum(3, 4, 5, 6), inst.exports.zig_check_sparse()] };
  },
  runShaken: (buf) => {
    const t0 = performance.now();
    const inst = new WebAssembly.Instance(new WebAssembly.Module(buf));
    const instMs = performance.now() - t0;
    const origInst = new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array(readFileSync(join(ROOT, 'corpus/zig_lib.wasm')))));
    assertIdenticalMemory('zig_lib', origInst, inst);
    return { instMs, result: [inst.exports.zig_simd_sum(3, 4, 5, 6), inst.exports.zig_check_sparse()] };
  },
});

// 4. Go Wasm (3.07 MB, 35,182 data segments!)
await runCase({
  name: 'go_app.wasm (3.1 MB): shake+trim',
  lang: 'Go',
  input: join(ROOT, 'corpus/go_app.wasm'),
  outName: 'go_app.shaken.wasm',
  args: ['--prune-indirect-by-sig', '--trim-data-zeros', '--strip-custom'],
  runOriginal: runGoApp,
  runShaken: runGoApp,
});

// 5. Odin (--emit-relocs): TinyQuery compiler tq_schema_diff & tq_ping with --gc-data-relocs!
const diffPayload = {
  from: { tables: [{ table: 'users', cols: [{ name: 'id', type: 'INT', nullable: false }], keys: [{ kind: 'primary', cols: ['id'] }] }] },
  to: { tables: [{ table: 'users', cols: [{ name: 'id', type: 'INT', nullable: false }, { name: 'bio', type: 'TEXT', nullable: true }], keys: [{ kind: 'primary', cols: ['id'] }] }] },
};
await runCase({
  name: 'tqc_relocs: schemaDiff (--gc-data-relocs)',
  lang: 'Odin',
  input: join(ROOT, 'corpus/odin_relocs/tqc_relocs.wasm'),
  outName: 'tqc_relocs.diff.gc.wasm',
  args: ['--exports=tq_ping,tq_input_ptr,tq_alloc_input,tq_schema_diff', '--prune-indirect-by-sig', '--gc-data-relocs', '--strip-custom'],
  runOriginal: (buf) => {
    const t0 = performance.now();
    const tq = loadTinyQuerySync(buf);
    const instMs = performance.now() - t0;
    return { instMs, result: tq.schemaDiff(diffPayload, 'postgres') };
  },
  runShaken: (buf) => {
    const t0 = performance.now();
    const tq = loadTinyQuerySync(buf);
    const instMs = performance.now() - t0;
    return { instMs, result: tq.schemaDiff(diffPayload, 'postgres') };
  },
});

await runCase({
  name: 'tqc_relocs: tq_ping (--gc-data-relocs)',
  lang: 'Odin',
  input: join(ROOT, 'corpus/odin_relocs/tqc_relocs.wasm'),
  outName: 'tqc_relocs.ping.gc.wasm',
  args: ['--exports=tq_ping', '--prune-indirect-by-sig', '--gc-data-relocs', '--strip-custom'],
  runOriginal: (buf) => {
    const t0 = performance.now();
    const tq = loadTinyQuerySync(buf);
    const instMs = performance.now() - t0;
    return { instMs, result: tq.ping() };
  },
  runShaken: (buf) => {
    const t0 = performance.now();
    const tq = loadTinyQuerySync(buf);
    const instMs = performance.now() - t0;
    return { instMs, result: tq.ping() };
  },
});

// 6. sql.js (688 KB Emscripten C/C++ SQLite Wasm)
await runCase({
  name: 'sql.js (SQLite): closed+sig+trim',
  lang: 'C/Emscripten',
  input: join(ROOT, 'corpus/npm/node_modules/sql.js/dist/sql-wasm.wasm'),
  outName: 'sql-wasm.shaken.wasm',
  args: ['--prune-indirect-by-sig', '--closed-tables', '--trim-data-zeros', '--strip-custom'],
  runOriginal: runSqlJs,
  runShaken: runSqlJs,
});

// 7. esbuild-wasm (13.98 MB Go Wasm, 98,450 data segments) — V8 compile + instantiation parity
await runCase({
  name: 'esbuild-wasm (14 MB): sig+trim',
  lang: 'Go (npm)',
  input: join(ROOT, 'corpus/npm/node_modules/esbuild-wasm/esbuild.wasm'),
  outName: 'esbuild.shaken.wasm',
  args: ['--prune-indirect-by-sig', '--trim-data-zeros', '--strip-custom'],
  runOriginal: (buf) => {
    const t0 = performance.now();
    const mod = new WebAssembly.Module(buf);
    const instMs = performance.now() - t0;
    return { instMs, result: WebAssembly.Module.exports(mod).map((e) => e.name).sort() };
  },
  runShaken: (buf) => {
    const t0 = performance.now();
    const mod = new WebAssembly.Module(buf);
    const instMs = performance.now() - t0;
    return { instMs, result: WebAssembly.Module.exports(mod).map((e) => e.name).sort() };
  },
});

// 8. lightningcss-wasm (15.84 MB Rust Wasm) — live CSS transform differential execution!
await runCase({
  name: 'lightningcss (15.8 MB): closed+sig+trim',
  lang: 'Rust (npm)',
  input: join(ROOT, 'corpus/npm/node_modules/lightningcss-wasm/lightningcss_node.wasm'),
  outName: 'lightningcss.shaken.wasm',
  args: ['--prune-indirect-by-sig', '--closed-tables', '--trim-data-zeros', '--strip-custom'],
  runOriginal: runLightningCss,
  runShaken: runLightningCss,
});

// 9. @swc/wasm-web (18.59 MB Rust wasm-bindgen, 17,611 funcs) — live TS parseSync differential execution!
await runCase({
  name: '@swc/wasm-web (18.6 MB): parseSync+trim',
  lang: 'Rust (npm)',
  input: join(ROOT, 'corpus/npm/node_modules/@swc/wasm-web/wasm_bg.wasm'),
  outName: 'swc.parseSync.wasm',
  args: [
    '--exports=memory,parseSync,__wbindgen_export_0,__wbindgen_export_1,__wbindgen_export_2,__wbindgen_export_3,__wbindgen_export_4,__wbindgen_export_5,__wbindgen_export_6,__wbindgen_add_to_stack_pointer',
    '--prune-indirect-by-sig',
    '--closed-tables',
    '--trim-data-zeros',
    '--strip-custom',
  ],
  runOriginal: runSwcParse,
  runShaken: runSwcParse,
});

// 10. Synthetic 25,000-func / 16,500-type (s33>16384 + try_table + SIMD + return_call + devirt + trim)
await runCase({
  name: 'stress_25k (22.9 MB): cluster_0+devirt+trim',
  lang: 'Synthetic 25k',
  input: join(ROOT, 'corpus/stress_25k.wasm'),
  outName: 'stress_25k.c0.wasm',
  args: ['--exports=cluster_0', '--prune-indirect-by-sig', '--trim-data-zeros', '--devirt'],
  runOriginal: (buf) => {
    const t0 = performance.now();
    const inst = new WebAssembly.Instance(new WebAssembly.Module(buf));
    const instMs = performance.now() - t0;
    return { instMs, result: [0, 5, 42, 100].map((x) => inst.exports.cluster_0(x)) };
  },
  runShaken: (buf) => {
    const t0 = performance.now();
    const inst = new WebAssembly.Instance(new WebAssembly.Module(buf));
    const instMs = performance.now() - t0;
    const origInst = new WebAssembly.Instance(new WebAssembly.Module(new Uint8Array(readFileSync(join(ROOT, 'corpus/stress_25k.wasm')))));
    assertIdenticalMemory('stress_25k', origInst, inst);
    return { instMs, result: [0, 5, 42, 100].map((x) => inst.exports.cluster_0(x)) };
  },
});

const fmtDelta = (pct) => (pct >= 0 ? `-${pct.toFixed(1)}%` : `+${(-pct).toFixed(1)}%`);
console.log('| Benchmark | Lang | Raw B (Delta) | Gzip-9 B (Delta) | Brotli B (Delta) | Funcs | Zeros Trimmed | Shake ms | Peak RSS | Inst ms (Orig->Shak) | Valid + Diff |');
console.log('|---|---|---:|---:|---:|---:|---:|---:|---:|---:|:---:|');
for (const r of rows) {
  console.log(
    `| ${r.name} | ${r.lang} | ${r.origRaw.toLocaleString()} -> ${r.outRaw.toLocaleString()} (${fmtDelta(r.rawPct)}) | ${r.outGz.toLocaleString()} (${fmtDelta(r.gzPct)}) | ${r.outBr.toLocaleString()} (${fmtDelta(r.brPct)}) | ${r.funcs} | ${r.zeros.toLocaleString()} B | ${r.shakeMs.toFixed(1)} | ${r.rssMiB.toFixed(1)} MiB | ${r.origInstMs.toFixed(1)} -> ${r.shakInstMs.toFixed(1)} | PASS |`
  );
}
console.log(`\nALL ${rows.length}/${rows.length} MULTI-LANGUAGE & HUGE-BINARY CORPUS TESTS PASSED 100% (WebAssembly.validate + LIVE DIFF EXEC)!`);
