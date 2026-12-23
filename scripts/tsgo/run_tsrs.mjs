// Run tsrs.wasm (@tsrs/wasm, the Rust port of TypeScript 7) once in this process, using the
// package's own host, and optionally dump the wasmshake coverage trace of an instrumented build.
//   node --stack-size=6000 run_tsrs.mjs <wasm> <trace.json|-> <cwd> [tsc args...]
// Exit code: tsc's own status, 99 if the wasm hit `unreachable`, 98 on a stack overflow, or 5 for
// any other crash, matching run.cjs.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const { run } = await import(path.join(ROOT, 'corpus/tsrs/package/node-run.js'));
const { extractTraceFromInstance } = await import(path.join(ROOT, 'packages/wasmshake-plugin/split-runtime.mjs'));
const [wasmPath, traceOut, cwd, ...args] = process.argv.slice(2);

// The host creates the instance internally; keep a handle so the trace can be read afterwards.
let instance = null;
const OrigInstance = WebAssembly.Instance;
WebAssembly.Instance = new Proxy(OrigInstance, {
  construct(target, argv) { instance = Reflect.construct(target, argv); return instance; },
});

const module = new WebAssembly.Module(fs.readFileSync(wasmPath));
const r = run(module, { args, cwd });
process.stdout.write(r.stdout);
process.stderr.write(r.stderr);
if (traceOut !== '-' && instance) fs.writeFileSync(traceOut, JSON.stringify(extractTraceFromInstance(instance)));
let code = r.exitCode;
if (code === 5 && /trapped \(RuntimeError: unreachable/.test(r.stderr)) code = 99;
else if (code === 5 && /call stack/i.test(r.stderr)) code = 98;
process.exit(code);
