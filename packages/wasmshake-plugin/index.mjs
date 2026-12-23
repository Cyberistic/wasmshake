// Core runtime for `wasmshake-plugin`:
// - Real AST post-DCE export extraction + class-method AST shaking (`./ast-extract.mjs`)
// - Dual-engine execution: native `wasmshake` fast-path + zero-install self-hosted `wasmshake.wasm` fallback
// - SHA-256 content-addressable disk cache with structured JSON metadce reports
// - Bidirectional JS <-> Wasm `metadce` dead import stub stripping (AST-based)

import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath } from 'node:url';
import { parse as acornParse } from 'acorn';
import { extractWasmExportsFromAst } from './ast-extract.mjs';
import {
  extractTraceFromInstance,
  resetTraceOnInstance,
  isSplitPrimaryModule,
  instantiateSplitWasm,
  instantiateSplitWasmSync,
  instantiateMultiSplitWasm,
  instantiateMultiSplitWasmSync,
} from './split-runtime.mjs';

export {
  extractWasmExportsFromAst,
  extractTraceFromInstance,
  resetTraceOnInstance,
  isSplitPrimaryModule,
  instantiateSplitWasm,
  instantiateSplitWasmSync,
  instantiateMultiSplitWasm,
  instantiateMultiSplitWasmSync,
};

const FLAG_PRUNE_INDIRECT_BY_SIG = 1 << 0;
const FLAG_CLOSED_TABLES = 1 << 1;
const FLAG_TRIM_DATA_ZEROS = 1 << 2;
const FLAG_GC_DATA_RELOCS = 1 << 3;
const FLAG_DEVIRT = 1 << 4;
const FLAG_DEVIRT_UNCHECKED = 1 << 5;
const FLAG_TRAP_STUB = 1 << 6;
const FLAG_STRIP_CUSTOM = 1 << 7;
const FLAG_KEEP_IMPORTS = 1 << 8;
const FLAG_ICF_SAFE = 1 << 9;
const FLAG_ICF_ALL = 1 << 10;
const FLAG_STRICT_EXPORTS = 1 << 11;
const FLAG_GC_DATA_PROFILE = 1 << 12;
const FLAG_PRUNE_COLD_BLOCKS = 1 << 13;
const FLAG_OPT = 1 << 14;
const FLAG_REORDER_FUNCS = 1 << 15;
const FLAG_SUPEROPT = 1 << 16;
const FLAG_INLINE_IMPORTS = 1 << 17;
const FLAG_CF_TRAMPOLINES = 1 << 18;

const PREINIT_FLAG_DROP_START = 1 << 0;

const INST_FLAG_TRACE_DATA = 1 << 0;
const INST_FLAG_TRACE_BLOCKS = 1 << 1;
const INST_FLAG_TRACE_MEM_HWM = 1 << 2;

const DEFRAG_FLAG_RELOCS = 1 << 0;
const DEFRAG_FLAG_SHRINK_AUTO = 1 << 1;
const DEFRAG_FLAG_PRUNE_SIG = 1 << 2;
const DEFRAG_FLAG_CLOSED_TABLES = 1 << 3;
const DEFRAG_FLAG_TRIM_ZEROS = 1 << 4;
const DEFRAG_FLAG_OPT = 1 << 5;
const DEFRAG_FLAG_STRIP_CUSTOM = 1 << 6;

let cachedWasmEngine = null;

function getWasmEngine() {
  if (cachedWasmEngine) return cachedWasmEngine;
  const wasmFile = fileURLToPath(new URL('./wasmshake.wasm', import.meta.url));
  const bytes = readFileSync(wasmFile);
  const mod = new WebAssembly.Module(bytes);
  const inst = new WebAssembly.Instance(mod, {
    odin_env: { write: () => {} },
  });
  cachedWasmEngine = inst.exports;
  return cachedWasmEngine;
}

/**
 * Inspect a `.wasm` binary directly via V8's `WebAssembly.Module.exports` to get
 * the exact list of export names in the binary (zero external deps).
 */
export function getWasmModuleExports(wasmBytes) {
  const mod = new WebAssembly.Module(wasmBytes);
  return WebAssembly.Module.exports(mod).map((e) => e.name);
}

function normalizeIcf(icf) {
  if (icf === 'all') return 'all';
  if (icf === true || icf === 'safe') return 'safe';
  return 'none';
}

function resolveProfileInput(profile) {
  if (profile === undefined || profile === null) {
    return { text: null, filePath: null };
  }
  if (typeof profile === 'string') {
    const trimmed = profile.trimStart();
    if (!trimmed.startsWith('{') && !trimmed.startsWith('[') && existsSync(profile)) {
      return { text: readFileSync(profile, 'utf8'), filePath: profile };
    }
    return { text: profile, filePath: null };
  }
  return { text: JSON.stringify(profile), filePath: null };
}

