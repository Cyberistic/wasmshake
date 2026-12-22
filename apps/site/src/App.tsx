import { ArrowDown, ArrowUpRight, Github, Moon, Play, Sun, X } from "lucide-react";
import { useEffect, useState } from "react";
import { BenchmarksSection } from "./components/BenchmarksSection";
import { EdgeDemosSection } from "./components/EdgeDemosSection";
import { GpuLifterSection } from "./components/GpuLifterSection";
import { HeroAtmosphere } from "./components/HeroAtmosphere";
import { MarkdownArticle } from "./components/MarkdownArticle";
import { StudioWorkbench } from "./components/StudioWorkbench";
import { TypeSafetyEdgeStrip } from "./components/TypeSafetyEdgeStrip";
import { ALL_BENCHMARKS, type BenchmarkRow } from "./data/benchmarks";
import { WRITEUPS, type WriteupEntry } from "./data/writeups";

type FilmId = "studio" | "monologue";

const LAUNCH_FILMS: readonly {
  readonly id: FilmId;
  readonly label: string;
  readonly duration: string;
  readonly title: string;
  readonly src: string;
}[] = [
  {
    id: "studio",
    label: "Launch Cut",
    duration: "0:16",
    title: "WasmShake — 16s Launch Cut",
    src: "/media/wasmshake_launch_studio.mp4",
  },
  {
    id: "monologue",
    label: "The Monolith",
    duration: "0:50",
    title: '"THEY SAID WASM SHAKING WASN\'T POSSIBLE" — Stop-Motion Short',
    src: "/media/wasmshake_monologue.mp4",
  },
];

export function App({
  extraBenchmarks = [],
}: {
  readonly extraBenchmarks?: readonly BenchmarkRow[];
}) {
  const [dark, setDark] = useState(true);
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
      window.history.replaceState(null, "", "#");
    }
  };

  const allBenchmarks: readonly BenchmarkRow[] = [...extraBenchmarks, ...ALL_BENCHMARKS];

  return (
    <div className="min-h-screen bg-[var(--bg)] text-[var(--ink)]">
      {/* HERO WITH PAINTED STUDIO SKY BACKDROP */}
      <div className="hero-sky">
        <HeroAtmosphere />

        {/* Clean Top Navbar */}
        <header className="relative z-20 mx-auto flex max-w-[1120px] items-center justify-between gap-4 px-5 py-5 sm:px-8">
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
          </a>

          <nav className="hidden items-center gap-7 text-sm font-medium text-[var(--ink-2)] md:flex">
            <a href="#benchmarks" className="transition hover:text-[var(--ink)]">
              Benchmarks
            </a>
            <a href="#gpu-lifter" className="transition hover:text-[var(--ink)]">
              WebGPU
            </a>
            <a href="#edge-demos" className="transition hover:text-[var(--ink)]">
              Edge Image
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

        {/* Hero Headline + Single KPI Line + Dual CTAs + Charts Studio Window */}
        <section className="relative z-10 mx-auto max-w-[1120px] px-5 pt-10 pb-20 text-center sm:px-8 sm:pt-14">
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
            any WebAssembly binary.
          </h1>

          <div className="rise-in mt-7 flex flex-wrap items-center justify-center gap-3">
            <a
              href="#benchmarks"
              className="inline-flex items-center gap-2 rounded-xl bg-[var(--ink)] px-5 py-3 text-sm font-bold text-[var(--bg)] shadow-lg transition hover:-translate-y-0.5 hover:opacity-95"
            >
              <span>Explore Benchmarks</span>
              <ArrowDown className="h-4 w-4" />
            </a>

            <button
              type="button"
              data-testid="watch-film-btn"
              onClick={() => setFilmOpen(true)}
              className="glass-pill inline-flex cursor-pointer items-center gap-2 rounded-xl px-5 py-3 text-sm font-semibold text-[var(--ink)] shadow-sm transition hover:-translate-y-0.5"
            >
              <Play className="h-4 w-4 fill-current" />
              <span>Watch Film</span>
              <span className="font-mono-code text-xs opacity-65">0:16</span>
            </button>
          </div>

          <StudioWorkbench />
        </section>
      </div>

      {/* SECTION 1: BIG-NAME BENCHMARKS INTERACTIVE CHART */}
      <BenchmarksSection rows={allBenchmarks} />

      {/* CAPABILITY STRIP: STRICT TYPESCRIPT .d.ts & CLOUDFLARE / RIVET ACTORS */}
      <TypeSafetyEdgeStrip />

      {/* SECTION 2: WEBGPU WGSL LIFTER + RAM COMPACTION CHARTS */}
      <GpuLifterSection onOpenWriteup={() => openWriteup(WRITEUPS[0]!)} />

      {/* SECTION 3: CLOUDFLARE 1 MiB EDGE BUDGET + LATENCY + LIVE DEMOS */}
      <EdgeDemosSection />

      {/* ULTRA-MINIMAL FOOTER WITH PRACTICAL WRITE-UPS */}
      <footer className="border-t border-[var(--line)] bg-[var(--surface)]/60 py-10">
        <div className="mx-auto flex max-w-[1120px] flex-wrap items-center justify-between gap-6 px-5 sm:px-8">
          <div className="flex items-center gap-3">
            <img
              src="/wasmshake-taro-logo.jpg"
              alt="WasmShake"
              className="h-9 w-9 rounded-xl border border-[var(--line)] object-cover"
            />
            <span className="text-sm font-extrabold text-[var(--ink)]">WasmShake</span>
          </div>

          <div className="flex flex-wrap items-center gap-x-5 gap-y-2 text-xs font-medium text-[var(--ink-2)]">
            {WRITEUPS.map((w) => (
              <button
                key={w.slug}
                type="button"
                data-testid={`writeup-card-${w.slug}`}
                onClick={() => openWriteup(w)}
                className="cursor-pointer transition hover:text-[var(--taro)]"
              >
                {w.shortLabel}
              </button>
            ))}
            <span className="hidden h-3.5 w-px bg-[var(--line-strong)] sm:inline-block" />
            <a
              href="https://github.com/Cyberistic/wasmshake"
              target="_blank"
              rel="noreferrer"
              className="transition hover:text-[var(--ink)]"
            >
              GitHub ↗
            </a>
            <a
              href="https://wasmshake-effect-ui-demo.cyb3ristic.workers.dev"
              target="_blank"
              rel="noreferrer"
              className="transition hover:text-[var(--ink)]"
            >
              Effect UI ↗
            </a>
            <a
              href="https://wasmshake-masonry-demo.cyb3ristic.workers.dev"
              target="_blank"
              rel="noreferrer"
              className="transition hover:text-[var(--ink)]"
            >
              TanStack Image ↗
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
                  style={{
                    backgroundColor: `${activeWriteup.accent}22`,
                    color: activeWriteup.accent,
                  }}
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
      {filmOpen &&
        (() => {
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
