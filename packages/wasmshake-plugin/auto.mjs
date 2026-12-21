// Frontier 2 (v0.8.0): Autonomous One-Command Profile-Guided Tree-Shaker (`wasmshake auto`).
//
// Pipeline:
//   1. Instrument `<in.wasm>` (`--trace-data --trace-blocks --trace-mem-hwm`) into a temp file.
//   2. Execute `<workload.mjs>` with `WASMSHAKE_WASM_PATH=<inst.wasm>` AND an automatic zero-boilerplate
//      Node `--import` WebAssembly instantiation hook that captures the live function + block + `.data`
//      + memory-HWM trace automatically (even if `<workload.mjs>` has zero trace code!).
//   3. Shake `<in.wasm>` with the live trace (+ optional `--split` / `--preinit` + strict `.d.ts`!).
//   4. Re-execute `<workload.mjs>` against BOTH `<in.wasm>` AND `<out_dir>/shaken.wasm`, asserting
//      100% exact stdout / JSON live differential parity!
//   5. Emit `<out_dir>/shaken.wasm`, `<out_dir>/shaken.d.ts`, `<out_dir>/trace.json`, `<out_dir>/report.json`,
//      and a PR-ready Markdown summary table.

import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { brotliCompressSync, constants as zconst } from 'node:zlib';
import {
  defragInProcess,
  generateDtsInProcess,
  instrumentWasmInProcess,
  shakeWasmInProcess,
  splitWasmInProcess,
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
    `| **Live Parity** | \`${report.origStdoutHash}\` | \`${report.shakenStdoutHash}\` | ${report.parityPassed ? '✅ **100% Exact Match**' : '❌ **MISMATCH**'} |`,
  ];
  if (report.split) {
    lines.push(`| **Lazy Split Primary** | ${fmtKiB(report.origBytes)} | ${fmtKiB(report.split.primaryBytes)} (+ ${fmtKiB(report.split.secondaryBytes)} lazy) | **${fmtPct(report.origBytes, report.split.primaryBytes)}** |`);
  }
  lines.push('');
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
  const runPath = resolve(options.run);
  const outDir = resolve(options.out);
  const split = Boolean(options.split);
  const preinit = Boolean(options.preinit);
  const binPath = findNativeBin(options.binPath);
  const engine = binPath ? 'native' : 'wasm';

  if (!existsSync(wasmPath)) throw new Error(`Input wasm not found: ${wasmPath}`);
  if (!existsSync(runPath)) throw new Error(`Workload script not found: ${runPath}`);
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
        'instrument', wasmPath, '-o', instPath,
        '--trace-data', '--trace-blocks', '--trace-mem-hwm', '--quiet',
      ], { maxBuffer: 64 * 1024 * 1024 });
    } else {
      const ins = instrumentWasmInProcess(origBytes, {
        traceData: true,
        traceBlocks: true,
        traceMemHwm: true,
      });
      writeFileSync(instPath, ins.bytes);
    }

    // Step 2: Run `<workload.mjs>` on instrumented binary to capture real live trace automatically.
    rmSync(tracePath, { force: true });
    const traceRun = runWorkload(runPath, instPath, { WASMSHAKE_TRACE_OUT: tracePath }, hookPath);
    if (traceRun.status !== 0) {
      throw new Error(`Instrumented workload failed (exit ${traceRun.status}):\n${traceRun.stderr || traceRun.stdout}`);
    }
    if (!existsSync(tracePath)) {
      throw new Error(
        `No WasmShake trace captured from ${runPath}. Ensure the workload loads process.env.WASMSHAKE_WASM_PATH via WebAssembly.Instance / WebAssembly.instantiate.`,
      );
    }
    const trace = JSON.parse(readFileSync(tracePath, 'utf8'));

    // Step 3: Shake `<in.wasm>` with captured trace (+ optional memory HWM tightening + split + strict `.d.ts`).
    let shakeReport;
    if (binPath) {
      const rawRep = execFileSync(binPath, [
        'shake', wasmPath, '-o', shakenPath,
        `--profile=${tracePath}`,
        '--gc-data-profile', '--prune-cold-blocks',
        '--icf=safe', '--opt', '--trim-data-zeros', '--reorder-funcs', '--strip-custom',
        '--report-json',
      ], { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
      shakeReport = JSON.parse(rawRep.trim());
    } else {
      const sh = shakeWasmInProcess(origBytes, {
        profile: trace,
        pruneIndirectBySig: false,
        gcDataProfile: true,
        pruneColdBlocks: true,
        icf: 'safe',
        opt: true,
        trimDataZeros: true,
        reorderFuncs: true,
        stripCustom: true,
      });
      writeFileSync(shakenPath, sh.bytes);
      shakeReport = sh.report;
    }

    // Step 4: Live differential parity check (orig vs shaken), plus safe memory-HWM tightening check.
    const origRun = runWorkload(runPath, wasmPath);
    if (origRun.status !== 0) {
      throw new Error(`Original workload failed (exit ${origRun.status}):\n${origRun.stderr || origRun.stdout}`);
    }

    // Try safe HWM initial-memory compaction when trace recorded mem_hwm; auto-verify & keep only if 100% parity!
    if (trace.mem_hwm && trace.mem_hwm.max_addr > 0 && origMemPages > 1) {
      const hwmPages = Math.max(1, Math.ceil(trace.mem_hwm.max_addr / 65536));
      if (hwmPages < origMemPages) {
        const candPath = join(tmpDir, 'shaken_hwm.wasm');
        let candOk = false;
        try {
          if (binPath) {
            execFileSync(binPath, [
              'defrag', shakenPath, '-o', candPath,
              `--shrink-memory-min=${hwmPages}`, '--quiet',
            ], { maxBuffer: 64 * 1024 * 1024, stdio: 'pipe' });
            candOk = existsSync(candPath);
          } else {
            const df = defragInProcess(readFileSync(shakenPath), { shrinkMemoryMin: hwmPages });
            writeFileSync(candPath, df.bytes);
            candOk = true;
          }
        } catch { candOk = false; }
        if (candOk) {
          const candBytes = readFileSync(candPath);
          const candPages = readMemoryMinPages(candBytes);
          if (candPages > 0 && candPages < origMemPages && WebAssembly.validate(candBytes)) {
            const candRun = runWorkload(runPath, candPath);
            if (candRun.status === 0 && candRun.stdout === origRun.stdout) {
              writeFileSync(shakenPath, candBytes);
            }
          }
        }
      }
    }

    const shakenBytes = readFileSync(shakenPath);
    if (!WebAssembly.validate(shakenBytes)) {
      throw new Error('Shaken binary failed WebAssembly.validate()');
    }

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
          '--gc-data-profile', '--trim-data-zeros', '--strip-custom', '--report-json',
        ], { encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 }).trim());
        splitInfo = {
          primaryPath: primPath,
          secondaryPath: secPath,
          primaryBytes: spRep.primaryBytes,
          secondaryBytes: spRep.secondaryBytes,
        };
      } else {
        const sp = splitWasmInProcess(origBytes, trace, {
          gcDataProfile: true,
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
      workload: runPath,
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
      dtsBytes: Buffer.byteLength(dtsContent, 'utf8'),
      split: splitInfo,
      parityPassed,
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
