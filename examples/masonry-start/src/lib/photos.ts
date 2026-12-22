export interface MasonryPhoto {
  readonly id: string;
  readonly frame: string;
  readonly title: string;
  readonly location: string;
  readonly src: string;
  readonly width: number;
  readonly height: number;
}

export const EDGE_CDN_URL =
  "https://wasmshake-edge-image-transform.cyb3ristic.workers.dev";

export const MASONRY_PHOTOS: readonly MasonryPhoto[] = [
  {
    id: "p01",
    frame: "01A",
    title: "Alpine Mist & Timber",
    location: "64°N · 1200×1600",
    src: "https://picsum.photos/id/10/1200/1600.jpg",
    width: 1200,
    height: 1600,
  },
  {
    id: "p02",
    frame: "02A",
    title: "Highland Valley",
    location: "57°N · 1280×800",
    src: "https://picsum.photos/id/11/1280/800.jpg",
    width: 1280,
    height: 800,
  },
  {
    id: "p03",
    frame: "03A",
    title: "Atlantic Shoreline",
    location: "41°N · 1200×1400",
    src: "https://picsum.photos/id/12/1200/1400.jpg",
    width: 1200,
    height: 1400,
  },
  {
    id: "p04",
    frame: "04A",
    title: "Pebble Drift",
    location: "43°N · 1200×900",
    src: "https://picsum.photos/id/13/1200/900.jpg",
    width: 1200,
    height: 900,
  },
  {
    id: "p05",
    frame: "05A",
    title: "Basalt Surf",
    location: "63°N · 1080×1620",
    src: "https://picsum.photos/id/14/1080/1620.jpg",
    width: 1080,
    height: 1620,
  },
  {
    id: "p06",
    frame: "06A",
    title: "Cascade Gorge",
    location: "45°N · 1200×1200",
    src: "https://picsum.photos/id/15/1200/1200.jpg",
    width: 1200,
    height: 1200,
  },
  {
    id: "p07",
    frame: "07A",
    title: "Pacific Fog Line",
    location: "37°N · 1280×720",
    src: "https://picsum.photos/id/16/1280/720.jpg",
    width: 1280,
    height: 720,
  },
  {
    id: "p08",
    frame: "08A",
    title: "Cedar Trail",
    location: "47°N · 1000×1400",
    src: "https://picsum.photos/id/17/1000/1400.jpg",
    width: 1000,
    height: 1400,
  },
  {
    id: "p09",
    frame: "09A",
    title: "Meadow Study",
    location: "51°N · 1200×850",
    src: "https://picsum.photos/id/18/1200/850.jpg",
    width: 1200,
    height: 850,
  },
  {
    id: "p10",
    frame: "10A",
    title: "Birch Bark Grain",
    location: "59°N · 1080×1500",
    src: "https://picsum.photos/id/19/1080/1500.jpg",
    width: 1080,
    height: 1500,
  },
  {
    id: "p11",
    frame: "11A",
    title: "Studio Desk Flatlay",
    location: "34°N · 1200×900",
    src: "https://picsum.photos/id/20/1200/900.jpg",
    width: 1200,
    height: 900,
  },
  {
    id: "p12",
    frame: "12A",
    title: "Noir Hound Portrait",
    location: "48°N · 1280×960",
    src: "https://picsum.photos/id/237/1280/960.jpg",
    width: 1280,
    height: 960,
  },
];
