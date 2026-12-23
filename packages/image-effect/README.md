# `@wasmshake/image-transform-effect`

Effect v4 & `effect/ui` (`Html.component`) Elm-Architecture responsive Image service, Schema, Layer, **ThumbHash** blur-up, and optional React adapter — built for Cloudflare Workers Free-Tier Edge Image Optimization.

- **Zero-React Live Demo:** [wasmshake-effect.sudokw.com](https://wasmshake-effect.sudokw.com)
- **Site & Docs:** [wasmshake.sudokw.com](https://wasmshake.sudokw.com) · [GitHub](https://github.com/sudo-kw/wasmshake)

## Install

```bash
npm install @wasmshake/image-transform-effect effect
```

## Entrypoints

- `@wasmshake/image-transform-effect` — Core Effect v4 `ImageTransformer` Service, `Layer`, `Schema`, URL builder, and pure TEA model/update.
- `@wasmshake/image-transform-effect/ui` — Native zero-React `effect/ui` `EdgeImageComponent` (`Html.component`) + `FetchImageMeta` `Command.Service`.
- `@wasmshake/image-transform-effect/react` — Optional `<EffectImage />` React adapter & `<ImageTransformerProvider />`.
- `@wasmshake/image-transform-effect/thumbhash` — Zero-dependency ThumbHash PNG decoder.
