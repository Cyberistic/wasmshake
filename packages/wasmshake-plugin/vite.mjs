// Rollup / Vite / Rolldown plugin for post-AST-tree-shaking WebAssembly tree-shaking.
// Runs in `generateBundle` AFTER the bundler's own AST tree-shaker has removed dead JS/TS code!

import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import {
  extractWasmExportsFromAst,
  generateDtsInProcess,
  getWasmModuleExports,
  shakeWasmCached,
  stripDeadWasmImportStubs,
} from './index.mjs';

/**
 * Rollup / Vite / Rolldown plugin.
 *
 * @param {import('./index.d.ts').WasmshakePluginOptions} options
 */
export function wasmshakeVitePlugin(options) {
  const {
    wasmPath,
    assetName = 'module.wasm',
    binPath,
    engine = 'auto',
    cacheDir,
    implicitExports = ['memory'],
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
    stripDeadImportStubs = false,
    emitDts = false,
    onReport = null,
  } = options;

  let isServe = false;

  return {
    name: 'wasmshake-plugin',
    configResolved(config) {
      isServe = config.command === 'serve';
    },
    generateBundle(_outputOptions, bundle) {
      if (isServe || !wasmPath) return;

      const origWasmBytes = readFileSync(wasmPath);
      const knownExports = new Set(getWasmModuleExports(origWasmBytes));

      // Analyze ALL surviving JS chunks AFTER Rollup/Vite/Rolldown AST tree-shaking!
      const parseFn = typeof this.parse === 'function' ? (src) => this.parse(src) : null;
      const collected = new Set(implicitExports.filter((e) => knownExports.has(e)));
      let failedOpen = false;
      let failReason = null;
      let facadesAnalyzed = 0;

      for (const item of Object.values(bundle)) {
        if (item.type !== 'chunk') continue;
        const res = extractWasmExportsFromAst(item.code, { parse: parseFn, knownExports });
        facadesAnalyzed += res.facadesAnalyzed;
        if (res.failedOpen) {
          failedOpen = true;
          failReason = `${item.fileName}: ${res.reason}`;
          break;
        }
        for (const e of res.exports) collected.add(e);
      }

      const exportsList = failedOpen ? [] : [...collected].sort();
      const result = shakeWasmCached({
        wasmPath,
        exportsList,
        binPath,
        engine,
        cacheDir,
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
        cfTrampolines,
        reorderFuncs,
      });

      let strippedStubs = 0;
      if (stripDeadImportStubs && result.prunedImports.length > 0) {
        for (const item of Object.values(bundle)) {
          if (item.type !== 'chunk') continue;
          const s = stripDeadWasmImportStubs(item.code, result.prunedImports, parseFn);
          item.code = s.code;
          strippedStubs += s.strippedCount;
        }
      }

      this.emitFile({
        type: 'asset',
        fileName: assetName,
        source: result.bytes,
      });

      let dtsOutput = null;
      if (emitDts) {
        dtsOutput = generateDtsInProcess(result.bytes);
        if (typeof emitDts === 'string') {
          mkdirSync(dirname(emitDts), { recursive: true });
          writeFileSync(emitDts, dtsOutput, 'utf8');
        } else {
          this.emitFile({
            type: 'asset',
            fileName: `${assetName}.d.ts`,
            source: dtsOutput,
          });
        }
      }

      if (typeof onReport === 'function') {
        onReport({
          bundler: 'rollup',
          assetName,
          failedOpen,
          failReason,
          facadesAnalyzed,
          extractedExports: exportsList,
          strippedImportStubs: strippedStubs,
          dtsEmitted: Boolean(emitDts),
          ...result,
        });
      }
    },
  };
}

export default wasmshakeVitePlugin;
