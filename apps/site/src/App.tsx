import {
  ArrowRight,
  ArrowUpRight,
  BookOpen,
  Check,
  Copy,
  Github,
  Moon,
  Play,
  ShieldCheck,
  Sun,
  Terminal,
  X,
} from "lucide-react";
import { useEffect, useState } from "react";
import { BenchmarksSection } from "./components/BenchmarksSection";
import { EdgeDemosSection } from "./components/EdgeDemosSection";
import { GpuLifterSection } from "./components/GpuLifterSection";
import { HeroAtmosphere } from "./components/HeroAtmosphere";
import { MarkdownArticle } from "./components/MarkdownArticle";
import { StudioWorkbench } from "./components/StudioWorkbench";
import { ALL_BENCHMARKS, ALL_FEATURES, ECOSYSTEM_TILES, type BenchmarkRow } from "./data/benchmarks";
import { WRITEUPS, type WriteupEntry } from "./data/writeups";

const CLI_CMD = "npx wasmshake auto --wasm=app.wasm --run=workload.mjs";

type FilmId = "studio" | "speedrun" | "monologue";

const LAUNCH_FILMS: readonly {
  readonly id: FilmId;
  readonly label: string;
  readonly duration: string;
  readonly title: string;
  readonly src: string;
}[] = [
  {
    id: "studio",
    label: "The 1 MiB Wall",
    duration: "0:30",
    title: "WasmShake — The 1 MiB Wall (Studio Tour & WebGPU Lifter)",
    src: "/media/wasmshake_launch_studio.mp4",
  },
  {
    id: "speedrun",
    label: "Deadpan Speed-Run",
    duration: "0:22",
    title: "WasmShake — 31× Compile Race & 7-Monolith Speed-Run",
    src: "/media/wasmshake_speedrun_bench.mp4",
  },
  {
    id: "monologue",
    label: "The Monolith",
    duration: "0:50",
    title: '"THEY SAID WASM SHAKING WASN\'T POSSIBLE" — Stop-Motion Short',
    src: "/media/wasmshake_monologue.mp4",
  },
];

