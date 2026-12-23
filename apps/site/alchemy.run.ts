import * as Alchemy from "alchemy";
import * as Cloudflare from "@alchemy.run/cloudflare";
import * as Effect from "effect/Effect";

const SITE_DOMAIN = "wasmshake.sudokw.com";

const siteAssetHeaders = [
  "/assets/*",
  "  Cache-Control: public, max-age=31536000, immutable",
  "/fonts/*",
  "  Cache-Control: public, max-age=31536000, immutable",
  "/media/*",
  "  Cache-Control: public, max-age=31536000, immutable",
  "",
].join("\n");

export class WasmShakeSite extends Cloudflare.Website.Vite<WasmShakeSite>()("WasmShakeSite", {
  name: "wasmshake-site",
  rootDir: ".",
  domain: SITE_DOMAIN,
  workersDev: { enabled: false, previewsEnabled: false },
  assets: { htmlHandling: "drop-trailing-slash", headers: siteAssetHeaders },
}) {}

export default Alchemy.Stack(
  "wasmshake-site",
  {
    providers: Cloudflare.providers(),
    state: Cloudflare.state(),
  },
  Effect.gen(function* () {
    const site = yield* WasmShakeSite;
    return { url: site.url };
  }),
);