/**
 * Content-addressable cache key:
 * sha256("wasmshake/v3\0" || flags || wasmBytes || sortedExports).
 */
export function computeCacheKey(wasmBytes, exportsList, flags = {}) {
  const h = createHash('sha256');
  h.update('wasmshake/v3\0');
  const resolvedProfile = resolveProfileInput(flags.profile);
  h.update(JSON.stringify({
    pruneIndirectBySig: Boolean(flags.pruneIndirectBySig),
    closedTables: Boolean(flags.closedTables),
    trimDataZeros: Boolean(flags.trimDataZeros),
    gcDataRelocs: Boolean(flags.gcDataRelocs),
    icf: normalizeIcf(flags.icf),
    devirt: Boolean(flags.devirt),
    devirtUnchecked: Boolean(flags.devirtUnchecked),
    trapStub: Boolean(flags.trapStub),
    stripCustom: Boolean(flags.stripCustom),
    keepImports: Boolean(flags.keepImports),
    strictExports: Boolean(flags.strictExports),
    profile: resolvedProfile.text,
    gcDataProfile: Boolean(flags.gcDataProfile),
    pruneColdBlocks: Boolean(flags.pruneColdBlocks),
    opt: Boolean(flags.opt),
    superopt: Boolean(flags.superopt),
    inlineImports: Boolean(flags.inlineImports),
    cfTrampolines: typeof flags.cfTrampolines === 'string' ? flags.cfTrampolines : Boolean(flags.cfTrampolines),
    reorderFuncs: Boolean(flags.reorderFuncs),
  }));
  h.update('\0');
  h.update(wasmBytes);
  h.update('\0');
  const sorted = exportsList && exportsList.length > 0 ? [...new Set(exportsList)].sort() : ['*'];
  h.update(sorted.join(','));
  return h.digest('hex');
}

function defaultBinPath() {
  const local = fileURLToPath(new URL('../../wasmshake', import.meta.url));
  return existsSync(local) ? local : 'wasmshake';
}

/**
 * Shake a `.wasm` Buffer purely in-process via the bundled self-hosted `wasmshake.wasm`
 * (zero native binary required; works on macOS, Linux, Windows, WebContainers, CI).
 */
export function shakeWasmInProcess(wasmBytes, options = {}) {
  const {
    exportsList = [],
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
    gcDataProfile = false,
    pruneColdBlocks = false,
    opt = false,
    superopt = false,
    inlineImports = false,
    cfTrampolines = false,
    reorderFuncs = false,
  } = options;

  const ex = getWasmEngine();
  const t0 = performance.now();

  const inBytes = wasmBytes instanceof Uint8Array ? wasmBytes : new Uint8Array(wasmBytes);
  const inPtr = ex.ws_alloc_in(inBytes.length);
  if (!inPtr) throw new Error('wasmshake.wasm: failed to allocate input buffer');
  new Uint8Array(ex.memory.buffer, inPtr, inBytes.length).set(inBytes);

  const sortedExps = exportsList && exportsList.length > 0 ? [...new Set(exportsList)].sort().join(',') : '';
  const expBuf = Buffer.from(sortedExps, 'utf8');
  if (expBuf.length > 0) {
    const expPtr = ex.ws_alloc_exports(expBuf.length);
    if (!expPtr) throw new Error('wasmshake.wasm: failed to allocate exports buffer');
    new Uint8Array(ex.memory.buffer, expPtr, expBuf.length).set(expBuf);
  }

  let flags = 0;
  if (pruneIndirectBySig) flags |= FLAG_PRUNE_INDIRECT_BY_SIG;
  if (closedTables) flags |= FLAG_CLOSED_TABLES;
  if (trimDataZeros) flags |= FLAG_TRIM_DATA_ZEROS;
  if (gcDataRelocs) flags |= FLAG_GC_DATA_RELOCS;
  if (devirt) flags |= FLAG_DEVIRT;
  if (devirtUnchecked) flags |= FLAG_DEVIRT_UNCHECKED;
  if (trapStub) flags |= FLAG_TRAP_STUB;
  if (stripCustom) flags |= FLAG_STRIP_CUSTOM;
  if (keepImports) flags |= FLAG_KEEP_IMPORTS;
  if (strictExports) flags |= FLAG_STRICT_EXPORTS;
  if (gcDataProfile) flags |= FLAG_GC_DATA_PROFILE;
  if (pruneColdBlocks) flags |= FLAG_PRUNE_COLD_BLOCKS;
  if (opt) flags |= FLAG_OPT;
  if (superopt) flags |= FLAG_SUPEROPT;
  if (inlineImports) flags |= FLAG_INLINE_IMPORTS;
  if (cfTrampolines) flags |= FLAG_CF_TRAMPOLINES;
  if (reorderFuncs) flags |= FLAG_REORDER_FUNCS;
  const icfMode = normalizeIcf(icf);
  if (icfMode === 'safe') flags |= FLAG_ICF_SAFE;
  else if (icfMode === 'all') flags |= FLAG_ICF_ALL;

  const rc = options.profile
    ? (() => {
        const profStr = typeof options.profile === 'string' ? options.profile : JSON.stringify(options.profile);
        const profBuf = Buffer.from(profStr, 'utf8');
        const profPtr = ex.ws_alloc_profile(profBuf.length);
        if (!profPtr) throw new Error('wasmshake.wasm: failed to allocate profile buffer');
        new Uint8Array(ex.memory.buffer, profPtr, profBuf.length).set(profBuf);
        return ex.ws_shake_profile(inBytes.length, expBuf.length, profBuf.length, flags >>> 0);
      })()
    : ex.ws_shake(inBytes.length, expBuf.length, flags >>> 0);
  if (rc !== 0) {
    throw new Error(`wasmshake.wasm failed with error code ${rc}`);
  }

  const outLen = ex.ws_out_len();
  const outPtr = ex.ws_out_ptr();
  const outBytes = Buffer.from(new Uint8Array(ex.memory.buffer, outPtr, outLen));

  const repLen = ex.ws_report_len();
  const repPtr = ex.ws_report_ptr();
  const report = JSON.parse(Buffer.from(new Uint8Array(ex.memory.buffer, repPtr, repLen)).toString('utf8'));
  report.elapsedMs = Number((performance.now() - t0).toFixed(2));
  report.engine = 'wasm';

  return {
    bytes: outBytes,
    report,
    prunedImports: report.prunedImports || [],
    engine: 'wasm',
  };
}

