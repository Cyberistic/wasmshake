// `wasmshake auto`: one-command profile-guided shake that never returns a wrong answer.
//
//   wasmshake auto --wasm=in.wasm --run=train.mjs --out=out/ [--check=unseen.mjs ...] [--split]
//
//   1. Instrument <in.wasm> (function + branch coverage).
//   2. Run the training workload <train.mjs> with WASMSHAKE_WASM_PATH=<instrumented> and record
//      which code ran (a Node --import hook captures the trace; the workload needs no trace code).
//   3. Shake fail-stop only: --profile --on-cold=trap --prune-cold-blocks. No --gc-data-profile,
//      --opt or --icf, and no memory shrinking: those can change results in ways that can't be
//      proven safe.
//   4. Prove the result fail-stop with verify-shake (same result or a trap, never a different
//      answer). The command fails if the proof fails.
//   5. Re-run the training workload against both builds (must be identical), then every held-out
//      --check workload, which the profile never saw: identical, trap (a coverage gap: add such
//      inputs to training, or use --split), or WRONG (fails the command; cannot happen if
//      verify-shake passed, so it would be a bug worth reporting).
//   6. Emit shaken.wasm, shaken.d.ts, trace.json, report.json and a Markdown summary.

import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { brotliCompressSync, gzipSync, constants as zconst } from 'node:zlib';
import {
  generateDtsInProcess,
  instrumentWasmInProcess,
  shakeWasmInProcess,
  splitWasmInProcess,
  verifyShakeInProcess,
} from './index.mjs';

function findNativeBin(explicitBin) {
  if (explicitBin) return explicitBin;
  const local = fileURLToPath(new URL('../../wasmshake', import.meta.url));
  if (existsSync(local)) return local;
  return null;
}

function brotliSize(buf) {
  const quality = buf.byteLength > 10 * 1024 * 1024 ? 9 : 11;
  return brotliCompressSync(buf, { params: { [zconst.BROTLI_PARAM_QUALITY]: quality } }).byteLength;
}

function sha256Hex(str) {
  return createHash('sha256').update(str).digest('hex').slice(0, 16);
}

