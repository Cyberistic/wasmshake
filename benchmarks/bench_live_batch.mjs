#!/usr/bin/env node
// Live 12-image concurrent Masonry Batch & Cloudflare CDN Cache Benchmark
// Usage: node benchmarks/bench_live_batch.mjs [worker_base_url]

import { performance } from "node:perf_hooks";

const BASE = (process.argv[2] ?? "https://wasmshake-edge-image-transform.cyb3ristic.workers.dev").replace(/\/+$/, "");

const PHOTOS = [
  [10, 1200, 1600], [11, 1280, 800],  [12, 1200, 1400], [13, 1200, 900],
  [14, 1080, 1620], [15, 1200, 1200], [16, 1280, 720],  [17, 1000, 1400],
  [18, 1200, 850],  [19, 1080, 1500], [20, 1200, 900],  [237, 1280, 960],
];

const nonce = Date.now();
const urls = PHOTOS.map(
  ([id, w, h]) =>
    `${BASE}/image/https://picsum.photos/id/${id}/${w}/${h}.jpg?width=480&quality=80&format=webp&thumbhash=1&bench=${nonce}`,
);

async function runBatch(label) {
  const t0 = performance.now();
  const rows = await Promise.all(
    urls.map(async (u) => {
      const s = performance.now();
      const res = await fetch(u, { headers: { accept: "image/webp,*/*" } });
      const buf = await res.arrayBuffer();
      return {
        status: res.status,
        ms: performance.now() - s,
        bytes: buf.byteLength,
        xCache: res.headers.get("x-cache"),
        cfCache: res.headers.get("cf-cache-status"),
        cors: res.headers.get("access-control-allow-origin"),
        hasThumbHash: Boolean(res.headers.get("x-thumbhash")),
      };
    }),
  );
  const wallMs = performance.now() - t0;
  const times = rows.map((r) => r.ms).sort((a, b) => a - b);
  const ok = rows.filter((r) => r.status === 200).length;
  const xHits = rows.filter((r) => r.xCache === "HIT").length;
  const cfHits = rows.filter((r) => r.cfCache === "HIT").length;
  const thCount = rows.filter((r) => r.hasThumbHash).length;
  const totalKB = (rows.reduce((a, r) => a + r.bytes, 0) / 1024).toFixed(1);
  console.log(
    `${label}: wall=${wallMs.toFixed(0)}ms | ok=${ok}/${urls.length} | cf-cache HIT=${cfHits}/${urls.length} | x-cache HIT=${xHits}/${urls.length} | thumbhash=${thCount}/${urls.length} | p50=${times[Math.floor(times.length / 2)].toFixed(0)}ms p95=${times[times.length - 1].toFixed(0)}ms | total=${totalKB} KB`,
  );
  return { label, wallMs, ok, cfHits, xHits, thCount, totalKB };
}

console.log(`Benchmarking ${BASE} (${urls.length} concurrent masonry images)...`);
await runBatch("Batch #1 (12 concurrent COLD MISS)");
await runBatch("Batch #2 (12 concurrent CDN HIT)");
await runBatch("Batch #3 (12 concurrent CDN HIT)");
