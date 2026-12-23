#!/usr/bin/env node
// `npx wasmshake` — Unified CLI for `wasmshake-plugin` (v0.10.3)
// Supports:
//   wasmshake auto    --wasm=<in.wasm> --run=<train.mjs> [--run=<more.mjs> ...] --out=<out_dir> [--check=<unseen.mjs> ...] [--host-table-calls] [--split] [--preinit] [--markdown] [--json]
//   wasmshake bisect  --wasm=<in.wasm> --profile=<trace.json> --test=<check.mjs> [--mode=funcs|blocks|data] [--out=<patched.json>] [--json]
//   wasmshake edge    <in.wasm> -o <out_dir> [--profile=<trace.json>] [--budget-kb=1024] [...]
//   wasmshake component <in.wasm> -o <out.wasm> [--exports=a,b] [...]
//   wasmshake attest  <in.wasm> -o <out.wasm> --attest=<attest.json> [...]
//   wasmshake verify-attest <attest.json> --input=<in.wasm> --output=<out.wasm> [...]
//   wasmshake inspect <in.wasm> [...]
//   wasmshake bloat   <in.wasm> [...]
//   wasmshake dts     <in.wasm> [-o <out.d.ts>] [...]
//   wasmshake shake   <in.wasm> -o <out.wasm> [...]
//   (+ transparent forwarding to native `wasmshake` binary for all subcommands, with zero-install
//      in-process `wasmshake.wasm` fallback when native binary is not present!)

import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { brotliCompressSync, constants as zconst } from 'node:zlib';
import { runAuto } from './auto.mjs';
import { runBisect } from './bisect.mjs';
import {
  generateDtsInProcess,
  shakeWasmInProcess,
} from './index.mjs';

function findNativeBinary() {
  const local = fileURLToPath(new URL('../../wasmshake', import.meta.url));
  if (existsSync(local)) return local;
  const probe = spawnSync('wasmshake', ['--help'], { stdio: 'ignore' });
  if (probe.status === 0) return 'wasmshake';
  return null;
}

function printHelp() {
  console.log(`wasmshake (v0.10.3) — Autonomous WebAssembly Tree-Shaker CLI

Usage:
  wasmshake auto          --wasm=<in.wasm> --run=<train.mjs> [--run=<more.mjs> ...] --out=<out_dir> [--check=<unseen.mjs> ...] [--host-table-calls] [--split] [--preinit] [--markdown] [--json]
  wasmshake bisect        --wasm=<in.wasm> --profile=<trace.json> --test=<check.mjs> [--mode=funcs|blocks|data] [--out=<patched.json>] [--json]
  wasmshake edge          <in.wasm> -o <out_dir> [--profile=<trace.json>] [--preinit-snap=<snap.bin>] [--exports=a,b] [--worker-name=<name>] [--budget-kb=1024] [--cf-trampolines[=spec]] [--no-cf-trampolines]
  wasmshake component     <in.wasm> -o <out.wasm> [--exports=a,b] [--opt] [--superopt] [--icf=safe] [--trim-data-zeros] [--reorder-funcs]
  wasmshake attest        <in.wasm> -o <out.wasm> --attest=<attest.json> [shake options...]
  wasmshake verify-attest <attest.json> --input=<in.wasm> --output=<out.wasm> [--profile=<trace.json>]
  wasmshake inspect       <in.wasm> [--top=N] [--per-export]
  wasmshake bloat         <in.wasm> [--exports=a,b] [--top=20] [...]
  wasmshake dts           <in.wasm> [-o <out.d.ts>] [--module-name=<name>]
  wasmshake shake         <in.wasm> -o <out.wasm> [options]
  wasmshake tier          <in.wasm> -o <out_dir> [--exports=a,b] [--gpu-func=<name>] [--profile=<trace.json>]`);
}