/**
 * Instrument any `.wasm` binary in-process via bundled `wasmshake.wasm` for profile-guided tree-shaking.
 */
export function instrumentWasmInProcess(wasmBytes, options = {}) {
  const {
    traceData = false,
    dataBlockSize = 256,
    traceBlocks = false,
    minBlockFunc = 256,
    minBlockArm = 128,
    traceMemHwm = false,
  } = options;
  const ex = getWasmEngine();
  const t0 = performance.now();
  const inBytes = wasmBytes instanceof Uint8Array ? wasmBytes : new Uint8Array(wasmBytes);
  const inPtr = ex.ws_alloc_in(inBytes.length);
  if (!inPtr) throw new Error('wasmshake.wasm: failed to allocate input buffer');
  new Uint8Array(ex.memory.buffer, inPtr, inBytes.length).set(inBytes);

  let instFlags = 0;
  if (traceData) instFlags |= INST_FLAG_TRACE_DATA;
  if (traceBlocks) instFlags |= INST_FLAG_TRACE_BLOCKS;
  if (traceMemHwm) instFlags |= INST_FLAG_TRACE_MEM_HWM;

  const rc = typeof ex.ws_instrument_ex === 'function'
    ? ex.ws_instrument_ex(inBytes.length, instFlags >>> 0, dataBlockSize | 0, minBlockFunc | 0, minBlockArm | 0)
    : ex.ws_instrument(inBytes.length);
  if (rc !== 0) throw new Error(`wasmshake.wasm instrument failed with error code ${rc}`);

  const outBytes = Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_out_ptr(), ex.ws_out_len()));
  const report = JSON.parse(Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_report_ptr(), ex.ws_report_len())).toString('utf8'));
  report.elapsedMs = Number((performance.now() - t0).toFixed(2));
  report.engine = 'wasm';
  return { bytes: outBytes, report, engine: 'wasm' };
}

/**
 * Profile-guided lazy module split (`--on-cold=split`) purely in-process via bundled `wasmshake.wasm`.
 */
