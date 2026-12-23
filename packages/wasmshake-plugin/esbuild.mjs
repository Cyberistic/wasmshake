// esbuild plugin for post-AST-tree-shaking WebAssembly tree-shaking.
// Runs in `onEnd` AFTER esbuild's tree-shaker emits the final bundled JS!

import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import {
  extractWasmExportsFromAst,
  generateDtsInProcess,
  getWasmModuleExports,
  shakeWasmCached,
  stripDeadWasmImportStubs,
} from './index.mjs';

/**
 * esbuild plugin.
 *
 * @param {import('./index.d.ts').WasmshakeEsbuildOptions} options
 */
export function wasmshakeEsbuildPlugin(options) {
  const {
    wasmPath,
    outWasmPath = null,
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

  return {
    name: 'wasmshake-esbuild',
    setup(build) {
      // Ensure metafile is enabled so we know exact output JS files.
      build.initialOptions.metafile = true;

      build.onEnd((result) => {
        if (result.errors && result.errors.length > 0) return;
        if (!wasmPath) return;

        const origWasmBytes = readFileSync(wasmPath);
        const knownExports = new Set(getWasmModuleExports(origWasmBytes));
        const collected = new Set(implicitExports.filter((e) => knownExports.has(e)));
        let failedOpen = false;
        let failReason = null;
        let facadesAnalyzed = 0;

        const jsOutputs = [];
        if (result.outputFiles && result.outputFiles.length > 0) {
          for (const f of result.outputFiles) {
            if (/\.[cm]?js$/.test(f.path)) {
              jsOutputs.push({ path: f.path, code: f.text, inMemory: f });
            }
          }
        } else if (result.metafile && result.metafile.outputs) {
          for (const outPath of Object.keys(result.metafile.outputs)) {
            if (/\.[cm]?js$/.test(outPath)) {
              const abs = resolve(outPath);
              jsOutputs.push({ path: abs, code: readFileSync(abs, 'utf8'), inMemory: null });
            }
          }
        }

        for (const out of jsOutputs) {
          const res = extractWasmExportsFromAst(out.code, { knownExports });
          facadesAnalyzed += res.facadesAnalyzed;
          if (res.failedOpen) {
            failedOpen = true;
            failReason = `${out.path}: ${res.reason}`;
            break;
          }
          for (const e of res.exports) collected.add(e);
        }

        const exportsList = failedOpen ? [] : [...collected].sort();
        const shakeRes = shakeWasmCached({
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
        if (stripDeadImportStubs && shakeRes.prunedImports.length > 0) {
          for (const out of jsOutputs) {
            const s = stripDeadWasmImportStubs(out.code, shakeRes.prunedImports);
            if (s.strippedCount > 0) {
              strippedStubs += s.strippedCount;
              if (out.inMemory) {
                out.inMemory.contents = Buffer.from(s.code, 'utf8');
              } else {
                writeFileSync(out.path, s.code, 'utf8');
              }
            }
          }
        }

        let targetWasm = outWasmPath;
        if (!targetWasm) {
          const baseDir = build.initialOptions.outdir
            ? resolve(build.initialOptions.outdir)
            : build.initialOptions.outfile
              ? dirname(resolve(build.initialOptions.outfile))
              : process.cwd();
          targetWasm = join(baseDir, assetName);
        }
        mkdirSync(dirname(targetWasm), { recursive: true });
        writeFileSync(targetWasm, shakeRes.bytes);

        if (emitDts) {
          const dtsOutput = generateDtsInProcess(shakeRes.bytes);
          const dtsPath = typeof emitDts === 'string' ? emitDts : `${targetWasm}.d.ts`;
          mkdirSync(dirname(dtsPath), { recursive: true });
          writeFileSync(dtsPath, dtsOutput, 'utf8');
        }

        if (typeof onReport === 'function') {
          onReport({
            bundler: 'esbuild',
            assetName: targetWasm,
            failedOpen,
            failReason,
            facadesAnalyzed,
            extractedExports: exportsList,
            strippedImportStubs: strippedStubs,
            dtsEmitted: Boolean(emitDts),
            ...shakeRes,
          });
        }
      });
    },
  };
}

export default wasmshakeEsbuildPlugin;