export function App({ extraBenchmarks = [] }: { readonly extraBenchmarks?: readonly BenchmarkRow[] }) {
  const [dark, setDark] = useState(true);
  const [copiedCli, setCopiedCli] = useState(false);
  const [filmOpen, setFilmOpen] = useState(false);
  const [activeFilm, setActiveFilm] = useState<FilmId>("studio");
  const [activeWriteup, setActiveWriteup] = useState<WriteupEntry | null>(null);

  useEffect(() => {
    setDark(document.documentElement.classList.contains("dark"));
    const syncHash = () => {
      const hash = window.location.hash;
      if (hash.startsWith("#writeup/")) {
        const slug = hash.slice("#writeup/".length);
        const found = WRITEUPS.find((w) => w.slug === slug) ?? null;
        setActiveWriteup(found);
      }
    };
    syncHash();
    window.addEventListener("hashchange", syncHash);
    return () => window.removeEventListener("hashchange", syncHash);
  }, []);

  const toggleTheme = () => {
    const next = !dark;
    setDark(next);
    document.documentElement.classList.toggle("dark", next);
    try {
      localStorage.setItem("wasmshake-site:theme", next ? "dark" : "light");
    } catch {
      // ignore storage failure
    }
  };

  const openWriteup = (entry: WriteupEntry) => {
    setActiveWriteup(entry);
    window.history.replaceState(null, "", `#writeup/${entry.slug}`);
  };

  const closeWriteup = () => {
    setActiveWriteup(null);
    if (window.location.hash.startsWith("#writeup/")) {
      window.history.replaceState(null, "", "#writeups");
    }
  };

  const allBenchmarks: readonly BenchmarkRow[] = [...extraBenchmarks, ...ALL_BENCHMARKS];

  return (
    <div className="min-h-screen bg-[var(--bg)] text-[var(--ink)]">
      {/* HERO WITH PAINTED STUDIO SKY BACKDROP (sheet.dipxsy.app aesthetic) */}
      <div className="hero-sky">
        <HeroAtmosphere />
        {/* Top Navbar */}
        <header className="relative z-20 mx-auto flex max-w-[1180px] items-center justify-between gap-4 px-5 py-5 sm:px-8">
          <a href="#" className="flex items-center gap-2.5">
            <span className="inline-flex h-9 w-9 overflow-hidden rounded-xl border border-white/25 bg-[#fff7eb] shadow-md">
              <img
                src="/wasmshake-taro-logo.jpg"
                alt="WasmShake Boba Taro Mascot"
                className="h-full w-full object-cover"
              />
            </span>
            <span className="text-lg font-extrabold tracking-tight text-[var(--ink)]">
              WasmShake
            </span>
            <span className="font-mono-code hidden rounded-full border border-[var(--line-strong)] bg-[var(--surface-glass)] px-2 py-0.5 text-[10px] font-semibold text-[var(--ink-2)] backdrop-blur sm:inline-block">
              v0.10.0
            </span>
          </a>

          <nav className="hidden items-center gap-6 text-sm font-medium text-[var(--ink-2)] md:flex">
            <a href="#gpu-lifter" className="transition hover:text-[var(--ink)]">
              GPU Lifter
            </a>
            <a href="#features" className="transition hover:text-[var(--ink)]">
              Features
            </a>
            <a href="#benchmarks" className="transition hover:text-[var(--ink)]">
              Benchmarks
            </a>
            <a href="#edge-demos" className="transition hover:text-[var(--ink)]">
              Edge &amp; Effect UI
            </a>
            <a href="#writeups" className="transition hover:text-[var(--ink)]">
              Write-Ups
            </a>
          </nav>

          <div className="flex items-center gap-2">
            <a
              href="https://github.com/Cyberistic/wasmshake"
              target="_blank"
              rel="noreferrer"
              className="glass-pill hidden items-center gap-1.5 rounded-xl px-3 py-1.5 text-xs font-semibold text-[var(--ink)] transition hover:opacity-90 sm:inline-flex"
            >
              <Github className="h-3.5 w-3.5" />
              <span>GitHub</span>
            </a>

            <button
              type="button"
              onClick={toggleTheme}
              aria-label="Toggle light or dark sky theme"
              data-testid="theme-toggle"
              className="glass-pill inline-flex h-8 w-8 cursor-pointer items-center justify-center rounded-xl text-[var(--ink)] transition hover:scale-105"
            >
              {dark ? <Sun className="h-4 w-4" /> : <Moon className="h-4 w-4" />}
            </button>

            <a
              href="https://wasmshake-effect-ui-demo.cyb3ristic.workers.dev"
              target="_blank"
              rel="noreferrer"
              className="inline-flex items-center gap-1 rounded-xl bg-[var(--ink)] px-3.5 py-1.5 text-xs font-bold text-[var(--bg)] shadow-md transition hover:opacity-90"
            >
              <span>Live Demos</span>
              <ArrowUpRight className="h-3.5 w-3.5" />
            </a>
          </div>
        </header>

        {/* Hero Typography + Inline 3D Badges + CTAs + Interactive Studio Window */}
        <section className="relative z-10 mx-auto max-w-[1180px] px-5 pt-10 pb-20 text-center sm:px-8 sm:pt-14">
          <h1 className="rise-in mx-auto max-w-4xl text-4xl leading-[1.08] font-black tracking-[-0.03em] text-[var(--ink)] sm:text-6xl lg:text-[68px]">
            Tree-shake{" "}
            <span
              className="hero-inline-badge bg-gradient-to-br from-[#d8b4fe] via-[#a855f7] to-[#6d28d9]"
              aria-hidden="true"
              title="WasmShake Boba Taro"
            >
              <img
                src="/wasmshake-taro-logo.jpg"
                alt=""
                className="h-[82%] w-[82%] rounded-[0.2em] object-cover"
              />
            </span>{" "}
            any WebAssembly binary.{" "}
            <span
              className="hero-inline-badge bg-gradient-to-br from-[#6ee7b7] via-[#10b981] to-[#047857]"
              aria-hidden="true"
              title="WebGPU WGSL Compute Lifter"
            >
              <svg viewBox="0 0 24 24" className="h-[62%] w-[62%] fill-white drop-shadow">
                <path d="M13 2 4 14h7l-1 8 10-12h-7l0-8Z" />
              </svg>
            </span>
          </h1>

          <p className="rise-in mx-auto mt-5 max-w-2xl text-base leading-relaxed font-medium text-[var(--ink-2)] sm:text-lg">
            Zero-dependency WebAssembly tree-shaker, Wizer-style pre-initializer,{" "}
            <strong className="text-[var(--ink)]">WebGPU WGSL compute lifter</strong>, and
            Cloudflare Workers Free-Tier image engine — built in pure Odin and machine-proved in
            Lean 4.
          </p>

          {/* Primary + Film CTAs */}
          <div className="rise-in mt-7 flex flex-wrap items-center justify-center gap-3">
            <a
              href="#gpu-lifter"
              className="inline-flex items-center gap-2 rounded-xl bg-[var(--ink)] px-5 py-3 text-sm font-bold text-[var(--bg)] shadow-lg transition hover:-translate-y-0.5 hover:opacity-95"
            >
              <span>Explore GPU Lifter</span>
              <ArrowRight className="h-4 w-4" />
            </a>

            <button
              type="button"
              data-testid="watch-film-btn"
              onClick={() => setFilmOpen(true)}
              className="glass-pill inline-flex cursor-pointer items-center gap-2 rounded-xl px-5 py-3 text-sm font-semibold text-[var(--ink)] shadow-sm transition hover:-translate-y-0.5"
            >
              <Play className="h-4 w-4 fill-current" />
              <span>Watch Launch Film</span>
              <span className="font-mono-code text-xs opacity-65">0:30</span>
            </button>
          </div>

          {/* "-- or --" + Frosted Copyable CLI Pill */}
          <div className="rise-in mx-auto mt-4 flex max-w-lg flex-col items-center gap-2.5">
            <div className="flex w-44 items-center gap-3 text-[11px] font-medium text-[var(--ink-3)]">
              <span className="h-px flex-1 bg-[var(--line-strong)]" />
              <span>or</span>
              <span className="h-px flex-1 bg-[var(--line-strong)]" />
            </div>

            <button
              type="button"
              onClick={() => {
                navigator.clipboard?.writeText(CLI_CMD);
                setCopiedCli(true);
                setTimeout(() => setCopiedCli(false), 1800);
              }}
              className="glass-pill font-mono-code inline-flex max-w-full cursor-pointer items-center gap-3 rounded-xl px-4 py-2.5 text-xs text-[var(--ink)] shadow-sm transition hover:border-[var(--taro)]"
            >
              <Terminal className="h-3.5 w-3.5 shrink-0 text-[var(--taro)]" />
              <span className="truncate">{CLI_CMD}</span>
              {copiedCli ? (
                <Check className="h-3.5 w-3.5 shrink-0 text-emerald-400" />
              ) : (
                <Copy className="h-3.5 w-3.5 shrink-0 opacity-65" />
              )}
            </button>
          </div>

          {/* macOS Studio Workbench rising out of the clouds */}
          <StudioWorkbench />
        </section>
      </div>

      {/* ECOSYSTEM ENAMEL APP TILES STRIP (sheet.dipxsy.app tactile detail) */}
      <section className="border-y border-[var(--line)] bg-[var(--surface)]/60 py-10">
        <div className="mx-auto max-w-[1160px] px-5 sm:px-8">
          <div className="font-mono-code mb-6 text-center text-[11px] font-semibold uppercase tracking-[0.18em] text-[var(--ink-3)]">
            Language-Agnostic · Post-AST-DCE Bundlers · Edge &amp; GPU Ready
          </div>
          <div className="grid grid-cols-3 gap-4 sm:grid-cols-4 md:grid-cols-6 lg:grid-cols-12">
            {ECOSYSTEM_TILES.map((tile) => (
              <div key={tile.name} className="flex flex-col items-center gap-2 text-center">
                <div
                  className="app-tile"
                  style={{ ["--enamel" as string]: tile.enamel }}
                  title={`${tile.name} — ${tile.role}`}
                >
                  <div className="tile-face font-mono-code">{tile.badge}</div>
                </div>
                <div>
                  <div className="text-xs font-bold text-[var(--ink)]">{tile.name}</div>
                  <div className="font-mono-code text-[10px] text-[var(--ink-3)]">{tile.role}</div>
                </div>
              </div>
            ))}
          </div>
        </div>
      </section>

      {/* SPOTLIGHT 1: WEBGPU WGSL COMPUTE LIFTER + 3-TIER FALLBACK */}
      <GpuLifterSection onOpenWriteup={() => openWriteup(WRITEUPS[0]!)} />

      {/* SPOTLIGHT 2: ALL 12 CAPABILITIES GRID */}
      <section id="features" className="border-y border-[var(--line)] bg-[var(--surface)]/45 py-20">
        <div className="mx-auto max-w-[1160px] px-5 sm:px-8">
          <div className="max-w-2xl">
            <div className="font-mono-code inline-flex items-center gap-2 rounded-full border border-[var(--line-strong)] bg-[var(--surface)] px-3 py-1 text-xs font-semibold text-[var(--ink-2)]">
              <ShieldCheck className="h-3.5 w-3.5 text-[var(--matcha)]" />
              Zero External Dependencies · Pure Odin + Self-Hosted 50 KiB Wasm
            </div>
            <h2 className="mt-4 text-3xl font-black tracking-tight text-[var(--ink)] sm:text-5xl">
              Not just DCE — a full{" "}
              <span className="font-editorial italic font-normal text-[var(--taro)]">
                Wasm binary supercompiler.
              </span>
            </h2>
          </div>

          <div className="mt-10 grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-3">
            {ALL_FEATURES.map((feat) => (
              <div key={feat.title} className="craft-card flex flex-col justify-between rounded-2xl p-5">
                <div>
                  <div className="flex items-center justify-between gap-2">
                    <code className="font-mono-code rounded-md border border-[var(--line)] bg-[var(--surface-2)] px-2 py-0.5 text-[11px] font-semibold text-[var(--ink-2)]">
                      {feat.command}
                    </code>
                    <span
                      className="h-2 w-2 rounded-full"
                      style={{ backgroundColor: feat.accent }}
                    />
                  </div>
                  <h3 className="mt-3.5 text-lg font-extrabold text-[var(--ink)]">{feat.title}</h3>
                  <p className="mt-1.5 text-sm leading-relaxed text-[var(--ink-2)]">{feat.desc}</p>
                </div>
                <div
                  className="font-mono-code mt-4 border-t border-[var(--line)] pt-3 text-xs font-bold"
                  style={{ color: feat.accent }}
                >
                  {feat.metric}
                </div>
              </div>
            ))}
          </div>
        </div>
      </section>

      {/* SPOTLIGHT 3: REAL-WORLD BIG-NAME BENCHMARKS */}
      <BenchmarksSection rows={allBenchmarks} />

      {/* SPOTLIGHT 4: CLOUDFLARE WORKERS EDGE IMAGE + EFFECT UI + TANSTACK */}
      <div className="border-y border-[var(--line)] bg-[var(--surface)]/45">
        <EdgeDemosSection />
      </div>

      {/* SPOTLIGHT 5: DEEP ENGINEERING WRITE-UPS */}
      <section id="writeups" className="mx-auto max-w-[1160px] px-5 py-20 sm:px-8">
        <div className="max-w-2xl">
          <div className="font-mono-code inline-flex items-center gap-2 rounded-full border border-sky-500/30 bg-sky-500/10 px-3 py-1 text-xs font-semibold text-sky-400">
            <BookOpen className="h-3.5 w-3.5" />
            Engineering Write-Ups
          </div>
          <h2 className="mt-4 text-3xl font-black tracking-tight text-[var(--ink)] sm:text-5xl">
            How every pass works{" "}
            <span className="font-editorial italic font-normal text-[var(--taro)]">
              under the hood.
            </span>
          </h2>
          <p className="mt-3 text-base leading-relaxed text-[var(--ink-2)]">
            No hand-waving. Real opcodes, real WGSL output, real Lean 4 proofs, and exact observed
            numbers from our Odin compiler passes.
          </p>
        </div>

        <div className="mt-8 grid grid-cols-1 gap-4 md:grid-cols-2 lg:grid-cols-3">
          {WRITEUPS.map((w, idx) => (
            <button
              key={w.slug}
              type="button"
              data-testid={`writeup-card-${w.slug}`}
              onClick={() => openWriteup(w)}
              className={`craft-card group flex cursor-pointer flex-col justify-between rounded-2xl p-6 text-left ${
                idx === 0 ? "md:col-span-2" : ""
              }`}
            >
              <div>
                <div className="flex items-center justify-between gap-2">
                  <span
                    className="font-mono-code rounded-full px-2.5 py-0.5 text-[11px] font-bold"
                    style={{ backgroundColor: `${w.accent}22`, color: w.accent }}
                  >
                    {w.tag}
                  </span>
                  <span className="font-mono-code text-[11px] text-[var(--ink-3)]">
                    {w.readingTime}
                  </span>
                </div>
                <h3 className="mt-3 text-xl font-extrabold leading-snug text-[var(--ink)] transition group-hover:text-[var(--taro)]">
                  {w.title}
                </h3>
                <p className="mt-2 text-sm leading-relaxed text-[var(--ink-2)]">{w.subtitle}</p>
              </div>
              <div className="mt-5 flex items-center justify-between border-t border-[var(--line)] pt-3">
                <span className="font-mono-code text-xs font-semibold text-[var(--ink)]">
                  {w.heroStat}
                </span>
                <span className="inline-flex items-center gap-1 text-xs font-bold text-[var(--taro)]">
                  Read Essay <ArrowRight className="h-3.5 w-3.5" />
                </span>
              </div>
            </button>
          ))}
        </div>
      </section>

      {/* FOOTER */}
      <footer className="border-t border-[var(--line)] bg-[var(--surface)]/60 py-12">
        <div className="mx-auto flex max-w-[1160px] flex-wrap items-center justify-between gap-6 px-5 sm:px-8">
          <div className="flex items-center gap-3">
            <img
              src="/wasmshake-taro-logo.jpg"
              alt="WasmShake Boba Taro"
              className="h-10 w-10 rounded-xl border border-[var(--line)] object-cover"
            />
            <div>
              <div className="text-sm font-extrabold text-[var(--ink)]">WasmShake</div>
              <div className="font-mono-code text-xs text-[var(--ink-3)]">
                Pure Odin · Zero External Deps · MIT License · Deployed via Alchemy
              </div>
            </div>
          </div>

          <div className="flex flex-wrap gap-4 font-mono-code text-xs text-[var(--ink-2)]">
            <a
              href="https://github.com/Cyberistic/wasmshake"
              target="_blank"
              rel="noreferrer"
              className="hover:text-[var(--ink)]"
            >
              GitHub ↗
            </a>
            <a
              href="https://wasmshake-effect-ui-demo.cyb3ristic.workers.dev"
              target="_blank"
              rel="noreferrer"
              className="hover:text-[var(--ink)]"
            >
              Effect UI Demo ↗
            </a>
            <a
              href="https://wasmshake-masonry-demo.cyb3ristic.workers.dev"
              target="_blank"
              rel="noreferrer"
              className="hover:text-[var(--ink)]"
            >
              TanStack Masonry ↗
            </a>
            <a
              href="https://wasmshake-edge-image-transform.cyb3ristic.workers.dev/healthz"
              target="_blank"
              rel="noreferrer"
              className="hover:text-[var(--ink)]"
            >
              Worker /healthz ↗
            </a>
          </div>
        </div>
      </footer>

      {/* FULL-SCREEN WRITE-UP READER MODAL */}
      {activeWriteup && (
        <div
          className="fixed inset-0 z-50 flex items-center justify-center bg-black/70 p-3 backdrop-blur-md sm:p-6"
          onClick={closeWriteup}
        >
          <div
            data-testid="writeup-modal"
            className="flex max-h-[92vh] w-full max-w-4xl flex-col overflow-hidden rounded-2xl border border-[var(--line-strong)] bg-[var(--bg)] shadow-2xl"
            onClick={(e) => e.stopPropagation()}
          >
            <div className="flex items-center justify-between gap-4 border-b border-[var(--line)] bg-[var(--surface)] px-5 py-3.5">
              <div className="flex items-center gap-2.5">
                <span
                  className="font-mono-code rounded-full px-2.5 py-0.5 text-[11px] font-bold"
                  style={{ backgroundColor: `${activeWriteup.accent}22`, color: activeWriteup.accent }}
                >
                  {activeWriteup.tag}
                </span>
                <span className="font-mono-code text-xs text-[var(--ink-3)]">
                  {activeWriteup.readingTime}
                </span>
              </div>
              <button
                type="button"
                data-testid="close-writeup-btn"
                onClick={closeWriteup}
                className="inline-flex cursor-pointer items-center gap-1 rounded-lg border border-[var(--line)] px-2.5 py-1 text-xs font-semibold text-[var(--ink)] hover:bg-[var(--surface-2)]"
              >
                <X className="h-4 w-4" />
                <span>Close</span>
              </button>
            </div>
            <div className="overflow-y-auto px-6 py-8 sm:px-10">
              <MarkdownArticle markdown={activeWriteup.markdown} />
            </div>
          </div>
        </div>
      )}

      {/* 3-FILM LAUNCH THEATER MODAL */}
      {filmOpen && (() => {
        const film = LAUNCH_FILMS.find((f) => f.id === activeFilm) ?? LAUNCH_FILMS[0]!;
        return (
          <div
            className="fixed inset-0 z-50 flex items-center justify-center bg-black/80 p-4 backdrop-blur-md"
            onClick={() => setFilmOpen(false)}
          >
            <div
              data-testid="film-modal"
              className="relative w-full max-w-4xl overflow-hidden rounded-2xl border border-white/15 bg-[#0b0b12] shadow-2xl"
              onClick={(e) => e.stopPropagation()}
            >
              <div className="flex flex-wrap items-center justify-between gap-2 border-b border-white/10 px-4 py-3 text-xs text-white/80">
                <div className="flex flex-wrap items-center gap-1.5">
                  {LAUNCH_FILMS.map((f) => (
                    <button
                      key={f.id}
                      type="button"
                      data-testid={`film-tab-${f.id}`}
                      onClick={() => setActiveFilm(f.id)}
                      className={`font-mono-code cursor-pointer rounded-lg px-2.5 py-1 text-[11px] font-semibold transition ${
                        activeFilm === f.id
                          ? "bg-[#c9a7f5] text-[#101018]"
                          : "bg-white/8 text-white/70 hover:bg-white/15 hover:text-white"
                      }`}
                    >
                      {f.label} <span className="opacity-70">{f.duration}</span>
                    </button>
                  ))}
                </div>
                <button
                  type="button"
                  data-testid="close-film-btn"
                  onClick={() => setFilmOpen(false)}
                  className="cursor-pointer rounded-md p-1 hover:bg-white/10"
                >
                  <X className="h-4 w-4" />
                </button>
              </div>
              <video
                key={film.src}
                src={film.src}
                controls
                autoPlay
                playsInline
                className="max-h-[76vh] w-full bg-black object-contain"
              />
              <div className="font-mono-code border-t border-white/10 px-4 py-2 text-[11px] text-white/55">
                {film.title}
              </div>
            </div>
          </div>
        );
      })()}
    </div>
  );
}
