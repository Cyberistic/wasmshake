// Post-`unjs/unwasm` auto-discovery Rollup/Vite/Rolldown plugin, `@wasmshake/nitro` module hook,
// and bidirectional JS <-> Wasm fixed-point DCE engine.

import { parse as acornParse } from 'acorn';
import {
  extractWasmExportsFromAst,
  generateDtsInProcess,
  shakeWasmInProcess,
  stripDeadWasmImportStubs,
} from './index.mjs';
import { parseWasmInterface } from './parse-wasm.mjs';

function parseJsAst(code, parseFn = null) {
  return parseFn
    ? parseFn(code)
    : acornParse(code, { ecmaVersion: 'latest', sourceType: 'module', allowHashBang: true });
}

function isAstNode(x) {
  return x !== null && typeof x === 'object' && typeof x.type === 'string';
}

function forEachAstChild(node, cb) {
  for (const key of Object.keys(node)) {
    if (key === 'parent' || key === 'start' || key === 'end' || key === 'loc') continue;
    const val = node[key];
    if (Array.isArray(val)) {
      for (const item of val) {
        if (isAstNode(item)) cb(item);
      }
    } else if (isAstNode(val)) {
      cb(val);
    }
  }
}

function walkAst(node, enter, leave) {
  if (!isAstNode(node)) return;
  if (enter && enter(node) === false) return;
  forEachAstChild(node, (child) => walkAst(child, enter, leave));
  if (leave) leave(node);
}

function isFunctionAstNode(node) {
  return (
    node.type === 'FunctionDeclaration' ||
    node.type === 'FunctionExpression' ||
    node.type === 'ArrowFunctionExpression'
  );
}

function collectPatternNames(pattern, out) {
  if (!pattern) return;
  switch (pattern.type) {
    case 'Identifier':
      out.push(pattern.name);
      break;
    case 'AssignmentPattern':
      collectPatternNames(pattern.left, out);
      break;
    case 'RestElement':
      collectPatternNames(pattern.argument, out);
      break;
    case 'ArrayPattern':
      for (const el of pattern.elements) if (el) collectPatternNames(el, out);
      break;
    case 'ObjectPattern':
      for (const prop of pattern.properties) {
        if (prop.type === 'RestElement') collectPatternNames(prop.argument, out);
        else collectPatternNames(prop.value, out);
      }
      break;
  }
}

function isIdentifierReference(node) {
  const p = node.parent;
  if (!p) return false;
  if (p.type === 'MemberExpression' && p.property === node && !p.computed) return false;
  if (p.type === 'Property' && p.key === node && !p.computed && !p.shorthand) return false;
  if (p.type === 'MethodDefinition' && p.key === node && !p.computed) return false;
  if (p.type === 'PropertyDefinition' && p.key === node && !p.computed) return false;
  if (p.type === 'LabeledStatement' && p.label === node) return false;
  if ((p.type === 'BreakStatement' || p.type === 'ContinueStatement') && p.label === node) return false;
  if (p.type === 'VariableDeclarator' && p.id === node) return false;
  if (
    (p.type === 'FunctionDeclaration' ||
      p.type === 'FunctionExpression' ||
      p.type === 'ClassDeclaration' ||
      p.type === 'ClassExpression') &&
    p.id === node
  ) {
    return false;
  }
  if (isFunctionAstNode(p) && p.params.includes(node)) return false;
  if (p.type === 'CatchClause' && p.param === node) return false;
  if (
    p.type === 'ImportSpecifier' ||
    p.type === 'ImportDefaultSpecifier' ||
    p.type === 'ImportNamespaceSpecifier'
  ) {
    return false;
  }
  if (p.type === 'ExportSpecifier' && p.exported === node && p.local !== node) return false;

  // Exclude pattern targets inside destructuring (except Property.value when shorthand is handled separately).
  let cur = node;
  let par = p;
  while (par) {
    if (par.type === 'Property' && par.value === cur && par.parent && par.parent.type === 'ObjectPattern') {
      return false;
    }
    if (par.type === 'ArrayPattern' && par.elements.includes(cur)) return false;
    if (par.type === 'RestElement' && par.argument === cur) return false;
    if (par.type === 'AssignmentPattern' && par.left === cur) return false;
    if (par.type === 'VariableDeclarator' && par.id === cur) return false;
    if (isFunctionAstNode(par) && par.params.includes(cur)) return false;
    if (
      par.type === 'ObjectPattern' ||
      par.type === 'ArrayPattern' ||
      par.type === 'AssignmentPattern' ||
      par.type === 'RestElement'
    ) {
      cur = par;
      par = par.parent;
      continue;
    }
    break;
  }
  return true;
}

