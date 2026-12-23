import { renderToString } from "react-dom/server";
import { App, FAQ } from "./App";

export const render = () => renderToString(<App />);

export const jsonLd = () =>
  JSON.stringify([
    {
      "@context": "https://schema.org",
      "@type": "SoftwareApplication",
      name: "wasmshake",
      description: "Tree-shake any WebAssembly binary: no source code, no recompiling, same outputs.",
      applicationCategory: "DeveloperApplication",
      operatingSystem: "macOS, Linux, Windows",
      offers: { "@type": "Offer", price: "0", priceCurrency: "USD" },
      license: "https://opensource.org/licenses/MIT",
      url: "https://wasmshake.sudokw.com/",
      downloadUrl: "https://www.npmjs.com/package/wasmshake",
      sameAs: ["https://github.com/sudo-kw/wasmshake"],
      author: { "@type": "Organization", name: "sudo_kw", url: "https://www.sudokw.com" },
    },
    {
      "@context": "https://schema.org",
      "@type": "FAQPage",
      mainEntity: FAQ.map((f) => ({ "@type": "Question", name: f.q, acceptedAnswer: { "@type": "Answer", text: f.a } })),
    },
  ]).replace(/</g, "\\u003c");
