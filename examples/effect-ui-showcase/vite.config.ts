import path from "node:path";
import { fileURLToPath } from "node:url";
import { defineConfig } from "vite";

const root = path.dirname(fileURLToPath(import.meta.url));

export default defineConfig({
  resolve: {
    dedupe: ["effect"],
    alias: [
      {
        find: "@wasmshake/image-transform-effect/ui",
        replacement: path.resolve(root, "../../packages/image-effect/src/effect-ui.ts"),
      },
      {
        find: "@wasmshake/image-transform-effect/thumbhash",
        replacement: path.resolve(root, "../../packages/image-effect/src/thumbhash.ts"),
      },
      {
        find: "@wasmshake/image-transform-effect",
        replacement: path.resolve(root, "../../packages/image-effect/src/index.ts"),
      },
    ],
  },
  server: {
    port: 4181,
  },
  build: {
    target: "es2022",
  },
});