function getPropName(prop) {
  if (!prop.computed && prop.key.type === 'Identifier') return prop.key.name;
  if (prop.key.type === 'Literal' && typeof prop.key.value === 'string') return prop.key.value;
  return null;
}

function isSafeStubValue(node) {
  if (!node) return false;
  return (
    node.type === 'ArrowFunctionExpression' ||
    node.type === 'FunctionExpression' ||
    node.type === 'Identifier' ||
    (node.type === 'MemberExpression' && !node.computed && node.object.type === 'Identifier')
  );
}

/**
 * Collect identifier names referenced inside the AST spans of import stubs that
 * `stripDeadWasmImportStubs` is about to remove.
 */
function collectStubReferencedNames(code, prunedImports, parseFn = null) {
  const referenced = new Set();
  if (!prunedImports || prunedImports.length === 0) return referenced;

  const byMod = new Map();
  for (const imp of prunedImports) {
    if (!byMod.has(imp.module)) byMod.set(imp.module, new Set());
    byMod.get(imp.module).add(imp.name);
  }

  let ast;
  try {
    ast = parseJsAst(code, parseFn);
  } catch {
    return referenced;
  }

  walkAst(ast, (node) => {
    forEachAstChild(node, (child) => {
      child.parent = node;
    });
  });

  walkAst(ast, (node) => {
    if (node.type === 'Property' && node.value && node.value.type === 'ObjectExpression') {
      const modName = getPropName(node);
      const deadFields = modName ? byMod.get(modName) : null;
      if (!deadFields) return;
      for (const inner of node.value.properties) {
        if (inner.type !== 'Property') continue;
        const fn = getPropName(inner);
        if (fn && deadFields.has(fn) && isSafeStubValue(inner.value)) {
          walkAst(inner.value, (n) => {
            if (n.type === 'Identifier' && isIdentifierReference(n)) {
              referenced.add(n.name);
            }
          });
        }
      }
    }
  });

  return referenced;
}

function isPureHelperInit(node) {
  return (
    node !== null &&
    (node.type === 'ArrowFunctionExpression' || node.type === 'FunctionExpression')
  );
}

/**
 * Transitively prune top-level, non-exported pure helper functions/arrows that became
 * completely unreachable after dead Wasm import stubs were stripped.
 *
 * Only prunes helpers that are (a) in the transitive closure of `seedNames` (names
 * referenced by stripped stubs) AND (b) unreachable from any surviving root statement
 * or export. Fails open if `eval`/`with` is present or AST parsing fails.
 *
 * @param {string} code
 * @param {Iterable<string>} seedNames
 * @param {((code: string) => any) | null} [parseFn]
 * @returns {{ code: string, prunedHelpers: string[] }}
 */