function parseBisectArgs(args) {
  const opts = { mode: 'funcs', json: false, verbose: false, extraFlags: [] };
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    const next = () => {
      if (i + 1 >= args.length) throw new Error(`${a} requires a value`);
      return args[++i];
    };
    if (a.startsWith('--wasm=')) opts.wasm = a.slice(7);
    else if (a === '--wasm') opts.wasm = next();
    else if (a.startsWith('--profile=')) opts.profile = a.slice(10);
    else if (a === '--profile') opts.profile = next();
    else if (a.startsWith('--test=')) opts.test = a.slice(7);
    else if (a === '--test') opts.test = next();
    else if (a.startsWith('--mode=')) opts.mode = a.slice(7);
    else if (a === '--mode') opts.mode = next();
    else if (a.startsWith('--out=')) opts.out = a.slice(6);
    else if (a === '--out' || a === '-o') opts.out = next();
    else if (a.startsWith('--bin=')) opts.bin = a.slice(6);
    else if (a === '--json') opts.json = true;
    else if (a === '--verbose') opts.verbose = true;
    else if (a === '--closed-tables' || a === '--opt' || a === '--superopt' || a === '--strip-custom') opts.extraFlags.push(a);
    else if (a === '--help' || a === '-h') { printHelp(); process.exit(0); }
    else throw new Error(`Unknown bisect option: ${a}`);
  }
  if (!opts.wasm || !opts.profile || !opts.test) {
    throw new Error('wasmshake bisect requires --wasm=<in.wasm> --profile=<trace.json> --test=<check.mjs>');
  }
  return opts;
}

function parseAutoArgs(args) {
  const opts = { split: false, preinit: false, markdown: false, json: false, check: [], hostTableCalls: false };
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    const next = () => {
      if (i + 1 >= args.length) throw new Error(`${a} requires a value`);
      return args[++i];
    };
    if (a.startsWith('--wasm=')) opts.wasm = a.slice(7);
    else if (a === '--wasm') opts.wasm = next();
    else if (a.startsWith('--run=')) opts.run = [...(opts.run || []), a.slice(6)];
    else if (a === '--run') opts.run = [...(opts.run || []), next()];
    else if (a.startsWith('--out=')) opts.out = a.slice(6);
    else if (a === '--out' || a === '-o') opts.out = next();
    else if (a.startsWith('--check=')) opts.check.push(a.slice(8));
    else if (a === '--check') opts.check.push(next());
    else if (a === '--host-table-calls') opts.hostTableCalls = true;
    else if (a === '--split') opts.split = true;
    else if (a === '--preinit') opts.preinit = true;
    else if (a === '--markdown') opts.markdown = true;
    else if (a === '--json') opts.json = true;
    else if (a === '--help' || a === '-h') { printHelp(); process.exit(0); }
    else throw new Error(`Unknown auto option: ${a}`);
  }
  if (!opts.wasm || !opts.run || !opts.out) {
    throw new Error('wasmshake auto requires --wasm=<in.wasm> --run=<workload.mjs> --out=<out_dir>');
  }
  return opts;
}

function runDtsInProcessCli(args) {
  let inPath = '', outPath = '', moduleName = '';
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === '-o' || a === '--out') outPath = args[++i];
    else if (a.startsWith('-o=')) outPath = a.slice(3);
    else if (a.startsWith('--out=')) outPath = a.slice(6);
    else if (a.startsWith('--module-name=')) moduleName = a.slice(14);
    else if (!a.startsWith('-') && !inPath) inPath = a;
  }
  if (!inPath) { console.error('error: dts requires <in.wasm>'); process.exit(2); }
  const dts = generateDtsInProcess(readFileSync(inPath), { moduleName });
  if (outPath) writeFileSync(outPath, dts, 'utf8');
  else process.stdout.write(dts);
}

