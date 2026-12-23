#!/usr/bin/env node
// Frontier 3 (v0.8.0): Zero-Dependency Wasm PR Bloat-Diff GitHub Action Engine.
//
// Compares base vs PR `.wasm` files using `wasmshake inspect` + `wasmshake bloat`,
// computes exact raw & Brotli-11 byte deltas, extracts the Top-5 dominator retainers
// and measured actionable recommendations (`--gc-relocs`, `--prune-indirect-by-sig`,
// `--icf`, `--trim-data-zeros`, `--strip-custom`, `--closed-tables`), and renders
// a crisp PR comment Markdown report.

import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { basename, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { brotliCompressSync, constants as zconst } from 'node:zlib';

function defaultBinPath() {
  const repoLocal = fileURLToPath(new URL('../../../wasmshake', import.meta.url));
  if (existsSync(repoLocal)) return repoLocal;
  return 'wasmshake';
}

function brotliSize(buf) {
  const q = buf.byteLength > 10 * 1024 * 1024 ? 9 : 11;
  return brotliCompressSync(buf, { params: { [zconst.BROTLI_PARAM_QUALITY]: q } }).byteLength;
}

function fmtSize(bytes) {
  if (Math.abs(bytes) >= 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(2)} MiB`;
  if (Math.abs(bytes) >= 1024) return `${(bytes / 1024).toFixed(2)} KiB`;
  return `${bytes} B`;
}

function fmtDelta(baseVal, headVal) {
  const diff = headVal - baseVal;
  const sign = diff > 0 ? '+' : '';
  const pct = baseVal > 0 ? ((diff / baseVal) * 100).toFixed(1) : '0.0';
  const pctSign = diff > 0 ? '+' : '';
  return `${sign}${fmtSize(diff)} (${pctSign}${pct}%)`;
}

export function escapeMarkdownCell(s) {
  return String(s)
    .replace(/[\r\n]+/g, ' ')
    .replace(/[\x00-\x1f\x7f]/g, '')
    .replace(/`/g, '&#96;')
    .replace(/\|/g, '\\|')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

export function parseInspectOutput(text) {
  const funcsM = text.match(/Functions:\s+(\d+)\s+defined\s+\((\d+)\s+code bytes\)/);
  const dataM = text.match(/Data:\s+(\d+)\s+segments\s+\([^)]*payload=(\d+)\s+B/);
  const exportsM = text.match(/Exports:\s+(\d+)/);
  const importsM = text.match(/Imports:\s+(\d+)/);
  const tablesM = text.match(/Tables:.*?(\d+)\s+table slots/);
  return {
    definedFuncs: funcsM ? Number(funcsM[1]) : 0,
    codeBytes: funcsM ? Number(funcsM[2]) : 0,
    dataSegments: dataM ? Number(dataM[1]) : 0,
    dataBytes: dataM ? Number(dataM[2]) : 0,
    exports: exportsM ? Number(exportsM[1]) : 0,
    imports: importsM ? Number(importsM[1]) : 0,
    tableSlots: tablesM ? Number(tablesM[1]) : 0,
  };
}

export function parseBloatOutput(text, topN = 5) {
  const retainers = [];
  const recommendations = [];
  const lines = text.split(/\r?\n/);

  let section = '';
  for (const line of lines) {
    if (line.startsWith('Top ') && line.includes('Retainers')) {
      section = 'retainers';
      continue;
    }
    if (line.startsWith('Indirect-Call Signature Groups:')) {
      section = 'sigs';
      continue;
    }
    if (line.startsWith('Actionable Recommendations:')) {
      section = 'recs';
      continue;
    }

    if (section === 'retainers') {
      const m = line.match(/^\s*(\d+)\s+(\d+)\s+B\s+([\d.]+)%\s+(\d+)\s+B\s+(.+?)\s{2,}(.+)$/);
      if (m && retainers.length < topN) {
        retainers.push({
          rank: Number(m[1]),
          retainedBytes: Number(m[2]),
          sharePct: Number(m[3]),
          shallowBytes: Number(m[4]),
          item: m[5].trim(),
          chain: m[6].trim(),
        });
      }
    } else if (section === 'recs') {
      const m = line.match(/^\s*•\s+(--[a-z0-9-]+(?:\s+\([^)]+\))?)\s*:\s*(.+)$/);
      if (m) {
        recommendations.push({
          flag: m[1].trim(),
          detail: m[2].trim(),
        });
      }
    }
  }
  return { retainers, recommendations };
}

