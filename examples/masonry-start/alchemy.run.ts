import * as Alchemy from "alchemy";
import * as Cloudflare from "@alchemy.run/cloudflare";
import * as Effect from "effect/Effect";

export class MasonryDemo extends Cloudflare.Website.Vite<MasonryDemo>()("MasonryDemo", {
  name: "wasmshake-masonry-demo",
  rootDir: ".",
  workersDev: true,
}) {}

export default Alchemy.Stack(
  "wasmshake-masonry-demo",
  {
    providers: Cloudflare.providers(),
    state: Cloudflare.state(),
  },
  Effect.gen(function* () {
    const site = yield* MasonryDemo;
    return { url: site.url };
  }),
);
