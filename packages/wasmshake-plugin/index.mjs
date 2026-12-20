// Core runtime for `wasmshake-plugin`:
// - Real AST post-DCE export extraction (re-exported from `./ast-extract.mjs`)
// - SHA-256 content-addressable disk cache invoking `wasmshake` with `--report-json`
// - Bidirectional JS <-> Wasm `metadce` dead import stub stripping (AST-based)

import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { parse as acornParse } from 'acorn';
import { extractWasmExportsFromAst } from './ast-extract.mjs';

export { extractWasmExportsFromAst };

/**
 * Inspect a `.wasm` binary directly via V8's `WebAssembly.Module.exports` to get
 * the exact list of export names in the binary (zero external deps).
 */
export function getWasmModuleExports(wasmBytes) {
  const mod = new WebAssembly.Module(wasmBytes);
  return WebAssembly.Module.exports(mod).map((e) => e.name);
}

/**
 * Content-addressable cache key:
 * sha256("wasmshake/v2\0" || flags || wasmBytes || sortedExports).
 */
export function computeCacheKey(wasmBytes, exportsList, flags = {}) {
  const h = createHash('sha256');
  h.update('wasmshake/v2\0');
  h.update(JSON.stringify({
    pruneIndirectBySig: Boolean(flags.pruneIndirectBySig),
    closedTables: Boolean(flags.closedTables),
    trimDataZeros: Boolean(flags.trimDataZeros),
    gcDataRelocs: Boolean(flags.gcDataRelocs),
    devirt: Boolean(flags.devirt),
    devirtUnchecked: Boolean(flags.devirtUnchecked),
    trapStub: Boolean(flags.trapStub),
    stripCustom: Boolean(flags.stripCustom),
    keepImports: Boolean(flags.keepImports),
  }));
  h.update('\0');
  h.update(wasmBytes);
  h.update('\0');
  const sorted = exportsList && exportsList.length > 0 ? [...new Set(exportsList)].sort() : ['*'];
  h.update(sorted.join(','));
  return h.digest('hex');
}

function defaultBinPath() {
  const local = resolve(new URL('../../wasmshake', import.meta.url).pathname);
  return existsSync(local) ? local : 'wasmshake';
}

/**
 * Invoke `wasmshake` with content-addressable disk caching (atomic temp + rename)
 * and structured `--report-json` metadce output.
 */
export function shakeWasmCached({
  wasmPath,
  exportsList = [],
  binPath = defaultBinPath(),
  cacheDir = resolve(process.cwd(), '.wasmshake-cache'),
  pruneIndirectBySig = true,
  closedTables = false,
  trimDataZeros = true,
  gcDataRelocs = false,
  devirt = false,
  devirtUnchecked = false,
  trapStub = false,
  stripCustom = true,
  keepImports = false,
}) {
  const wasmBytes = readFileSync(wasmPath);
  const flags = {
    pruneIndirectBySig,
    closedTables,
    trimDataZeros,
    gcDataRelocs,
    devirt,
    devirtUnchecked,
    trapStub,
    stripCustom,
    keepImports,
  };
  const key = computeCacheKey(wasmBytes, exportsList, flags);
  mkdirSync(cacheDir, { recursive: true });
  const cachedWasm = join(cacheDir, `${key}.wasm`);
  const cachedMeta = join(cacheDir, `${key}.json`);

  if (existsSync(cachedWasm) && existsSync(cachedMeta)) {
    const report = JSON.parse(readFileSync(cachedMeta, 'utf8'));
    return {
      bytes: readFileSync(cachedWasm),
      report,
      prunedImports: report.prunedImports || [],
      cacheKey: key,
      cacheHit: true,
    };
  }

  const tmpWasm = join(cacheDir, `${key}.${process.pid}.tmp.wasm`);
  const tmpMeta = join(cacheDir, `${key}.${process.pid}.tmp.json`);
  const args = ['shake', wasmPath, '-o', tmpWasm, '--report-json'];
  if (exportsList && exportsList.length > 0) {
    args.push(`--exports=${[...new Set(exportsList)].sort().join(',')}`);
  }
  if (pruneIndirectBySig) args.push('--prune-indirect-by-sig');
  if (closedTables) args.push('--closed-tables');
  if (trimDataZeros) args.push('--trim-data-zeros');
  if (gcDataRelocs) args.push('--gc-data-relocs');
  if (devirt) args.push('--devirt');
  if (devirtUnchecked) args.push('--devirt-unchecked');
  if (trapStub) args.push('--trap-stub');
  if (stripCustom) args.push('--strip-custom');
  if (keepImports) args.push('--keep-imports');

  const stdout = execFileSync(binPath, args, { encoding: 'utf8' });
  const report = JSON.parse(stdout.trim());
  writeFileSync(tmpMeta, JSON.stringify(report));
  renameSync(tmpWasm, cachedWasm);
  renameSync(tmpMeta, cachedMeta);

  return {
    bytes: readFileSync(cachedWasm),
    report,
    prunedImports: report.prunedImports || [],
    cacheKey: key,
    cacheHit: false,
  };
}