export function splitWasmInProcess(wasmBytes, profile, options = {}) {
  const {
    exportsList = [],
    pruneIndirectBySig = false,
    closedTables = false,
    trimDataZeros = true,
    gcDataRelocs = false,
    gcDataProfile = false,
    stripCustom = true,
    keepImports = false,
    strictExports = false,
  } = options;

  const ex = getWasmEngine();
  const t0 = performance.now();
  const inBytes = wasmBytes instanceof Uint8Array ? wasmBytes : new Uint8Array(wasmBytes);
  const inPtr = ex.ws_alloc_in(inBytes.length);
  if (!inPtr) throw new Error('wasmshake.wasm: failed to allocate input buffer');
  new Uint8Array(ex.memory.buffer, inPtr, inBytes.length).set(inBytes);

  const sortedExps = exportsList && exportsList.length > 0 ? [...new Set(exportsList)].sort().join(',') : '';
  const expBuf = Buffer.from(sortedExps, 'utf8');
  if (expBuf.length > 0) {
    const expPtr = ex.ws_alloc_exports(expBuf.length);
    if (!expPtr) throw new Error('wasmshake.wasm: failed to allocate exports buffer');
    new Uint8Array(ex.memory.buffer, expPtr, expBuf.length).set(expBuf);
  }

  const profStr = typeof profile === 'string' ? profile : JSON.stringify(profile);
  const profBuf = Buffer.from(profStr, 'utf8');
  const profPtr = ex.ws_alloc_profile(profBuf.length);
  if (!profPtr) throw new Error('wasmshake.wasm: failed to allocate profile buffer');
  new Uint8Array(ex.memory.buffer, profPtr, profBuf.length).set(profBuf);

  let flags = 0;
  if (pruneIndirectBySig) flags |= FLAG_PRUNE_INDIRECT_BY_SIG;
  if (closedTables) flags |= FLAG_CLOSED_TABLES;
  if (trimDataZeros) flags |= FLAG_TRIM_DATA_ZEROS;
  if (gcDataRelocs) flags |= FLAG_GC_DATA_RELOCS;
  if (gcDataProfile) flags |= FLAG_GC_DATA_PROFILE;
  if (stripCustom) flags |= FLAG_STRIP_CUSTOM;
  if (keepImports) flags |= FLAG_KEEP_IMPORTS;
  if (strictExports) flags |= FLAG_STRICT_EXPORTS;

  const rc = ex.ws_split(inBytes.length, expBuf.length, profBuf.length, flags >>> 0);
  if (rc !== 0) throw new Error(`wasmshake.wasm split failed with error code ${rc}`);

  const primaryBytes = Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_out_ptr(), ex.ws_out_len()));
  const secondaryBytes = Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_sec_ptr(), ex.ws_sec_len()));
  const report = JSON.parse(Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_report_ptr(), ex.ws_report_len())).toString('utf8'));
  report.elapsedMs = Number((performance.now() - t0).toFixed(2));
  report.engine = 'wasm';
  return { primaryBytes, secondaryBytes, report, engine: 'wasm' };
}

/**
 * Export all internal mutable scalar globals (`__ws_g_<idx>`) and memory (`__ws_mem`)
 * purely in-process via bundled `wasmshake.wasm` for Wizer-style build-time snapshotting.
 */
export function exposeGlobalsInProcess(wasmBytes) {
  const ex = getWasmEngine();
  const t0 = performance.now();
  const inBytes = wasmBytes instanceof Uint8Array ? wasmBytes : new Uint8Array(wasmBytes);
  const inPtr = ex.ws_alloc_in(inBytes.length);
  if (!inPtr) throw new Error('wasmshake.wasm: failed to allocate input buffer');
  new Uint8Array(ex.memory.buffer, inPtr, inBytes.length).set(inBytes);

  const rc = ex.ws_expose_globals(inBytes.length);
  if (rc !== 0) throw new Error(`wasmshake.wasm expose-globals failed with error code ${rc}`);

  const outBytes = Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_out_ptr(), ex.ws_out_len()));
  const report = JSON.parse(Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_report_ptr(), ex.ws_report_len())).toString('utf8'));
  report.elapsedMs = Number((performance.now() - t0).toFixed(2));
  report.engine = 'wasm';
  return { bytes: outBytes, report, engine: 'wasm' };
}

/**
 * Apply a `WSS1` post-init snapshot to a `.wasm` binary purely in-process via bundled `wasmshake.wasm`.
 */
export function preinitWasmInProcess(wasmBytes, snapshotBytes, options = {}) {
  const { noopFuncs = [], dropStart = false } = options;
  const ex = getWasmEngine();
  const t0 = performance.now();
  const inBytes = wasmBytes instanceof Uint8Array ? wasmBytes : new Uint8Array(wasmBytes);
  const snapBytes = snapshotBytes instanceof Uint8Array ? snapshotBytes : new Uint8Array(snapshotBytes);

  const inPtr = ex.ws_alloc_in(inBytes.length);
  if (!inPtr) throw new Error('wasmshake.wasm: failed to allocate input buffer');
  new Uint8Array(ex.memory.buffer, inPtr, inBytes.length).set(inBytes);

  const snapPtr = ex.ws_alloc_snapshot(snapBytes.length);
  if (!snapPtr) throw new Error('wasmshake.wasm: failed to allocate snapshot buffer');
  new Uint8Array(ex.memory.buffer, snapPtr, snapBytes.length).set(snapBytes);

  const noopStr = noopFuncs && noopFuncs.length > 0 ? noopFuncs.join(',') : '';
  const noopBuf = Buffer.from(noopStr, 'utf8');
  if (noopBuf.length > 0) {
    const noopPtr = ex.ws_alloc_exports(noopBuf.length);
    if (!noopPtr) throw new Error('wasmshake.wasm: failed to allocate noop buffer');
    new Uint8Array(ex.memory.buffer, noopPtr, noopBuf.length).set(noopBuf);
  }

  const pflags = dropStart ? PREINIT_FLAG_DROP_START : 0;
  const rc = ex.ws_preinit(inBytes.length, snapBytes.length, noopBuf.length, pflags >>> 0);
  if (rc !== 0) throw new Error(`wasmshake.wasm preinit failed with error code ${rc}`);

  const outBytes = Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_out_ptr(), ex.ws_out_len()));
  const report = JSON.parse(Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_report_ptr(), ex.ws_report_len())).toString('utf8'));
  report.elapsedMs = Number((performance.now() - t0).toFixed(2));
  report.engine = 'wasm';
  return { bytes: outBytes, report, engine: 'wasm' };
}

