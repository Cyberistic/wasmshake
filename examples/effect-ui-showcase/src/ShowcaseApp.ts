import { Schema } from "effect";
import { Command, Component, UiSchema } from "effect/ui";
import { Html } from "effect/ui/html";
import { Switch } from "effect/ui/kit";
import {
  EdgeImageComponent,
  ImageFormatSchema,
} from "@wasmshake/image-transform-effect/ui";
import { BatchTelemetrySchema, ProbeCdnBatch } from "./commands";
import { EDGE_CDN_URL, SHOWCASE_PHOTOS, type ShowcasePhoto } from "./photos";

const BOOT_TIME_MS = typeof performance !== "undefined" ? performance.now() : 0;

function formatElapsedMs(): string {
  const delta = Math.max(
    0,
    Math.round((typeof performance !== "undefined" ? performance.now() : 0) - BOOT_TIME_MS),
  );
  const secs = Math.floor(delta / 1000);
  const ms = String(delta % 1000).padStart(3, "0");
  return `+${String(secs).padStart(2, "0")}.${ms}s`;
}

const ThemeSchema = Schema.Literals(["light", "dark"]);
const MaxWidthSchema = Schema.Literals([480, 640, 960, 1280]);

const CardMetaSchema = Schema.Struct({
  thumbhash: Schema.NullOr(Schema.String),
  cacheStatus: Schema.NullOr(Schema.String),
  cfCacheStatus: Schema.NullOr(Schema.String),
  loaded: Schema.Boolean,
  failed: Schema.Boolean,
});

type CardMeta = typeof CardMetaSchema.Type;

const TimelineEntrySchema = Schema.Struct({
  seq: Schema.Number,
  at: Schema.String,
  tag: Schema.String,
  detail: Schema.String,
  tone: Schema.Literals(["taro", "matcha", "butter", "coral", "sky"]),
});

type TimelineEntry = typeof TimelineEntrySchema.Type;

export const ShowcaseModelSchema = Schema.Struct({
  format: ImageFormatSchema,
  maxWidth: MaxWidthSchema,
  quality: Schema.Number,
  imageOpacity: Schema.Number,
  useThumbhash: Schema.Boolean,
  theme: ThemeSchema,
  generation: Schema.Number,
  cards: Schema.Record(Schema.String, CardMetaSchema),
  batchStats: Schema.NullOr(BatchTelemetrySchema),
  batchError: Schema.NullOr(Schema.String),
  timeline: Schema.Array(TimelineEntrySchema),
  timelineOpen: Schema.Boolean,
  seq: Schema.Number,
});

export type ShowcaseModel = typeof ShowcaseModelSchema.Type;

export const ShowcaseMessage = UiSchema.TaggedEnum({
  SelectedFormat: { format: ImageFormatSchema },
  SelectedMaxWidth: { maxWidth: MaxWidthSchema },
  UpdatedQuality: { quality: Schema.Number },
  UpdatedImageOpacity: { opacity: Schema.Number, commit: Schema.Boolean },
  ToggledThumbHash: { enabled: Schema.Boolean },
  ToggledTheme: { dark: Schema.Boolean },
  RequestedBatchProbe: {},
  CompletedBatchProbe: { stats: BatchTelemetrySchema },
  FailedBatchProbe: { reason: Schema.String },
  ImageMetaLoaded: {
    id: Schema.String,
    thumbhash: Schema.String,
    cacheStatus: Schema.NullOr(Schema.String),
    cfCacheStatus: Schema.NullOr(Schema.String),
  },
  ImageLoaded: {
    id: Schema.String,
    thumbhash: Schema.NullOr(Schema.String),
  },
  ImageFailed: {
    id: Schema.String,
    reason: Schema.String,
  },
  ClearedTimeline: {},
  ToggledTimeline: {},
});

export type ShowcaseMessage = typeof ShowcaseMessage.Type;

const MAX_TIMELINE_ENTRIES = 50;

function pushTimeline(
  model: ShowcaseModel,
  tag: string,
  detail: string,
  tone: TimelineEntry["tone"],
): { readonly seq: number; readonly timeline: readonly TimelineEntry[] } {
  const nextSeq = model.seq + 1;
  const entry: TimelineEntry = {
    seq: nextSeq,
    at: formatElapsedMs(),
    tag,
    detail,
    tone,
  };
  return {
    seq: nextSeq,
    timeline: [entry, ...model.timeline].slice(0, MAX_TIMELINE_ENTRIES),
  };
}

