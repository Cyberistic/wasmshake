# `@wasmshake/image-transform-tanstack`

Zero-CLS responsive `<Image />` component with built-in **ThumbHash** blur-up, interactive opacity crossfade, and **TanStack Query** SSR prefetching — built for Cloudflare Workers Free-Tier Edge Image Optimization.

- **Live Demo:** [wasmshake-masonry-demo.cyb3ristic.workers.dev](https://wasmshake-masonry-demo.cyb3ristic.workers.dev)
- **Site & Docs:** [wasmshake.sudokw.com](https://wasmshake.sudokw.com) · [GitHub](https://github.com/Cyberistic/wasmshake)

## Install

```bash
npm install @wasmshake/image-transform-tanstack
```

## Quick Example

```tsx
import { Image } from "@wasmshake/image-transform-tanstack";

export function Photo() {
  return (
    <Image
      src="https://example.com/photo.jpg"
      alt="Shiba Boba"
      width={800}
      height={600}
      placeholder="thumbhash"
    />
  );
}
```
