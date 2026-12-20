// Language-agnostic post-AST-DCE WebAssembly export extractor.
// Uses real JS AST parsing (acorn or Rollup's `this.parse`) + lexical scope binding resolution
// + factory-returned facade dataflow. ZERO hardcoded library/wrapper maps and ZERO regex scanning.

import { parse as acornParse } from 'acorn';

function isNode(x) {
  return x !== null && typeof x === 'object' && typeof x.type === 'string';
}

function forEachChild(node, cb) {
  for (const key of Object.keys(node)) {
    if (key === 'parent' || key === 'start' || key === 'end' || key === 'loc') continue;
    const val = node[key];
    if (Array.isArray(val)) {
      for (const item of val) {
        if (isNode(item)) cb(item);
      }
    } else if (isNode(val)) {
      cb(val);
    }
  }
}

function walk(node, enter, leave) {
  if (!isNode(node)) return;
  if (enter && enter(node) === false) return;
  forEachChild(node, (child) => walk(child, enter, leave));
  if (leave) leave(node);
}

function isFunctionNode(node) {
  return (
    node.type === 'FunctionDeclaration' ||
    node.type === 'FunctionExpression' ||
    node.type === 'ArrowFunctionExpression'
  );
}

function getStaticPropName(prop) {
  if (!prop.computed && prop.key.type === 'Identifier') return prop.key.name;
  if (prop.key.type === 'Literal' && (typeof prop.key.value === 'string' || typeof prop.key.value === 'number')) {
    return String(prop.key.value);
  }
  return null;
}

function getStaticMemberName(mem) {
  if (!mem.computed && mem.property.type === 'Identifier') return mem.property.name;
  if (mem.computed && mem.property.type === 'Literal' && (typeof mem.property.value === 'string' || typeof mem.property.value === 'number')) {
    return String(mem.property.value);
  }
  return null;
}

function unwrapExpr(node) {
  let cur = node;
  while (cur) {
    if (cur.type === 'ChainExpression') cur = cur.expression;
    else if (cur.type === 'AwaitExpression') cur = cur.argument;
    else if (cur.type === 'ParenthesizedExpression') cur = cur.expression;
    else break;
  }
  return cur;
}

function isModuleExports(mem) {
  return (
    mem.type === 'MemberExpression' &&
    !mem.computed &&
    mem.object.type === 'Identifier' &&
    mem.object.name === 'module' &&
    mem.property.type === 'Identifier' &&
    mem.property.name === 'exports'
  );
}

function isWebAssemblyExportsAccess(mem) {
  if (mem.type !== 'MemberExpression') return false;
  if (isModuleExports(mem)) return false;
  return getStaticMemberName(mem) === 'exports';
}

function collectPatternBindings(pattern, out) {
  if (!pattern) return;
  switch (pattern.type) {
    case 'Identifier':
      out.push(pattern);
      break;
    case 'AssignmentPattern':
      collectPatternBindings(pattern.left, out);
      break;
    case 'RestElement':
      collectPatternBindings(pattern.argument, out);
      break;
    case 'ArrayPattern':
      for (const el of pattern.elements) if (el) collectPatternBindings(el, out);
      break;
    case 'ObjectPattern':
      for (const prop of pattern.properties) {
        if (prop.type === 'RestElement') collectPatternBindings(prop.argument, out);
        else collectPatternBindings(prop.value, out);
      }
      break;
  }
}

function isReferenceIdentifier(node) {
  const p = node.parent;
  if (!p) return false;
  if (p.type === 'MemberExpression' && p.property === node && !p.computed) return false;
  if (p.type === 'Property' && p.key === node && !p.computed) return false;
  if (p.type === 'MethodDefinition' && p.key === node && !p.computed) return false;
  if (p.type === 'PropertyDefinition' && p.key === node && !p.computed) return false;
  if (p.type === 'LabeledStatement' && p.label === node) return false;
  if ((p.type === 'BreakStatement' || p.type === 'ContinueStatement') && p.label === node) return false;
  if (p.type === 'VariableDeclarator' && p.id === node) return false;
  if (p.type === 'AssignmentExpression' && p.left === node && p.operator === '=') return false;
  if ((p.type === 'FunctionDeclaration' || p.type === 'FunctionExpression' || p.type === 'ClassDeclaration' || p.type === 'ClassExpression') && p.id === node) return false;
  if (isFunctionNode(p) && p.params.includes(node)) return false;
  if (p.type === 'CatchClause' && p.param === node) return false;
  if (p.type === 'ImportSpecifier' || p.type === 'ImportDefaultSpecifier' || p.type === 'ImportNamespaceSpecifier') return false;
  if (p.type === 'ExportSpecifier' && p.exported === node && p.local !== node) return false;
  // Pattern target inside destructuring
  let cur = node;
  let par = p;
  while (par) {
    if (par.type === 'Property' && par.value === cur && par.parent && par.parent.type === 'ObjectPattern') return false;
    if (par.type === 'ArrayPattern' && par.elements.includes(cur)) return false;
    if (par.type === 'RestElement' && par.argument === cur) return false;
    if (par.type === 'AssignmentPattern' && par.left === cur) return false;
    if (par.type === 'VariableDeclarator' && par.id === cur) return false;
    if (isFunctionNode(par) && par.params.includes(cur)) return false;
    if (par.type === 'ObjectPattern' || par.type === 'ArrayPattern' || par.type === 'AssignmentPattern' || par.type === 'RestElement') {
      cur = par;
      par = par.parent;
      continue;
    }
    break;
  }
  return true;
}