export function pruneDeadLocalHelpers(code, seedNames, parseFn = null) {
  const seeds = new Set(seedNames || []);
  if (seeds.size === 0) return { code, prunedHelpers: [] };

  let ast;
  try {
    ast = parseJsAst(code, parseFn);
  } catch {
    return { code, prunedHelpers: [] };
  }

  if (!ast || ast.type !== 'Program' || !Array.isArray(ast.body)) {
    return { code, prunedHelpers: [] };
  }

  // Attach parent pointers and fail-open on `eval` or `with`.
  let hasUnsafeDynamic = false;
  walkAst(ast, (node) => {
    if (node.type === 'WithStatement') hasUnsafeDynamic = true;
    if (node.type === 'CallExpression' && node.callee.type === 'Identifier' && node.callee.name === 'eval') {
      hasUnsafeDynamic = true;
    }
    forEachAstChild(node, (child) => {
      child.parent = node;
    });
  });
  if (hasUnsafeDynamic) return { code, prunedHelpers: [] };

  // Collect exported names so we NEVER prune an exported binding.
  const exportedNames = new Set();
  for (const stmt of ast.body) {
    if (stmt.type === 'ExportNamedDeclaration') {
      if (stmt.declaration) {
        if (stmt.declaration.id && stmt.declaration.id.type === 'Identifier') {
          exportedNames.add(stmt.declaration.id.name);
        }
        if (stmt.declaration.type === 'VariableDeclaration') {
          for (const d of stmt.declaration.declarations) {
            const names = [];
            collectPatternNames(d.id, names);
            for (const n of names) exportedNames.add(n);
          }
        }
      }
      if (Array.isArray(stmt.specifiers)) {
        for (const spec of stmt.specifiers) {
          if (spec.local && spec.local.type === 'Identifier') {
            exportedNames.add(spec.local.name);
          }
        }
      }
    } else if (stmt.type === 'ExportDefaultDeclaration') {
      if (stmt.declaration && stmt.declaration.type === 'Identifier') {
        exportedNames.add(stmt.declaration.name);
      } else if (stmt.declaration && stmt.declaration.id && stmt.declaration.id.type === 'Identifier') {
        exportedNames.add(stmt.declaration.id.name);
      }
    }
  }

  // Collect candidate top-level pure helper declarations.
  // Map<name, { name, node, stmt, start, end, canRemoveWholeStmt }>
  const candidates = new Map();
  const candidateNodes = new Set();

  for (const stmt of ast.body) {
    if (stmt.type === 'FunctionDeclaration' && stmt.id && stmt.id.type === 'Identifier') {
      const name = stmt.id.name;
      if (!exportedNames.has(name) && !candidates.has(name)) {
        candidates.set(name, {
          name,
          node: stmt,
          stmt,
          start: stmt.start,
          end: stmt.end,
        });
        candidateNodes.add(stmt);
      }
    } else if (
      stmt.type === 'VariableDeclaration' &&
      stmt.declarations.length === 1 &&
      stmt.declarations[0].id.type === 'Identifier' &&
      isPureHelperInit(stmt.declarations[0].init)
    ) {
      const decl = stmt.declarations[0];
      const name = decl.id.name;
      if (!exportedNames.has(name) && !candidates.has(name)) {
        candidates.set(name, {
          name,
          node: decl.init,
          stmt,
          start: stmt.start,
          end: stmt.end,
        });
        candidateNodes.add(stmt);
      }
    }
  }

  if (candidates.size === 0) return { code, prunedHelpers: [] };

  // Helper to collect free references to top-level candidate names within a subtree,
  // respecting lexical shadowing inside nested functions/blocks.
  function collectTopLevelRefs(rootNode) {
    const refs = new Set();
    const scopeStack = [new Set()];

    function isShadowed(name) {
      for (let i = scopeStack.length - 1; i >= 0; i--) {
        if (scopeStack[i].has(name)) return true;
      }
      return false;
    }

    function enter(node) {
      if (isFunctionAstNode(node)) {
        const s = new Set();
        if (node.id && node.id.type === 'Identifier' && node !== rootNode) {
          s.add(node.id.name);
        }
        const paramNames = [];
        for (const p of node.params) collectPatternNames(p, paramNames);
        for (const pn of paramNames) s.add(pn);
        scopeStack.push(s);
        return;
      }
      if (node.type === 'BlockStatement' && node.parent && !isFunctionAstNode(node.parent)) {
        scopeStack.push(new Set());
      } else if (node.type === 'CatchClause') {
        const s = new Set();
        if (node.param) {
          const names = [];
          collectPatternNames(node.param, names);
          for (const n of names) s.add(n);
        }
        scopeStack.push(s);
      } else if (node.type === 'VariableDeclarator') {
        const names = [];
        collectPatternNames(node.id, names);
        const top = scopeStack[scopeStack.length - 1];
        for (const n of names) top.add(n);
      } else if (node.type === 'FunctionDeclaration' && node !== rootNode && node.id) {
        scopeStack[scopeStack.length - 1].add(node.id.name);
      } else if (node.type === 'Identifier' && isIdentifierReference(node)) {
        if (candidates.has(node.name) && !isShadowed(node.name)) {
          refs.add(node.name);
        }
      }
    }

    function leave(node) {
      if (isFunctionAstNode(node) || node.type === 'CatchClause') {
        scopeStack.pop();
      } else if (node.type === 'BlockStatement' && node.parent && !isFunctionAstNode(node.parent)) {
        scopeStack.pop();
      }
    }

    walkAst(rootNode, enter, leave);
    return refs;
  }

  // Build candidate -> candidate edges and root -> candidate edges.
  const candEdges = new Map();
  for (const [name, cand] of candidates) {
    const refs = collectTopLevelRefs(cand.node);
    refs.delete(name); // ignore self-recursion
    candEdges.set(name, refs);
  }

  // Reassigned candidates must be treated as live roots (never pruned).
  const rootLive = new Set();
  for (const stmt of ast.body) {
    if (candidateNodes.has(stmt)) continue;
    const refs = collectTopLevelRefs(stmt);
    for (const r of refs) rootLive.add(r);
  }
  // Also check if any candidate is mutated via AssignmentExpression anywhere in AST.
  walkAst(ast, (node) => {
    if (node.type === 'AssignmentExpression' && node.left.type === 'Identifier' && candidates.has(node.left.name)) {
      rootLive.add(node.left.name);
    }
  });

  // Reachability from surviving roots.
  const live = new Set(rootLive);
  const liveQueue = [...rootLive];
  while (liveQueue.length > 0) {
    const cur = liveQueue.pop();
    const nexts = candEdges.get(cur);
    if (!nexts) continue;
    for (const nxt of nexts) {
      if (!live.has(nxt)) {
        live.add(nxt);
        liveQueue.push(nxt);
      }
    }
  }

  // Transitive closure of candidates reachable from `seeds` (the removed stub refs).
  const seedReachable = new Set();
  const seedQueue = [];
  for (const s of seeds) {
    if (candidates.has(s) && !seedReachable.has(s)) {
      seedReachable.add(s);
      seedQueue.push(s);
    }
  }
  while (seedQueue.length > 0) {
    const cur = seedQueue.pop();
    const nexts = candEdges.get(cur);
    if (!nexts) continue;
    for (const nxt of nexts) {
      if (candidates.has(nxt) && !seedReachable.has(nxt)) {
        seedReachable.add(nxt);
        seedQueue.push(nxt);
      }
    }
  }

  // Prune candidates that are both seed-reachable and NOT live from surviving roots.
  const toRemove = [];
  for (const name of seedReachable) {
    if (!live.has(name)) {
      toRemove.push(candidates.get(name));
    }
  }

  if (toRemove.length === 0) return { code, prunedHelpers: [] };

  toRemove.sort((a, b) => b.start - a.start);
  let out = code;
  for (const cand of toRemove) {
    let end = cand.end;
    while (end < out.length && (out[end] === ' ' || out[end] === '\t')) end++;
    if (out[end] === '\r' && out[end + 1] === '\n') end += 2;
    else if (out[end] === '\n') end += 1;
    out = out.slice(0, cand.start) + out.slice(end);
  }

  return {
    code: out,
    prunedHelpers: toRemove.map((c) => c.name).sort(),
  };
}

