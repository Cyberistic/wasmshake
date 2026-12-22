interface ParticleSpec {
  readonly id: number;
  readonly left: string;
  readonly top: string;
  readonly size: number;
  readonly duration: string;
  readonly delay: string;
  readonly kind: "mote" | "petal" | "spark";
  readonly driftX: string;
  readonly driftY: string;
  readonly colorVar: string;
}

const PARTICLES: readonly ParticleSpec[] = [
  { id: 1, left: "6%", top: "78%", size: 5, duration: "13s", delay: "-1s", kind: "mote", driftX: "64px", driftY: "-110px", colorVar: "var(--taro)" },
  { id: 2, left: "12%", top: "62%", size: 8, duration: "16s", delay: "-4s", kind: "petal", driftX: "120px", driftY: "-40px", colorVar: "var(--coral)" },
  { id: 3, left: "18%", top: "84%", size: 4, duration: "11s", delay: "-7s", kind: "spark", driftX: "48px", driftY: "-130px", colorVar: "var(--butter)" },
  { id: 4, left: "24%", top: "48%", size: 7, duration: "18s", delay: "-2s", kind: "petal", driftX: "155px", driftY: "28px", colorVar: "var(--matcha)" },
  { id: 5, left: "31%", top: "72%", size: 4, duration: "14s", delay: "-9s", kind: "mote", driftX: "78px", driftY: "-95px", colorVar: "var(--taro)" },
  { id: 6, left: "38%", top: "30%", size: 3.5, duration: "12s", delay: "-3s", kind: "spark", driftX: "92px", driftY: "-55px", colorVar: "var(--butter)" },
  { id: 7, left: "46%", top: "65%", size: 7, duration: "17s", delay: "-11s", kind: "petal", driftX: "140px", driftY: "-25px", colorVar: "var(--taro)" },
  { id: 8, left: "54%", top: "24%", size: 4, duration: "15s", delay: "-6s", kind: "mote", driftX: "110px", driftY: "-45px", colorVar: "var(--matcha)" },
  { id: 9, left: "63%", top: "54%", size: 8, duration: "19s", delay: "-8s", kind: "petal", driftX: "160px", driftY: "20px", colorVar: "var(--coral)" },
  { id: 10, left: "70%", top: "80%", size: 5, duration: "12.5s", delay: "-2.5s", kind: "spark", driftX: "70px", driftY: "-120px", colorVar: "var(--butter)" },
  { id: 11, left: "77%", top: "42%", size: 4, duration: "14.5s", delay: "-10s", kind: "mote", driftX: "95px", driftY: "-70px", colorVar: "var(--taro)" },
  { id: 12, left: "83%", top: "68%", size: 9, duration: "16.5s", delay: "-5s", kind: "petal", driftX: "130px", driftY: "-35px", colorVar: "var(--matcha)" },
  { id: 13, left: "89%", top: "76%", size: 4.5, duration: "11.5s", delay: "-1.5s", kind: "spark", driftX: "58px", driftY: "-115px", colorVar: "var(--butter)" },
  { id: 14, left: "93%", top: "50%", size: 7, duration: "15.5s", delay: "-12s", kind: "petal", driftX: "105px", driftY: "18px", colorVar: "var(--taro)" },
  { id: 15, left: "15%", top: "36%", size: 3.5, duration: "13.5s", delay: "-6.5s", kind: "spark", driftX: "84px", driftY: "-42px", colorVar: "var(--matcha)" },
  { id: 16, left: "60%", top: "74%", size: 5, duration: "14s", delay: "-3.5s", kind: "mote", driftX: "76px", driftY: "-104px", colorVar: "var(--taro)" },
  { id: 17, left: "42%", top: "18%", size: 3, duration: "16s", delay: "-9.5s", kind: "spark", driftX: "112px", driftY: "-28px", colorVar: "var(--butter)" },
  { id: 18, left: "80%", top: "28%", size: 6.5, duration: "17.5s", delay: "-4.5s", kind: "petal", driftX: "138px", driftY: "24px", colorVar: "var(--coral)" },
];

/**
 * Atmospheric hero background layer:
 * - Soft drifting breeze ribbons
 * - Painterly left & right trees with staggered organic wind-sway
 * - Floating light motes, firefly sparks, and drifting leaf/blossom petals
 */