/**
 * Analyze a bundled JS/ESM source string with a real AST parser to extract
 * the minimal set of WebAssembly export names reachable at runtime.
 *
 * @param {string} code - Bundled JS source (typically post-Rollup/Vite/esbuild tree-shaking).
 * @param {{ parse?: (code: string) => any, knownExports?: Iterable<string> | null }} [options]
 * @returns {{
 *   exports: string[] | null,
 *   failedOpen: boolean,
 *   reason: string | null,
 *   facadesAnalyzed: number,
 *   directExportRefs: number
 * }}
 */
export function extractWasmExportsFromAst(code, options = {}) {
  const { parse = null, knownExports = null } = options;
  const knownSet = knownExports ? new Set(knownExports) : null;

  let ast;
  try {
    ast = parse
      ? parse(code)
      : acornParse(code, { ecmaVersion: 'latest', sourceType: 'module', allowHashBang: true });
  } catch (err) {
    return {
      exports: null,
      failedOpen: true,
      reason: `AST parse failed: ${err.message}`,
      facadesAnalyzed: 0,
      directExportRefs: 0,
    };
  }

  // 1. Attach parent pointers.
  walk(ast, (node) => {
    forEachChild(node, (child) => {
      child.parent = node;
    });
  });

  // 2. Build lexical scope tree & bindings.
  let nextBindingId = 1;
  const allBindings = new Map(); // id -> Binding
  const nodeScope = new WeakMap();
  const fnBindings = new Map(); // fnNode -> Binding | null (for named/assigned functions)
  const bindingToFn = new Map(); // bindingId -> fnNode
  const classBindings = new Map(); // classNode -> Binding | null
  const bindingToClass = new Map(); // bindingId -> classNode

  function makeScope(parent, isFunctionScope, ownerNode) {
    return { parent, isFunctionScope, ownerNode, bindings: new Map() };
  }

  function declareBinding(scope, idNode, declNode, initNode) {
    const existing = scope.bindings.get(idNode.name);
    if (existing) {
      if (initNode && !existing.initNode) existing.initNode = initNode;
      return existing;
    }
    const b = {
      id: nextBindingId++,
      name: idNode.name,
      scope,
      idNode,
      declNode,
      initNode: initNode || null,
      refs: [],
      writes: [],
      exported: false,
    };
    scope.bindings.set(idNode.name, b);
    allBindings.set(b.id, b);
    return b;
  }

  function hoistScope(scope) {
    let cur = scope;
    while (cur && !cur.isFunctionScope && cur.parent) cur = cur.parent;
    return cur;
  }

  const rootScope = makeScope(null, true, ast);
  const wasmImportExportsBindings = new Set(); // bindingId from `import * as w from './x.wasm'`
  const wasmImportPropBindings = new Map(); // bindingId -> exportName from `import { f } from './x.wasm'`
  const wasmReExportNames = []; // from `export { f } from './x.wasm'`
  let wasmExportAllSource = null;

  function isWasmModuleSource(sourceNode) {
    return Boolean(
      sourceNode &&
      sourceNode.type === 'Literal' &&
      typeof sourceNode.value === 'string' &&
      /\.wasm(?:[?#].*)?$/.test(sourceNode.value),
    );
  }

  // Pass 2a: Create scopes & declare bindings.
  function buildScopes(node, scope) {
    nodeScope.set(node, scope);
    let innerScope = scope;

    if (node.type === 'BlockStatement' || node.type === 'ForStatement' || node.type === 'ForInStatement' || node.type === 'ForOfStatement') {
      if (!isFunctionNode(node.parent)) {
        innerScope = makeScope(scope, false, node);
        nodeScope.set(node, innerScope);
      }
    } else if (node.type === 'CatchClause') {
      innerScope = makeScope(scope, false, node);
      nodeScope.set(node, innerScope);
      if (node.param) {
        const ids = [];
        collectPatternBindings(node.param, ids);
        for (const id of ids) declareBinding(innerScope, id, node, null);
      }
    } else if (node.type === 'FunctionDeclaration') {
      if (node.id) {
        const b = declareBinding(scope, node.id, node, node);
        fnBindings.set(node, b);
        bindingToFn.set(b.id, node);
      }
      innerScope = makeScope(scope, true, node);
      nodeScope.set(node, innerScope);
      for (const p of node.params) {
        const ids = [];
        collectPatternBindings(p, ids);
        for (const id of ids) declareBinding(innerScope, id, node, null);
      }
    } else if (node.type === 'FunctionExpression' || node.type === 'ArrowFunctionExpression') {
      innerScope = makeScope(scope, true, node);
      nodeScope.set(node, innerScope);
      if (node.id) {
        const b = declareBinding(innerScope, node.id, node, node);
        fnBindings.set(node, b);
        bindingToFn.set(b.id, node);
      }
      for (const p of node.params) {
        const ids = [];
        collectPatternBindings(p, ids);
        for (const id of ids) declareBinding(innerScope, id, node, null);
      }
    } else if (node.type === 'ClassDeclaration' && node.id) {
      const b = declareBinding(scope, node.id, node, node);
      classBindings.set(node, b);
      bindingToClass.set(b.id, node);
    } else if (node.type === 'VariableDeclaration') {
      const targetScope = node.kind === 'var' ? hoistScope(scope) : scope;
      for (const d of node.declarations) {
        const ids = [];
        collectPatternBindings(d.id, ids);
        for (const id of ids) {
          const init = d.id === id ? d.init : null;
          const b = declareBinding(targetScope, id, d, init);
          if (init && isFunctionNode(init)) {
            fnBindings.set(init, b);
            bindingToFn.set(b.id, init);
          } else if (init && init.type === 'ClassExpression') {
            classBindings.set(init, b);
            bindingToClass.set(b.id, init);
          }
        }
      }
    } else if (node.type === 'ImportDeclaration') {
      const isWasmSrc = isWasmModuleSource(node.source);
      for (const spec of node.specifiers) {
        const b = declareBinding(rootScope, spec.local, spec, null);
        if (isWasmSrc) {
          if (spec.type === 'ImportNamespaceSpecifier' || spec.type === 'ImportDefaultSpecifier') {
            wasmImportExportsBindings.add(b.id);
          } else if (spec.type === 'ImportSpecifier') {
            const impName = spec.imported.type === 'Identifier'
              ? spec.imported.name
              : String(spec.imported.value);
            wasmImportPropBindings.set(b.id, impName);
          }
        }
      }
    } else if (node.type === 'ExportAllDeclaration' && isWasmModuleSource(node.source)) {
      wasmExportAllSource = node.source.value;
    } else if (node.type === 'ExportNamedDeclaration' && isWasmModuleSource(node.source)) {
      for (const spec of node.specifiers || []) {
        const impName = spec.local.type === 'Identifier'
          ? spec.local.name
          : String(spec.local.value);
        wasmReExportNames.push(impName);
      }
    }

    forEachChild(node, (child) => buildScopes(child, innerScope));
  }
  buildScopes(ast, rootScope);

  function resolveBinding(node, name) {
    let cur = node;
    while (cur && !nodeScope.has(cur)) cur = cur.parent;
    let sc = cur ? nodeScope.get(cur) : rootScope;
    while (sc) {
      if (sc.bindings.has(name)) return sc.bindings.get(name);
      sc = sc.parent;
    }
    return null;
  }

  // Pass 2b: Resolve all identifier references, writes, exports, and function param bindings.
  const idToBinding = new WeakMap();
  const fnParamBindings = new WeakMap(); // fnNode -> (Binding | null)[]
  const fnReturnExprs = new WeakMap(); // fnNode -> Node[]
  const allFunctions = [];
  const rawExportsNodes = [];

  walk(ast, (node) => {
    if (isFunctionNode(node)) {
      allFunctions.push(node);
      const sc = nodeScope.get(node);
      fnParamBindings.set(
        node,
        node.params.map((p) => (p.type === 'Identifier' ? sc.bindings.get(p.name) || null : null)),
      );
      fnReturnExprs.set(node, []);
      if (node.type === 'ArrowFunctionExpression' && node.body.type !== 'BlockStatement') {
        fnReturnExprs.get(node).push(node.body);
      }
    } else if (node.type === 'ReturnStatement' && node.argument) {
      let cur = node.parent;
      while (cur && !isFunctionNode(cur)) cur = cur.parent;
      if (cur && fnReturnExprs.has(cur)) fnReturnExprs.get(cur).push(node.argument);
    } else if (node.type === 'ExportNamedDeclaration') {
      if (node.declaration) {
        if (node.declaration.type === 'FunctionDeclaration' && node.declaration.id) {
          const b = resolveBinding(node.declaration, node.declaration.id.name);
          if (b) b.exported = true;
        } else if (node.declaration.type === 'ClassDeclaration' && node.declaration.id) {
          const b = resolveBinding(node.declaration, node.declaration.id.name);
          if (b) b.exported = true;
        } else if (node.declaration.type === 'VariableDeclaration') {
          for (const d of node.declaration.declarations) {
            const ids = [];
            collectPatternBindings(d.id, ids);
            for (const id of ids) {
              const b = resolveBinding(d, id.name);
              if (b) b.exported = true;
            }
          }
        }
      }
      for (const spec of node.specifiers || []) {
        const b = resolveBinding(node, spec.local.name);
        if (b) b.exported = true;
      }
    } else if (node.type === 'ExportDefaultDeclaration') {
      if (node.declaration.type === 'Identifier') {
        const b = resolveBinding(node, node.declaration.name);
        if (b) b.exported = true;
      } else if (node.declaration.type === 'ClassDeclaration' && node.declaration.id) {
        const b = resolveBinding(node.declaration, node.declaration.id.name);
        if (b) b.exported = true;
      }
    } else if (node.type === 'AssignmentExpression' && node.left.type === 'Identifier') {
      const b = resolveBinding(node, node.left.name);
      if (b) {
        b.writes.push(node.right);
        idToBinding.set(node.left, b);
      }
    } else if (node.type === 'Identifier' && isReferenceIdentifier(node)) {
      const b = resolveBinding(node, node.name);
      if (b) {
        b.refs.push(node);
        idToBinding.set(node, b);
      }
    } else if (isWebAssemblyExportsAccess(node)) {
      rawExportsNodes.push(node);
    }
  });

  // Helper: resolve callee of CallExpression to a known Function node in this bundle.
  function resolveCallTargetFn(callNode) {
    if (!callNode || callNode.type !== 'CallExpression') return null;
    if (callNode.callee.type === 'Identifier') {
      const b = idToBinding.get(callNode.callee);
      if (b && bindingToFn.has(b.id)) return bindingToFn.get(b.id);
    }
    return null;
  }

  // 3. Propagate Wasm `exports` object bindings & functions returning `exports`.
  const exportsBindings = new Set(wasmImportExportsBindings); // bindingId
  const exportsReturningFns = new Set(); // fnNode

  function exprIsExportsObject(expr) {
    const u = unwrapExpr(expr);
    if (!u) return false;
    if (isWebAssemblyExportsAccess(u)) return true;
    if (u.type === 'Identifier') {
      const b = idToBinding.get(u);
      return Boolean(b && exportsBindings.has(b.id));
    }
    if (u.type === 'CallExpression') {
      const fn = resolveCallTargetFn(u);
      return Boolean(fn && exportsReturningFns.has(fn));
    }
    return false;
  }

  function propagateExportsFromNode(exprNode) {
    let changed = false;
    let cur = exprNode;
    let par = cur.parent;
    while (par && (par.type === 'AwaitExpression' || par.type === 'ChainExpression' || par.type === 'ParenthesizedExpression')) {
      cur = par;
      par = cur.parent;
    }
    if (!par) return false;

    if (par.type === 'VariableDeclarator' && par.init === cur && par.id.type === 'Identifier') {
      const b = resolveBinding(par, par.id.name);
      if (b && !exportsBindings.has(b.id)) {
        exportsBindings.add(b.id);
        changed = true;
      }
    } else if (par.type === 'AssignmentExpression' && par.right === cur && par.left.type === 'Identifier') {
      const b = idToBinding.get(par.left);
      if (b && !exportsBindings.has(b.id)) {
        exportsBindings.add(b.id);
        changed = true;
      }
    } else if (par.type === 'CallExpression') {
      const argIdx = par.arguments.indexOf(cur);
      const targetFn = resolveCallTargetFn(par);
      if (targetFn && argIdx >= 0) {
        const pbs = fnParamBindings.get(targetFn) || [];
        const pb = pbs[argIdx];
        if (pb && !exportsBindings.has(pb.id)) {
          exportsBindings.add(pb.id);
          changed = true;
        }
      }
    } else if (par.type === 'ReturnStatement' && par.argument === cur) {
      let f = par.parent;
      while (f && !isFunctionNode(f)) f = f.parent;
      if (f && !exportsReturningFns.has(f)) {
        exportsReturningFns.add(f);
        changed = true;
      }
    } else if (par.type === 'ArrowFunctionExpression' && par.body === cur) {
      if (!exportsReturningFns.has(par)) {
        exportsReturningFns.add(par);
        changed = true;
      }
    }
    return changed;
  }

  for (let iter = 0; iter < 16; iter++) {
    let changed = false;
    for (const rn of rawExportsNodes) {
      if (propagateExportsFromNode(rn)) changed = true;
    }
    for (const bid of [...exportsBindings]) {
      const b = allBindings.get(bid);
      for (const ref of b.refs) {
        if (propagateExportsFromNode(ref)) changed = true;
      }
    }
    for (const fn of [...exportsReturningFns]) {
      const fb = fnBindings.get(fn);
      if (!fb) continue;
      for (const ref of fb.refs) {
        if (ref.parent && ref.parent.type === 'CallExpression' && ref.parent.callee === ref) {
          if (propagateExportsFromNode(ref.parent)) changed = true;
        }
      }
    }
    if (!changed) break;
  }

  // 4. Inspect EVERY use of an `exports` object:
  //    - direct property access (`exp.foo`, `exp["foo"]`) -> directAccessNodes
  //    - destructuring (`const { a, b: c } = exp`) -> exportPropBindings
  //    - dynamic access / spread / unknown escape -> FAIL OPEN!
  let failedOpen = false;
  let failReason = null;
  const exportPropBindings = new Map(wasmImportPropBindings); // bindingId -> exportName
  const directAccessSites = []; // { node: MemberExpression, name: string }

  function failOpen(reason) {
    if (!failedOpen) {
      failedOpen = true;
      failReason = reason;
    }
  }
  if (wasmExportAllSource !== null) {
    failOpen(`export * from Wasm module '${wasmExportAllSource}'`);
  }

  function inspectExportsUse(exprNode) {
    let cur = exprNode;
    let par = cur.parent;
    while (par && (par.type === 'AwaitExpression' || par.type === 'ChainExpression' || par.type === 'ParenthesizedExpression')) {
      cur = par;
      par = cur.parent;
    }
    if (!par) return;

    // 4a. MemberExpression: exp.foo or exp["foo"] or exp[dyn]
    if (par.type === 'MemberExpression' && par.object === cur) {
      const name = getStaticMemberName(par);
      if (name === null) {
        failOpen('dynamic computed exports[...] access');
      } else {
        directAccessSites.push({ node: par, name });
      }
      return;
    }

    // 4b. Destructuring: const { a, b: localB } = exp
    if (par.type === 'VariableDeclarator' && par.init === cur && par.id.type === 'ObjectPattern') {
      for (const prop of par.id.properties) {
        if (prop.type === 'RestElement') {
          failOpen('object rest destructuring on exports');
          return;
        }
        const keyName = getStaticPropName(prop);
        if (keyName === null) {
          failOpen('computed destructuring key on exports');
          return;
        }
        let target = prop.value;
        if (target.type === 'AssignmentPattern') target = target.left;
        if (target.type === 'Identifier') {
          const b = resolveBinding(par, target.name);
          if (b) exportPropBindings.set(b.id, keyName);
        } else {
          failOpen(`nested pattern destructuring on exports.${keyName}`);
          return;
        }
      }
      return;
    }

    // 4c. Known alias / known call / known return
    if (par.type === 'VariableDeclarator' && par.init === cur && par.id.type === 'Identifier') return;
    if (par.type === 'AssignmentExpression' && par.right === cur && par.left.type === 'Identifier') return;
    if (par.type === 'CallExpression' && resolveCallTargetFn(par)) return;
    if (par.type === 'ReturnStatement' && par.argument === cur) return;
    if (par.type === 'ArrowFunctionExpression' && par.body === cur) return;
    // Benign truthiness / typeof / null comparison checks on exports
    if (par.type === 'UnaryExpression' && (par.operator === '!' || par.operator === 'typeof')) return;
    if (par.type === 'BinaryExpression' && (par.operator === '===' || par.operator === '!==' || par.operator === '==' || par.operator === '!=')) return;
    if (par.type === 'IfStatement' && par.test === cur) return;
    if (par.type === 'LogicalExpression' || par.type === 'ConditionalExpression') return;

    // Anything else (Object.keys(exp), {...exp}, passing to unknown fn, etc.) -> fail open!
    failOpen(`exports object escapes via ${par.type}`);
  }

  for (const rn of rawExportsNodes) inspectExportsUse(rn);
  for (const bid of exportsBindings) {
    const b = allBindings.get(bid);
    if (b.exported) failOpen(`exports alias '${b.name}' is exported from module`);
    for (const ref of b.refs) inspectExportsUse(ref);
  }
  for (const fn of exportsReturningFns) {
    const fb = fnBindings.get(fn);
    if (fb && fb.exported) failOpen(`exports-returning function '${fb.name}' is exported from module`);
  }

  if (failedOpen) {
    return {
      exports: null,
      failedOpen: true,
      reason: failReason,
      facadesAnalyzed: 0,
      directExportRefs: directAccessSites.length,
    };
  }

  // 5. Identify Facade Factories:
  //    Functions that return an ObjectExpression `{ propA: ..., propB: ... }` wrapping Wasm exports!
  const fnContainsWasm = new Set();
  for (const bid of exportPropBindings.keys()) {
    let sc = allBindings.get(bid).scope;
    while (sc) {
      if (sc.ownerNode && isFunctionNode(sc.ownerNode)) fnContainsWasm.add(sc.ownerNode);
      sc = sc.parent;
    }
  }
  for (const site of directAccessSites) {
    let cur = site.node.parent;
    while (cur) {
      if (isFunctionNode(cur)) fnContainsWasm.add(cur);
      cur = cur.parent;
    }
  }

  // Map: rootFactoryFn -> { fnNode, objExpr, props: Map<propName, valueNode>, usedProps: Set<string>, escaped: boolean }
  const facades = new Map();
  // Map: wrapperFn -> rootFactoryFn (e.g. loadTinyQuerySync -> bindInstance)
  const fnReturnsFacade = new Map();

  for (const fn of allFunctions) {
    if (!fnContainsWasm.has(fn)) continue;
    const rets = fnReturnExprs.get(fn) || [];
    if (rets.length !== 1 || rets[0].type !== 'ObjectExpression') continue;
    const obj = rets[0];
    const props = new Map();
    let validObj = true;
    for (const prop of obj.properties) {
      if (prop.type !== 'Property') { validObj = false; break; }
      const pname = getStaticPropName(prop);
      if (pname === null) { validObj = false; break; }
      props.set(pname, prop.value);
    }
    if (!validObj || props.size === 0) continue;
    facades.set(fn, { fnNode: fn, objExpr: obj, props, usedProps: new Set(), escaped: false });
    fnReturnsFacade.set(fn, fn);
  }

  // Propagate facade-returning wrappers (e.g. loadTinyQuerySync / loadTinyQuery -> bindInstance).
  for (let iter = 0; iter < 8; iter++) {
    let changed = false;
    for (const fn of allFunctions) {
      if (fnReturnsFacade.has(fn)) continue;
      const rets = fnReturnExprs.get(fn) || [];
      if (rets.length === 0) continue;
      let targetFacade = null;
      let allMatch = true;
      for (const r of rets) {
        const u = unwrapExpr(r);
        const calleeFn = resolveCallTargetFn(u);
        const f = calleeFn ? fnReturnsFacade.get(calleeFn) : null;
        if (!f) { allMatch = false; break; }
        if (targetFacade && targetFacade !== f) { allMatch = false; break; }
        targetFacade = f;
      }
      if (allMatch && targetFacade) {
        fnReturnsFacade.set(fn, targetFacade);
        changed = true;
      }
    }
    if (!changed) break;
  }

  // Track every facade instance across call sites and aliases.
  const facadeInstanceBindings = new Map(); // bindingId -> rootFactoryFn
  const facadeCallSites = []; // { callNode, rootFacadeFn }

  for (const [fn, rootFacade] of fnReturnsFacade.entries()) {
    const fb = fnBindings.get(fn);
    if (!fb) continue;
    for (const ref of fb.refs) {
      if (ref.parent && ref.parent.type === 'CallExpression' && ref.parent.callee === ref) {
        // Ignore calls from wrapper factories returning the same facade (e.g. loadTinyQuerySync -> bindInstance)
        let enc = ref.parent.parent;
        while (enc && !isFunctionNode(enc)) enc = enc.parent;
        if (enc && fnReturnsFacade.get(enc) === rootFacade) continue;
        facadeCallSites.push({ callNode: ref.parent, rootFacade });
      }
    }
  }

  function traceFacadeExpr(exprNode, rootFacade) {
    const info = facades.get(rootFacade);
    let cur = exprNode;
    let par = cur.parent;
    while (par && (par.type === 'AwaitExpression' || par.type === 'ChainExpression' || par.type === 'ParenthesizedExpression')) {
      cur = par;
      par = cur.parent;
    }
    if (!par) return;

    if (par.type === 'MemberExpression' && par.object === cur) {
      const name = getStaticMemberName(par);
      if (name === null) {
        info.escaped = true;
      } else {
        info.usedProps.add(name);
      }
      return;
    }
    if (par.type === 'VariableDeclarator' && par.init === cur) {
      if (par.id.type === 'Identifier') {
        const b = resolveBinding(par, par.id.name);
        if (b && !facadeInstanceBindings.has(b.id)) {
          facadeInstanceBindings.set(b.id, rootFacade);
        }
      } else if (par.id.type === 'ObjectPattern') {
        for (const prop of par.id.properties) {
          if (prop.type === 'RestElement') { info.escaped = true; return; }
          const keyName = getStaticPropName(prop);
          if (keyName === null) { info.escaped = true; return; }
          info.usedProps.add(keyName);
        }
      } else {
        info.escaped = true;
      }
      return;
    }
    if (par.type === 'AssignmentExpression' && par.right === cur && par.left.type === 'Identifier') {
      const b = idToBinding.get(par.left);
      if (b && !facadeInstanceBindings.has(b.id)) {
        facadeInstanceBindings.set(b.id, rootFacade);
      }
      return;
    }
    if (par.type === 'CallExpression') {
      const argIdx = par.arguments.indexOf(cur);
      const targetFn = resolveCallTargetFn(par);
      if (targetFn && argIdx >= 0) {
        const pbs = fnParamBindings.get(targetFn) || [];
        const pb = pbs[argIdx];
        if (pb && !facadeInstanceBindings.has(pb.id)) {
          facadeInstanceBindings.set(pb.id, rootFacade);
          return;
        }
      }
      info.escaped = true;
      return;
    }
    if (par.type === 'ExpressionStatement') return;
    info.escaped = true;
  }

  for (const { callNode, rootFacade } of facadeCallSites) {
    traceFacadeExpr(callNode, rootFacade);
  }
  // Propagate facade instance aliases to fixed point.
  const visitedFacadeBindings = new Set();
  while (true) {
    let progressed = false;
    for (const [bid, rootFacade] of [...facadeInstanceBindings.entries()]) {
      if (visitedFacadeBindings.has(bid)) continue;
      visitedFacadeBindings.add(bid);
      progressed = true;
      const b = allBindings.get(bid);
      if (b.exported) facades.get(rootFacade).escaped = true;
      for (const ref of b.refs) traceFacadeExpr(ref, rootFacade);
    }
    if (!progressed) break;
  }

  // Also check if any facade-returning wrapper function is exported from the bundle (external callers could call any method).
  // Note: if the bundle has NO module exports (standalone app bundle), none are exported.
  // If a facade factory IS exported AND has no local callers (library build), mark escaped for soundness!
  for (const [fn, rootFacade] of fnReturnsFacade.entries()) {
    const fb = fnBindings.get(fn);
    if (fb && fb.exported) {
      facades.get(rootFacade).escaped = true;
    }
  }

  // 5b. Class-Method AST Shaking:
  //     Detect ES6 `class C { m1() { wasm.x() } ... }` and `C.prototype.m = fn` inside Wasm wrapper modules.
  //     Exclude provably unreferenced non-lifecycle class method bodies from Wasm export extraction
  //     (failing open on a class if exported, subclassed, or reflected via C.prototype[dyn] / for..in / Object.getOwnPropertyNames).
  const LIFECYCLE_METHODS = new Set([
    'constructor',
    'free',
    '__destroy_into_raw',
    '__wrap',
    'ptr',
    '__wbg_ptr',
    'dispose',
    'toString',
    'valueOf',
    'toJSON',
  ]);
  const PROTOTYPE_REFLECT_FNS = new Set([
    'getOwnPropertyNames',
    'getOwnPropertyDescriptors',
    'getOwnPropertySymbols',
    'keys',
    'entries',
    'values',
    'ownKeys',
  ]);

  function isSymbolLifecycleKey(keyNode) {
    return (
      keyNode &&
      keyNode.type === 'MemberExpression' &&
      !keyNode.computed &&
      keyNode.object.type === 'Identifier' &&
      keyNode.object.name === 'Symbol' &&
      keyNode.property.type === 'Identifier' &&
      (keyNode.property.name === 'dispose' ||
        keyNode.property.name === 'asyncDispose' ||
        keyNode.property.name === 'iterator')
    );
  }

  // Map: bindingId (or classNode for anonymous classes) -> ClassInfo
  const classInfos = new Map();
  const protoDefLhsNodes = new Set();
  let hasForIn = false;

  function getOrCreateClassInfo(key, binding, classNode) {
    let info = classInfos.get(key);
    if (!info) {
      info = {
        key,
        binding: binding || null,
        classNode: classNode || null,
        methods: [], // { name: string, node: Node, lifecycle: boolean, isStatic: boolean }
        escaped: false,
      };
      classInfos.set(key, info);
    }
    return info;
  }

  walk(ast, (node) => {
    if (node.type === 'ForInStatement') {
      hasForIn = true;
    } else if (node.type === 'ClassDeclaration' || node.type === 'ClassExpression') {
      const b = classBindings.get(node) || null;
      const key = b ? b.id : node;
      const info = getOrCreateClassInfo(key, b, node);
      if (node.superClass) info.escaped = true;
      if (b && b.exported) info.escaped = true;
      for (const item of node.body.body) {
        if (item.type === 'MethodDefinition') {
          if (item.computed) {
            if (isSymbolLifecycleKey(item.key)) {
              info.methods.push({ name: `[Symbol.${item.key.property.name}]`, node: item.value, lifecycle: true, isStatic: Boolean(item.static) });
            } else {
              info.escaped = true;
            }
          } else {
            const mname = getStaticPropName(item);
            if (mname === null) {
              info.escaped = true;
            } else {
              const isLife = item.kind === 'constructor' || LIFECYCLE_METHODS.has(mname);
              info.methods.push({ name: mname, node: item.value, lifecycle: isLife, isStatic: Boolean(item.static) });
            }
          }
        }
      }
    } else if (
      node.type === 'AssignmentExpression' &&
      node.operator === '=' &&
      node.left.type === 'MemberExpression' &&
      node.left.object.type === 'MemberExpression' &&
      getStaticMemberName(node.left.object) === 'prototype' &&
      node.left.object.object.type === 'Identifier'
    ) {
      const cb = idToBinding.get(node.left.object.object);
      if (cb) {
        const info = getOrCreateClassInfo(cb.id, cb, bindingToClass.get(cb.id) || null);
        if (cb.exported) info.escaped = true;
        const mname = getStaticMemberName(node.left);
        if (mname === null) {
          info.escaped = true;
        } else if (isFunctionNode(node.right)) {
          protoDefLhsNodes.add(node.left);
          info.methods.push({
            name: mname,
            node: node.right,
            lifecycle: LIFECYCLE_METHODS.has(mname),
            isStatic: false,
          });
        }
      }
    }
  });

  // Check per-class reflection / dynamic access fail-open rules.
  for (const info of classInfos.values()) {
    if (hasForIn) {
      info.escaped = true;
      continue;
    }
    if (info.binding) {
      for (const ref of info.binding.refs) {
        const par = ref.parent;
        if (!par) continue;
        // C[dyn]
        if (par.type === 'MemberExpression' && par.object === ref) {
          const prop = getStaticMemberName(par);
          if (prop === null) {
            info.escaped = true;
            break;
          }
          // C.prototype...
          if (prop === 'prototype') {
            const gpar = par.parent;
            if (gpar && gpar.type === 'MemberExpression' && gpar.object === par) {
              if (getStaticMemberName(gpar) === null) {
                info.escaped = true;
                break;
              }
            } else if (gpar && gpar.type === 'CallExpression' && gpar.arguments.includes(par)) {
              const callee = gpar.callee;
              if (callee.type === 'MemberExpression' && !callee.computed && callee.object.type === 'Identifier') {
                const objName = callee.object.name;
                const fnName = callee.property.name;
                if ((objName === 'Object' || objName === 'Reflect') && PROTOTYPE_REFLECT_FNS.has(fnName)) {
                  info.escaped = true;
                  break;
                }
              }
            }
          }
        }
      }
    }
    if (info.escaped) continue;
    // Check `this[dyn]` inside any method of C.
    for (const m of info.methods) {
      walk(m.node, (n) => {
        if (n.type === 'MemberExpression' && n.object.type === 'ThisExpression' && getStaticMemberName(n) === null) {
          info.escaped = true;
          return false;
        }
      });
      if (info.escaped) break;
    }
  }

  // Keep only non-escaped classes that actually contain at least one method touching Wasm.
  const methodNodeHasWasm = new Set();
  for (const site of directAccessSites) {
    let cur = site.node;
    while (cur) {
      if (isFunctionNode(cur)) methodNodeHasWasm.add(cur);
      cur = cur.parent;
    }
  }
  for (const bid of exportPropBindings.keys()) {
    const b = allBindings.get(bid);
    for (const ref of b.refs) {
      let cur = ref;
      while (cur) {
        if (isFunctionNode(cur)) methodNodeHasWasm.add(cur);
        cur = cur.parent;
      }
    }
  }

  const deadMethodNodes = new Set();
  const candidateDeadMethods = []; // { name, node }
  let classesAnalyzed = 0;

  for (const info of classInfos.values()) {
    if (info.escaped || info.methods.length === 0) continue;
    const touchesWasm = info.methods.some((m) => methodNodeHasWasm.has(m.node));
    if (!touchesWasm) continue;
    classesAnalyzed++;
    for (const m of info.methods) {
      if (!m.lifecycle) {
        deadMethodNodes.add(m.node);
        candidateDeadMethods.push(m);
      }
    }
  }

  // Fixed-point: revive any candidate class method whose name is statically referenced anywhere
  // outside dead method bodies (and outside unvisited facade properties).
  if (deadMethodNodes.size > 0) {
    const referencedPropNames = new Set();

    function collectPropRefsInSubtree(root, skipDead) {
      walk(root, (node) => {
        if (skipDead && deadMethodNodes.has(node)) return false;
        if (node.type === 'MemberExpression') {
          if (protoDefLhsNodes.has(node)) return;
          const name = getStaticMemberName(node);
          if (name !== null) referencedPropNames.add(name);
        } else if (node.type === 'ObjectPattern') {
          for (const prop of node.properties) {
            if (prop.type === 'Property') {
              const name = getStaticPropName(prop);
              if (name !== null) referencedPropNames.add(name);
            }
          }
        }
      });
    }

    collectPropRefsInSubtree(ast, true);

    while (true) {
      let revived = false;
      for (const m of candidateDeadMethods) {
        if (!deadMethodNodes.has(m.node)) continue;
        if (referencedPropNames.has(m.name)) {
          deadMethodNodes.delete(m.node);
          collectPropRefsInSubtree(m.node, false);
          revived = true;
        }
      }
      if (!revived) break;
    }

    // Also prune non-exported module helper functions whose ONLY references live inside dead methods.
    function isInsideDeadNode(node) {
      let cur = node;
      while (cur) {
        if (deadMethodNodes.has(cur)) return true;
        cur = cur.parent;
      }
      return false;
    }

    while (true) {
      let addedDeadFn = false;
      for (const fn of allFunctions) {
        if (deadMethodNodes.has(fn)) continue;
        const fb = fnBindings.get(fn);
        if (!fb || fb.exported || fb.refs.length === 0) continue;
        if (fb.refs.every((r) => isInsideDeadNode(r))) {
          deadMethodNodes.add(fn);
          addedDeadFn = true;
        }
      }
      if (!addedDeadFn) break;
    }
  }

  function isInsideDeadMethod(node) {
    if (deadMethodNodes.size === 0) return false;
    let cur = node;
    while (cur) {
      if (deadMethodNodes.has(cur)) return true;
      cur = cur.parent;
    }
    return false;
  }

  // 6. Collect live Wasm exports:
  //    - For non-escaped Facade Factories: run exact intra-factory AST transitive reachability
  //      starting ONLY from used facade properties (plus non-declaration init statements in factory)!
  //    - For everything outside non-escaped Facade Factories: every direct access & referenced export binding is live!
  const liveExports = new Set();

  function addExportName(name) {
    if (!knownSet || knownSet.has(name)) {
      liveExports.add(name);
    }
  }

  // Build set of AST nodes belonging to non-escaped Facade Factories so we know which refs are scoped to them.
  const activeFacadeFns = new Set();
  for (const [fn, info] of facades.entries()) {
    if (!info.escaped) activeFacadeFns.add(fn);
  }

  function enclosingActiveFacade(node) {
    let cur = node;
    while (cur) {
      if (activeFacadeFns.has(cur)) return cur;
      cur = cur.parent;
    }
    return null;
  }

  // 6a. Exact transitive reachability inside each non-escaped Facade Factory.
  for (const fn of activeFacadeFns) {
    const info = facades.get(fn);
    const visitedNodes = new Set();
    const visitedBindings = new Set();
    const workNodes = [];

    // Seed 1: Used facade property value expressions.
    for (const pname of info.usedProps) {
      const valNode = info.props.get(pname);
      if (valNode) workNodes.push(valNode);
    }

    // Seed 2: Any eager non-declaration statements in the factory body (excluding the `return { ... }` and helper decls).
    if (fn.body && fn.body.type === 'BlockStatement') {
      for (const stmt of fn.body.body) {
        if (stmt.type === 'FunctionDeclaration') continue;
        if (stmt.type === 'ReturnStatement' && stmt.argument === info.objExpr) continue;
        if (stmt.type === 'VariableDeclaration') {
          // Only seed eager non-destructuring-exports, non-function-init declarators with possible side effects.
          for (const d of stmt.declarations) {
            if (!d.init) continue;
            if (isFunctionNode(d.init)) continue;
            if (d.id.type === 'ObjectPattern' && exprIsExportsObject(d.init)) continue;
            if (d.id.type === 'Identifier' && exprIsExportsObject(d.init)) continue;
            // Pure identifier alias (e.g. `const encoder = sharedEncoder`) is pulled lazily when referenced!
            if (d.init.type === 'Identifier') continue;
            workNodes.push(d.init);
          }
          continue;
        }
        workNodes.push(stmt);
      }
    }

    // Traverse worklist transitively across helper functions & local variables.
    while (workNodes.length > 0) {
      const root = workNodes.pop();
      if (!root || visitedNodes.has(root)) continue;
      visitedNodes.add(root);

      walk(root, (node) => {
        if (node !== root && visitedNodes.has(node)) return false;
        visitedNodes.add(node);

        if (node.type === 'MemberExpression' && exprIsExportsObject(node.object)) {
          const name = getStaticMemberName(node);
          if (name !== null) addExportName(name);
        }
        if (node.type === 'Identifier' && isReferenceIdentifier(node)) {
          const b = idToBinding.get(node);
          if (!b) return;
          if (exportPropBindings.has(b.id)) {
            addExportName(exportPropBindings.get(b.id));
          }
          if (!visitedBindings.has(b.id)) {
            visitedBindings.add(b.id);
            if (b.initNode && !visitedNodes.has(b.initNode)) {
              // Avoid dragging in the whole exports destructuring object; only follow helper functions / values.
              if (!exprIsExportsObject(b.initNode)) {
                workNodes.push(b.initNode);
              }
            }
            for (const w of b.writes) {
              if (!visitedNodes.has(w) && !exprIsExportsObject(w)) workNodes.push(w);
            }
          }
        }
      });
    }
  }

  // 6b. All direct accesses & export-prop binding refs OUTSIDE non-escaped Facade Factories & dead class methods.
  for (const name of wasmReExportNames) addExportName(name);
  for (const site of directAccessSites) {
    if (!enclosingActiveFacade(site.node) && !isInsideDeadMethod(site.node)) {
      addExportName(site.name);
    }
  }
  for (const [bid, expName] of exportPropBindings.entries()) {
    const b = allBindings.get(bid);
    for (const ref of b.refs) {
      if (!enclosingActiveFacade(ref) && !isInsideDeadMethod(ref)) {
        addExportName(expName);
        break;
      }
    }
  }

  return {
    exports: [...liveExports].sort(),
    failedOpen: false,
    reason: null,
    facadesAnalyzed: facades.size,
    classesAnalyzed,
    classMethodsPruned: candidateDeadMethods.filter((m) => deadMethodNodes.has(m.node)).length,
    directExportRefs: directAccessSites.length,
  };
}
