import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { registerHooks } from 'node:module';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { inflateSync } from 'node:zlib';

// Resolve extensionless relative `.ts` imports so `node --test` can import `src/*.ts` directly.
registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier.startsWith('./') || specifier.startsWith('../')) {
      if (!/\.[cm]?[jt]sx?$/.test(specifier) && context.parentURL) {
        const candidate = new URL(`${specifier}.ts`, context.parentURL);
        if (existsSync(fileURLToPath(candidate))) {
          return { url: candidate.href, shortCircuit: true };
        }
      }
    }
    return nextResolve(specifier, context);
  },
});

const {
  base64ToBytes,
  thumbHashToApproximateAspectRatio,
  thumbHashToDataURL,
  thumbHashToRGBA,
} = await import(pathToFileURL(fileURLToPath(new URL('../src/thumbhash.ts', import.meta.url))).href);

let effectMod = null;
let coreMod = null;
try {
  effectMod = await import('effect');
  coreMod = await import(pathToFileURL(fileURLToPath(new URL('../src/core.ts', import.meta.url))).href);
} catch {
  // `effect` package may not be installed in a bare checkout; Effect runtime tests skip cleanly.
}

function makeHeaderHash({ hasAlpha = false, isLandscape = false, minorDim = 4, pScaleBit4 = false } = {}) {
  const hash = new Uint8Array(16);
  hash[2] = hasAlpha ? 0x80 : 0x00;
  hash[3] = (minorDim & 7) | (pScaleBit4 ? 0x80 : 0x00);
  hash[4] = isLandscape ? 0x80 : 0x00;
  return hash;
}

test('thumbHashToApproximateAspectRatio reads isLandscape from hash[4] & 0x80 (landscape + portrait)', () => {
  const landscape = makeHeaderHash({ hasAlpha: false, isLandscape: true, minorDim: 4, pScaleBit4: false });
  assert.equal(thumbHashToApproximateAspectRatio(landscape), 7 / 4);
  const rgbaL = thumbHashToRGBA(landscape);
  assert.ok(rgbaL.w > rgbaL.h);

  const portrait = makeHeaderHash({ hasAlpha: false, isLandscape: false, minorDim: 4, pScaleBit4: true });
  assert.equal(thumbHashToApproximateAspectRatio(portrait), 4 / 7);
  const rgbaP = thumbHashToRGBA(portrait);
  assert.ok(rgbaP.h > rgbaP.w);

  assert.equal(thumbHashToApproximateAspectRatio(makeHeaderHash({ hasAlpha: true, isLandscape: true, minorDim: 3 })), 5 / 3);
  assert.equal(thumbHashToApproximateAspectRatio(makeHeaderHash({ hasAlpha: true, isLandscape: false, minorDim: 3, pScaleBit4: true })), 3 / 5);
});

test('thumbHashToApproximateAspectRatio clamps lx/ly >= 3 and guards hash.length < 5', () => {
  assert.equal(thumbHashToApproximateAspectRatio(makeHeaderHash({ isLandscape: true, minorDim: 2 })), 7 / 3);
  assert.equal(thumbHashToApproximateAspectRatio(makeHeaderHash({ isLandscape: false, minorDim: 1 })), 3 / 7);
  assert.equal(thumbHashToApproximateAspectRatio(new Uint8Array(0)), 1);
  assert.equal(thumbHashToApproximateAspectRatio(new Uint8Array(4)), 1);
});

function makeMetaResponse(overrides = {}) {
  const body = {
    width: 120,
    height: 80,
    originalWidth: 1200,
    originalHeight: 800,
    format: 'webp',
    bytes: 4096,
    thumbhash: '',
    ...overrides,
  };
  return new Response(JSON.stringify(body), {
    status: 200,
    headers: { 'content-type': 'application/json', 'x-cache': 'HIT' },
  });
}

