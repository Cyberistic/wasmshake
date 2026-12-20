# `wasmshake-plugin`

Post-AST-tree-shaking WebAssembly tree-shaker plugin for **Vite**, **Rollup**, **Rolldown**, and **esbuild**.

Runs **after** your JS/TS bundler has eliminated dead JavaScript/TypeScript code, walks the surviving AST with zero regexes and zero hardcoded wrapper maps, extracts the exact Wasm exports actually reachable from your app, invokes the native `wasmshake` binary (with SHA-256 content-addressable disk caching), and optionally strips dead JS import stubs (`stripDeadImportStubs: true`).

## Prerequisites

Install the `wasmshake` CLI binary on your `PATH` (or pass `binPath: '/path/to/wasmshake'`):

```bash
# Build from source (requires Odin)
git clone https://github.com/Cyberistic/wasmshake.git
cd wasmshake && make build
```

Then install the plugin:

```bash
npm install -D wasmshake-plugin
```

## Quickstart

### Vite

```ts
// vite.config.ts
import { defineConfig } from 'vite';
import { wasmshakeVitePlugin } from 'wasmshake-plugin/vite';

export default defineConfig({
  plugins: [
    wasmshakeVitePlugin({
      wasmPath: './src/assets/module.wasm',
      assetName: 'module.wasm',
      pruneIndirectBySig: true,
      trimDataZeros: true,
      stripCustom: true,
      stripDeadImportStubs: true,
    }),
  ],
});
```

### Rollup / Rolldown

```js
// rollup.config.mjs (or rolldown.config.mjs)
import { wasmshakeVitePlugin } from 'wasmshake-plugin/vite';

export default {
  input: 'src/index.js',
  output: { dir: 'dist', format: 'esm' },
  plugins: [
    wasmshakeVitePlugin({
      wasmPath: './src/module.wasm',
      assetName: 'module.wasm',
      pruneIndirectBySig: true,
      trimDataZeros: true,
      stripCustom: true,
    }),
  ],
};
```

### esbuild

```js
// build.mjs
import * as esbuild from 'esbuild';
import { wasmshakeEsbuildPlugin } from 'wasmshake-plugin/esbuild';

await esbuild.build({
  entryPoints: ['src/index.ts'],
  bundle: true,
  format: 'esm',
  outdir: 'dist',
  plugins: [
    wasmshakeEsbuildPlugin({
      wasmPath: './src/module.wasm',
      assetName: 'module.wasm',
      pruneIndirectBySig: true,
      trimDataZeros: true,
      stripCustom: true,
      stripDeadImportStubs: true,
    }),
  ],
});
```

## Library Author Guide: Reclaiming Dead `.rodata` / `.data` with `--emit-relocs`

Standard stripped `.wasm` binaries merge all `.rodata`/`.data` symbols into opaque active data segments, so tree-shakers can strip dead code and zero runs (`trimDataZeros: true`) but cannot identify dead non-zero constants (lookup tables, grammar tables, RTTI).

If you publish a `.wasm` library and want downstream consumers to tree-shake dead static data too:

1. **Expose independent operations as separate Wasm exports** (avoid a single runtime string-dispatch registry that retains all subsystems).
2. **Link with `wasm-ld --emit-relocs`** so `linking`, `reloc.CODE`, and `reloc.DATA` sections preserve exact `DATA` symbol boundaries:
   - **Odin**: `odin build . -target:js_wasm32 -o:size -extra-linker-flags:"--emit-relocs --gc-sections"`
   - **C / Clang**: `clang --target=wasm32 -Os -Wl,--emit-relocs,--gc-sections,--no-entry ...`
   - **Rust**: `RUSTFLAGS="-C link-arg=--emit-relocs" cargo build --target wasm32-unknown-unknown --release`
3. **Enable `gcDataRelocs: true`** in the plugin options (or `--gc-data-relocs` in the CLI). `wasmshake` traces transitive `DATA` symbol reachability from live functions, zeros dead symbols in place (zero address shifts), splits them out via `--trim-data-zeros`, and strips the custom relocation sections from the final production `.wasm`.

## Options

| Option | Default | Description |
|---|---|---|
| `wasmPath` | *(required)* | Path to input `.wasm` binary |
| `assetName` | `'module.wasm'` | Emitted `.wasm` filename in output directory |
| `outWasmPath` | `null` | *(esbuild only)* Explicit output path for shaken `.wasm` |
| `binPath` | local `./wasmshake` or `'wasmshake'` on `PATH` | Path to `wasmshake` binary |
| `cacheDir` | `'.wasmshake-cache'` | SHA-256 content-addressable cache directory |
| `implicitExports` | `['memory']` | Exports always kept if present in the binary |
| `pruneIndirectBySig` | `true` | Signature-filtered `call_indirect` pruning on closed tables |
| `closedTables` | `false` | Treat imported/exported tables as closed |
| `trimDataZeros` | `true` | Losslessly strip/split zero runs (`>= 16 B`) in active data |
| `gcDataRelocs` | `false` | GC unreachable `.rodata`/`.data` via `--emit-relocs` metadata |
| `devirt` | `false` | Guarded, trap-preserving single-target `call_indirect` devirtualization |
| `devirtUnchecked` | `false` | Unchecked single-target `call_indirect` devirtualization |
| `trapStub` | `false` | Shared `unreachable` stub instead of sparse active `elem` splitting |
| `stripCustom` | `true` | Strip custom sections (`name`, `producers`, relocs, debug) |
| `keepImports` | `false` | Keep unused function/tag imports |
| `stripDeadImportStubs` | `false` | Strip pruned Wasm import stubs from emitted JS via AST |
| `onReport` | `null` | Callback receiving `PluginReportEvent` metrics |

## License

MIT