/**
 * Check that `shakenBytes` is fail-stop with respect to `origBytes` (same result or a trap,
 * never a different answer), in-process via the bundled `wasmshake.wasm`. Same check as the
 * `wasmshake verify-shake` CLI. Returns `{ ok: true }` or `{ ok: false, reason }`.
 */
export function verifyShakeInProcess(origBytes, shakenBytes, { hostTableCalls = false } = {}) {
  const ex = getWasmEngine();
  const a = origBytes instanceof Uint8Array ? origBytes : new Uint8Array(origBytes);
  const b = shakenBytes instanceof Uint8Array ? shakenBytes : new Uint8Array(shakenBytes);
  const aPtr = ex.ws_alloc_in(a.length);
  if (!aPtr) throw new Error('wasmshake.wasm: failed to allocate input buffer');
  new Uint8Array(ex.memory.buffer, aPtr, a.length).set(a);
  const bPtr = ex.ws_alloc_snapshot(b.length);
  if (!bPtr) throw new Error('wasmshake.wasm: failed to allocate second buffer');
  new Uint8Array(ex.memory.buffer, bPtr, b.length).set(b);
  const rc = ex.ws_verify_shake(a.length, b.length, hostTableCalls ? 1 : 0);
  if (rc < 0) throw new Error(`wasmshake.wasm verify-shake could not parse its inputs (code ${rc})`);
  if (rc === 0) return { ok: true };
  const reason = Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_report_ptr(), ex.ws_report_len())).toString('utf8');
  return { ok: false, reason };
}

/**
 * Generate a strict TypeScript declaration file (`.d.ts`) directly from a `.wasm` binary
 * purely in-process via bundled self-hosted `wasmshake.wasm`.
 */
export function generateDtsInProcess(wasmBytes, options = {}) {
  const { moduleName = '', splitManifest = null } = options;
  const ex = getWasmEngine();
  if (typeof ex.ws_dts !== 'function') {
    throw new Error('wasmshake.wasm: ws_dts export not available (rebuild wasmshake.wasm)');
  }
  const inBytes = wasmBytes instanceof Uint8Array ? wasmBytes : new Uint8Array(wasmBytes);
  const inPtr = ex.ws_alloc_in(inBytes.length);
  if (!inPtr) throw new Error('wasmshake.wasm: failed to allocate input buffer');
  new Uint8Array(ex.memory.buffer, inPtr, inBytes.length).set(inBytes);

  const modBuf = moduleName ? Buffer.from(moduleName, 'utf8') : Buffer.alloc(0);
  if (modBuf.length > 0) {
    const modPtr = ex.ws_alloc_exports(modBuf.length);
    if (!modPtr) throw new Error('wasmshake.wasm: failed to allocate moduleName buffer');
    new Uint8Array(ex.memory.buffer, modPtr, modBuf.length).set(modBuf);
  }

  const manStr = splitManifest
    ? (typeof splitManifest === 'string' ? splitManifest : JSON.stringify(splitManifest))
    : '';
  const manBuf = manStr ? Buffer.from(manStr, 'utf8') : Buffer.alloc(0);
  if (manBuf.length > 0) {
    const manPtr = ex.ws_alloc_profile(manBuf.length);
    if (!manPtr) throw new Error('wasmshake.wasm: failed to allocate manifest buffer');
    new Uint8Array(ex.memory.buffer, manPtr, manBuf.length).set(manBuf);
  }

  const rc = ex.ws_dts(inBytes.length, modBuf.length, manBuf.length);
  if (rc !== 0) throw new Error(`wasmshake.wasm dts failed with error code ${rc}`);

  return Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_out_ptr(), ex.ws_out_len())).toString('utf8');
}

/**
 * Linear-memory defragmentation & RAM compaction (`wasmshake defrag`) purely in-process.
 */
