import * as Alchemy from "alchemy";
import * as Cloudflare from "@alchemy.run/cloudflare";
import * as Effect from "effect/Effect";

export const EdgeImageWorker = Cloudflare.Worker("EdgeImageWorker", {
  name: "wasmshake-edge-image-transform",
  main: "./dist/worker.mjs",
  bundle: false,
  rules: [{ type: "CompiledWasm", globs: ["**/*.wasm"] }],
  workersDev: true,
  compatibility: { date: "2026-01-01", flags: [] },
  env: {
    ALLOWED_REMOTE_DOMAINS:
      "images.unsplash.com,upload.wikimedia.org,raw.githubusercontent.com,picsum.photos,fastly.picsum.photos,cdn.example.com,wasmshake-masonry-demo.cyb3ristic.workers.dev,wasmshake.sudokw.com,wasmshake-site.cyb3ristic.workers.dev",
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
