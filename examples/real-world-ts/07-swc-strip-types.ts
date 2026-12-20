// 07. @swc/wasm-web — call ONLY TypeScript `transformSync()` out of 17,611 Rust funcs & 1.82 MB .data!
//   18.59 MB -> 2.97 MB (v0.3 PGO) -> ~775 KB (-95.7%, v0.4 Extreme!)
import type { SwcModule } from './env.d.ts';

export function stripTypesBatch(
  swc: SwcModule,
  wasmBytes: BufferSource,
  sources: readonly string[],
): string[] {
  swc.initSync({ module: new WebAssembly.Module(wasmBytes) });
  const opts = {
    jsc: { parser: { syntax: 'typescript' as const }, target: 'es2022' as const },
  };
  return sources.map((code) => swc.transformSync(code, opts).code);
}