function normalizeWasmBytes(source) {
  if (source instanceof Uint8Array) return source;
  if (source instanceof ArrayBuffer) return new Uint8Array(source);
  if (ArrayBuffer.isView(source)) {
    return new Uint8Array(source.buffer, source.byteOffset, source.byteLength);
  }
  if (typeof source === 'string') {
    return Buffer.from(source, 'latin1');
  }
  throw new TypeError('wasmshake unwasm: expected Wasm asset source to be Uint8Array, Buffer, ArrayBuffer, or binary string');
}

function setsEqual(a, b) {
  if (a.size !== b.size) return false;
  for (const v of a) {
    if (!b.has(v)) return false;
  }
  return true;
}

/**
 * Bidirectional JS <-> Wasm fixed-point dead-code elimination engine.
 *
 * Iterates:
 *   1. `extractWasmExportsFromAst` over current JS chunks
 *   2. `shakeFn(wasmBytes, exportsList)`
 *   3. `stripDeadWasmImportStubs` + transitive `pruneDeadLocalHelpers`
 * until the live export set and pruned import set converge (monotonic, bounded).
 */
export function runFixedPointDce({
  chunks,
  wasmBytes,
  shakeFn = null,
  parseFn = null,
  implicitExports = ['memory'],
  maxIterations = 8,
  stripDeadImportStubs = true,
  pruneLocalHelpers = true,
}) {
  const origBytes = normalizeWasmBytes(wasmBytes);
  const effectiveShakeFn =
    typeof shakeFn === 'function'
      ? shakeFn
      : (bytes, exportsList) => shakeWasmInProcess(bytes, { exportsList });

  const iface = parseWasmInterface(origBytes);
  const knownExports = new Set(iface.exports.map((e) => e.name));
  const implicitList = (implicitExports || []).filter((e) => knownExports.has(e));

  const isStringArray = Array.isArray(chunks) && chunks.length > 0 && typeof chunks[0] === 'string';
  const workingChunks = (chunks || []).map((c, idx) =>
    typeof c === 'string'
      ? { fileName: `chunk-${idx}.js`, code: c }
      : { ...c, fileName: c.fileName || `chunk-${idx}.js`, code: c.code },
  );

  const bound = Math.max(1, Number.isFinite(maxIterations) ? Math.floor(maxIterations) : 8);
  const history = [];
  const cumulativePrunedMap = new Map(); // `${mod}\0${name}` -> { module, name }

  let prevExportsSet = null;
  let lastShakeResult = null;
  let lastExtractedExports = [];
  let failedOpen = false;
  let failReason = null;
  let totalFacadesAnalyzed = 0;
  let totalStrippedStubs = 0;
  let totalPrunedHelpers = 0;
  const allPrunedHelperNames = new Set();
  let converged = false;

  for (let iter = 1; iter <= bound; iter++) {
    const collected = new Set(implicitList);
    failedOpen = false;
    failReason = null;
    let iterFacades = 0;

    for (const ch of workingChunks) {
      const res = extractWasmExportsFromAst(ch.code, { parse: parseFn, knownExports });
      iterFacades += res.facadesAnalyzed;
      if (res.failedOpen) {
        failedOpen = true;
        failReason = `${ch.fileName}: ${res.reason}`;
        break;
      }
      for (const e of res.exports) {
        if (knownExports.has(e)) collected.add(e);
      }
    }
    totalFacadesAnalyzed = iterFacades;

    // Enforce monotonicity across iterations: exported set can only shrink.
    let currentExportsSet = collected;
    if (!failedOpen && prevExportsSet !== null) {
      currentExportsSet = new Set([...collected].filter((e) => prevExportsSet.has(e)));
    }

    // If exports did not shrink after iteration 1, fixed point is already reached!
    if (!failedOpen && prevExportsSet !== null && setsEqual(currentExportsSet, prevExportsSet)) {
      converged = true;
      break;
    }

    const exportsList = failedOpen ? [] : [...currentExportsSet].sort();
    lastExtractedExports = exportsList;
    if (!failedOpen) {
      prevExportsSet = currentExportsSet;
    }

    const shakeRes = effectiveShakeFn(origBytes, exportsList);
    lastShakeResult = shakeRes;

    const prunedImports = Array.isArray(shakeRes?.prunedImports) ? shakeRes.prunedImports : [];
    let newPrunedCount = 0;
    for (const imp of prunedImports) {
      const key = `${imp.module}\0${imp.name}`;
      if (!cumulativePrunedMap.has(key)) {
        cumulativePrunedMap.set(key, { module: imp.module, name: imp.name });
        newPrunedCount += 1;
      }
    }

    let iterStrippedStubs = 0;
    let iterPrunedHelpers = 0;

    if (stripDeadImportStubs && prunedImports.length > 0 && !failedOpen) {
      for (const ch of workingChunks) {
        const seedRefs = pruneLocalHelpers
          ? collectStubReferencedNames(ch.code, prunedImports, parseFn)
          : new Set();
        const stripped = stripDeadWasmImportStubs(ch.code, prunedImports, parseFn);
        if (stripped.strippedCount > 0) {
          ch.code = stripped.code;
          iterStrippedStubs += stripped.strippedCount;
          if (pruneLocalHelpers && seedRefs.size > 0) {
            const helperRes = pruneDeadLocalHelpers(ch.code, seedRefs, parseFn);
            if (helperRes.prunedHelpers.length > 0) {
              ch.code = helperRes.code;
              iterPrunedHelpers += helperRes.prunedHelpers.length;
              for (const h of helperRes.prunedHelpers) allPrunedHelperNames.add(h);
            }
          }
        }
      }
    }

    totalStrippedStubs += iterStrippedStubs;
    totalPrunedHelpers += iterPrunedHelpers;

    history.push({
      iteration: iter,
      exports: exportsList,
      exportsCount: exportsList.length,
      prunedImportsCount: prunedImports.length,
      newPrunedImportsCount: newPrunedCount,
      strippedStubs: iterStrippedStubs,
      prunedHelpers: iterPrunedHelpers,
    });

    // If failed open, or no JS code changed in this pass, next pass would see identical JS -> converged!
    if (failedOpen || (iterStrippedStubs === 0 && iterPrunedHelpers === 0)) {
      converged = true;
      break;
    }
  }

  return {
    bytes: lastShakeResult ? normalizeWasmBytes(lastShakeResult.bytes) : origBytes,
    report: lastShakeResult?.report ?? null,
    prunedImports: [...cumulativePrunedMap.values()],
    extractedExports: lastExtractedExports,
    failedOpen,
    failReason,
    facadesAnalyzed: totalFacadesAnalyzed,
    iterations: history.length,
    converged,
    history,
    strippedImportStubs: totalStrippedStubs,
    prunedHelperCount: totalPrunedHelpers,
    prunedHelpers: [...allPrunedHelperNames].sort(),
    chunks: isStringArray ? workingChunks.map((c) => c.code) : workingChunks,
  };
}