test('Effect memoization isolates per-caller AbortSignal so aborting caller 1 does not abort caller 2', { skip: !effectMod }, async () => {
  const { Effect, Exit } = effectMod;
  const { ImageTransformer, makeImageTransformerLayer } = coreMod;

  let fetchCalls = 0;
  let seenSignalAborted = false;
  let releaseFetch;
  const gate = new Promise((r) => { releaseFetch = r; });

  const layer = makeImageTransformerLayer({
    cdnUrl: 'https://cdn.test',
    fetchImpl: async (_url, init) => {
      fetchCalls += 1;
      if (init?.signal) {
        init.signal.addEventListener('abort', () => { seenSignalAborted = true; });
      }
      await gate;
      return makeMetaResponse({ width: 160, height: 100 });
    },
  });

  const prog = Effect.gen(function* () {
    const svc = yield* ImageTransformer;
    return yield* svc.fetchMeta('https://example.com/shared.jpg');
  }).pipe(Effect.provide(layer));

  const ac1 = new AbortController();
  const ac2 = new AbortController();

  const p1 = Effect.runPromiseExit(prog, { signal: ac1.signal });
  const p2 = Effect.runPromiseExit(prog, { signal: ac2.signal });

  // Wait a microtask so both callers subscribe to the shared promise
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(fetchCalls, 1, 'concurrent callers must deduplicate into one fetch');

  // Abort caller 1 while fetch is still in flight
  ac1.abort();
  const exit1 = await p1;
  assert.equal(Exit.isFailure(exit1), true, 'caller 1 must exit with failure/interruption');
  assert.equal(seenSignalAborted, false, 'shared fetch must NOT be aborted by caller 1');

  // Complete the shared fetch — caller 2 must still succeed!
  releaseFetch();
  const exit2 = await p2;
  assert.equal(Exit.isSuccess(exit2), true, 'caller 2 must succeed despite caller 1 aborting');
  assert.equal(exit2.value.width, 160);
  assert.equal(fetchCalls, 1);
});

test('Effect fetchCache="no-store" skips memo.set and honors caller AbortSignal', { skip: !effectMod }, async () => {
  const { Effect } = effectMod;
  const { ImageTransformer, makeImageTransformerLayer } = coreMod;

  let fetchCalls = 0;
  let sawSignalOnNoStore = false;

  const layer = makeImageTransformerLayer({
    cdnUrl: 'https://cdn.test',
    fetchImpl: async (_url, init) => {
      fetchCalls += 1;
      if (init?.cache === 'no-store' && init?.signal) {
        sawSignalOnNoStore = true;
      }
      return makeMetaResponse({ width: 120 + fetchCalls });
    },
  });

  const run = (fetchCache) =>
    Effect.runPromise(
      Effect.gen(function* () {
        const svc = yield* ImageTransformer;
        return yield* svc.fetchMeta('https://example.com/nostore.jpg', { fetchCache });
      }).pipe(Effect.provide(layer)),
    );

  const r1 = await run('no-store');
  assert.equal(r1.width, 121);
  assert.equal(sawSignalOnNoStore, true);

  // Because no-store skipped memo.set, a normal fetch must still hit fetchImpl
  const r2 = await run(undefined);
  assert.equal(r2.width, 122);
  assert.equal(fetchCalls, 2);

  // Subsequent normal fetch IS served from memo
  const r3 = await run(undefined);
  assert.equal(r3.width, 122);
  assert.equal(fetchCalls, 2);
});

test('Effect memo cache caps entries at 500 and evicts oldest', { skip: !effectMod }, async () => {
  const { Effect } = effectMod;
  const { ImageTransformer, makeImageTransformerLayer } = coreMod;

  const counts = new Map();
  const layer = makeImageTransformerLayer({
    cdnUrl: 'https://cdn.test',
    fetchImpl: async (url) => {
      const k = String(url);
      counts.set(k, (counts.get(k) ?? 0) + 1);
      return makeMetaResponse();
    },
  });

  const fetchOne = (i) =>
    Effect.runPromise(
      Effect.gen(function* () {
        const svc = yield* ImageTransformer;
        return yield* svc.fetchMeta(`https://example.com/img-${i}.jpg`);
      }).pipe(Effect.provide(layer)),
    );

  for (let i = 0; i < 505; i++) {
    await fetchOne(i);
  }

  // Entry 504 should still be cached
  await fetchOne(504);
  const url504 = [...counts.keys()].find((k) => k.includes('img-504.jpg'));
  assert.equal(counts.get(url504), 1, 'recent entry should remain cached');

  // Entry 0 should have been evicted when cap (500) was exceeded
  await fetchOne(0);
  const url0 = [...counts.keys()].find((k) => k.includes('img-0.jpg'));
  assert.equal(counts.get(url0), 2, 'oldest entry must be evicted once memo exceeds 500');
});

