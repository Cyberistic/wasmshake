#!/usr/bin/env node
// Real End-to-End TypeScript Bundler Tests (Rollup + esbuild + tsc) for `wasmshake-plugin`!
// Proves ZERO hardcoded wrapper maps, ZERO false positives, metadce import stripping,
// and 100% live execution parity between bundled+shaken vs original Wasm!

import { execFileSync } from 'node:child_process';
import { mkdirSync, readFileSync, rmSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import * as esbuild from 'esbuild';
import { rollup } from 'rollup';

import { extractWasmExportsFromAst } from '../../packages/wasmshake-plugin/ast-extract.mjs';
import { wasmshakeEsbuildPlugin } from '../../packages/wasmshake-plugin/esbuild.mjs';
import { wasmshakeVitePlugin } from '../../packages/wasmshake-plugin/vite.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(HERE, '../..');
const DIST = join(HERE, 'dist');
const CACHE = join(DIST, '.cache');
rmSync(DIST, { recursive: true, force: true });
mkdirSync(DIST, { recursive: true });

const TQ_WASM = '/Users/cyberistic/Documents/tinyquery/frontends/wasm/tq.wasm';
const C_WASM = join(ROOT, 'corpus/c_lib.wasm');
const RUST_WASM = join(ROOT, 'corpus/rust_lib_stripped.wasm');

// Minimal Rollup TS transform plugin using esbuild (strips TS types only, leaves full ESM for Rollup AST tree-shaker!).
function tsStripPlugin() {
  return {
    name: 'ts-strip',
    async load(id) {
      if (!id.endsWith('.ts')) return null;
      const src = readFileSync(id, 'utf8');
      const res = await esbuild.transform(src, { loader: 'ts', format: 'esm' });
      return res.code;
    },
  };
}

function assertEq(label, got, expected) {
  const a = JSON.stringify(got);
  const b = JSON.stringify(expected);
  if (a !== b) throw new Error(`ASSERTION FAILED [${label}]:\n  got:      ${a}\n  expected: ${b}`);
}

function runBundledJs(jsPath, wasmPath) {
  const out = execFileSync(process.execPath, [jsPath], {
    encoding: 'utf8',
    env: { ...process.env, WASM_PATH: wasmPath },
  });
  return JSON.parse(out.trim());
}

// 1. Type-check all TS apps + plugin `.d.ts` with real `tsc --noEmit`!
console.log('=== 1. TypeScript type-check (tsc --noEmit) ===');
execFileSync(join(HERE, 'node_modules/.bin/tsc'), ['-p', join(HERE, 'tsconfig.json')], { stdio: 'inherit' });
console.log('tsc --noEmit: PASS\n');

// 2. Unit check fail-open & AST precision edge cases.
console.log('=== 2. AST Extractor Precision & Fail-Open Checks ===');
{
  const dyn = extractWasmExportsFromAst(`
    function run(inst, k) { return inst.exports[k](); }
    run(new WebAssembly.Instance(mod), 'foo');
  `);
  assertEq('dynamic-computed-fail-open', dyn.failedOpen, true);

  const rest = extractWasmExportsFromAst(`
    const { foo, ...other } = instance.exports;
    foo();
  `);
  assertEq('rest-destructure-fail-open', rest.failedOpen, true);

  const alias = extractWasmExportsFromAst(`
    const e1 = instance.exports;
    const e2 = e1;
    const { a, b: localB, unused } = e2;
    const decoy = { unused: () => 1 };
    decoy.unused();
    a();
    localB();
  `, { knownExports: ['a', 'b', 'unused'] });
  assertEq('chained-alias-zero-fp', alias.failedOpen, false);
  assertEq('chained-alias-exports', alias.exports, ['a', 'b']);
  console.log('AST extractor edge cases (fail-open, rest, chained alias, decoy): PASS\n');
}

// 3. Build & live-verify all 3 TypeScript apps with BOTH esbuild AND Rollup!
const apps = [
  {
    id: 'app1-tinyquery',
    entry: join(HERE, 'app1-tinyquery.ts'),
    wasmPath: TQ_WASM,
    assetName: 'tq.shaken.wasm',
    expectedExports: ['memory', 'tq_alloc_input', 'tq_input_ptr', 'tq_transpile'],
    pluginOpts: {
      pruneIndirectBySig: true,
      trimDataZeros: true,
      stripCustom: true,
      stripDeadImportStubs: true,
    },
  },
  {
    id: 'app2-clib',
    entry: join(HERE, 'app2-clib.ts'),
    wasmPath: C_WASM,
    assetName: 'c_lib.shaken.wasm',
    expectedExports: ['c_math_square', 'c_simd_dot4', 'memory'],
    pluginOpts: {
      pruneIndirectBySig: true,
      closedTables: true,
      devirt: true,
      trimDataZeros: true,
      stripCustom: true,
    },
  },
  {
    id: 'app3-rustlib',
    entry: join(HERE, 'app3-rustlib.ts'),
    wasmPath: RUST_WASM,
    assetName: 'rust_lib.shaken.wasm',
    expectedExports: ['memory', 'rust_scale'],
    pluginOpts: {
      pruneIndirectBySig: true,
      trimDataZeros: true,
      stripCustom: true,
    },
  },
];

const summary = [];

for (const app of apps) {
  // --- A. esbuild ---
  const esDir = join(DIST, 'esbuild', app.id);
  mkdirSync(esDir, { recursive: true });
  const esJs = join(esDir, 'bundle.mjs');
  const esWasm = join(esDir, app.assetName);
  let esReport = null;

  await esbuild.build({
    entryPoints: [app.entry],
    bundle: true,
    format: 'esm',
    platform: 'node',
    treeShaking: true,
    outfile: esJs,
    plugins: [
      wasmshakeEsbuildPlugin({
        wasmPath: app.wasmPath,
        outWasmPath: esWasm,
        cacheDir: CACHE,
        ...app.pluginOpts,
        onReport: (r) => { esReport = r; },
      }),
    ],
  });

  if (!esReport) throw new Error(`esbuild onReport did not fire for ${app.id}`);
  assertEq(`${app.id}:esbuild:failedOpen`, esReport.failedOpen, false);
  assertEq(`${app.id}:esbuild:exports`, esReport.extractedExports, app.expectedExports);
  if (!WebAssembly.validate(readFileSync(esWasm))) throw new Error(`Invalid esbuild wasm for ${app.id}`);

  // Build an unstripped reference bundle to execute against the original unshaken `.wasm`.
  const refJs = join(esDir, 'ref.mjs');
  await esbuild.build({
    entryPoints: [app.entry],
    bundle: true,
    format: 'esm',
    platform: 'node',
    treeShaking: true,
    outfile: refJs,
  });

  const origOut = runBundledJs(refJs, app.wasmPath);
  const esOut = runBundledJs(esJs, esWasm);
  assertEq(`${app.id}:esbuild:live-exec`, esOut, origOut);

  // --- B. Rollup ---
  const roDir = join(DIST, 'rollup', app.id);
  mkdirSync(roDir, { recursive: true });
  const roJs = join(roDir, 'bundle.mjs');
  const roWasm = join(roDir, app.assetName);
  let roReport = null;

  const bundle = await rollup({
    input: app.entry,
    external: ['node:fs', 'node:path', 'node:url'],
    plugins: [
      tsStripPlugin(),
      wasmshakeVitePlugin({
        wasmPath: app.wasmPath,
        assetName: app.assetName,
        cacheDir: CACHE,
        ...app.pluginOpts,
        onReport: (r) => { roReport = r; },
      }),
    ],
  });
  await bundle.write({ file: roJs, format: 'esm' });
  await bundle.close();

  if (!roReport) throw new Error(`rollup onReport did not fire for ${app.id}`);
  assertEq(`${app.id}:rollup:failedOpen`, roReport.failedOpen, false);
  assertEq(`${app.id}:rollup:exports`, roReport.extractedExports, app.expectedExports);
  if (!WebAssembly.validate(readFileSync(roWasm))) throw new Error(`Invalid rollup wasm for ${app.id}`);

  const roOut = runBundledJs(roJs, roWasm);
  assertEq(`${app.id}:rollup:live-exec`, roOut, origOut);

  for (const [bundler, rep] of [['esbuild', esReport], ['rollup', roReport]]) {
    const pct = (100 * (1 - rep.report.outBytes / rep.report.origBytes)).toFixed(1);
    summary.push({
      app: app.id,
      bundler,
      exports: rep.extractedExports.join(', '),
      orig: rep.report.origBytes,
      out: rep.report.outBytes,
      pct,
      prunedImports: rep.prunedImports.length,
      strippedStubs: rep.strippedImportStubs,
      cacheHit: rep.cacheHit,
    });
  }
}

console.log('=== 3. End-to-End TypeScript Bundler Results (Rollup + esbuild) ===');
console.log('| App | Bundler | Extracted Exports (Zero Hardcoding) | Orig B | Shaken B (Delta) | Pruned Imports | Stripped JS Stubs | Live Exec |');
console.log('|---|---|---|---:|---:|---:|---:|:---:|');
for (const r of summary) {
  console.log(`| ${r.app} | ${r.bundler} | \`${r.exports}\` | ${r.orig.toLocaleString()} | ${r.out.toLocaleString()} (-${r.pct}%) | ${r.prunedImports} | ${r.strippedStubs} | PASS |`);
}
console.log('\nALL 6/6 TYPESCRIPT BUNDLER E2E BUILDS + LIVE EXECUTIONS PASSED 100%!');