function matchesAssetFilter(fileName, include, exclude) {
  if (include) {
    const ok = typeof include === 'function' ? include(fileName) : include.test(fileName);
    if (!ok) return false;
  }
  if (exclude) {
    const blocked = typeof exclude === 'function' ? exclude(fileName) : exclude.test(fileName);
    if (blocked) return false;
  }
  return true;
}

/**
 * Rollup / Vite / Rolldown plugin designed to run right after `unwasm({ esmImport: true })`.
 * Automatically discovers every emitted `.wasm` asset in `bundle` (no manual `wasmPath` needed),
 * runs bidirectional JS <-> Wasm fixed-point DCE, swaps `bundle[fileName].source` in place
 * (preserving `unwasm`'s asset references), and optionally emits `.d.ts`.
 */
export function wasmshakeUnwasmPlugin(options = {}) {
  const {
    include = null,
    exclude = null,
    implicitExports = ['memory'],
    fixedPoint = true,
    maxIterations = 8,
    stripDeadImportStubs = true,
    pruneLocalHelpers = true,
    emitDts = false,
    shakeFn = null,
    generateDtsFn = null,
    pruneIndirectBySig = true,
    closedTables = false,
    trimDataZeros = true,
    gcDataRelocs = false,
    icf = false,
    devirt = false,
    devirtUnchecked = false,
    trapStub = false,
    stripCustom = true,
    keepImports = false,
    strictExports = false,
    profile = undefined,
    gcDataProfile = false,
    pruneColdBlocks = false,
    opt = false,
    superopt = false,
    inlineImports = false,
    cfTrampolines = false,
    reorderFuncs = false,
    onReport = null,
  } = options;

  let isServe = false;

  const defaultShakeFn = (wasmBytes, exportsList) =>
    shakeWasmInProcess(wasmBytes, {
      exportsList,
      pruneIndirectBySig,
      closedTables,
      trimDataZeros,
      gcDataRelocs,
      icf,
      devirt,
      devirtUnchecked,
      trapStub,
      stripCustom,
      keepImports,
      strictExports,
      profile,
      gcDataProfile,
      pruneColdBlocks,
      opt,
      superopt,
      inlineImports,
      cfTrampolines: Boolean(cfTrampolines),
      reorderFuncs,
    });

  return {
    name: 'wasmshake-unwasm',
    configResolved(config) {
      isServe = config?.command === 'serve';
    },
    generateBundle(_outputOptions, bundle) {
      if (isServe || !bundle) return;

      const wasmAssets = Object.values(bundle).filter(
        (item) =>
          item &&
          item.type === 'asset' &&
          typeof item.fileName === 'string' &&
          item.fileName.toLowerCase().endsWith('.wasm') &&
          matchesAssetFilter(item.fileName, include, exclude),
      );

      if (wasmAssets.length === 0) return;

      const parseFn = typeof this?.parse === 'function' ? (src) => this.parse(src) : null;
      const chunkItems = Object.values(bundle).filter((item) => item && item.type === 'chunk');

      for (const asset of wasmAssets) {
        const origBytes = normalizeWasmBytes(asset.source);
        const result = runFixedPointDce({
          chunks: chunkItems.map((ch) => ({ fileName: ch.fileName, code: ch.code })),
          wasmBytes: origBytes,
          shakeFn: shakeFn || defaultShakeFn,
          parseFn,
          implicitExports,
          maxIterations: fixedPoint ? maxIterations : 1,
          stripDeadImportStubs,
          pruneLocalHelpers,
        });

        // Swap asset bytes in place without breaking `unwasm`'s `renderChunk` import specifiers.
        asset.source = result.bytes;

        // Propagate any stripped dead import stubs / dead local helpers back to bundle chunks.
        if (stripDeadImportStubs && (result.strippedImportStubs > 0 || result.prunedHelperCount > 0)) {
          for (let i = 0; i < chunkItems.length; i++) {
            chunkItems[i].code = result.chunks[i].code;
          }
        }

        let dtsFileName = null;
        if (emitDts) {
          const dtsSource =
            typeof generateDtsFn === 'function'
              ? generateDtsFn(result.bytes)
              : generateDtsInProcess(result.bytes);
          dtsFileName = typeof emitDts === 'function' ? emitDts(asset.fileName) : `${asset.fileName}.d.ts`;
          if (typeof this?.emitFile === 'function') {
            this.emitFile({
              type: 'asset',
              fileName: dtsFileName,
              source: dtsSource,
            });
          }
        }

        if (typeof onReport === 'function') {
          onReport({
            bundler: 'unwasm',
            fileName: asset.fileName,
            originalBytes: origBytes.length,
            shakenBytes: result.bytes.length,
            dtsEmitted: Boolean(emitDts),
            dtsFileName,
            ...result,
          });
        }
      }
    },
  };
}