/**
 * Bidirectional JS <-> Wasm metadce helper:
 * Given a list of pruned Wasm imports `[{ module, name }]`, safely strips matching
 * pure/function-literal properties inside matching `{ [module]: { [name]: ... } }`
 * import objects in bundled JS code using AST spans (zero regexes).
 */
export function stripDeadWasmImportStubs(code, prunedImports, parse = null) {
  if (!prunedImports || prunedImports.length === 0) {
    return { code, strippedCount: 0 };
  }
  const byMod = new Map();
  for (const imp of prunedImports) {
    if (!byMod.has(imp.module)) byMod.set(imp.module, new Set());
    byMod.get(imp.module).add(imp.name);
  }

  let ast;
  try {
    ast = parse
      ? parse(code)
      : acornParse(code, { ecmaVersion: 'latest', sourceType: 'module', allowHashBang: true });
  } catch {
    return { code, strippedCount: 0 };
  }

  const removals = []; // [start, end]
  function isSafeStubValue(node) {
    if (!node) return false;
    return (
      node.type === 'ArrowFunctionExpression' ||
      node.type === 'FunctionExpression' ||
      node.type === 'Identifier' ||
      (node.type === 'MemberExpression' && !node.computed && node.object.type === 'Identifier')
    );
  }

  function propName(prop) {
    if (!prop.computed && prop.key.type === 'Identifier') return prop.key.name;
    if (prop.key.type === 'Literal' && typeof prop.key.value === 'string') return prop.key.value;
    return null;
  }

  function visit(node) {
    if (!node || typeof node !== 'object') return;
    if (node.type === 'Property' && node.value && node.value.type === 'ObjectExpression') {
      const modName = propName(node);
      const deadFields = modName ? byMod.get(modName) : null;
      if (deadFields) {
        for (const inner of node.value.properties) {
          if (inner.type !== 'Property') continue;
          const fn = propName(inner);
          if (fn && deadFields.has(fn) && isSafeStubValue(inner.value)) {
            let end = inner.end;
            while (end < code.length && (code[end] === ' ' || code[end] === '\t')) end++;
            if (code[end] === ',') end++;
            removals.push([inner.start, end]);
          }
        }
      }
    }
    for (const key of Object.keys(node)) {
      if (key === 'start' || key === 'end' || key === 'loc') continue;
      const v = node[key];
      if (Array.isArray(v)) {
        for (const x of v) if (x && typeof x === 'object' && x.type) visit(x);
      } else if (v && typeof v === 'object' && v.type) {
        visit(v);
      }
    }
  }
  visit(ast);

  if (removals.length === 0) return { code, strippedCount: 0 };
  removals.sort((a, b) => b[0] - a[0]);
  let out = code;
  for (const [s, e] of removals) {
    out = out.slice(0, s) + out.slice(e);
  }
  return { code: out, strippedCount: removals.length };
}

export { wasmshakeVitePlugin } from './vite.mjs';
export { wasmshakeEsbuildPlugin } from './esbuild.mjs';
