// Ambient declaration for Cloudflare Workers static CompiledWasm imports (`*.wasm`).

declare module '*.wasm' {
  const mod: WebAssembly.Module;
  export default mod;
}