function fmtKiB(bytes) {
  if (bytes >= 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(2)} MiB`;
  if (bytes >= 1024) return `${(bytes / 1024).toFixed(2)} KiB`;
  return `${bytes} B`;
}

function fmtPct(orig, now) {
  if (!orig) return '0.0%';
  const pct = ((now - orig) / orig) * 100;
  return `${pct >= 0 ? '+' : ''}${pct.toFixed(1)}%`;
}

function readMemoryMinPages(wasmBytes) {
  try {
    // Quick parser for Wasm Memory section (id=5) initial min pages.
    let p = 8;
    const n = wasmBytes.length;
    const readUleb = () => {
      let res = 0, shift = 0;
      while (p < n) {
        const b = wasmBytes[p++];
        res |= (b & 0x7f) << shift;
        if ((b & 0x80) === 0) break;
        shift += 7;
      }
      return res >>> 0;
    };
    while (p < n) {
      const id = wasmBytes[p++];
      const sz = readUleb();
      const end = p + sz;
      if (id === 5) {
        const count = readUleb();
        if (count > 0) {
          const flags = wasmBytes[p++];
          const minPages = readUleb();
          if ((flags & 1) !== 0) readUleb();
          return minPages;
        }
        return 0;
      }
      p = end;
    }
  } catch { /* ignore */ }
  return 0;
}

function writeTracePreloadHook(tmpDir) {
  const splitRuntimeUrl = pathToFileURL(fileURLToPath(new URL('./split-runtime.mjs', import.meta.url))).href;
  const hookPath = join(tmpDir, 'wasmshake_trace_hook.mjs');
  const code = `
import { writeFileSync, existsSync } from 'node:fs';
import { extractTraceFromInstance } from ${JSON.stringify(splitRuntimeUrl)};

const tracked = [];
function maybeTrack(inst) {
  if (inst && inst.exports && typeof inst.exports.__wasmshake_num_funcs === 'function' && typeof inst.exports.__wasmshake_get_mask === 'function') {
    tracked.push(inst);
  }
  return inst;
}

const OrigInstance = WebAssembly.Instance;
WebAssembly.Instance = new Proxy(OrigInstance, {
  construct(target, args, newTarget) {
    return maybeTrack(Reflect.construct(target, args, newTarget));
  },
});

const origInstantiate = WebAssembly.instantiate.bind(WebAssembly);
WebAssembly.instantiate = async function (...args) {
  const res = await origInstantiate(...args);
  if (res && res.instance) maybeTrack(res.instance);
  else maybeTrack(res);
  return res;
};

if (typeof WebAssembly.instantiateStreaming === 'function') {
  const origStreaming = WebAssembly.instantiateStreaming.bind(WebAssembly);
  WebAssembly.instantiateStreaming = async function (...args) {
    const res = await origStreaming(...args);
    if (res && res.instance) maybeTrack(res.instance);
    return res;
  };
}

function mergeTraces(traces) {
  const base = traces[0];
  const fnSet = new Set(base.executed_funcs || []);
  const dataSet = base.data_trace ? new Set(base.data_trace.touched_blocks || []) : null;
  const blkSet = base.block_trace ? new Set(base.block_trace.executed_sites || []) : null;
  let maxAddr = base.mem_hwm ? base.mem_hwm.max_addr : 0;
  let memPages = base.mem_hwm ? base.mem_hwm.mem_pages : 0;
  for (let i = 1; i < traces.length; i++) {
    const t = traces[i];
    for (const f of (t.executed_funcs || [])) fnSet.add(f);
    if (dataSet && t.data_trace) for (const b of (t.data_trace.touched_blocks || [])) dataSet.add(b);
    if (blkSet && t.block_trace) for (const s of (t.block_trace.executed_sites || [])) blkSet.add(s);
    if (t.mem_hwm) {
      if (t.mem_hwm.max_addr > maxAddr) maxAddr = t.mem_hwm.max_addr;
      if (t.mem_hwm.mem_pages > memPages) memPages = t.mem_hwm.mem_pages;
    }
  }
  const out = { definedFuncs: base.definedFuncs, executed_funcs: [...fnSet].sort((a, b) => a - b) };
  if (dataSet) out.data_trace = { ...base.data_trace, touched_blocks: [...dataSet].sort((a, b) => a - b) };
  if (blkSet) out.block_trace = { ...base.block_trace, executed_sites: [...blkSet].sort((a, b) => a - b) };
  if (base.mem_hwm) out.mem_hwm = { max_addr: maxAddr, mem_pages: memPages };
  return out;
}

let flushed = false;
function flushTrace() {
  if (flushed) return;
  flushed = true;
  const outFile = process.env.WASMSHAKE_TRACE_OUT;
  if (!outFile || existsSync(outFile) || tracked.length === 0) return;
  const traces = tracked.map((inst) => extractTraceFromInstance(inst));
  writeFileSync(outFile, JSON.stringify(mergeTraces(traces)));
}

process.on('beforeExit', flushTrace);
process.on('exit', flushTrace);
`;
  writeFileSync(hookPath, code, 'utf8');
  return hookPath;
}

function verifyNative(binPath, origPath, shakenPath, hostTableCalls) {
  try {
    execFileSync(binPath, ['verify-shake', origPath, shakenPath, ...(hostTableCalls ? ['--host-table-calls'] : [])], { encoding: 'utf8', stdio: 'pipe' });
    return { ok: true };
  } catch (e) {
    return { ok: false, reason: String(e.stdout || e.message).replace(/^FAIL [^:]*: /, '').trim() };
  }
}

function runWorkload(workloadPath, wasmPath, extraEnv = {}, preloadHook = null, timeoutMs = 60000) {
  const args = [];
  if (preloadHook) {
    args.push('--import', pathToFileURL(preloadHook).href);
  }
  args.push(workloadPath);
  const t0 = performance.now();
  const sp = spawnSync(process.execPath, args, {
    encoding: 'utf8',
    timeout: timeoutMs,
    maxBuffer: 32 * 1024 * 1024,
    env: {
      ...process.env,
      WASMSHAKE_WASM_PATH: wasmPath,
      ...extraEnv,
    },
  });
  return {
    status: sp.status,
    signal: sp.signal,
    stdout: sp.stdout || '',
    stderr: sp.stderr || '',
    elapsedMs: Number((performance.now() - t0).toFixed(2)),
  };
}

// Union of several traces of the same instrumented binary: numeric arrays (executed functions,
// touched data blocks, executed branch sites) merge as sets, `max*` numbers take the maximum, and
// everything else must agree (it describes the binary, not the run).
export function mergeTraces(traces) {
  const merge = (a, b, key = '') => {
    if (Array.isArray(a) && Array.isArray(b)) return [...new Set([...a, ...b])].sort((x, y) => x - y);
    if (typeof a === 'number' && typeof b === 'number') {
      if (/max/i.test(key)) return Math.max(a, b);
      if (a !== b) throw new Error(`traces disagree on ${key} (${a} vs ${b}): were they captured from the same instrumented binary?`);
      return a;
    }
    if (a && b && typeof a === 'object' && typeof b === 'object') {
      const out = { ...a };
      for (const k of Object.keys(b)) out[k] = k in a ? merge(a[k], b[k], k) : b[k];
      return out;
    }
    return a ?? b;
  };
  return traces.reduce((acc, t) => merge(acc, t));
}

export function formatAutoMarkdown(report) {
  const lines = [
    '### WasmShake Auto Report',
    '',
    '| Metric | Original | Shaken | Delta |',
    '| :--- | ---: | ---: | ---: |',
    `| **Raw Size** | ${fmtKiB(report.origBytes)} (${report.origBytes} B) | ${fmtKiB(report.shakenBytes)} (${report.shakenBytes} B) | **${fmtPct(report.origBytes, report.shakenBytes)}** |`,
    `| **Brotli Size** | ${fmtKiB(report.origBrotli)} (${report.origBrotli} B) | ${fmtKiB(report.shakenBrotli)} (${report.shakenBrotli} B) | **${fmtPct(report.origBrotli, report.shakenBrotli)}** |`,
    `| **Defined Funcs** | ${report.origFuncs} | ${report.keptFuncs} (${report.hotFuncs} hot) | **${fmtPct(report.origFuncs, report.keptFuncs)}** |`,
    `| **Initial RAM** | ${report.origMemPages} pages (${fmtKiB(report.origMemPages * 65536)}) | ${report.shakenMemPages} pages (${fmtKiB(report.shakenMemPages * 65536)}) | **${fmtPct(report.origMemPages || 1, report.shakenMemPages || 1)}** |`,
    `| **Training parity** | \`${report.origStdoutHash}\` | \`${report.shakenStdoutHash}\` | ${report.parityPassed ? '✅ identical' : '❌ MISMATCH'} |`,
    `| **verify-shake** | | | ✅ fail-stop: same result or a trap, never a different answer${report.hostTableCalls ? ' (assuming the host only calls table entries)' : ''} |`,
  ];
  if (report.reorder) {
    const { kept, gzip: [pg, rg], brotli: [pb, rb] } = report.reorder;
    lines.push(`| **Function reordering** | ${pg} B gz / ${pb} B br | ${rg} B gz / ${rb} B br | ${kept ? 'kept' : 'skipped: it grew the compressed file'} |`);
  }
  if (report.checks.length > 0) {
    const n = (k) => report.checks.filter((c) => c.outcome === k).length;
    lines.push(`| **Held-out workloads** | ${report.checks.length} | | ${n('identical')} identical, ${n('trap')} trap (coverage gap), ${n('wrong')} wrong${n('skipped') ? `, ${n('skipped')} skipped` : ''} |`);
  }
  if (report.split) {
    lines.push(`| **Lazy Split Primary** | ${fmtKiB(report.origBytes)} | ${fmtKiB(report.split.primaryBytes)} (+ ${fmtKiB(report.split.secondaryBytes)} lazy) | **${fmtPct(report.origBytes, report.split.primaryBytes)}** |`);
  }
  lines.push('');
  for (const c of report.checks.filter((x) => x.outcome === 'trap')) {
    lines.push(`- **Trap in held-out \`${c.workload.split('/').pop()}\`**: ${c.trapAt.length ? c.trapAt.join('; ') : 'location unavailable (wasm engine)'}. Add such inputs to training, or run \`wasmshake heal\` with this stack.`);
  }
  lines.push(`- **Artifacts**: \`shaken.wasm\`, \`shaken.d.ts\` (${report.dtsBytes} B), \`trace.json\`, \`report.json\``);
  if (report.profileDataZeroedBytes > 0 || report.profilePrunedBlocks > 0) {
    lines.push(`- **PGO Pruning**: ${report.profileDataZeroedBytes} B cold \`.data\` zeroed, ${report.profilePrunedBlocks} cold blocks pruned, ${report.icfFoldedFuncs} ICF folded`);
  }
  lines.push(`- **Total Time**: ${report.elapsedMs} ms (engine: \`${report.engine}\`)`);
  return lines.join('\n');
}

