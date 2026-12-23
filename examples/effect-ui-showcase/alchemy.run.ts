import * as Alchemy from "alchemy";
import * as Cloudflare from "@alchemy.run/cloudflare";
import * as Effect from "effect/Effect";

export class EffectUiDemo extends Cloudflare.Website.Vite<EffectUiDemo>()("EffectUiDemo", {
  name: "wasmshake-effect-ui-demo",
  rootDir: ".",
  domain: "wasmshake-effect.sudokw.com",
  workersDev: { enabled: false, previewsEnabled: false },
}) {}

export default Alchemy.Stack(
  "wasmshake-effect-ui-demo",
  {
    providers: Cloudflare.providers(),
    state: Cloudflare.state(),
  },
  Effect.gen(function* () {
    const site = yield* EffectUiDemo;
    return { url: site.url };
  }),
);