export function defragInProcess(wasmBytes, options = {}) {
  const {
    defragRelocs = false,
    shrinkMemoryMin = null,
    stackSize = 0,
    profile = null,
    exportsList = [],
    pruneIndirectBySig = false,
    closedTables = false,
    trimDataZeros = false,
    opt = false,
    stripCustom = false,
  } = options;
  const ex = getWasmEngine();
  if (typeof ex.ws_defrag !== 'function') {
    throw new Error('wasmshake.wasm: ws_defrag export not available (rebuild wasmshake.wasm)');
  }
  const t0 = performance.now();
  const inBytes = wasmBytes instanceof Uint8Array ? wasmBytes : new Uint8Array(wasmBytes);
  const inPtr = ex.ws_alloc_in(inBytes.length);
  if (!inPtr) throw new Error('wasmshake.wasm: failed to allocate input buffer');
  new Uint8Array(ex.memory.buffer, inPtr, inBytes.length).set(inBytes);

  const sortedExps = exportsList && exportsList.length > 0 ? [...new Set(exportsList)].sort().join(',') : '';
  const expBuf = Buffer.from(sortedExps, 'utf8');
  if (expBuf.length > 0) {
    const expPtr = ex.ws_alloc_exports(expBuf.length);
    if (!expPtr) throw new Error('wasmshake.wasm: failed to allocate exports buffer');
    new Uint8Array(ex.memory.buffer, expPtr, expBuf.length).set(expBuf);
  }

  let profLen = 0;
  if (profile) {
    const profStr = typeof profile === 'string' ? profile : JSON.stringify(profile);
    const profBuf = Buffer.from(profStr, 'utf8');
    const profPtr = ex.ws_alloc_profile(profBuf.length);
    if (!profPtr) throw new Error('wasmshake.wasm: failed to allocate profile buffer');
    new Uint8Array(ex.memory.buffer, profPtr, profBuf.length).set(profBuf);
    profLen = profBuf.length;
  }

  let flags = 0;
  if (defragRelocs) flags |= DEFRAG_FLAG_RELOCS;
  if (shrinkMemoryMin === 'auto') flags |= DEFRAG_FLAG_SHRINK_AUTO;
  if (pruneIndirectBySig) flags |= DEFRAG_FLAG_PRUNE_SIG;
  if (closedTables) flags |= DEFRAG_FLAG_CLOSED_TABLES;
  if (trimDataZeros) flags |= DEFRAG_FLAG_TRIM_ZEROS;
  if (opt) flags |= DEFRAG_FLAG_OPT;
  if (stripCustom) flags |= DEFRAG_FLAG_STRIP_CUSTOM;

  const shrinkPages = typeof shrinkMemoryMin === 'number' && shrinkMemoryMin > 0 ? shrinkMemoryMin | 0 : 0;
  const rc = ex.ws_defrag(inBytes.length, expBuf.length, profLen, shrinkPages, stackSize | 0, flags >>> 0);
  if (rc !== 0) throw new Error(`wasmshake.wasm defrag failed with error code ${rc}`);

  const outBytes = Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_out_ptr(), ex.ws_out_len()));
  const report = JSON.parse(Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_report_ptr(), ex.ws_report_len())).toString('utf8'));
  report.elapsedMs = Number((performance.now() - t0).toFixed(2));
  report.engine = 'wasm';
  return { bytes: outBytes, report, engine: 'wasm' };
}

/**
 * Compile a micro-Wasm module into zero-page synchronous pure-JS (`wasmshake to-js`) + strict `.d.ts`.
 */
export function toJsInProcess(wasmBytes, options = {}) {
  const { tightMemory = true } = options;
  const ex = getWasmEngine();
  if (typeof ex.ws_to_js !== 'function') {
    throw new Error('wasmshake.wasm: ws_to_js export not available (rebuild wasmshake.wasm)');
  }
  const t0 = performance.now();
  const inBytes = wasmBytes instanceof Uint8Array ? wasmBytes : new Uint8Array(wasmBytes);
  const inPtr = ex.ws_alloc_in(inBytes.length);
  if (!inPtr) throw new Error('wasmshake.wasm: failed to allocate input buffer');
  new Uint8Array(ex.memory.buffer, inPtr, inBytes.length).set(inBytes);

  const rc = ex.ws_to_js(inBytes.length, tightMemory ? 1 : 0);
  if (rc !== 0) throw new Error(`wasmshake.wasm to-js failed with error code ${rc}`);

  const js = Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_out_ptr(), ex.ws_out_len())).toString('utf8');
  const dts = ex.ws_sec_len() > 0
    ? Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_sec_ptr(), ex.ws_sec_len())).toString('utf8')
    : '';
  const report = JSON.parse(Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_report_ptr(), ex.ws_report_len())).toString('utf8'));
  report.elapsedMs = Number((performance.now() - t0).toFixed(2));
  report.engine = 'wasm';
  return { js, dts, report, engine: 'wasm' };
}

