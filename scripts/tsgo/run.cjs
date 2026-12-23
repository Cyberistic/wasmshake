// Run a Go js/wasm build of tsgo once, in this process, and optionally dump the wasmshake
// coverage trace of an instrumented build afterwards.
//   node run.cjs <goroot> <wasm> <trace.json|-> <cwd> [tsgo args...]
// Exit code: tsgo's own exit code, 99 if the wasm trapped (stderr starts with WASM_TRAP), or 98 on a
// JS stack overflow (deeply nested input).
"use strict";
const fs = require("fs");
const path = require("path");
const [goroot, wasmPath, traceOut, cwd, ...args] = process.argv.slice(2);

globalThis.require = require;
globalThis.fs = fs;
globalThis.path = path;
require(path.join(goroot, "lib/wasm/wasm_exec.js"));

// Go's js/wasm resumes goroutines from event callbacks, so a trap is often thrown outside
// go.run(): catch it here too.
process.on("uncaughtException", (e) => {
  if (e instanceof RangeError && /call stack/.test(e.message)) {
    process.stderr.write("STACK_OVERFLOW\n");
    process.exit(98); // a property of the input (deep recursion), not of the build
  }
  if (e instanceof WebAssembly.RuntimeError) {
    process.stderr.write(`WASM_TRAP ${e.message}\n${process.env.TRAP_STACK ? e.stack + "\n" : ""}`);
    process.exit(99);
  }
  throw e;
});

(async () => {
  const go = new Go();
  go.argv = ["tsgo", ...args];
  // Minimal env: Go's js/wasm caps argv+env at a few KB, and GOMAXPROCS>1 aborts (no threads).
  go.env = { TMPDIR: require("os").tmpdir(), HOME: process.env.HOME || "/" };
  let code = 0;
  go.exit = (c) => { code = c; };
  process.chdir(cwd);
  const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasmPath), go.importObject);
  try {
    await go.run(instance);
  } catch (e) {
    if (e instanceof WebAssembly.RuntimeError) {
      process.stderr.write(`WASM_TRAP ${e.message}\n${process.env.TRAP_STACK ? e.stack + "\n" : ""}`);
      process.exit(99);
    }
    throw e;
  }
  if (traceOut !== "-") {
    const { extractTraceFromInstance } = await import(path.join(__dirname, "../../packages/wasmshake-plugin/split-runtime.mjs"));
    fs.writeFileSync(traceOut, JSON.stringify(extractTraceFromInstance(instance)));
  }
  process.exit(code);
})();