test('buildImageViewDescriptor reflects custom breakpoints, omits thumbhash=1 on <img>, and keeps priority LCP visible', { skip: !effectMod }, () => {
  const { buildImageViewDescriptor, initImageModel } = coreMod;
  const input = {
    src: 'https://example.com/hero.jpg',
    alt: 'hero',
    cdnUrl: 'https://cdn.test',
    width: 400,
    breakpoints: [200, 500],
  };
  const view = buildImageViewDescriptor(input, initImageModel(input));
  assert.ok(view.imgAttrs.srcSet?.includes('200w'));
  assert.ok(view.imgAttrs.srcSet?.includes('500w'));
  assert.equal(view.imgAttrs.src.includes('thumbhash=1'), false, '<img> src must not append thumbhash=1');
  assert.equal(view.imgAttrs.srcSet?.includes('thumbhash=1'), false, '<img> srcSet must not append thumbhash=1');
  assert.equal(view.imgStyle.opacity, 0, 'non-priority image starts hidden for blur-up fade');

  const prioInput = { ...input, priority: true, placeholder: 'thumbhash' };
  const prioView = buildImageViewDescriptor(prioInput, initImageModel(prioInput));
  assert.equal(prioView.imgStyle.opacity, 1, 'priority hero image must never start at opacity: 0 (LCP)');
  assert.equal(prioView.imgAttrs.decoding, 'auto');
  assert.equal(prioView.imgAttrs.fetchPriority, 'high');
});

function referenceScalarThumbHashToRGBA(hash) {
  const { PI, min, max, cos, round } = Math;
  const header24 = (hash[0] ?? 0) | ((hash[1] ?? 0) << 8) | ((hash[2] ?? 0) << 16);
  const header16 = (hash[3] ?? 0) | ((hash[4] ?? 0) << 8);
  const lDc = (header24 & 63) / 63;
  const pDc = ((header24 >> 6) & 63) / 31.5 - 1;
  const qDc = ((header24 >> 12) & 63) / 31.5 - 1;
  const lScale = ((header24 >> 18) & 31) / 31;
  const hasAlpha = (header24 >> 23) !== 0;
  const pScale = ((header16 >> 3) & 63) / 63;
  const qScale = ((header16 >> 9) & 63) / 63;
  const isLandscape = (header16 >> 15) !== 0;
  const lx = max(3, isLandscape ? (hasAlpha ? 5 : 7) : header16 & 7);
  const ly = max(3, isLandscape ? header16 & 7 : (hasAlpha ? 5 : 7));
  const aDc = hasAlpha ? ((hash[5] ?? 0) & 15) / 15 : 1;
  const aScale = hasAlpha ? ((hash[5] ?? 0) >> 4) / 15 : 1;
  const acStart = hasAlpha ? 6 : 5;
  let acIndex = 0;
  const decodeChannel = (nx, ny, scale) => {
    const ac = [];
    for (let cy = 0; cy < ny; cy++) {
      for (let cx = cy > 0 ? 0 : 1; cx * ny < nx * (ny - cy); cx++) {
        const byte = hash[acStart + (acIndex >> 1)] ?? 0;
        const nibble = (byte >> ((acIndex & 1) << 2)) & 15;
        ac.push((nibble / 7.5 - 1) * scale);
        acIndex++;
      }
    }
    return ac;
  };
  const lAc = decodeChannel(lx, ly, lScale);
  const pAc = decodeChannel(3, 3, pScale * 1.25);
  const qAc = decodeChannel(3, 3, qScale * 1.25);
  const aAc = hasAlpha ? decodeChannel(5, 5, aScale) : [];
  const ratio = lx / ly;
  const w = round(ratio > 1 ? 32 : 32 * ratio);
  const h = round(ratio > 1 ? 32 / ratio : 32);
  const rgba = new Uint8Array(w * h * 4);
  const fx = new Float32Array(max(lx, 5));
  const fy = new Float32Array(max(ly, 5));
  for (let y = 0, i = 0; y < h; y++) {
    for (let x = 0; x < w; x++, i += 4) {
      let l = lDc, p = pDc, q = qDc, a = aDc;
      for (let cx = 0; cx < max(lx, 5); cx++) fx[cx] = cos((PI / w) * (x + 0.5) * cx);
      for (let cy = 0; cy < max(ly, 5); cy++) fy[cy] = cos((PI / h) * (y + 0.5) * cy);
      for (let cy = 0, j = 0; cy < ly; cy++) {
        const fy2 = fy[cy] * 2;
        for (let cx = cy > 0 ? 0 : 1; cx * ly < lx * (ly - cy); cx++, j++) l += lAc[j] * fx[cx] * fy2;
      }
      for (let cy = 0, j = 0; cy < 3; cy++) {
        const fy2 = fy[cy] * 2;
        for (let cx = cy > 0 ? 0 : 1; cx < 3 - cy; cx++, j++) {
          const f = fx[cx] * fy2;
          p += pAc[j] * f;
          q += qAc[j] * f;
        }
      }
      if (hasAlpha) {
        for (let cy = 0, j = 0; cy < 5; cy++) {
          const fy2 = fy[cy] * 2;
          for (let cx = cy > 0 ? 0 : 1; cx < 5 - cy; cx++, j++) a += aAc[j] * fx[cx] * fy2;
        }
      }
      const b = l - (2 / 3) * p;
      const r = (3 * l - b + q) / 2;
      const g = r - q;
      rgba[i] = max(0, min(255, round(255 * r)));
      rgba[i + 1] = max(0, min(255, round(255 * g)));
      rgba[i + 2] = max(0, min(255, round(255 * b)));
      rgba[i + 3] = max(0, min(255, round(255 * a)));
    }
  }
  return { w, h, rgba };
}

