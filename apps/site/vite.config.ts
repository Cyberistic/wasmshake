import tailwindcss from "@tailwindcss/vite";
import react from "@vitejs/plugin-react";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { createServer, defineConfig, type Plugin } from "vite";

const root = path.dirname(fileURLToPath(import.meta.url));

// Render the page to static HTML after every build, so content (and the LCP image) is in the first response.
const prerender = (): Plugin => ({
  name: "prerender",
  apply: "build",
  async closeBundle() {
    const server = await createServer({ root, server: { middlewareMode: true }, appType: "custom", logLevel: "error" });
    try {
      const mod = (await server.ssrLoadModule("/src/entry-server.tsx")) as { render: () => string; jsonLd: () => string };
      const file = path.resolve(root, "dist/index.html");
      const html = readFileSync(file, "utf8")
        .replace('<div id="root"></div>', `<div id="root">${mod.render()}</div>`)
        .replace("</head>", `    <script type="application/ld+json">${mod.jsonLd()}</script>\n  </head>`);
      writeFileSync(file, html);
    } finally {
      await server.close();
    }
  },
});

export default defineConfig({
  plugins: [tailwindcss(), react(), prerender()],
  server: {
    port: 4182,
    fs: {
      allow: [root, path.resolve(root, "../../benchmarks")],
      deny: [".env", ".env.*", "*.{crt,pem}", ".git", "**/.git/**"],
    },
  },
});
