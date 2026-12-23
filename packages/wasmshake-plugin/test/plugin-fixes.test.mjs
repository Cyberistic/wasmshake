import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const pkgDir = fileURLToPath(new URL('..', import.meta.url));
const indexMod = await import('../index.mjs');
const viteMod = await import('../vite.mjs');
const esbuildMod = await import('../esbuild.mjs');
const preinitMod = await import('../preinit.mjs');
const autoMod = await import('../auto.mjs');
const bisectMod = await import('../bisect.mjs');
const cfWorkersMod = await import('../cf-workers.mjs');
const splitMod = await import('../split-runtime.mjs');

function uleb(v) {
  v = v >>> 0;
  const out = [];
  do { let b = v & 0x7f; v >>>= 7; if (v) b |= 0x80; out.push(b); } while (v);
  return out;
}
function encStr(s) { const b = [...Buffer.from(s, 'utf8')]; return [...uleb(b.length), ...b]; }
function encVec(items) { return [...uleb(items.length), ...items.flat()]; }
function encSec(id, body) { return [id, ...uleb(body.length), ...body]; }
function funcType(p, r) { return [0x60, ...uleb(p.length), ...p, ...uleb(r.length), ...r]; }
function encBody(locals, code) {
  const b = [...uleb(locals.length), ...locals.flatMap(([c, t]) => [...uleb(c), t]), ...code, 0x0b];
  return [...uleb(b.length), ...b];
}

function buildTinyWasm({ extraGlobal = null } = {}) {
  const I32 = 0x7f;
  const types = [
    funcType([], [I32]),
    funcType([I32], [I32]),
  ];
  const funcs = [
    { t: 0, c: [0x41, 42] },
    { t: 1, c: [0x20, 0, 0x41, 1, 0x6a] },
  ];
  const globals = [
    // mutable i32 global 0 = 0
    [0x7f, 0x01, 0x41, 0x00, 0x0b],
  ];
  if (extraGlobal) globals.push(extraGlobal);
  const secs = [
    encSec(1, encVec(types)),
    encSec(3, [...uleb(funcs.length), ...funcs.flatMap((f) => uleb(f.t))]),
    encSec(5, encVec([[0x00, 1]])),
    encSec(6, encVec(globals)),
    encSec(7, encVec([
      [...encStr('memory'), 0x02, 0],
      [...encStr('keep_me'), 0x00, 0],
      [...encStr('drop_me'), 0x00, 1],
    ])),
    encSec(10, encVec(funcs.map((f) => encBody([], f.c)))),
  ];
  return new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, ...secs.flat()]);
}

test('index.d.ts declares zero ghost value exports vs index.mjs runtime', () => {
  const dts = readFileSync(join(pkgDir, 'index.d.ts'), 'utf8');
  const declaredFns = [...dts.matchAll(/^export function\s+([A-Za-z0-9_]+)/gm)].map((m) => m[1]);
  const runtimeKeys = new Set(Object.keys(indexMod));

  for (const fn of declaredFns) {
    assert.ok(runtimeKeys.has(fn), `Ghost export '${fn}' in index.d.ts is NOT exported by index.mjs`);
  }
  for (const k of runtimeKeys) {
    assert.ok(declaredFns.includes(k), `Runtime export '${k}' in index.mjs is missing from index.d.ts`);
  }
});