test('cosine-LUT thumbHashToRGBA is pixel-exact against reference scalar decoder across opaque/alpha hashes', () => {
  let seed = 0x1337c0de;
  const nextByte = () => (seed = (seed * 1664525 + 1013904223) >>> 0) & 255;
  for (let k = 0; k < 40; k++) {
    const hash = new Uint8Array(28);
    for (let i = 0; i < hash.length; i++) hash[i] = nextByte();
    hash[2] = (hash[2] & 0x7f) | ((k & 1) ? 0x80 : 0);
    hash[4] = (hash[4] & 0x7f) | ((k & 2) ? 0x80 : 0);
    const fast = thumbHashToRGBA(hash);
    const ref = referenceScalarThumbHashToRGBA(hash);
    assert.equal(fast.w, ref.w);
    assert.equal(fast.h, ref.h);
    assert.deepEqual(fast.rgba, ref.rgba, `pixel mismatch on hash #${k}`);
  }
});

test('thumbHashToDataURL emits compact RGB PNG (colorType=2) for opaque hashes and RGBA PNG (colorType=6) for alpha', () => {
  const opaque = makeHeaderHash({ hasAlpha: false, isLandscape: true, minorDim: 4 });
  opaque[0] = 0x2a;
  opaque[1] = 0x55;
  opaque[5] = 0x73;
  const opaqueUri = thumbHashToDataURL(Buffer.from(opaque).toString('base64'));
  assert.ok(opaqueUri.startsWith('data:image/png;base64,'));
  const opaquePng = base64ToBytes(opaqueUri.slice('data:image/png;base64,'.length));
  assert.equal(opaquePng[25], 2, 'opaque ThumbHash PNG must use colorType=2 (RGB)');
  const opaqueDv = new DataView(opaquePng.buffer, opaquePng.byteOffset, opaquePng.byteLength);
  const ow = opaqueDv.getUint32(16, false);
  const oh = opaqueDv.getUint32(20, false);
  const opaqueIdatLen = opaqueDv.getUint32(33, false);
  const inflatedOpaque = inflateSync(opaquePng.subarray(41, 41 + opaqueIdatLen));
  assert.equal(inflatedOpaque.length, oh * (ow * 3 + 1));

  const alpha = makeHeaderHash({ hasAlpha: true, isLandscape: true, minorDim: 4 });
  alpha[0] = 0x2a;
  alpha[5] = 0x48;
  const alphaUri = thumbHashToDataURL(Buffer.from(alpha).toString('base64'));
  const alphaPng = base64ToBytes(alphaUri.slice('data:image/png;base64,'.length));
  assert.equal(alphaPng[25], 6, 'alpha ThumbHash PNG must use colorType=6 (RGBA)');
  const alphaDv = new DataView(alphaPng.buffer, alphaPng.byteOffset, alphaPng.byteLength);
  const aw = alphaDv.getUint32(16, false);
  const ah = alphaDv.getUint32(20, false);
  const alphaIdatLen = alphaDv.getUint32(33, false);
  const inflatedAlpha = inflateSync(alphaPng.subarray(41, 41 + alphaIdatLen));
  assert.equal(inflatedAlpha.length, ah * (aw * 4 + 1));
});