/**
 * Generate a zero-copy typed-array ESM bridge + strict `.d.ts` (`wasmshake bridge`) purely in-process.
 */
export function bridgeInProcess(wasmBytes, options = {}) {
  const { wasmPath = '' } = options;
  const ex = getWasmEngine();
  if (typeof ex.ws_bridge !== 'function') {
    throw new Error('wasmshake.wasm: ws_bridge export not available (rebuild wasmshake.wasm)');
  }
  const t0 = performance.now();
  const inBytes = wasmBytes instanceof Uint8Array ? wasmBytes : new Uint8Array(wasmBytes);
  const inPtr = ex.ws_alloc_in(inBytes.length);
  if (!inPtr) throw new Error('wasmshake.wasm: failed to allocate input buffer');
  new Uint8Array(ex.memory.buffer, inPtr, inBytes.length).set(inBytes);

  const wpBuf = wasmPath ? Buffer.from(wasmPath, 'utf8') : Buffer.alloc(0);
  if (wpBuf.length > 0) {
    const wpPtr = ex.ws_alloc_exports(wpBuf.length);
    if (!wpPtr) throw new Error('wasmshake.wasm: failed to allocate wasmPath buffer');
    new Uint8Array(ex.memory.buffer, wpPtr, wpBuf.length).set(wpBuf);
  }

  const rc = ex.ws_bridge(inBytes.length, wpBuf.length);
  if (rc !== 0) throw new Error(`wasmshake.wasm bridge failed with error code ${rc}`);

  const mjs = Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_out_ptr(), ex.ws_out_len())).toString('utf8');
  const dts = Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_sec_ptr(), ex.ws_sec_len())).toString('utf8');
  const report = JSON.parse(Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_report_ptr(), ex.ws_report_len())).toString('utf8'));
  report.elapsedMs = Number((performance.now() - t0).toFixed(2));
  report.engine = 'wasm';
  return { mjs, dts, report, engine: 'wasm' };
}

/**
 * Lift a hot Wasm numeric/SIMD loop export into a WebGPU WGSL compute shader + strict TS launcher (`wasmshake gpu-lift`).
 */
export function gpuLiftInProcess(wasmBytes, funcName) {
  const ex = getWasmEngine();
  if (typeof ex.ws_gpu_lift !== 'function') {
    throw new Error('wasmshake.wasm: ws_gpu_lift export not available (rebuild wasmshake.wasm)');
  }
  const t0 = performance.now();
  const inBytes = wasmBytes instanceof Uint8Array ? wasmBytes : new Uint8Array(wasmBytes);
  const inPtr = ex.ws_alloc_in(inBytes.length);
  if (!inPtr) throw new Error('wasmshake.wasm: failed to allocate input buffer');
  new Uint8Array(ex.memory.buffer, inPtr, inBytes.length).set(inBytes);

  const fnBuf = Buffer.from(String(funcName), 'utf8');
  const fnPtr = ex.ws_alloc_exports(fnBuf.length);
  if (!fnPtr) throw new Error('wasmshake.wasm: failed to allocate funcName buffer');
  new Uint8Array(ex.memory.buffer, fnPtr, fnBuf.length).set(fnBuf);

  const rc = ex.ws_gpu_lift(inBytes.length, fnBuf.length);
  if (rc !== 0) throw new Error(`wasmshake.wasm gpu-lift failed with error code ${rc}`);

  const wgsl = Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_out_ptr(), ex.ws_out_len())).toString('utf8');
  const ts = Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_sec_ptr(), ex.ws_sec_len())).toString('utf8');
  const report = JSON.parse(Buffer.from(new Uint8Array(ex.memory.buffer, ex.ws_report_ptr(), ex.ws_report_len())).toString('utf8'));
  report.elapsedMs = Number((performance.now() - t0).toFixed(2));
  report.engine = 'wasm';
  return { wgsl, ts, report, engine: 'wasm' };
}

/**
 * Invoke `wasmshake` with content-addressable disk caching (atomic temp + rename)
 * and structured JSON metadce output.
 *
 * Engine resolution:
 *  - `engine: 'wasm'` or `binPath: null`: always runs bundled in-process `wasmshake.wasm`
 *  - `engine: 'native'`: requires native `wasmshake` binary
 *  - `engine: 'auto'` (default): tries native binary fast-path, falls back automatically to `wasmshake.wasm`
 */