function runShakeInProcessCli(args) {
  let inPath = '', outPath = '', reportJson = false, quiet = false;
  const opts = {
    exportsList: [],
    pruneIndirectBySig: false,
    closedTables: false,
    trimDataZeros: false,
    gcDataRelocs: false,
    icf: false,
    devirt: false,
    devirtUnchecked: false,
    trapStub: false,
    stripCustom: false,
    keepImports: false,
    strictExports: false,
    opt: false,
    superopt: false,
    inlineImports: false,
    cfTrampolines: false,
    reorderFuncs: false,
  };
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === '-o' || a === '--out') outPath = args[++i];
    else if (a.startsWith('-o=')) outPath = a.slice(3);
    else if (a.startsWith('--out=')) outPath = a.slice(6);
    else if (a.startsWith('--exports=')) opts.exportsList = a.slice(10).split(',').map((s) => s.trim()).filter(Boolean);
    else if (a === '--prune-indirect-by-sig') opts.pruneIndirectBySig = true;
    else if (a === '--closed-tables') opts.closedTables = true;
    else if (a === '--trim-data-zeros') opts.trimDataZeros = true;
    else if (a === '--gc-relocs' || a === '--gc-data-relocs') opts.gcDataRelocs = true;
    else if (a === '--icf' || a === '--icf=safe') opts.icf = 'safe';
    else if (a === '--icf=all') opts.icf = 'all';
    else if (a === '--devirt') opts.devirt = true;
    else if (a === '--devirt-unchecked') opts.devirtUnchecked = true;
    else if (a === '--trap-stub') opts.trapStub = true;
    else if (a === '--strip-custom') opts.stripCustom = true;
    else if (a === '--keep-imports') opts.keepImports = true;
    else if (a === '--strict-exports') opts.strictExports = true;
    else if (a === '--opt') opts.opt = true;
    else if (a === '--superopt') opts.superopt = true;
    else if (a === '--inline-imports') opts.inlineImports = true;
    else if (a === '--cf-trampolines') opts.cfTrampolines = true;
    else if (a === '--reorder-funcs') opts.reorderFuncs = true;
    else if (a === '--report-json') reportJson = true;
    else if (a === '--quiet') quiet = true;
    else if (!a.startsWith('-') && !inPath) inPath = a;
  }
  if (!inPath || !outPath) { console.error('error: shake requires <in.wasm> -o <out.wasm>'); process.exit(2); }
  const res = shakeWasmInProcess(readFileSync(inPath), opts);
  writeFileSync(outPath, res.bytes);
  if (reportJson) console.log(JSON.stringify(res.report));
  else if (!quiet) console.log(`wasmshake (wasm): ${inPath} -> ${outPath} (${res.report.origBytes} B -> ${res.bytes.length} B)`);
}

function runInspectFallback(args) {
  const inPath = args.find((a) => !a.startsWith('-'));
  if (!inPath) { console.error('error: inspect requires <in.wasm>'); process.exit(2); }
  const buf = readFileSync(inPath);
  const mod = new WebAssembly.Module(buf);
  const exps = WebAssembly.Module.exports(mod);
  const imps = WebAssembly.Module.imports(mod);
  const br = brotliCompressSync(buf, { params: { [zconst.BROTLI_PARAM_QUALITY]: 11 } }).length;
  console.log(`=== wasmshake inspect (wasm-fallback): ${inPath} (${buf.length} B | brotli ${br} B) ===`);
  console.log(`  Imports: ${imps.length} | Exports: ${exps.length}`);
}

const [, , cmd, ...rest] = process.argv;

if (!cmd || cmd === '-h' || cmd === '--help' || cmd === 'help') {
  printHelp();
  process.exit(0);
}

try {
  if (cmd === 'auto') {
    const opts = parseAutoArgs(rest);
    const { report, markdown } = runAuto(opts);
    if (opts.json) console.log(JSON.stringify(report, null, 2));
    else console.log(markdown);
    process.exit(0);
  }

  if (cmd === 'bisect') {
    const opts = parseBisectArgs(rest);
    const res = runBisect(opts);
    if (opts.json) {
      console.log(JSON.stringify(res, null, 2));
    } else {
      console.log(`wasmshake bisect (--mode=${res.mode}): pinpointed ${res.culprits.length} culprit(s) in ${res.steps} steps (pool=${res.coldPoolSize}, ${res.elapsedMs} ms)`);
      console.log(`  Culprits: [${res.culprits.join(', ')}]`);
      if (res.keepFuncsFlag) console.log(`  Flag:     ${res.keepFuncsFlag}`);
      if (res.outPath) console.log(`  Patched:  ${res.outPath}`);
    }
    process.exit(0);
  }

  const nativeBin = findNativeBinary();
  if (nativeBin) {
    const sp = spawnSync(nativeBin, [cmd, ...rest], { stdio: 'inherit' });
    process.exit(sp.status ?? 1);
  }

  if (cmd === 'dts') { runDtsInProcessCli(rest); process.exit(0); }
  if (cmd === 'shake') { runShakeInProcessCli(rest); process.exit(0); }
  if (cmd === 'inspect') { runInspectFallback(rest); process.exit(0); }

  console.error(`error: command '${cmd}' requires native wasmshake binary on PATH.`);
  process.exit(1);
} catch (err) {
  console.error(`error: ${err?.message || err}`);
  process.exit(1);
}
