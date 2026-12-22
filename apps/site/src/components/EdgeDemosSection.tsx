import { ArrowUpRight, Check, Copy, Layers, Sparkles } from "lucide-react";
import { useState } from "react";

const TANSTACK_SNIPPET = `import { Image, prefetchImageBatch } from "@wasmshake/image-tanstack";
// Peer deps: react + @tanstack/react-query ONLY (zero Effect!)

export function GalleryCard({ src }: { src: string }) {
  return (
    <Image
      src={src}
      cdnUrl="https://wasmshake-edge-image-transform.cyb3ristic.workers.dev"
      width={1152}
      height={864}
      layout="fullWidth"
      format="auto"
      placeholder="thumbhash" // SSR-safe zero-dep PNG blur-up
    />
  );
}`;

const EFFECT_UI_SNIPPET = `import { Html } from "effect/ui/html";
import { EdgeImageComponent } from "@wasmshake/image-effect/ui";
// Built on real effect@4.2.1 effect/ui — ZERO React, ZERO TanStack!

export const GalleryCard = Html.component({
  name: "GalleryCard",
  /* ...pure Elm-Architecture Model, UiSchema.TaggedEnum, Command.Service... */
}).make({
  view: (h) =>
    EdgeImageComponent(h, {
      src: "https://raw.githubusercontent.com/.../04-shiba-vending.jpg",
      alt: "Shiba Boba Vending",
      width: 1152,
      height: 864,
      format: "auto",
      placeholder: "thumbhash",
    }),
});`;