export function compareWasmFiles({ basePath, headPath, binPath = defaultBinPath(), exportsList = '', topN = 5 }) {
  const absBase = resolve(basePath);
  const absHead = resolve(headPath);
  const baseBuf = readFileSync(absBase);
  const headBuf = readFileSync(absHead);

  const baseInspectRaw = execFileSync(binPath, ['inspect', absBase, '--top=5'], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
  const headInspectRaw = execFileSync(binPath, ['inspect', absHead, '--top=5'], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });

  const bloatArgs = ['bloat', absHead, `--top=${topN}`];
  if (exportsList) bloatArgs.push(`--exports=${exportsList}`);
  const headBloatRaw = execFileSync(binPath, bloatArgs, { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });

  const baseInfo = {
    path: absBase,
    name: basename(absBase),
    rawBytes: baseBuf.length,
    brotliBytes: brotliSize(baseBuf),
    ...parseInspectOutput(baseInspectRaw),
  };
  const headInfo = {
    path: absHead,
    name: basename(absHead),
    rawBytes: headBuf.length,
    brotliBytes: brotliSize(headBuf),
    ...parseInspectOutput(headInspectRaw),
  };

  const { retainers, recommendations } = parseBloatOutput(headBloatRaw, topN);
  const rawDelta = headInfo.rawBytes - baseInfo.rawBytes;
  const brotliDelta = headInfo.brotliBytes - baseInfo.brotliBytes;
  const statusEmoji = rawDelta < 0 ? '🟢' : rawDelta === 0 ? '⚪' : '🔴';

  const md = [
    `## ${statusEmoji} WasmShake PR Size & Bloat Diff`,
    '',
    `Comparing \`${escapeMarkdownCell(baseInfo.name)}\` (base) → \`${escapeMarkdownCell(headInfo.name)}\` (PR):`,
    '',
    '| Metric | Base | PR | Delta |',
    '| :--- | ---: | ---: | ---: |',
    `| **Raw \`.wasm\`** | ${fmtSize(baseInfo.rawBytes)} (${baseInfo.rawBytes} B) | ${fmtSize(headInfo.rawBytes)} (${headInfo.rawBytes} B) | **${fmtDelta(baseInfo.rawBytes, headInfo.rawBytes)}** |`,
    `| **Brotli-11** | ${fmtSize(baseInfo.brotliBytes)} (${baseInfo.brotliBytes} B) | ${fmtSize(headInfo.brotliBytes)} (${headInfo.brotliBytes} B) | **${fmtDelta(baseInfo.brotliBytes, headInfo.brotliBytes)}** |`,
    `| **Defined Functions** | ${baseInfo.definedFuncs} (${fmtSize(baseInfo.codeBytes)}) | ${headInfo.definedFuncs} (${fmtSize(headInfo.codeBytes)}) | ${headInfo.definedFuncs - baseInfo.definedFuncs >= 0 ? '+' : ''}${headInfo.definedFuncs - baseInfo.definedFuncs} |`,
    `| **Data Payload** | ${fmtSize(baseInfo.dataBytes)} (${baseInfo.dataSegments} segs) | ${fmtSize(headInfo.dataBytes)} (${headInfo.dataSegments} segs) | ${fmtDelta(baseInfo.dataBytes, headInfo.dataBytes)} |`,
    `| **Exports / Table Slots** | ${baseInfo.exports} / ${baseInfo.tableSlots} | ${headInfo.exports} / ${headInfo.tableSlots} | ${headInfo.exports - baseInfo.exports >= 0 ? '+' : ''}${headInfo.exports - baseInfo.exports} / ${headInfo.tableSlots - baseInfo.tableSlots >= 0 ? '+' : ''}${headInfo.tableSlots - baseInfo.tableSlots} |`,
  ];

  if (retainers.length > 0) {
    md.push('', `### Top ${retainers.length} Dominator Retainers (PR Binary)`, '');
    md.push('| # | Retained | Share | Shallow | Item | Retainer Chain |');
    md.push('| ---: | ---: | ---: | ---: | :--- | :--- |');
    for (const r of retainers) {
      md.push(`| ${r.rank} | ${fmtSize(r.retainedBytes)} (${r.retainedBytes} B) | ${r.sharePct.toFixed(2)}% | ${r.shallowBytes} B | \`${escapeMarkdownCell(r.item)}\` | \`${escapeMarkdownCell(r.chain)}\` |`);
    }
  }

  if (recommendations.length > 0) {
    md.push('', '### Actionable Optimization Suggestions', '');
    for (const rec of recommendations) {
      md.push(`- \`${escapeMarkdownCell(rec.flag)}\` — ${escapeMarkdownCell(rec.detail)}`);
    }
  } else {
    md.push('', '### Actionable Optimization Suggestions', '', '- Binary is already well-shaken for the selected exports & flags.');
  }

  return {
    base: baseInfo,
    head: headInfo,
    rawDelta,
    brotliDelta,
    retainers,
    recommendations,
    markdown: md.join('\n') + '\n',
  };
}

