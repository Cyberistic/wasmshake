import { useEffect, useMemo, useState } from "react";
import { ALL_BENCHMARKS, type BenchmarkCategory, type BenchmarkRow } from "./data/benchmarks";
import { thumbHashToDataURL } from "./lib/thumbhash";

const GITHUB = "https://github.com/Cyberistic/wasmshake";
const EDGE = "https://wasmshake-edge-image-transform.cyb3ristic.workers.dev";
const GALLERY = "https://raw.githubusercontent.com/Cyberistic/wasmshake/main/examples/masonry-start/public/gallery";
const DEMOS = [
  { name: "React", note: "Works on TanStack Start (& Query).", href: "https://wasmshake-masonry-demo.cyb3ristic.workers.dev", bg: "var(--yellow)" },
  { name: "Effect UI", note: "Zero React. Native Effect components.", href: "https://wasmshake-effect-ui-demo.cyb3ristic.workers.dev", bg: "var(--taro)" },
  { name: "Anywhere else", note: "It's a URL. Vue, Svelte, plain <img>.", href: `${EDGE}/healthz`, bg: "var(--mint)" },
];

const fmtKb = (kb: number) => (kb >= 1024 ? `${(kb / 1024).toFixed(1)} MB` : `${Math.round(kb)} KB`);
const fmtUsd = (n: number) => `$${n.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;

export function App() {
  return (
    <div className="dots min-h-screen">
      <Nav />
      <Hero />
      <Films />
      <Results />
      <Images />
      <Extras />
      <Footer />
    </div>
  );
}

function Nav() {
  return (
    <nav className="mx-auto flex max-w-[1180px] items-center justify-between px-5 py-5">
      <a href="#" className="flex items-center gap-2 text-[26px] no-underline text-[var(--ink)] display">
        <img src="/mascot.svg" alt="" className="h-11 w-11" />
        wasmshake
      </a>
      <div className="flex items-center gap-3">
        <a href="#images" className="hidden font-bold text-[var(--ink)] sm:inline">Images</a>
        <a href="#results" className="hidden font-bold text-[var(--ink)] sm:inline">Results</a>
        <a href={GITHUB} className="nb-btn !px-4 !py-2 !text-base" style={{ background: "var(--paper)" }}>GitHub ↗</a>
      </div>
    </nav>
  );
}

function Hero() {
  const duck = ALL_BENCHMARKS.find((r) => r.id === "bn-duckdb")!;
  return (
    <header className="mx-auto grid max-w-[1180px] items-center gap-10 px-5 pb-20 pt-10 md:grid-cols-[1.25fr_1fr]">
      <div>
        <h1 className="display text-[44px] sm:text-[84px]">
          Shake the <span className="mark">dead code</span> out of any WebAssembly.
        </h1>
        <p className="mt-8 max-w-[560px] text-[22px] font-medium leading-snug">
          No source code. No recompiling. Same outputs, a fraction of the size.
        </p>
        <div className="mt-9 flex flex-wrap gap-4">
          <a href="#results" className="nb-btn" style={{ background: "var(--yellow)" }}>See the results ↓</a>
          <a href={GITHUB} className="nb-btn" style={{ background: "var(--paper)" }}>Star on GitHub</a>
        </div>
      </div>
      <div className="relative">
        <img src="/mascot.svg" alt="WasmShake boba mascot" className="wobble mx-auto w-[300px]" />
        <div className="nb mx-auto -mt-4 max-w-[420px] p-5" style={{ transform: "rotate(1.5deg)" }}>
          <div className="mono text-sm font-bold">@duckdb/duckdb-wasm</div>
          <ShrinkRow label="before" kb={duck.origRawKb} pct={100} color="var(--red)" />
          <ShrinkRow label="after" kb={duck.shakenRawKb} pct={(duck.shakenRawKb / duck.origRawKb) * 100} color="var(--mint)" />
        </div>
      </div>
    </header>
  );
}

function Films() {
  return (
    <section className="mx-auto grid max-w-[1180px] items-start gap-8 px-5 pb-10 md:grid-cols-[2fr_1fr]">
      <video className="nb aspect-video w-full !p-0" src="/media/wasmshake_hero.mp4" poster="/media/hero_poster.jpg" autoPlay muted loop playsInline />
      <video className="nb aspect-[1244/1660] w-full max-w-[360px] !p-0 justify-self-center" src="/media/wasmshake_monologue.mp4" poster="/media/monologue_poster.jpg" controls playsInline preload="metadata" />
    </section>
  );
}

function ShrinkRow({ label, kb, pct, color }: { label: string; kb: number; pct: number; color: string }) {
  return (
    <div className="mt-3 grid grid-cols-[56px_1fr_80px] items-center gap-3">
      <span className="mono text-sm">{label}</span>
      <div className="bar" style={{ width: `${Math.max(pct, 4)}%`, background: color }} />
      <span className="mono text-right text-sm font-bold">{fmtKb(kb)}</span>
    </div>
  );
}

const CATS: readonly BenchmarkCategory[] = ["All", "ML & AI", "Media", "Databases", "Toolchains"];
type Metric = "size" | "compile";

function Results() {
  const [cat, setCat] = useState<BenchmarkCategory>("All");
  const [metric, setMetric] = useState<Metric>("size");
  const pick = (r: BenchmarkRow): [number, number] | null =>
    metric === "size" ? [r.origRawKb, r.shakenRawKb] : r.origCompileMs && r.shakenCompileMs ? [r.origCompileMs, r.shakenCompileMs] : null;
  // one global max so every bar shares the same scale (biggest original = 100%)
  const all = ALL_BENCHMARKS.flatMap((r) => (pick(r) ? [{ r, v: pick(r)! }] : [])).sort((a, b) => b.v[0] - a.v[0]);
  const max = all[0]?.v[0] ?? 1;
  const rows = all.filter(({ r }) => cat === "All" || r.category === cat);
  const fmt = (v: number) => (metric === "size" ? fmtKb(v) : `${v.toFixed(1)} ms`);

  return (
    <section id="results" className="mx-auto max-w-[1180px] px-5 py-20">
      <h2 className="display text-[38px] sm:text-[64px]">Don't believe us? Here are the results:</h2>
      <p className="mt-4 text-xl font-medium">Unmodified npm packages. Same outputs, checked on inputs the profiler never saw.</p>
      <div className="mt-8 flex flex-wrap items-center gap-2">
        {CATS.map((c) => (
          <button key={c} className="chip" aria-pressed={cat === c} onClick={() => setCat(c)}>{c}</button>
        ))}
        <span className="mx-2 hidden h-6 w-[3px] bg-[var(--ink)] sm:block" />
        <button className="chip" aria-pressed={metric === "size"} onClick={() => setMetric("size")}>Size</button>
        <button className="chip" aria-pressed={metric === "compile"} onClick={() => setMetric("compile")}>Startup (V8 compile)</button>
      </div>
      <div className="nb mt-6 p-5 sm:p-7">
        <div className="mb-5 flex gap-5 text-sm font-bold">
          <span className="flex items-center gap-2"><i className="inline-block h-3 w-6 rounded-full border-2 border-[var(--ink)] bg-[var(--red)]" />original</span>
          <span className="flex items-center gap-2"><i className="inline-block h-3 w-6 rounded-full border-2 border-[var(--ink)] bg-[var(--mint)]" />shaken</span>
        </div>
        {/* fixed height = all rows, so switching filters never shifts the page */}
        <div className="min-h-[calc(var(--rows)*80px)] sm:min-h-[calc(var(--rows)*52px)]" style={{ ["--rows" as string]: all.length }}>
          {rows.map(({ r, v: [a, b] }) => (
            <div key={r.id} className="grid h-[80px] grid-cols-[minmax(0,1fr)_auto] content-center items-center gap-x-4 gap-y-1.5 sm:h-[52px] sm:grid-cols-[minmax(0,180px)_1fr_auto]">
              <span className="truncate font-bold">{r.shortName}</span>
              <div className="col-span-2 row-start-2 flex flex-col gap-1.5 sm:col-span-1 sm:row-start-auto">
                <div className="bar" style={{ width: `${Math.max((a / max) * 100, 1.5)}%`, background: "var(--red)" }} />
                <div className="bar" style={{ width: `${Math.max((b / max) * 100, 1.5)}%`, background: "var(--mint)" }} />
              </div>
              <span className="mono text-right text-xs sm:w-[220px] sm:text-sm">
                {fmt(a)} → <b>{fmt(b)}</b>{" "}
                <span className="nb-sm ml-1 inline-block bg-[var(--yellow)] px-1.5 text-xs font-bold !shadow-none">
                  {metric === "size" ? `−${Math.round((1 - b / a) * 100)}%` : `${(a / b).toFixed(1)}×`}
                </span>
              </span>
            </div>
          ))}
        </div>
      </div>
    </section>
  );
}

// Cloudflare Images: first 5,000 unique transforms free, then $0.50 / 1,000.
// Workers Paid: $5 incl. 10M requests + 30M CPU-ms; then $0.30/M req, $0.02/M CPU-ms. ~43 ms CPU per 12 MP photo.
const cfImages = (n: number) => (Math.max(0, n - 5000) / 1000) * 0.5;
const workers = (n: number) => 5 + (Math.max(0, n - 10e6) / 1e6) * 0.3 + (Math.max(0, n * 43.3 - 30e6) / 1e6) * 0.02;

function Images() {
  const [exp, setExp] = useState(6); // 10^6 images / month
  const n = Math.round(10 ** exp);
  const a = cfImages(n);
  const b = workers(n);
  return (
    <section id="images" className="border-y-[3px] border-[var(--ink)] bg-[var(--taro)]">
      <div className="mx-auto max-w-[1180px] px-5 py-20">
        <h2 className="display max-w-[980px] text-[38px] sm:text-[64px]">
          Cloudflare charges <span className="mark !bg-[var(--yellow)]">$0.50</span> per 1,000 image optimizations.
        </h2>
        <p className="mt-5 max-w-[720px] text-[22px] font-medium leading-snug">
          Or run them yourself, on their Workers. We shook a whole image pipeline (AVIF, WebP, JPEG, PNG, HEIC, ThumbHash) into one Worker.
        </p>

        <div className="mt-10 grid gap-6 lg:grid-cols-[1.1fr_1fr]">
          <div className="nb p-6 sm:p-8">
            <div className="flex items-baseline justify-between gap-4">
              <span className="text-lg font-bold">Images per month</span>
              <span className="display text-[40px]">{n.toLocaleString("en-US")}</span>
            </div>
            <input className="nb-range mt-4" type="range" min={4} max={7} step={0.01} value={exp} onChange={(e) => setExp(Number(e.target.value))} aria-label="Images per month" />
            <PriceRow label="Cloudflare Images" usd={a} pct={100} color="var(--red)" />
            <PriceRow label="WasmShake on Workers" usd={b} pct={a > 0 ? (b / a) * 100 : 100} color="var(--mint)" />
            <p className="mono mt-6 text-xs leading-relaxed">
              Cloudflare's published prices. Workers Paid plan ($5/mo) with ~43 ms CPU per 12 MP photo, from our benchmark.
            </p>
          </div>
          <EdgeImage />
        </div>

        <div className="mt-6 grid gap-6 md:grid-cols-3">
          {DEMOS.map((d) => (
            <a key={d.name} href={d.href} className="nb block p-6 text-[var(--ink)] no-underline transition-transform hover:-translate-y-1" style={{ background: d.bg }}>
              <div className="display text-[34px]">{d.name}</div>
              <p className="mt-2 text-lg font-medium">{d.note}</p>
              <span className="mt-4 inline-block font-bold underline decoration-[3px] underline-offset-4">Open the live demo ↗</span>
            </a>
          ))}
        </div>
      </div>
    </section>
  );
}

function PriceRow({ label, usd, pct, color }: { label: string; usd: number; pct: number; color: string }) {
  return (
    <div className="mt-7">
      <div className="flex items-baseline justify-between">
        <span className="text-lg font-bold">{label}</span>
        <span className="display text-[34px]">{fmtUsd(usd)}<span className="text-base font-bold">/mo</span></span>
      </div>
      <div className="bar mt-2 !h-6" style={{ width: `${Math.max(pct, 2)}%`, background: color }} />
    </div>
  );
}

const PHOTOS = ["04-shiba-vending", "10-cat-boba-bar", "07-taro-vinyl"];

function EdgeImage() {
  const [photo, setPhoto] = useState(PHOTOS[0]);
  const [opacity, setOpacity] = useState(100);
  const [res, setRes] = useState<{ url: string; hash: string; kb: number } | null>(null);
  const src = `${EDGE}/image/${GALLERY}/${photo}.jpg?width=640&format=webp&thumbhash=1`;

  useEffect(() => {
    let live = true;
    let url = "";
    setRes(null);
    fetch(src).then(async (r) => {
      const hash = r.headers.get("x-thumbhash") ?? "";
      const blob = await r.blob();
      url = URL.createObjectURL(blob);
      if (live) setRes({ url, hash, kb: blob.size / 1024 });
    }).catch(() => {});
    return () => { live = false; if (url) URL.revokeObjectURL(url); };
  }, [src]);

  const placeholder = useMemo(() => (res?.hash ? thumbHashToDataURL(res.hash) : ""), [res?.hash]);

  return (
    <div className="nb overflow-hidden">
      <div className="relative aspect-[4/3] border-b-[3px] border-[var(--ink)] bg-[var(--cream)]">
        {placeholder && <img src={placeholder} alt="" className="absolute inset-0 h-full w-full object-cover" />}
        {res && <img src={res.url} alt="Optimized by the WasmShake Worker" className="absolute inset-0 h-full w-full object-cover" style={{ opacity: opacity / 100 }} />}
        <span className="nb-sm mono absolute left-3 top-3 bg-[var(--paper)] px-2 py-1 text-xs font-bold">
          {res ? `live from the Worker · ${res.kb.toFixed(0)} KB WebP` : "loading…"}
        </span>
      </div>
      <div className="p-5">
        <div className="flex items-center justify-between text-sm font-bold">
          <span>ThumbHash</span><span>Image</span>
        </div>
        <input className="nb-range mt-2" type="range" min={0} max={100} value={opacity} onChange={(e) => setOpacity(Number(e.target.value))} aria-label="Blend ThumbHash and image" />
        <div className="mt-4 flex gap-2">
          {PHOTOS.map((p, i) => (
            <button key={p} className="chip" aria-pressed={photo === p} onClick={() => setPhoto(p)}>Photo {i + 1}</button>
          ))}
        </div>
      </div>
    </div>
  );
}

const EXTRAS = [
  { t: "Exact TypeScript types", d: "Shook out an export? Calling it is now a compile error, not a runtime crash.", bg: "var(--yellow)" },
  { t: "Runs on Workers & Rivet", d: "Packages like PGlite break on Cloudflare and Rivet because they compile Wasm at runtime. We precompile it, no fork needed.", bg: "var(--pink)" },
  { t: "WebGPU lifting", d: "Hot SIMD loops become WebGPU compute shaders, with Wasm and JS fallbacks.", bg: "var(--mint)" },
  { t: "0 ms blur-up", d: "Every image ships a ThumbHash, so the page paints before the photo lands.", bg: "var(--paper)" },
];

function Extras() {
  return (
    <section className="mx-auto max-w-[1180px] px-5 py-20">
      <h2 className="display text-[44px] sm:text-[64px]">Also in the cup.</h2>
      <div className="mt-10 grid gap-6 sm:grid-cols-2">
        {EXTRAS.map((x, i) => (
          <div key={x.t} className="nb p-7" style={{ background: x.bg, transform: `rotate(${i % 2 ? 0.8 : -0.8}deg)` }}>
            <div className="display text-[32px]">{x.t}</div>
            <p className="mt-3 text-lg font-medium leading-snug">{x.d}</p>
          </div>
        ))}
      </div>
    </section>
  );
}

function Footer() {
  return (
    <footer className="border-t-[3px] border-[var(--ink)] bg-[var(--yellow)]">
      <div className="mx-auto flex max-w-[1180px] flex-wrap items-center justify-between gap-6 px-5 py-12">
        <div className="flex items-center gap-4">
          <img src="/mascot.svg" alt="" className="h-20 w-20" />
          <div>
            <div className="display text-[40px]">wasmshake</div>
            <div className="font-bold">MIT licensed. Pure Odin, zero dependencies.</div>
          </div>
        </div>
        <a href={GITHUB} className="nb-btn" style={{ background: "var(--paper)" }}>Get started on GitHub ↗</a>
      </div>
    </footer>
  );
}