export function EdgeDemosSection() {
  const [sdkTab, setSdkTab] = useState<"effect-ui" | "tanstack">("effect-ui");
  const [copied, setCopied] = useState(false);

  const snippet = sdkTab === "effect-ui" ? EFFECT_UI_SNIPPET : TANSTACK_SNIPPET;

  return (
    <section id="edge-demos" className="mx-auto max-w-[1160px] px-5 py-20 sm:px-8">
      <div className="max-w-2xl">
        <div className="font-mono-code inline-flex items-center gap-2 rounded-full border border-emerald-500/30 bg-emerald-500/10 px-3 py-1 text-xs font-semibold text-[var(--matcha)]">
          <Sparkles className="h-3.5 w-3.5" />
          Live on Cloudflare Workers Free Tier
        </div>
        <h2 className="mt-4 text-3xl font-black tracking-tight text-[var(--ink)] sm:text-5xl">
          5 codecs + 4.7 KiB Odin DCT JPEG.{" "}
          <span className="font-editorial italic font-normal text-[var(--matcha)]">Zero Docker.</span>
        </h2>
        <p className="mt-3 text-base leading-relaxed text-[var(--ink-2)]">
          Our edge image transformer packs Photon, MozJPEG, SIMD128 WebP, Apple HEIC (libheif),
          AVIF, and a <strong className="text-[var(--ink)]">4.7 KiB pure-Odin SIMD128 DCT JPEG</strong>{" "}
          shrink-on-load decoder into <strong className="text-[var(--ink)]">770.8 KiB gz</strong> —
          processing 12 MP photos + ThumbHash in{" "}
          <strong className="text-[var(--ink)]">43.3 ms</strong> and serving 12-image Cloudflare CDN
          batches in <strong className="text-[var(--ink)]">110 ms</strong>.
        </p>
      </div>

      {/* Live Deployed Showcase Cards */}
      <div className="mt-8 grid grid-cols-1 gap-5 md:grid-cols-2">
        {/* Effect UI Standalone Demo Card */}
        <a
          href="https://wasmshake-effect-ui-demo.cyb3ristic.workers.dev"
          target="_blank"
          rel="noreferrer"
          className="craft-card group block overflow-hidden rounded-2xl p-6"
        >
          <div className="flex items-center justify-between gap-2">
            <span className="font-mono-code rounded-full bg-[var(--taro-soft)] px-3 py-1 text-xs font-bold text-[var(--taro)]">
              effect@4.2.1 · ZERO REACT
            </span>
            <span className="inline-flex items-center gap-1 text-xs font-semibold text-[var(--ink-2)] transition group-hover:text-[var(--taro)]">
              Open Live Demo <ArrowUpRight className="h-4 w-4" />
            </span>
          </div>
          <h3 className="mt-4 text-2xl font-extrabold text-[var(--ink)]">
            Effect UI Elm-Architecture Showcase
          </h3>
          <p className="mt-2 text-sm leading-relaxed text-[var(--ink-2)]">
            Built 100% on <code className="font-mono-code text-xs">effect/ui</code>,{" "}
            <code className="font-mono-code text-xs">effect/ui/html</code>, and{" "}
            <code className="font-mono-code text-xs">effect/ui/kit</code> with{" "}
            <code className="font-mono-code text-xs">@wasmshake/image-effect/ui</code>. Watch live{" "}
            <code className="font-mono-code text-xs">UiSchema.TaggedEnum</code> messages and{" "}
            <code className="font-mono-code text-xs">Command.Service</code> Cloudflare CDN batch
            probes execute in real time.
          </p>
          <div className="mt-4 flex flex-wrap gap-2 font-mono-code text-[11px] text-[var(--ink-3)]">
            <span className="rounded-md border border-[var(--line)] px-2 py-0.5">0 KB React</span>
            <span className="rounded-md border border-[var(--line)] px-2 py-0.5">12/12 CF-CDN HIT</span>
            <span className="rounded-md border border-[var(--line)] px-2 py-0.5">Live TEA Timeline</span>
          </div>
        </a>

        {/* TanStack Start Masonry Demo Card */}
        <a
          href="https://wasmshake-masonry-demo.cyb3ristic.workers.dev"
          target="_blank"
          rel="noreferrer"
          className="craft-card group block overflow-hidden rounded-2xl p-6"
        >
          <div className="flex items-center justify-between gap-2">
            <span className="font-mono-code rounded-full bg-[var(--butter-soft)] px-3 py-1 text-xs font-bold text-[var(--butter)]">
              TANSTACK START + QUERY
            </span>
            <span className="inline-flex items-center gap-1 text-xs font-semibold text-[var(--ink-2)] transition group-hover:text-[var(--butter)]">
              Open Live Demo <ArrowUpRight className="h-4 w-4" />
            </span>
          </div>
          <h3 className="mt-4 text-2xl font-extrabold text-[var(--ink)]">
            Boba Taro Masonry Grid (TanStack ↔ Effect)
          </h3>
          <p className="mt-2 text-sm leading-relaxed text-[var(--ink-2)]">
            Full SSR TanStack Start demo comparing strictly isolated{" "}
            <code className="font-mono-code text-xs">@wasmshake/image-tanstack</code> and{" "}
            <code className="font-mono-code text-xs">@wasmshake/image-effect</code> side-by-side
            with instant zero-dep ThumbHash blur-up and live Cloudflare CDN probes.
          </p>
          <div className="mt-4 flex flex-wrap gap-2 font-mono-code text-[11px] text-[var(--ink-3)]">
            <span className="rounded-md border border-[var(--line)] px-2 py-0.5">Zero Cross-Deps</span>
            <span className="rounded-md border border-[var(--line)] px-2 py-0.5">Unpic-Style srcSet</span>
            <span className="rounded-md border border-[var(--line)] px-2 py-0.5">Stored-DEFLATE PNG TH</span>
          </div>
        </a>
      </div>

      {/* SDK Code Switcher */}
      <div className="craft-card mt-6 overflow-hidden rounded-2xl">
        <div className="flex flex-wrap items-center justify-between gap-3 border-b border-[var(--line)] bg-[var(--surface-2)]/50 px-4 py-2.5">
          <div className="flex items-center gap-2">
            <Layers className="h-4 w-4 text-[var(--taro)]" />
            <button
              type="button"
              onClick={() => setSdkTab("effect-ui")}
              className={`font-mono-code cursor-pointer rounded-lg px-3 py-1 text-xs font-semibold ${
                sdkTab === "effect-ui"
                  ? "bg-[var(--taro)] text-[#101018]"
                  : "text-[var(--ink-2)] hover:text-[var(--ink)]"
              }`}
            >
              @wasmshake/image-effect/ui
            </button>
            <button
              type="button"
              onClick={() => setSdkTab("tanstack")}
              className={`font-mono-code cursor-pointer rounded-lg px-3 py-1 text-xs font-semibold ${
                sdkTab === "tanstack"
                  ? "bg-[var(--butter)] text-[#101018]"
                  : "text-[var(--ink-2)] hover:text-[var(--ink)]"
              }`}
            >
              @wasmshake/image-tanstack
            </button>
          </div>

          <button
            type="button"
            onClick={() => {
              navigator.clipboard?.writeText(snippet);
              setCopied(true);
              setTimeout(() => setCopied(false), 1500);
            }}
            className="inline-flex cursor-pointer items-center gap-1.5 rounded-lg border border-[var(--line)] px-2.5 py-1 text-xs font-medium text-[var(--ink-2)] hover:text-[var(--ink)]"
          >
            {copied ? <Check className="h-3.5 w-3.5 text-emerald-400" /> : <Copy className="h-3.5 w-3.5" />}
            <span>{copied ? "Copied" : "Copy"}</span>
          </button>
        </div>

        <pre className="font-mono-code overflow-x-auto bg-[#0c0e17] p-5 text-[12.5px] leading-relaxed text-[#e6e3f5]">
          <code>{snippet}</code>
        </pre>
      </div>
    </section>
  );
}