function breakpointsForMaxWidth(maxWidth: number): readonly number[] {
  const all = [320, 480, 640, 960, 1280];
  return all.filter((w) => w <= maxWidth);
}

function KitSwitch<M>(
  h: Html.H<M>,
  options: {
    readonly label: string;
    readonly checked: boolean;
    readonly testId: string;
    readonly onToggle: (checked: boolean) => M;
  },
) {
  return Switch(h, {
    props: { checked: options.checked },
    onToggle: ({ checked }) => options.onToggle(checked),
    view: (parts) =>
      h.label.class("kit-switch-label nb-box-sm mono").children(
        parts.root(h.button.class("eui-switch").attr("data-testid", options.testId)).children(
          parts.thumb(h.span.class("eui-switch-thumb")),
        ),
        options.label,
      ),
  });
}

function renderCard(
  h: Html.H<ShowcaseMessage>,
  model: ShowcaseModel,
  photo: ShowcasePhoto,
  index: number,
) {
  const card = model.cards[photo.id];
  const breakpoints = breakpointsForMaxWidth(model.maxWidth);
  const badgeClass = `card-badge nb-box-sm mono bg-${photo.accent}`;

  return h.figure
    .key(`${photo.id}`)
    .class("masonry-card nb-box")
    .style({ animationDelay: `${Math.min(index * 35, 360)}ms` })
    .children(
      h.div.class("card-media").children(
        EdgeImageComponent(h, {
          key: `${photo.id}:${model.generation}:${model.format}:${model.maxWidth}:${model.quality}:${model.useThumbhash ? "th" : "raw"}`,
          props: {
            src: photo.src,
            alt: photo.title,
            // stored with the photo record, so the blur is in the first render (no request needed)
            thumbhash: model.useThumbhash ? photo.thumbhash : undefined,
            cdnUrl: EDGE_CDN_URL,
            width: Math.min(photo.width, model.maxWidth),
            height: Math.round(
              Math.min(photo.width, model.maxWidth) * (photo.height / photo.width),
            ),
            aspectRatio: photo.width / photo.height,
            layout: "fullWidth",
            fit: "scale-down",
            quality: model.quality,
            format: model.format,
            breakpoints,
            sizes:
              "(min-width: 1400px) 24vw, (min-width: 1024px) 32vw, (min-width: 640px) 48vw, 96vw",
            priority: index < 4,
            placeholder: model.useThumbhash ? "thumbhash" : "empty",
            imageOpacity: model.imageOpacity,
          },
          onEmit: {
            MetaLoaded: (ev) =>
              ShowcaseMessage.ImageMetaLoaded({
                id: photo.id,
                thumbhash: ev.thumbhash,
                cacheStatus: ev.cacheStatus,
                cfCacheStatus: ev.cfCacheStatus,
              }),
            Loaded: (ev) =>
              ShowcaseMessage.ImageLoaded({
                id: photo.id,
                thumbhash: ev.thumbhash,
              }),
            Failed: (ev) =>
              ShowcaseMessage.ImageFailed({
                id: photo.id,
                reason: ev.reason,
              }),
          },
        }),
        h.span.class(badgeClass).children(`${photo.frame} · effect/ui`),
      ),
      h.figcaption.class("card-caption").children(
        h.div.children(
          h.div.class("card-title").children(photo.title),
          h.div.class("card-loc mono").children(photo.location),
        ),
        card?.failed
          ? h.span.class("status-chip mono bg-coral").children("ERR")
          : card?.thumbhash
            ? h.span
                .class("status-chip mono bg-matcha")
                .attr("title", `ThumbHash: ${card.thumbhash} · CF: ${card.cfCacheStatus ?? "n/a"}`)
                .children(
                  card.cfCacheStatus === "HIT"
                    ? `TH:${card.thumbhash.slice(0, 6)} · HIT`
                    : `TH:${card.thumbhash.slice(0, 6)}`,
                )
            : h.span
                .class("status-chip mono bg-butter")
                .children(card?.loaded ? "READY" : "EDGE…"),
      ),
    );
}