/**
 * 1-line Nitro module hook registering `wasmshakeUnwasmPlugin` in Nitro's
 * `rollup:before` / `rollupConfig.plugins` right after `unwasm`.
 */
export function wasmshakeNitroModule(options = {}) {
  return {
    name: '@wasmshake/nitro',
    setup(nitro) {
      if (!nitro || !nitro.hooks || typeof nitro.hooks.hook !== 'function') {
        throw new Error('wasmshakeNitroModule: expected a Nitro instance with `nitro.hooks.hook`');
      }
      nitro.hooks.hook('rollup:before', (_nitro, rollupConfig) => {
        if (!rollupConfig) return;
        if (!Array.isArray(rollupConfig.plugins)) {
          rollupConfig.plugins = rollupConfig.plugins ? [rollupConfig.plugins] : [];
        }
        const plugin = wasmshakeUnwasmPlugin({
          pruneIndirectBySig: true,
          trimDataZeros: true,
          stripDeadImportStubs: true,
          fixedPoint: true,
          ...options,
        });
        const unwasmIdx = rollupConfig.plugins.findIndex(
          (p) =>
            p &&
            typeof p === 'object' &&
            typeof p.name === 'string' &&
            p.name.toLowerCase().includes('unwasm'),
        );
        if (unwasmIdx >= 0) {
          rollupConfig.plugins.splice(unwasmIdx + 1, 0, plugin);
        } else {
          rollupConfig.plugins.push(plugin);
        }
      });
    },
  };
}

export default wasmshakeUnwasmPlugin;