test('package.json exports map each subpath to its dedicated .d.mts file', () => {
  const pkg = JSON.parse(readFileSync(join(pkgDir, 'package.json'), 'utf8'));
  const expected = {
    '.': './index.d.ts',
    './client': './client.d.ts',
    './split': './split-runtime.d.mts',
    './preinit': './preinit.d.mts',
    './auto': './auto.d.mts',
    './bisect': './bisect.d.mts',
    './cf-workers': './cf-workers.d.mts',
    './vite': './vite.d.mts',
    './esbuild': './esbuild.d.mts',
  };
  for (const [sub, typesPath] of Object.entries(expected)) {
    assert.equal(pkg.exports[sub]?.types, typesPath);
    const bare = typesPath.replace(/^\.\//, '');
    assert.ok(pkg.files.includes(bare), `package.json files array must include ${bare}`);
  }
  assert.equal(typeof viteMod.default, 'function');
  assert.equal(typeof esbuildMod.default, 'function');
  assert.equal(typeof autoMod.mergeTraces, 'function');
  assert.equal(typeof preinitMod.preinitWasm, 'function');
  assert.equal(typeof bisectMod.runBisect, 'function');
  assert.equal(typeof cfWorkersMod.patchEmscriptenForWorkers, 'function');
  assert.equal(typeof splitMod.instantiateSplitModulesSync, 'function');
});

test('patchEmscriptenForWorkers preserves { instance, module } return contract', async () => {
  const glue = `
export async function boot(Module, imports) {
  var binary = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0]);
  return WebAssembly.instantiate(binary, imports);
}
`;
  const patched = cfWorkersMod.patchEmscriptenForWorkers(glue);
  const tmp = mkdtempSync(join(tmpdir(), 'ws-cf-test-'));
  try {
    const file = join(tmp, 'boot.mjs');
    writeFileSync(file, patched, 'utf8');
    const { boot } = await import(`file://${file}`);
    const wasmBytes = buildTinyWasm();
    const precompiled = new WebAssembly.Module(wasmBytes);
    const res = await boot({ wasmModule: precompiled }, {});
    assert.ok(res && res.instance instanceof WebAssembly.Instance, 'must return { instance, module }');
    assert.equal(res.module, precompiled);
    assert.equal(res.instance.exports.keep_me(), 42);
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test('computeCacheKey and shakeWasmCached forward all documented ShakeWasmOptions', () => {
  const wasmBytes = buildTinyWasm();
  const k1 = indexMod.computeCacheKey(wasmBytes, ['keep_me'], { opt: false, strictExports: false });
  const k2 = indexMod.computeCacheKey(wasmBytes, ['keep_me'], { opt: true, strictExports: false });
  const k3 = indexMod.computeCacheKey(wasmBytes, ['keep_me'], { opt: false, strictExports: true });
  const k4 = indexMod.computeCacheKey(wasmBytes, ['keep_me'], { profile: { definedFuncs: 2, executed_funcs: [0] } });
  const k5 = indexMod.computeCacheKey(wasmBytes, ['keep_me'], { gcDataProfile: true, pruneColdBlocks: true });
  assert.notEqual(k1, k2);
  assert.notEqual(k1, k3);
  assert.notEqual(k1, k4);
  assert.notEqual(k1, k5);

  const tmp = mkdtempSync(join(tmpdir(), 'ws-cache-test-'));
  try {
    const wasmPath = join(tmp, 'tiny.wasm');
    writeFileSync(wasmPath, wasmBytes);
    // strictExports: true with nonexistent export must throw when forwarded through shakeWasmCached
    assert.throws(() => {
      indexMod.shakeWasmCached({
        wasmPath,
        exportsList: ['does_not_exist'],
        engine: 'wasm',
        cacheDir: join(tmp, 'cache'),
        strictExports: true,
      });
    }, /wasmshake\.wasm failed/);

    const ok = indexMod.shakeWasmCached({
      wasmPath,
      exportsList: ['keep_me', 'memory'],
      engine: 'wasm',
      cacheDir: join(tmp, 'cache'),
      opt: true,
      superopt: true,
      inlineImports: true,
      reorderFuncs: true,
      strictExports: true,
    });
    assert.ok(WebAssembly.validate(ok.bytes));
    assert.equal(ok.report.reorderedFuncs, true);
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test('esbuild plugin updates out.inMemory.contents when write: false and stripDeadImportStubs: true', () => {
  const I32 = 0x7f;
  // Module with 1 imported func env.dead_imp and 2 exports: keep_me (returns 7) & drop_me (calls dead_imp)
  const types = [funcType([], [I32])];
  const imports = [[...encStr('env'), ...encStr('dead_imp'), 0x00, 0]];
  const funcs = [
    { t: 0, c: [0x41, 7] },
    { t: 0, c: [0x10, 0] },
  ];
  const secs = [
    encSec(1, encVec(types)),
    encSec(2, encVec(imports)),
    encSec(3, [...uleb(funcs.length), ...funcs.flatMap((f) => uleb(f.t))]),
    encSec(7, encVec([
      [...encStr('keep_me'), 0x00, 1],
      [...encStr('drop_me'), 0x00, 2],
    ])),
    encSec(10, encVec(funcs.map((f) => encBody([], f.c)))),
  ];
  const wasmBytes = new Uint8Array([0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, ...secs.flat()]);

  const tmp = mkdtempSync(join(tmpdir(), 'ws-esbuild-mem-'));
  try {
    const wasmPath = join(tmp, 'mod.wasm');
    const outWasmPath = join(tmp, 'out.wasm');
    writeFileSync(wasmPath, wasmBytes);

    let onEndCb = null;
    const plugin = esbuildMod.wasmshakeEsbuildPlugin({
      wasmPath,
      outWasmPath,
      engine: 'wasm',
      cacheDir: join(tmp, 'cache'),
      stripDeadImportStubs: true,
    });
    plugin.setup({
      initialOptions: {},
      onEnd(cb) { onEndCb = cb; },
    });

    const jsSrc = `
const imports = { env: { dead_imp: () => 0 } };
const inst = new WebAssembly.Instance(mod, imports);
console.log(inst.exports.keep_me());
`;
    const inMemoryFile = {
      path: join(tmp, 'bundle.js'),
      contents: Buffer.from(jsSrc, 'utf8'),
      get text() { return Buffer.from(this.contents).toString('utf8'); },
    };

    onEndCb({ errors: [], outputFiles: [inMemoryFile] });
    assert.equal(inMemoryFile.text.includes('dead_imp'), false, 'inMemory.contents must have dead import stub stripped');
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});

test('preinitWasm freezes deterministic host APIs by default, restores them in finally, and rejects mutable v128/ref globals', async () => {
  const wasmBytes = buildTinyWasm();
  const origDateNow = Date.now;
  const origPerfNow = performance.now;
  const origRandom = Math.random;
  const origGetRandomValues = globalThis.crypto.getRandomValues;

  const observed = [];
  for (let run = 0; run < 2; run++) {
    const res = await preinitMod.preinitWasm(wasmBytes, (exposedBytes) => {
      const randBuf = new Uint8Array(8);
      globalThis.crypto.getRandomValues(randBuf);
      observed.push({
        dateNow: Date.now(),
        perfNow: performance.now(),
        mathRand: Math.random(),
        cryptoBytes: [...randBuf],
      });
      const inst = new WebAssembly.Instance(new WebAssembly.Module(exposedBytes));
      return { instance: inst };
    });
    assert.ok(WebAssembly.validate(res.bytes));
  }

  // Deterministic across runs
  assert.equal(observed[0].dateNow, 0);
  assert.equal(observed[0].perfNow, 0);
  assert.deepEqual(observed[0], observed[1]);

  // Restored cleanly
  assert.equal(Date.now, origDateNow);
  assert.equal(performance.now, origPerfNow);
  assert.equal(Math.random, origRandom);
  assert.equal(globalThis.crypto.getRandomValues, origGetRandomValues);

  // Restored cleanly even when runInit throws
  await assert.rejects(
    () => preinitMod.preinitWasm(wasmBytes, () => { throw new Error('boom'); }),
    /boom/,
  );
  assert.equal(Date.now, origDateNow);
  assert.equal(performance.now, origPerfNow);
  assert.equal(Math.random, origRandom);
  assert.equal(globalThis.crypto.getRandomValues, origGetRandomValues);

  // Opt-out via allowNondeterministic: true keeps real Date.now()
  let realNow = 0;
  await preinitMod.preinitWasm(
    wasmBytes,
    (exposedBytes) => {
      realNow = Date.now();
      return { instance: new WebAssembly.Instance(new WebAssembly.Module(exposedBytes)) };
    },
    { allowNondeterministic: true },
  );
  assert.ok(realNow > 1_000_000_000_000, 'allowNondeterministic: true must not freeze Date.now');

  // Mutable v128 global must throw a clear error
  const v128Global = [0x7b, 0x01, 0xfd, 0x0c, ...new Array(16).fill(0), 0x0b];
  const wasmWithMutV128 = buildTinyWasm({ extraGlobal: v128Global });
  assert.ok(WebAssembly.validate(wasmWithMutV128));
  const instV128 = new WebAssembly.Instance(new WebAssembly.Module(wasmWithMutV128));
  assert.throws(
    () => preinitMod.captureSnapshotFromInstance(instV128, { wasmBytes: wasmWithMutV128 }),
    /unsupported mutable v128 global/i,
  );

  // Mutable funcref global must throw a clear error
  const funcrefGlobal = [0x70, 0x01, 0xd0, 0x70, 0x0b];
  const wasmWithMutRef = buildTinyWasm({ extraGlobal: funcrefGlobal });
  assert.ok(WebAssembly.validate(wasmWithMutRef));
  const instRef = new WebAssembly.Instance(new WebAssembly.Module(wasmWithMutRef));
  assert.throws(
    () => preinitMod.captureSnapshotFromInstance(instRef, { wasmBytes: wasmWithMutRef }),
    /unsupported mutable funcref global/i,
  );
});

test('runBisect forwards options in wasm-engine fallback (bin: null)', () => {
  const wasmBytes = buildTinyWasm();
  const tmp = mkdtempSync(join(tmpdir(), 'ws-bisect-test-'));
  try {
    const wasmPath = join(tmp, 'mod.wasm');
    const profilePath = join(tmp, 'trace.json');
    const testScript = join(tmp, 'check.mjs');
    writeFileSync(wasmPath, wasmBytes);
    // Profile marks only func 0 (keep_me) as executed; func 1 (drop_me) is cold
    writeFileSync(profilePath, JSON.stringify({ definedFuncs: 2, executed_funcs: [0] }), 'utf8');
    // Check script calls drop_me(5) and expects 6
    writeFileSync(testScript, `
import { readFileSync } from 'node:fs';
const mod = new WebAssembly.Module(readFileSync(process.env.WASMSHAKE_WASM_PATH));
const inst = new WebAssembly.Instance(mod);
if (inst.exports.drop_me(5) !== 6) process.exit(1);
`, 'utf8');

    const res = bisectMod.runBisect({
      wasm: wasmPath,
      profile: profilePath,
      test: testScript,
      mode: 'funcs',
      bin: null,
      opt: true,
      reorderFuncs: true,
      extraFlags: ['--superopt'],
    });
    assert.deepEqual(res.culprits, [1]);
    assert.equal(res.verifiedPass, true);
    assert.equal(res.keepFuncsFlag, '--keep-funcs=1');
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
});