export const ShowcaseAppNoDeps = Html.component({
  name: "WasmShakeEffectUiShowcase",
  model: ShowcaseModelSchema,
  message: ShowcaseMessage,
}).make({
  init: () => ({
    format: "auto" as const,
    maxWidth: 960 as const,
    quality: 82,
    imageOpacity: 1,
    useThumbhash: true,
    theme: "light" as const,
    generation: 0,
    cards: {},
    batchStats: null,
    batchError: null,
    timeline: [
      {
        seq: 1,
        at: "+00.000s",
        tag: "Mounted",
        detail: "WasmShakeEffectUiShowcase initialized (effect@4.2.1 · zero React)",
        tone: "taro" as const,
      },
    ],
    timelineOpen: true,
    seq: 1,
  }),
  update: {
    SelectedFormat: ($, { format }) => {
      const log = pushTimeline($.model, "SelectedFormat", `format="${format}"`, "matcha");
      return $.evolve({
        format,
        cards: {},
        generation: (g) => g + 1,
        ...log,
      });
    },
    SelectedMaxWidth: ($, { maxWidth }) => {
      const log = pushTimeline($.model, "SelectedMaxWidth", `maxWidth=${maxWidth}w`, "sky");
      return $.evolve({
        maxWidth,
        cards: {},
        generation: (g) => g + 1,
        ...log,
      });
    },
    UpdatedQuality: ($, { quality }) => {
      const clamped = Math.max(40, Math.min(95, Math.round(quality)));
      const log = pushTimeline($.model, "UpdatedQuality", `quality=${clamped}`, "butter");
      return $.evolve({
        quality: clamped,
        cards: {},
        generation: (g) => g + 1,
        ...log,
      });
    },
    UpdatedImageOpacity: ($, { opacity, commit }) => {
      const clamped = Math.max(0, Math.min(1, opacity));
      const pct = Math.round(clamped * 100);
      if (!commit) {
        return $.evolve({
          imageOpacity: clamped,
          useThumbhash: clamped < 1 ? true : $.model.useThumbhash,
        });
      }
      const log = pushTimeline(
        $.model,
        "UpdatedImageOpacity",
        `TH ↔ IMG blend=${pct}%`,
        "taro",
      );
      return $.evolve({
        imageOpacity: clamped,
        useThumbhash: clamped < 1 ? true : $.model.useThumbhash,
        ...log,
      });
    },
    ToggledThumbHash: ($, { enabled }) => {
      const log = pushTimeline(
        $.model,
        "ToggledThumbHash",
        `placeholder="${enabled ? "thumbhash" : "empty"}"`,
        "taro",
      );
      return $.evolve({
        useThumbhash: enabled,
        cards: {},
        generation: (g) => g + 1,
        ...log,
      });
    },
    ToggledTheme: ($, { dark }) => {
      const theme = dark ? ("dark" as const) : ("light" as const);
      const log = pushTimeline($.model, "ToggledTheme", `theme="${theme}"`, "taro");
      return $.evolve({ theme, ...log });
    },
    RequestedBatchProbe: ($) => {
      const log = pushTimeline(
        $.model,
        "RequestedBatchProbe",
        `12 images · concurrency=6 · fmt=${$.model.format} · q=${$.model.quality}`,
        "coral",
      );
      return $.evolve({ batchError: null, ...log }).run(
        ProbeCdnBatch.make({
          format: $.model.format,
          quality: $.model.quality,
        }).pipe(
          Command.match({
            onSuccess: (stats) => ShowcaseMessage.CompletedBatchProbe({ stats }),
            onFailure: (err) => ShowcaseMessage.FailedBatchProbe({ reason: err.reason }),
          }),
        ),
      );
    },
    CompletedBatchProbe: ($, { stats }) => {
      const log = pushTimeline(
        $.model,
        "CompletedBatchProbe",
        `${stats.wallMs}ms · CF-HIT ${stats.cfHits}/${stats.total} · W-HIT ${stats.workerHits}/${stats.total} · ${(stats.totalBytes / 1024).toFixed(1)}KB`,
        "matcha",
      );
      return $.evolve({
        batchStats: stats,
        batchError: null,
        ...log,
      });
    },
    FailedBatchProbe: ($, { reason }) => {
      const log = pushTimeline($.model, "FailedBatchProbe", reason, "coral");
      return $.evolve({ batchError: reason, ...log });
    },
    ImageMetaLoaded: ($, { id, thumbhash, cacheStatus, cfCacheStatus }) => {
      const prev = $.model.cards[id];
      const nextCard: CardMeta = {
        thumbhash,
        cacheStatus,
        cfCacheStatus,
        loaded: prev?.loaded ?? false,
        failed: false,
      };
      const log = pushTimeline(
        $.model,
        "ImageMetaLoaded",
        `${id} · TH:${thumbhash.slice(0, 7)} · CF:${cfCacheStatus ?? "MISS"}`,
        "sky",
      );
      return $.evolve({
        cards: { ...$.model.cards, [id]: nextCard },
        ...log,
      });
    },
    ImageLoaded: ($, { id, thumbhash }) => {
      const prev = $.model.cards[id];
      const nextCard: CardMeta = {
        thumbhash: thumbhash ?? prev?.thumbhash ?? null,
        cacheStatus: prev?.cacheStatus ?? null,
        cfCacheStatus: prev?.cfCacheStatus ?? null,
        loaded: true,
        failed: false,
      };
      const log = pushTimeline($.model, "ImageLoaded", `${id} painted`, "matcha");
      return $.evolve({
        cards: { ...$.model.cards, [id]: nextCard },
        ...log,
      });
    },
    ImageFailed: ($, { id, reason }) => {
      const prev = $.model.cards[id];
      const nextCard: CardMeta = {
        thumbhash: prev?.thumbhash ?? null,
        cacheStatus: prev?.cacheStatus ?? null,
        cfCacheStatus: prev?.cfCacheStatus ?? null,
        loaded: true,
        failed: true,
      };
      const log = pushTimeline($.model, "ImageFailed", `${id} · ${reason}`, "coral");
      return $.evolve({
        cards: { ...$.model.cards, [id]: nextCard },
        ...log,
      });
    },
    ClearedTimeline: ($) =>
      $.evolve({
        timeline: [],
      }),
    ToggledTimeline: ($) =>
      $.evolve({
        timelineOpen: (open) => !open,
      }),
  },
  view: (h, model) => {
    const loadedCount = Object.values(model.cards).filter((c) => c.loaded).length;
    const isProbing = h.isRunning(ProbeCdnBatch);

    return h.div
      .class("app-shell")
      .attr("data-theme", model.theme)
      .children(
        h.div.class("container").children(
          // Hero Card
          h.header.class("hero-card nb-box").children(
            h.div.class("hero-top").children(
              h.div.class("hero-brand").children(
                h.div.class("hero-avatar nb-box-sm").children(
                  h.img.attrs({
                    src: "/wasmshake-taro-logo.jpg",
                    alt: "WasmShake Boba Taro Mascot",
                    width: "88",
                    height: "88",
                  }),
                ),
                h.div.children(
                  h.div.class("badge-row").children(
                    h.span.class("pill nb-box-sm mono bg-taro").children("effect@4.2.1 · effect/ui"),
                    h.span.class("pill nb-box-sm mono bg-matcha").children("ZERO REACT · ZERO TANSTACK"),
                    h.span.class("pill nb-box-sm mono bg-butter").children("7.18 MB → 770.8 KiB gz"),
                  ),
                  h.h1.class("hero-title").children(
                    "WasmShake ",
                    h.span.class("hero-chip").children("Effect UI"),
                  ),
                  h.p.class("hero-sub").children(
                    "Pure Elm-Architecture ",
                    h.strong("Html.component"),
                    " + ",
                    h.strong("UiSchema.TaggedEnum"),
                    " + ",
                    h.strong("Command.Service"),
                    " driving 5 tree-shaken Wasm codecs & a 4.7 KiB Odin SIMD128 DCT JPEG decoder on Cloudflare Workers.",
                  ),
                ),
              ),
              h.div.class("hero-actions").children(
                h.a
                  .class("nb-btn bg-ink")
                  .attrs({
                    href: "https://github.com/sudo-kw/wasmshake",
                    target: "_blank",
                    rel: "noreferrer",
                  })
                  .children("GitHub ↗"),
                h.a
                  .class("nb-btn bg-coral")
                  .attrs({
                    href: `${EDGE_CDN_URL}/healthz`,
                    target: "_blank",
                    rel: "noreferrer",
                  })
                  .children("Worker /healthz ↗"),
              ),
            ),

            // 4 Craft Benchmark Pills
            h.div.class("stats-grid").children(
              h.div.class("stat-card nb-box-sm bg-matcha").children(
                h.div.class("stat-label mono").children("HD 720p → WebP"),
                h.div.class("stat-value").children("18.0 ms"),
                h.div.class("stat-note mono").children("3.6× faster · Odin DCT"),
              ),
              h.div.class("stat-card nb-box-sm bg-butter").children(
                h.div.class("stat-label mono").children("12 MP → 800w + TH"),
                h.div.class("stat-value").children("43.3 ms"),
                h.div.class("stat-note mono").children("4.7× faster · beats libvips"),
              ),
              h.div.class("stat-card nb-box-sm bg-taro").children(
                h.div.class("stat-label mono").children("Effect UI Runtime"),
                h.div.class("stat-value").children("0 KB React"),
                h.div.class("stat-note mono").children("Html.component + effect/ui/kit"),
              ),
              h.div.class("stat-card nb-box-sm bg-coral").children(
                h.div.class("stat-label mono").children("Zero Docker RAM"),
                h.div.class("stat-value").children("76.8 MiB"),
                h.div.class("stat-note mono").children("of 128 MiB Workers cap"),
              ),
            ),
          ),

          // Control Deck
          h.section.class("control-deck nb-box").attr("aria-label", "Image transform controls").children(
            h.div.class("control-group").children(
              // Format Selector
              h.div.class("seg-group mono").children(
                h.span.class("seg-label").children("FMT:"),
                (["auto", "webp", "avif", "jpeg"] as const).map((fmt) =>
                  h.button
                    .key(fmt)
                    .class("nb-btn seg-btn", model.format === fmt ? "bg-matcha" : "bg-surface")
                    .attrs({
                      type: "button",
                      "aria-pressed": `${model.format === fmt}`,
                      "data-testid": `fmt-${fmt}`,
                    })
                    .on("click", ShowcaseMessage.SelectedFormat({ format: fmt }))
                    .children(fmt),
                ),
              ),

              // Max Width Selector
              h.div.class("seg-group mono").children(
                h.span.class("seg-label").children("MAX W:"),
                ([480, 640, 960, 1280] as const).map((w) =>
                  h.button
                    .key(String(w))
                    .class("nb-btn seg-btn", model.maxWidth === w ? "bg-sky" : "bg-surface")
                    .attrs({
                      type: "button",
                      "aria-pressed": `${model.maxWidth === w}`,
                      "data-testid": `width-${w}`,
                    })
                    .on("click", ShowcaseMessage.SelectedMaxWidth({ maxWidth: w }))
                    .children(`${w}w`),
                ),
              ),

              // Quality Slider
              h.label.class("quality-box nb-box-sm mono").children(
                h.span.children(`Q${model.quality}`),
                h.input
                  .class("quality-slider")
                  .attrs({
                    type: "range",
                    min: "40",
                    max: "95",
                    step: "5",
                    "aria-label": "Image quality",
                    "data-testid": "quality-slider",
                  })
                  .value(String(model.quality))
                  .on("change", ({ value }) => {
                    const parsed = Number(value);
                    return Number.isFinite(parsed)
                      ? ShowcaseMessage.UpdatedQuality({ quality: parsed })
                      : undefined;
                  }),
              ),

              // ThumbHash ↔ Image Opacity Slider
              h.label.class("quality-box nb-box-sm mono").children(
                h.span.children("TH"),
                h.input
                  .class("quality-slider")
                  .attrs({
                    type: "range",
                    min: "0",
                    max: "100",
                    step: "1",
                    "aria-label": "Opacity between ThumbHash and image",
                    "data-testid": "opacity-slider",
                  })
                  .value(String(Math.round(model.imageOpacity * 100)))
                  .on("input", ({ value }) => {
                    const parsed = Number(value);
                    return Number.isFinite(parsed)
                      ? ShowcaseMessage.UpdatedImageOpacity({
                          opacity: parsed / 100,
                          commit: false,
                        })
                      : undefined;
                  })
                  .on("change", ({ value }) => {
                    const parsed = Number(value);
                    return Number.isFinite(parsed)
                      ? ShowcaseMessage.UpdatedImageOpacity({
                          opacity: parsed / 100,
                          commit: true,
                        })
                      : undefined;
                  }),
                h.span.class("fixed-num").style({ width: "5.2em", whiteSpace: "nowrap" }).children(`IMG ${Math.round(model.imageOpacity * 100)}%`),
              ),

              // ThumbHash Kit Switch
              KitSwitch(h, {
                label: "ThumbHash",
                checked: model.useThumbhash,
                testId: "toggle-thumbhash",
                onToggle: (enabled) => ShowcaseMessage.ToggledThumbHash({ enabled }),
              }),

              // Dark / Light Theme Kit Switch
              KitSwitch(h, {
                label: model.theme === "dark" ? "Dark" : "Light",
                checked: model.theme === "dark",
                testId: "toggle-theme",
                onToggle: (dark) => ShowcaseMessage.ToggledTheme({ dark }),
              }),
            ),

            h.div.class("control-group").children(
              h.span.class("mono fixed-num").style({ fontSize: "0.75rem", fontWeight: "600", width: "8em" }).children(
                `LOADED ${loadedCount}/${SHOWCASE_PHOTOS.length}`,
              ),
              h.button
                .class("nb-btn probe-btn bg-coral")
                .attrs({
                  type: "button",
                  "data-testid": "probe-batch-btn",
                })
                .disabled(isProbing)
                .on("click", ShowcaseMessage.RequestedBatchProbe())
                .children(isProbing ? "Running Effect Command…" : "Probe Cloudflare CDN Batch"),
            ),
          ),

          // Live CDN Batch Probe Telemetry Banner
          // One fixed-height slot for probe results, errors and the idle hint (no layout shift)
          model.batchStats !== null
            ? h.div
                .class("telemetry-banner nb-box-sm mono bg-matcha")
                .attr("data-testid", "cdn-batch-telemetry")
                .children(
                  h.span.children(
                    `● LIVE CLOUDFLARE CDN BATCH (EFFECT COMMAND · FMT=${model.batchStats.format.toUpperCase()} Q=${model.batchStats.quality})`,
                  ),
                  h.span.children(
                    `WALL: ${model.batchStats.wallMs} ms · CF-CDN HIT: ${model.batchStats.cfHits}/${model.batchStats.total} · WORKER CACHE HIT: ${model.batchStats.workerHits}/${model.batchStats.total} · META: ${(model.batchStats.totalBytes / 1024).toFixed(1)} KB`,
                  ),
                )
            : model.batchError !== null
              ? h.div
                  .class("telemetry-banner nb-box-sm mono bg-coral")
                  .attr("role", "alert")
                  .children(`Batch probe failed: ${model.batchError}`)
              : h.div
                  .class("telemetry-banner nb-box-sm mono")
                  .attr("data-testid", "cdn-batch-telemetry")
                  .children(`CLOUDFLARE CDN BATCH · press probe to fetch all ${SHOWCASE_PHOTOS.length} images at once`),

          // Live Elm-Architecture Message Timeline Panel
          h.section
            .class("timeline-panel nb-box")
            .attr("aria-label", "Elm Architecture Message Timeline")
            .children(
              h.div.class("timeline-header mono").children(
                h.div.class("timeline-title").children(
                  h.span.class("pulse-dot"),
                  h.span.children("LIVE ELM-ARCHITECTURE MESSAGE TIMELINE"),
                  h.span
                    .class("pill bg-taro")
                    .style({ padding: "0.08rem 0.48rem", fontSize: "0.65rem" })
                    .children(`${model.seq} dispatched`),
                ),
                h.div.class("timeline-actions").children(
                  h.button
                    .class("timeline-mini-btn")
                    .attr("type", "button")
                    .on("click", ShowcaseMessage.ClearedTimeline())
                    .children("Clear"),
                ),
              ),
              h.div
                  .class("timeline-list mono")
                  .attr("data-testid", "message-timeline")
                  .children(
                    model.timeline.length === 0
                      ? h.div.class("timeline-empty").children(
                          "Timeline cleared — click any format, slider, switch, or Probe button to watch pure TEA Messages flow.",
                        )
                      : model.timeline.map((entry) =>
                          h.div.key(String(entry.seq)).class("timeline-row").children(
                            h.span.class("timeline-seq").children(`#${entry.seq}`),
                            h.span.class("timeline-time").children(entry.at),
                            h.span
                              .class(`timeline-tag bg-${entry.tone}`)
                              .children(entry.tag),
                            h.span.class("timeline-detail").children(entry.detail),
                          ),
                        ),
                  ),
            ),

          // Live Edge Image Masonry Grid
          h.main.class("masonry-section").children(
            h.div.class("masonry-grid").children(
              SHOWCASE_PHOTOS.map((photo, idx) => renderCard(h, model, photo, idx)),
            ),
          ),

          h.footer.class("footer-note mono").children(
            "Powered by @wasmshake/image-transform-effect/ui · effect@4.2.1 (effect/ui · effect/ui/html · effect/ui/kit) · Cloudflare Edge Image Worker",
          ),
        ),
      );
  },
});

export const ShowcaseApp = ShowcaseAppNoDeps.pipe(
  Component.provide(ProbeCdnBatch.layer),
);
