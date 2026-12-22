export interface ShowcasePhoto {
  readonly id: string;
  readonly frame: string;
  readonly title: string;
  readonly location: string;
  readonly src: string;
  readonly width: number;
  readonly height: number;
  readonly accent: "taro" | "matcha" | "butter" | "coral" | "sky";
}

export const EDGE_CDN_URL =
  "https://wasmshake-edge-image-transform.cyb3ristic.workers.dev";

const GALLERY_ORIGIN =
  "https://raw.githubusercontent.com/Cyberistic/wasmshake/main/examples/masonry-start/public/gallery";

export const SHOWCASE_PHOTOS: readonly ShowcasePhoto[] = [
  {
    id: "nb01",
    frame: "01",
    title: "Shaking the Gem Tree",
    location: "832×1248 · Odin DCT 1/2",
    src: `${GALLERY_ORIGIN}/02-gem-tree-shake.jpg`,
    width: 832,
    height: 1248,
    accent: "taro",
  },
  {
    id: "nb02",
    frame: "02",
    title: "Taro Boba Mascot",
    location: "1024×1024 · Odin DCT 1/2",
    src: `${GALLERY_ORIGIN}/01-taro-mascot.jpg`,
    width: 1024,
    height: 1024,
    accent: "matcha",
  },
  {
    id: "nb03",
    frame: "03",
    title: "Cat Boba Barista",
    location: "864×1152 · Odin DCT 1/2",
    src: `${GALLERY_ORIGIN}/10-cat-boba-bar.jpg`,
    width: 864,
    height: 1152,
    accent: "butter",
  },
  {
    id: "nb04",
    frame: "04",
    title: "Retro Coding Desk",
    location: "1344×756 · Odin DCT 1/2",
    src: `${GALLERY_ORIGIN}/08-retro-desk.jpg`,
    width: 1344,
    height: 756,
    accent: "coral",
  },
  {
    id: "nb05",
    frame: "05",
    title: "Edge Cloud Lighthouse",
    location: "1024×1024 · Odin DCT 1/2",
    src: `${GALLERY_ORIGIN}/03-edge-lighthouse.jpg`,
    width: 1024,
    height: 1024,
    accent: "sky",
  },
  {
    id: "nb06",
    frame: "06",
    title: "Polaroid Prism Boba",
    location: "864×1152 · Odin DCT 1/2",
    src: `${GALLERY_ORIGIN}/05-polaroid-prism.jpg`,
    width: 864,
    height: 1152,
    accent: "taro",
  },
  {
    id: "nb07",
    frame: "07",
    title: "Shiba Boba Vending",
    location: "1152×864 · Odin DCT 1/2",
    src: `${GALLERY_ORIGIN}/04-shiba-vending.jpg`,
    width: 1152,
    height: 864,
    accent: "matcha",
  },
  {
    id: "nb08",
    frame: "08",
    title: "Edge Express Train",
    location: "1152×864 · Odin DCT 1/2",
    src: `${GALLERY_ORIGIN}/09-edge-train.jpg`,
    width: 1152,
    height: 864,
    accent: "butter",
  },
  {
    id: "nb09",
    frame: "09",
    title: "Taro Vinyl Groove",
    location: "1024×1024 · Odin DCT 1/2",
    src: `${GALLERY_ORIGIN}/07-taro-vinyl.jpg`,
    width: 1024,
    height: 1024,
    accent: "coral",
  },
  {
    id: "nb10",
    frame: "10",
    title: "WasmShake Hero",
    location: "1344×756 · Odin DCT 1/2",
    src: `${GALLERY_ORIGIN}/06-wasmshake-hero.jpg`,
    width: 1344,
    height: 756,
    accent: "sky",
  },
  {
    id: "nb11",
    frame: "11",
    title: "Alpine Photo (Progressive)",
    location: "1200×1600 · MozJPEG Fallback",
    src: "https://picsum.photos/id/10/1200/1600.jpg",
    width: 1200,
    height: 1600,
    accent: "taro",
  },
  {
    id: "nb12",
    frame: "12",
    title: "Noir Hound (Progressive)",
    location: "1280×960 · MozJPEG Fallback",
    src: "https://picsum.photos/id/237/1280/960.jpg",
    width: 1280,
    height: 960,
    accent: "matcha",
  },
];