export function runAuto(options) {
  const t0 = performance.now();
  const wasmPath = resolve(options.wasm);
  // Several training workloads: each runs on the instrumented binary in its own process and the
  // traces merge (union of executed functions, data blocks and branch sites).
  const runPaths = [].concat(options.run || []).map((p) => resolve(p));
  const runPath = runPaths[0];
  const outDir = resolve(options.out);
  const split = Boolean(options.split);
  const preinit = Boolean(options.preinit);
  const hostTableCalls = Boolean(options.hostTableCalls);
  const checkPaths = [].concat(options.check || []).map((p) => resolve(p));
  for (const p of checkPaths) if (!existsSync(p)) throw new Error(`Held-out workload not found: ${p}`);
  const binPath = findNativeBin(options.binPath);
  const engine = binPath ? 'native' : 'wasm';

  if (!existsSync(wasmPath)) throw new Error(`Input wasm not found: ${wasmPath}`);
  for (const p of runPaths) if (!existsSync(p)) throw new Error(`Workload script not found: ${p}`);
  mkdirSync(outDir, { recursive: true });

  const origBytes = readFileSync(wasmPath);
  const origMemPages = readMemoryMinPages(origBytes);
  const tmpDir = mkdtempSync(join(tmpdir(), 'wasmshake-auto-'));

  try {
    const instPath = join(tmpDir, 'instrumented.wasm');
    const tracePath = join(outDir, 'trace.json');
    const shakenPath = join(outDir, 'shaken.wasm');
    const dtsPath = join(outDir, 'shaken.d.ts');
    const reportPath = join(outDir, 'report.json');
    const hookPath = writeTracePreloadHook(tmpDir);

    // Step 1: Instrument `<in.wasm>` with data + block + memory HWM tracing.
    if (binPath) {
      execFileSync(binPath, [
        'instrument', wasmPath, '-o', instPath, '--trace-blocks', '--quiet',
      ], { maxBuffer: 64 * 1024 * 1024 });
    } else {
      const ins = instrumentWasmInProcess(origBytes, {
        traceData: false,
        traceBlocks: true,
        traceMemHwm: false,
      });
      writeFileSync(instPath, ins.bytes);
    }

    // Step 2: Run each training workload on the instrumented binary and merge the traces.
    const traces = [];
    for (const [i, p] of runPaths.entries()) {
      const one = join(tmpDir, `trace.${i}.json`);
      const traceRun = runWorkload(p, instPath, { WASMSHAKE_TRACE_OUT: one }, hookPath);
      if (traceRun.status !== 0) {
        throw new Error(`Instrumented workload ${p} failed (exit ${traceRun.status}):\n${traceRun.stderr || traceRun.stdout}`);
      }
      if (!existsSync(one)) {
        throw new Error(
          `No WasmShake trace captured from ${p}. Ensure the workload loads process.env.WASMSHAKE_WASM_PATH via WebAssembly.Instance / WebAssembly.instantiate.`,
        );
      }
      traces.push(JSON.parse(readFileSync(one, 'utf8')));
    }
    const trace = mergeTraces(traces);
    writeFileSync(tracePath, JSON.stringify(trace));

    // Step 3: Shake `<in.wasm>` with captured trace (+ optional memory HWM tightening + split + strict `.d.ts`).
    // Function reordering shrinks the raw file but can grow the gzipped one (it moves similar code
    // out of gzip's 32 KB window), so shake both ways and keep it only if neither gzip nor brotli grows.
    const shakeOnce = (reorderFuncs) => {
      if (binPath) {
        const out = `${shakenPath}.${reorderFuncs ? 'r' : 'n'}`;
        const rawRep = execFileSync(binPath, [
          'shake', wasmPath, '-o', out,
          `--profile=${tracePath}`, '--on-cold=trap', '--prune-cold-blocks',
          '--trim-data-zeros', ...(reorderFuncs ? ['--reorder-funcs'] : []), '--strip-custom', '--report-json',
        ], { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
        const bytes = readFileSync(out);
        rmSync(out, { force: true });
        return { bytes, report: JSON.parse(rawRep.trim()) };
      }
      return shakeWasmInProcess(origBytes, {
        profile: trace,
        pruneIndirectBySig: false,
        gcDataProfile: false,
        pruneColdBlocks: true,
        trimDataZeros: true,
        reorderFuncs,
        stripCustom: true,
      });
    };
    const compressed = (b) => [gzipSync(b, { level: 9 }).length, brotliCompressSync(b, { params: { [zconst.BROTLI_PARAM_QUALITY]: 11 } }).length];
    const plain = shakeOnce(false), reordered = shakeOnce(true);
    const [pg, pb] = compressed(plain.bytes), [rg, rb] = compressed(reordered.bytes);
    const reorderKept = rg <= pg && rb <= pb;
    const chosen = reorderKept ? reordered : plain;
    writeFileSync(shakenPath, chosen.bytes);
    const shakeReport = chosen.report;
    const reorder = { kept: reorderKept, gzip: [pg, rg], brotli: [pb, rb] };

    // Step 4: Live differential parity check (orig vs shaken), plus safe memory-HWM tightening check.
    for (const p of runPaths.slice(1)) {
      const a = runWorkload(p, wasmPath), b = runWorkload(p, shakenPath);
      if (a.status !== 0) throw new Error(`Original workload ${p} failed (exit ${a.status}):\n${a.stderr || a.stdout}`);
      if (b.status !== 0 || a.stdout !== b.stdout) throw new Error(`Training parity FAILED on ${p}: shaken exit=${b.status}\n  ${b.stderr.slice(0, 300)}`);
    }
    const origRun = runWorkload(runPath, wasmPath);
    if (origRun.status !== 0) {
      throw new Error(`Original workload failed (exit ${origRun.status}):\n${origRun.stderr || origRun.stdout}`);
    }

    const shakenBytes = readFileSync(shakenPath);
    if (!WebAssembly.validate(shakenBytes)) {
      throw new Error('Shaken binary failed WebAssembly.validate()');
    }

    // Step 4: prove the shaken binary fail-stop (same result or a trap, never a different answer).
    const verify = binPath
      ? verifyNative(binPath, wasmPath, shakenPath, hostTableCalls)
      : verifyShakeInProcess(origBytes, shakenBytes, { hostTableCalls });
    if (!verify.ok) throw new Error(`verify-shake rejected the shaken binary: ${verify.reason}`);

    const shakenRun = runWorkload(runPath, shakenPath);
    const parityPassed = shakenRun.status === 0 && shakenRun.stdout === origRun.stdout;
    if (!parityPassed) {
      throw new Error(
        `Live differential parity FAILED!\n` +
        `  orig exit=${origRun.status}, shaken exit=${shakenRun.status}\n` +
        `  orig stdout:   ${origRun.stdout.slice(0, 300)}\n` +
        `  shaken stdout: ${shakenRun.stdout.slice(0, 300)}\n` +
        `  shaken stderr: ${shakenRun.stderr.slice(0, 300)}`,
      );
    }

    // Step 5: held-out workloads the profile never saw.
    const checks = checkPaths.map((p) => {
      const a = runWorkload(p, wasmPath), b = runWorkload(p, shakenPath);
      let outcome = 'wrong';
      if (a.status !== 0) outcome = 'skipped'; // the original itself fails on this workload
      else if (b.status === 0 && b.stdout === a.stdout) outcome = 'identical';
      else if (/RuntimeError: (unreachable|.*function signature mismatch)/.test(b.stderr)) outcome = 'trap';
      // Where did it trap? `wasmshake heal --dry-run` maps the stack back to the original function.
      let trapAt = [];
      if (outcome === 'trap' && binPath) {
        const log = join(tmpDir, 'check-stderr.log');
        writeFileSync(log, b.stderr.replace(/\n/g, ' '));
        try {
          trapAt = execFileSync(binPath, ['heal', wasmPath, shakenPath, `--trace=${tracePath}`, `--logs=${log}`, '--dry-run',
            ...(hostTableCalls ? ['--host-table-calls'] : [])], { encoding: 'utf8', stdio: 'pipe' })
            .split('\n').filter((l) => l.startsWith('  wasm-function') || l.startsWith('  trap stub')).map((l) => l.trim());
        } catch { /* location is best-effort; the trap itself is already reported */ }
      }
      return { workload: p, outcome, trapAt, origStdout: a.stdout.slice(0, 300), shakenStdout: b.stdout.slice(0, 300), shakenStderr: b.stderr.slice(0, 300) };
    });
    const wrong = checks.filter((c) => c.outcome === 'wrong');
    if (wrong.length > 0) {
      throw new Error(`Held-out workload gave a DIFFERENT result (please report this as a bug):\n` +
        wrong.map((c) => `  ${c.workload}\n    orig:   ${c.origStdout}\n    shaken: ${c.shakenStdout}\n    stderr: ${c.shakenStderr}`).join('\n'));
    }

    // Emit strict TypeScript `.d.ts` for shaken.wasm
    let dtsContent;
    if (binPath) {
      dtsContent = execFileSync(binPath, ['dts', shakenPath], { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 });
    } else {
      dtsContent = generateDtsInProcess(shakenBytes);
    }
    writeFileSync(dtsPath, dtsContent, 'utf8');

    // Optional `--split` (2-way lazy primary + secondary)
    let splitInfo = null;
    if (split) {
      const splitDir = join(outDir, 'split');
      mkdirSync(splitDir, { recursive: true });
      const primPath = join(splitDir, 'primary.wasm');
      const secPath = join(splitDir, 'secondary.wasm');
      if (binPath) {
        const spRep = JSON.parse(execFileSync(binPath, [
          'shake', wasmPath, '-o', primPath,
          `--profile=${tracePath}`, '--on-cold=split', `--split-out=${secPath}`,
          '--trim-data-zeros', '--strip-custom', '--report-json',
        ], { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 }).trim());
        splitInfo = {
          primaryPath: primPath,
          secondaryPath: secPath,
          primaryBytes: spRep.primaryBytes,
          secondaryBytes: spRep.secondaryBytes,
        };
      } else {
        const sp = splitWasmInProcess(origBytes, trace, {
          gcDataProfile: false,
          trimDataZeros: true,
          stripCustom: true,
        });
        writeFileSync(primPath, sp.primaryBytes);
        writeFileSync(secPath, sp.secondaryBytes);
        splitInfo = {
          primaryPath: primPath,
          secondaryPath: secPath,
          primaryBytes: sp.primaryBytes.length,
          secondaryBytes: sp.secondaryBytes.length,
        };
      }
    }

    const shakenMemPages = readMemoryMinPages(shakenBytes);
    const report = {
      version: '0.8.0',
      engine,
      wasmInput: wasmPath,
      workload: runPaths.join(','),
      outDir,
      preinitRequested: preinit,
      origBytes: origBytes.length,
      shakenBytes: shakenBytes.length,
      origBrotli: brotliSize(origBytes),
      shakenBrotli: brotliSize(shakenBytes),
      origFuncs: shakeReport.origFuncs ?? trace.definedFuncs ?? 0,
      keptFuncs: shakeReport.keptFuncs ?? 0,
      hotFuncs: (trace.executed_funcs || []).length,
      origMemPages,
      shakenMemPages,
      memHwmBytes: trace.mem_hwm ? trace.mem_hwm.max_addr : 0,
      profileDataZeroedBytes: shakeReport.profileDataZeroedBytes ?? 0,
      profilePrunedBlocks: shakeReport.profilePrunedBlocks ?? 0,
      icfFoldedFuncs: shakeReport.icfFoldedFuncs ?? 0,
      reorder,
      dtsBytes: Buffer.byteLength(dtsContent, 'utf8'),
      split: splitInfo,
      parityPassed,
      verified: true,
      hostTableCalls,
      checks: checks.map(({ workload, outcome, trapAt }) => ({ workload, outcome, trapAt })),
      origRunMs: origRun.elapsedMs,
      shakenRunMs: shakenRun.elapsedMs,
      origStdoutHash: sha256Hex(origRun.stdout),
      shakenStdoutHash: sha256Hex(shakenRun.stdout),
      elapsedMs: Number((performance.now() - t0).toFixed(2)),
    };
    writeFileSync(reportPath, JSON.stringify(report, null, 2) + '\n', 'utf8');
    return { report, markdown: formatAutoMarkdown(report) };
  } finally {
    rmSync(tmpDir, { recursive: true, force: true });
  }
}