export function HeroAtmosphere() {
  return (
    <div
      className="hero-atmosphere pointer-events-none absolute inset-0 z-[1] overflow-hidden select-none"
      aria-hidden="true"
    >
      {/* Subtle drifting breeze ribbons */}
      <svg
        className="breeze-layer absolute inset-0 h-full w-full"
        viewBox="0 0 1440 900"
        preserveAspectRatio="none"
        fill="none"
      >
        <path
          className="breeze-ribbon breeze-ribbon-1"
          d="M-120 260 C 180 210, 420 315, 760 255 C 1060 200, 1290 275, 1580 225"
          stroke="url(#breezeGradA)"
          strokeWidth="2.2"
          strokeLinecap="round"
        />
        <path
          className="breeze-ribbon breeze-ribbon-2"
          d="M-160 470 C 140 420, 460 510, 820 450 C 1110 402, 1320 465, 1600 415"
          stroke="url(#breezeGradB)"
          strokeWidth="1.8"
          strokeLinecap="round"
        />
        <path
          className="breeze-ribbon breeze-ribbon-3"
          d="M-100 660 C 230 615, 510 695, 890 640 C 1180 598, 1340 650, 1590 610"
          stroke="url(#breezeGradA)"
          strokeWidth="1.5"
          strokeLinecap="round"
        />
        <defs>
          <linearGradient id="breezeGradA" x1="0%" y1="0%" x2="100%" y2="0%">
            <stop offset="0%" stopColor="currentColor" stopOpacity="0" />
            <stop offset="35%" stopColor="currentColor" stopOpacity="0.32" />
            <stop offset="70%" stopColor="currentColor" stopOpacity="0.18" />
            <stop offset="100%" stopColor="currentColor" stopOpacity="0" />
          </linearGradient>
          <linearGradient id="breezeGradB" x1="0%" y1="0%" x2="100%" y2="0%">
            <stop offset="0%" stopColor="currentColor" stopOpacity="0" />
            <stop offset="50%" stopColor="currentColor" stopOpacity="0.25" />
            <stop offset="100%" stopColor="currentColor" stopOpacity="0" />
          </linearGradient>
        </defs>
      </svg>

      {/* Left Foreground Painterly Trees (swaying gently in the breeze, framing hero clouds) */}
      <svg
        className="tree-grove tree-grove-left absolute top-[150px] left-[-46px] w-[300px] sm:top-[120px] sm:w-[400px] lg:top-[110px] lg:w-[470px]"
        viewBox="0 0 460 560"
        fill="none"
      >
        {/* Distant background tree */}
        <g className="tree-sway-slow" style={{ transformOrigin: "105px 550px" }}>
          <path
            d="M96 560 C99 460, 102 375, 110 275 L122 275 C116 375, 118 460, 126 560 Z"
            className="tree-trunk-far"
          />
          <g className="canopy-rustle-1" style={{ transformOrigin: "115px 275px" }}>
            <ellipse cx="115" cy="235" rx="92" ry="74" className="tree-foliage-far" />
            <ellipse cx="64" cy="260" rx="64" ry="52" className="tree-foliage-far" />
            <ellipse cx="170" cy="262" rx="68" ry="50" className="tree-foliage-far" />
            <ellipse cx="118" cy="186" rx="62" ry="48" className="tree-foliage-far" />
          </g>
        </g>

        {/* Main left hero tree */}
        <g className="tree-sway-med" style={{ transformOrigin: "64px 555px" }}>
          <path
            d="M44 560 C52 450, 56 340, 62 215 C64 185, 76 185, 78 215 C82 335, 88 445, 100 560 Z"
            className="tree-trunk-near"
          />
          <path
            d="M68 315 C102 288, 132 268, 162 246"
            strokeWidth="10"
            strokeLinecap="round"
            className="tree-branch-near"
          />
          <g className="canopy-rustle-2" style={{ transformOrigin: "72px 235px" }}>
            <ellipse cx="78" cy="192" rx="108" ry="86" className="tree-foliage-near" />
            <ellipse cx="164" cy="222" rx="82" ry="62" className="tree-foliage-near" />
            <ellipse cx="30" cy="238" rx="76" ry="60" className="tree-foliage-near" />
            <ellipse cx="102" cy="132" rx="72" ry="56" className="tree-foliage-highlight" />
            <ellipse cx="176" cy="196" rx="48" ry="36" className="tree-foliage-highlight" />
          </g>
        </g>

        {/* Low foreground sapling / bush */}
        <g className="tree-sway-fast" style={{ transformOrigin: "215px 555px" }}>
          <path
            d="M208 560 C210 500, 214 450, 222 398 L230 400 C224 454, 224 504, 228 560 Z"
            className="tree-trunk-far"
          />
          <ellipse cx="226" cy="376" rx="64" ry="48" className="tree-foliage-mid" />
          <ellipse cx="272" cy="404" rx="52" ry="38" className="tree-foliage-mid" />
        </g>
      </svg>

      {/* Right Foreground Painterly Trees (mirrored organic grove swaying in phase) */}
      <svg
        className="tree-grove tree-grove-right absolute top-[160px] right-[-46px] w-[300px] sm:top-[130px] sm:w-[400px] lg:top-[120px] lg:w-[470px]"
        viewBox="0 0 460 560"
        fill="none"
      >
        {/* Distant background tree */}
        <g className="tree-sway-slow-alt" style={{ transformOrigin: "345px 550px" }}>
          <path
            d="M336 560 C340 462, 344 380, 350 282 L362 282 C358 380, 360 462, 366 560 Z"
            className="tree-trunk-far"
          />
          <g className="canopy-rustle-2" style={{ transformOrigin: "352px 282px" }}>
            <ellipse cx="348" cy="240" rx="94" ry="74" className="tree-foliage-far" />
            <ellipse cx="290" cy="268" rx="66" ry="50" className="tree-foliage-far" />
            <ellipse cx="404" cy="262" rx="66" ry="52" className="tree-foliage-far" />
            <ellipse cx="342" cy="190" rx="62" ry="46" className="tree-foliage-far" />
          </g>
        </g>

        {/* Main right hero tree */}
        <g className="tree-sway-med-alt" style={{ transformOrigin: "396px 555px" }}>
          <path
            d="M366 560 C376 445, 384 338, 388 214 C390 184, 404 184, 406 214 C410 338, 416 446, 424 560 Z"
            className="tree-trunk-near"
          />
          <path
            d="M394 318 C362 292, 330 272, 298 250"
            strokeWidth="10"
            strokeLinecap="round"
            className="tree-branch-near"
          />
          <g className="canopy-rustle-1" style={{ transformOrigin: "388px 236px" }}>
            <ellipse cx="384" cy="196" rx="108" ry="86" className="tree-foliage-near" />
            <ellipse cx="296" cy="226" rx="82" ry="62" className="tree-foliage-near" />
            <ellipse cx="430" cy="242" rx="74" ry="58" className="tree-foliage-near" />
            <ellipse cx="358" cy="136" rx="70" ry="54" className="tree-foliage-highlight" />
            <ellipse cx="286" cy="200" rx="46" ry="34" className="tree-foliage-highlight" />
          </g>
        </g>

        {/* Low foreground sapling */}
        <g className="tree-sway-fast-alt" style={{ transformOrigin: "242px 555px" }}>
          <path
            d="M236 560 C238 504, 240 454, 246 400 L254 402 C250 456, 250 506, 254 560 Z"
            className="tree-trunk-far"
          />
          <ellipse cx="238" cy="380" rx="62" ry="46" className="tree-foliage-mid" />
          <ellipse cx="192" cy="408" rx="50" ry="36" className="tree-foliage-mid" />
        </g>
      </svg>

      {/* Floating atmospheric particles (light motes, firefly sparks, drifting petals) */}
      <div className="absolute inset-0">
        {PARTICLES.map((p) => (
          <span
            key={p.id}
            className={`hero-particle hero-particle-${p.kind}`}
            style={{
              left: p.left,
              top: p.top,
              width: p.kind === "petal" ? `${p.size * 1.45}px` : `${p.size}px`,
              height: `${p.size}px`,
              backgroundColor: p.colorVar,
              animationDuration: p.duration,
              animationDelay: p.delay,
              ["--drift-x" as string]: p.driftX,
              ["--drift-y" as string]: p.driftY,
            }}
          />
        ))}
      </div>
    </div>
  );
}
