export interface ShowcasePhoto {
  readonly id: string;
  /** precomputed once (store it next to the image in your DB/CMS) so the blur paints before any request */
  readonly thumbhash: string;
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


export const SHOWCASE_PHOTOS: readonly ShowcasePhoto[] = [
  {
    id: "nb01",
    frame: "01",
    title: "Brown Sugar Boba",
    location: "Unsplash · 1600×2400 JPEG",
    src: "https://images.unsplash.com/photo-1558857563-b371033873b8?w=1600&q=85&fm=jpg",
    thumbhash: "ZDoGLQagRzKQqskWymhkp3N/BaNk",
    width: 1600,
    height: 2400,
    accent: "taro",
  },
  {
    id: "nb02",
    frame: "02",
    title: "Poppy Field",
    location: "Unsplash · 1600×1067 JPEG",
    src: "https://images.unsplash.com/photo-1490750967868-88aa4486c946?w=1600&q=85&fm=jpg",
    thumbhash: "XbgFdZRoeGdUhnhwend6eHNwOAeH",
    width: 1600,
    height: 1067,
    accent: "matcha",
  },
  {
    id: "nb03",
    frame: "03",
    title: "Moraine Lake",
    location: "Unsplash · 1600×1067 JPEG",
    src: "https://images.unsplash.com/photo-1493246507139-91e8fad9978e?w=1600&q=85&fm=jpg",
    thumbhash: "GAgKHYoTeHZvZ3dud3d6iJJ/JPhn",
    width: 1600,
    height: 1067,
    accent: "butter",
  },
  {
    id: "nb04",
    frame: "04",
    title: "Taro Sunset",
    location: "Unsplash · 1600×1067 JPEG",
    src: "https://images.unsplash.com/photo-1475924156734-496f6cac6ec1?w=1600&q=85&fm=jpg",
    thumbhash: "5AYOHYRjeHefd4eHeIeHiISANwda",
    width: 1600,
    height: 1067,
    accent: "coral",
  },
  {
    id: "nb05",
    frame: "05",
    title: "Turquoise Bay",
    location: "Unsplash · 1600×1067 JPEG",
    src: "https://images.unsplash.com/photo-1501785888041-af3ef285b470?w=1600&q=85&fm=jpg",
    thumbhash: "oLcFFYgCZliPdZc/iKiWg/7GkfpJ",
    width: 1600,
    height: 1067,
    accent: "sky",
  },
  {
    id: "nb06",
    frame: "06",
    title: "Peach Shoreline",
    location: "Unsplash · 1600×1063 JPEG",
    src: "https://images.unsplash.com/photo-1507525428034-b723cf961d3e?w=1600&q=85&fm=jpg",
    thumbhash: "LQgGHYZfU5d4hXdpmCh5gI+D9yeJ",
    width: 1600,
    height: 1063,
    accent: "taro",
  },
  {
    id: "nb07",
    frame: "07",
    title: "Milky Way Ridge",
    location: "Unsplash · 1600×1067 JPEG",
    src: "https://images.unsplash.com/photo-1519681393784-d120267933ba?w=1600&q=85&fm=jpg",
    thumbhash: "0+YRHYJ5iIiJd3hgeHeXiouA+EYY",
    width: 1600,
    height: 1067,
    accent: "matcha",
  },
  {
    id: "nb08",
    frame: "08",
    title: "Tokyo Dusk",
    location: "Unsplash · 1600×1065 JPEG",
    src: "https://images.unsplash.com/photo-1513407030348-c983a97b98d8?w=1600&q=85&fm=jpg",
    thumbhash: "3aYNFYh3eHiPiIiGiDeIdnhwlQd3",
    width: 1600,
    height: 1065,
    accent: "butter",
  },
  {
    id: "nb09",
    frame: "09",
    title: "Aerial Waves",
    location: "Unsplash · 1600×2847 JPEG",
    src: "https://images.unsplash.com/photo-1540206395-68808572332f?w=1600&q=85&fm=jpg",
    thumbhash: "3KYJHAZlSIeYYKt1iGe6MJ4K8w==",
    width: 1600,
    height: 2847,
    accent: "coral",
  },
  {
    id: "nb10",
    frame: "10",
    title: "Fern Falls",
    location: "Unsplash · 1600×2400 JPEG",
    src: "https://images.unsplash.com/photo-1433086966358-54859d0ed716?w=1600&q=85&fm=jpg",
    thumbhash: "1egJFQIGuXp2l4iomHaId/dpYwGY",
    width: 1600,
    height: 2400,
    accent: "sky",
  },
  {
    id: "nb11",
    frame: "11",
    title: "Cliffside Sunrise",
    location: "Unsplash · 1600×953 JPEG",
    src: "https://images.unsplash.com/photo-1470071459604-3b5ec3a7fe05?w=1600&q=85&fm=jpg",
    thumbhash: "G/gNHIJmeHh/h4eYiISUMAhJRA==",
    width: 1600,
    height: 953,
    accent: "taro",
  },
  {
    id: "nb12",
    frame: "12",
    title: "Orange in the Woods",
    location: "Unsplash · 1600×2057 JPEG",
    src: "https://images.unsplash.com/photo-1525609004556-c46c7d6cf023?w=1600&q=85&fm=jpg",
    thumbhash: "kBgGDQIYZ3iHJ7foWHkHdwd4c2AX",
    width: 1600,
    height: 2057,
    accent: "matcha",
  },
];
