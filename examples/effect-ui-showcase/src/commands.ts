import { Effect, Schema } from "effect";
import { Command } from "effect/ui";
import { ImageTransformer, makeImageTransformerLayer } from "@wasmshake/image-transform-effect";
import { ImageFormatSchema } from "@wasmshake/image-transform-effect/ui";
import { EDGE_CDN_URL, SHOWCASE_PHOTOS } from "./photos";

export const BatchTelemetrySchema = Schema.Struct({
  wallMs: Schema.Number,
  cfHits: Schema.Number,
  workerHits: Schema.Number,
  total: Schema.Number,
  totalBytes: Schema.Number,
  format: ImageFormatSchema,
  quality: Schema.Number,
});

export type BatchTelemetry = typeof BatchTelemetrySchema.Type;

export class BatchProbeError extends Schema.TaggedError<BatchProbeError>()(
  "BatchProbeError",
  {
    reason: Schema.String,
  },
) {}

/**
 * Effect UI `Command.Service` that runs a bounded-concurrency (`concurrency: 6`)
 * `Effect` fetch against all 12 gallery images via the live Cloudflare Edge Image Worker.
 */
export class ProbeCdnBatch extends Command.Service<ProbeCdnBatch>()(
  "showcase/ProbeCdnBatch",
  {
    args: {
      format: ImageFormatSchema,
      quality: Schema.Number,
    },
    success: BatchTelemetrySchema,
    error: BatchProbeError,
  },
) {
  static readonly layer = this.toLayer(
    Effect.succeed(({ format, quality }) =>
      Effect.gen(function* () {
        const t0 = performance.now();
        const freshLayer = makeImageTransformerLayer({
          cdnUrl: EDGE_CDN_URL,
          defaultConcurrency: 6,
        });

        const metas = yield* Effect.gen(function* () {
          const svc = yield* ImageTransformer;
          return yield* svc.prefetchBatch(
            SHOWCASE_PHOTOS.map((p) => p.src),
            {
              width: 120,
              quality: 70,
              format,
              concurrency: 6,
              fetchCache: "no-store",
            },
          );
        }).pipe(
          Effect.provide(freshLayer),
          Effect.mapError(
            (err) =>
              new BatchProbeError({
                reason:
                  err._tag === "ImageFetchError"
                    ? `Worker fetch failed (${err.status ?? "network"})`
                    : "Metadata decode failed",
              }),
          ),
        );

        return {
          wallMs: Math.round(performance.now() - t0),
          cfHits: metas.filter((m) => m.cfCacheStatus === "HIT").length,
          workerHits: metas.filter((m) => m.cacheStatus === "HIT").length,
          total: SHOWCASE_PHOTOS.length,
          totalBytes: metas.reduce((acc, m) => acc + m.bytes, 0),
          format,
          quality,
        };
      }),
    ),
  );
}
