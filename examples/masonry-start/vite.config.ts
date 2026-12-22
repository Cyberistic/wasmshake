import { tanstackStart } from "@tanstack/react-start/plugin/vite";
import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { defineConfig } from "vite";

const root = path.dirname(fileURLToPath(import.meta.url));

export default defineConfig({
  plugins: [
    tailwindcss(),
    tanstackStart(),
    react(),
  ],
  resolve: {
    preserveSymlinks: true,
    dedupe: ["react", "react-dom", "effect", "@tanstack/react-query"],
    alias: [
      {
        find: "@wasmshake/image-transform-tanstack",
        replacement: path.resolve(root, "../../packages/image-tanstack/src/index.ts"),
      },
      {
        find: "@wasmshake/image-transform-effect/react",
        replacement: path.resolve(root, "../../packages/image-effect/src/react.tsx"),
      },
      {
        find: "@wasmshake/image-transform-effect",
        replacement: path.resolve(root, "../../packages/image-effect/src/index.ts"),
      },
      {
        find: /^effect$/,
        replacement: path.resolve(root, "node_modules/effect/dist/index.js"),
      },
      {
        find: /^@tanstack\/react-query$/,
        replacement: path.resolve(root, "node_modules/@tanstack/react-query/build/modern/index.js"),
      },
    ],
  },
  server: {
    port: 4180,
  },
});