export function shakeWasmCached({
  wasmPath,
  exportsList = [],
  binPath = undefined,
  engine = 'auto',
  cacheDir = resolve(process.cwd(), '.wasmshake-cache'),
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
}) {
  const wasmBytes = readFileSync(wasmPath);
  const icfMode = normalizeIcf(icf);
  const resolvedProfile = resolveProfileInput(profile);
  const flags = {
    pruneIndirectBySig,
    closedTables,
    trimDataZeros,
    gcDataRelocs,
    icf: icfMode,
    devirt,
    devirtUnchecked,
    trapStub,
    stripCustom,
    keepImports,
    strictExports,
    profile: resolvedProfile.text ?? undefined,
    gcDataProfile,
    pruneColdBlocks,
    opt,
    superopt,
    inlineImports,
    cfTrampolines,
    reorderFuncs,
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
      engine: report.engine || 'cached',
    };
  }

  const useWasmOnly = engine === 'wasm' || binPath === null;
  const resolvedBin = binPath === undefined ? defaultBinPath() : binPath;

  const tmpWasm = join(cacheDir, `${key}.${process.pid}.tmp.wasm`);
  const tmpMeta = join(cacheDir, `${key}.${process.pid}.tmp.json`);

  let report;
  let outBytes;
  let usedEngine = 'native';

  if (!useWasmOnly) {
    let tmpProfile = null;
    try {
      const args = ['shake', wasmPath, '-o', tmpWasm, '--report-json'];
      if (exportsList && exportsList.length > 0) {
        args.push(`--exports=${[...new Set(exportsList)].sort().join(',')}`);
      }
      if (pruneIndirectBySig) args.push('--prune-indirect-by-sig');
      if (closedTables) args.push('--closed-tables');
      if (trimDataZeros) args.push('--trim-data-zeros');
      if (gcDataRelocs) args.push('--gc-data-relocs');
      if (icfMode === 'safe') args.push('--icf=safe');
      else if (icfMode === 'all') args.push('--icf=all');
      if (devirt) args.push('--devirt');
      if (devirtUnchecked) args.push('--devirt-unchecked');
      if (trapStub) args.push('--trap-stub');
      if (stripCustom) args.push('--strip-custom');
      if (keepImports) args.push('--keep-imports');
      if (strictExports) args.push('--strict-exports');
      if (resolvedProfile.text !== null) {
        let profilePath = resolvedProfile.filePath;
        if (!profilePath) {
          tmpProfile = join(cacheDir, `${key}.${process.pid}.tmp.profile.json`);
          writeFileSync(tmpProfile, resolvedProfile.text, 'utf8');
          profilePath = tmpProfile;
        }
        args.push(`--profile=${profilePath}`);
      }
      if (gcDataProfile) args.push('--gc-data-profile');
      if (pruneColdBlocks) args.push('--prune-cold-blocks');
      if (opt) args.push('--opt');
      if (superopt) args.push('--superopt');
      if (inlineImports) args.push('--inline-imports');
      if (cfTrampolines) {
        args.push(typeof cfTrampolines === 'string' ? `--cf-trampolines=${cfTrampolines}` : '--cf-trampolines');
      }
      if (reorderFuncs) args.push('--reorder-funcs');

      const stdout = execFileSync(resolvedBin, args, { encoding: 'utf8' });
      report = JSON.parse(stdout.trim());
      report.engine = 'native';
      outBytes = readFileSync(tmpWasm);
    } catch (err) {
      if (engine === 'native' || (err && err.code !== 'ENOENT' && err.code !== 'EACCES')) {
        throw err;
      }
      // Native binary not found -> seamlessly fall back to bundled self-hosted wasmshake.wasm!
      usedEngine = 'wasm';
    } finally {
      if (tmpProfile) rmSync(tmpProfile, { force: true });
    }
  } else {
    usedEngine = 'wasm';
  }

  if (usedEngine === 'wasm') {
    const res = shakeWasmInProcess(wasmBytes, {
      exportsList,
      pruneIndirectBySig,
      closedTables,
      trimDataZeros,
      gcDataRelocs,
      icf: icfMode,
      devirt,
      devirtUnchecked,
      trapStub,
      stripCustom,
      keepImports,
      strictExports,
      profile: resolvedProfile.text ?? undefined,
      gcDataProfile,
      pruneColdBlocks,
      opt,
      superopt,
      inlineImports,
      cfTrampolines: Boolean(cfTrampolines),
      reorderFuncs,
    });
    outBytes = res.bytes;
    report = res.report;
    writeFileSync(tmpWasm, outBytes);
  }

  writeFileSync(tmpMeta, JSON.stringify(report));
  renameSync(tmpWasm, cachedWasm);
  renameSync(tmpMeta, cachedMeta);

  return {
    bytes: outBytes,
    report,
    prunedImports: report.prunedImports || [],
    cacheKey: key,
    cacheHit: false,
    engine: usedEngine,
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
export { createCfTrampolineRuntime, patchEmscriptenForWorkers } from './cf-workers.mjs';