// CLI entrypoint when executed directly
const isMain = process.argv[1] && resolve(process.argv[1]) === resolve(fileURLToPath(import.meta.url));
if (isMain) {
  const args = process.argv.slice(2);
  let basePath = '', headPath = '', binPath = defaultBinPath(), outPath = '', exportsList = '', topN = 5, asJson = false, maxIncKb = null;
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a.startsWith('--base=')) basePath = a.slice(7);
    else if (a === '--base') basePath = args[++i];
    else if (a.startsWith('--head=')) headPath = a.slice(7);
    else if (a === '--head') headPath = args[++i];
    else if (a.startsWith('--bin=')) binPath = a.slice(6);
    else if (a === '--bin') binPath = args[++i];
    else if (a.startsWith('--out=')) outPath = a.slice(6);
    else if (a === '--out' || a === '-o') outPath = args[++i];
    else if (a.startsWith('--exports=')) exportsList = a.slice(10);
    else if (a.startsWith('--top=')) topN = Number(a.slice(6)) || 5;
    else if (a.startsWith('--fail-on-increase-kb=')) maxIncKb = Number(a.slice(22));
    else if (a === '--json') asJson = true;
  }
  if (!basePath || !headPath) {
    console.error('Usage: node action.mjs --base=<base.wasm> --head=<pr.wasm> [--bin=<wasmshake>] [--top=5] [--exports=a,b] [--out=<comment.md>] [--json] [--fail-on-increase-kb=N]');
    process.exit(2);
  }
  const result = compareWasmFiles({ basePath, headPath, binPath, exportsList, topN });
  if (outPath) writeFileSync(outPath, result.markdown, 'utf8');
  if (process.env.GITHUB_STEP_SUMMARY) {
    writeFileSync(process.env.GITHUB_STEP_SUMMARY, result.markdown, { flag: 'a' });
  }
  if (process.env.GITHUB_OUTPUT) {
    writeFileSync(
      process.env.GITHUB_OUTPUT,
      `raw-delta=${result.rawDelta}\nbrotli-delta=${result.brotliDelta}\n`,
      { flag: 'a' },
    );
  }
  if (asJson) console.log(JSON.stringify(result, null, 2));
  else console.log(result.markdown);

  if (maxIncKb !== null && Number.isFinite(maxIncKb) && result.rawDelta > maxIncKb * 1024) {
    console.error(`Wasm size budget exceeded: +${(result.rawDelta / 1024).toFixed(2)} KiB > ${maxIncKb} KiB`);
    process.exit(1);
  }
}
