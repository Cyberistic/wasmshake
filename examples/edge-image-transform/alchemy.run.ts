import * as Alchemy from "alchemy";
import * as Cloudflare from "@alchemy.run/cloudflare";
import * as Effect from "effect/Effect";

export const EdgeImageWorker = Cloudflare.Worker("EdgeImageWorker", {
  name: "wasmshake-edge-image-transform",
  main: "./dist/worker.mjs",
  bundle: false,
  rules: [{ type: "CompiledWasm", globs: ["**/*.wasm"] }],
  domain: "wasmshake-img.sudokw.com",
  workersDev: { enabled: false, previewsEnabled: false },
  compatibility: { date: "2026-01-01", flags: [] },
  // Workers Logs keep the worker's `wasmshake.cold_trap` lines, which `npm run heal` turns into
  // profile additions (the self-healing loop).
  observability: { enabled: true },
  env: {
    ALLOWED_REMOTE_DOMAINS:
      "images.unsplash.com,upload.wikimedia.org,raw.githubusercontent.com,picsum.photos,fastly.picsum.photos,cdn.example.com,wasmshake-tanstack.sudokw.com,wasmshake-effect.sudokw.com,wasmshake.sudokw.com",
  },
});

export default Alchemy.Stack(
  "wasmshake-edge-image-transform",
  {
    providers: Cloudflare.providers(),
    state: Cloudflare.state(),
  },
  Effect.gen(function* () {
    const worker = yield* EdgeImageWorker;
    return { url: worker.url };
  }),
);
