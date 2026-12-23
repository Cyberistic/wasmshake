import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';
import { registerHooks } from 'node:module';
import test from 'node:test';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { inflateSync } from 'node:zlib';

// Resolve extensionless relative `.ts` imports and allow `@tanstack/react-query`
// to work even when `node_modules` is not installed in this directory.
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
    if (specifier === '@tanstack/react-query') {
      try {
        return nextResolve(specifier, context);
      } catch {
        return {
          url: 'data:text/javascript,export function queryOptions(o){return o;} export function useQuery(){throw new Error("stub");}',
          shortCircuit: true,
        };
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
const {
  buildEdgeImageUrl,
  buildEdgeMetaUrl,
  DEFAULT_META_QUALITY,
  DEFAULT_META_WIDTH,
  resolveResponsiveImage,
} = await import(pathToFileURL(fileURLToPath(new URL('../src/url.ts', import.meta.url))).href);
const {
  imageMetaQueryOptions,
} = await import(pathToFileURL(fileURLToPath(new URL('../src/query.ts', import.meta.url))).href);

function makeHeaderHash({ hasAlpha = false, isLandscape = false, minorDim = 4, pScaleBit4 = false } = {}) {
  const hash = new Uint8Array(16);
  hash[2] = hasAlpha ? 0x80 : 0x00;
  // bit 7 of hash[3] is part of pScale (NOT isLandscape!) — set it intentionally to catch the old bug.
  hash[3] = (minorDim & 7) | (pScaleBit4 ? 0x80 : 0x00);
  hash[4] = isLandscape ? 0x80 : 0x00;
  return hash;
}

test('thumbHashToApproximateAspectRatio reads isLandscape from hash[4] & 0x80 (landscape + portrait)', () => {
  // Landscape without alpha: lx = 7, ly = 4 -> 7/4 = 1.75 (even with hash[3] bit 7 clear!)
  const landscape = makeHeaderHash({ hasAlpha: false, isLandscape: true, minorDim: 4, pScaleBit4: false });
  assert.equal(thumbHashToApproximateAspectRatio(landscape), 7 / 4);
  const rgbaL = thumbHashToRGBA(landscape);
  assert.ok(rgbaL.w > rgbaL.h, `expected landscape RGBA w > h, got ${rgbaL.w}x${rgbaL.h}`);

  // Portrait without alpha: lx = 4, ly = 7 -> 4/7 (even with hash[3] bit 7 SET!)
  const portrait = makeHeaderHash({ hasAlpha: false, isLandscape: false, minorDim: 4, pScaleBit4: true });
  assert.equal(thumbHashToApproximateAspectRatio(portrait), 4 / 7);
  const rgbaP = thumbHashToRGBA(portrait);
  assert.ok(rgbaP.h > rgbaP.w, `expected portrait RGBA h > w, got ${rgbaP.w}x${rgbaP.h}`);

  // Alpha landscape: lx = 5, ly = 3 -> 5/3
  const alphaLandscape = makeHeaderHash({ hasAlpha: true, isLandscape: true, minorDim: 3 });
  assert.equal(thumbHashToApproximateAspectRatio(alphaLandscape), 5 / 3);

  // Alpha portrait: lx = 3, ly = 5 -> 3/5
  const alphaPortrait = makeHeaderHash({ hasAlpha: true, isLandscape: false, minorDim: 3, pScaleBit4: true });
  assert.equal(thumbHashToApproximateAspectRatio(alphaPortrait), 3 / 5);
});

test('thumbHashToApproximateAspectRatio clamps lx/ly >= 3 and guards hash.length < 5', () => {
  // minorDim = 0, 1, 2 must clamp to 3 (matching thumbHashToRGBA)
  const clampedLandscape = makeHeaderHash({ hasAlpha: false, isLandscape: true, minorDim: 1 });
  assert.equal(thumbHashToApproximateAspectRatio(clampedLandscape), 7 / 3);

  const clampedPortrait = makeHeaderHash({ hasAlpha: false, isLandscape: false, minorDim: 0 });
  assert.equal(thumbHashToApproximateAspectRatio(clampedPortrait), 3 / 7);

  // Guard short hashes (< 5 bytes)
  assert.equal(thumbHashToApproximateAspectRatio(new Uint8Array(0)), 1);
  assert.equal(thumbHashToApproximateAspectRatio(new Uint8Array(4)), 1);
});

test('URL builder escapes query/hash/percent and resolveResponsiveImage builds srcSet', () => {
  const url = buildEdgeImageUrl('https://example.com/a%20b.jpg?v=1#frag', {
    cdnUrl: 'https://cdn.test/',
    width: 640,
    quality: 85,
    format: 'webp',
  });
  assert.ok(url.startsWith('https://cdn.test/image/https://example.com/a%2520b.jpg%3Fv=1%23frag?'));
  assert.ok(url.includes('width=640'));
  assert.ok(url.includes('quality=85'));
  assert.ok(url.includes('format=webp'));

  const metaUrl = buildEdgeMetaUrl('https://example.com/photo.jpg', {
    cdnUrl: 'https://cdn.test',
    width: 120,
    quality: 60,
  });
  assert.ok(metaUrl.includes('meta=1'));
  assert.ok(metaUrl.includes('quality=60'));

  const attrs = resolveResponsiveImage({
    src: 'https://example.com/photo.jpg',
    cdnUrl: 'https://cdn.test',
    width: 400,
    height: 300,
    breakpoints: [320, 640],
  });
  assert.ok(attrs.srcSet?.includes('320w'));
  assert.ok(attrs.srcSet?.includes('400w'));
  assert.ok(attrs.srcSet?.includes('640w'));
  assert.ok(attrs.srcSet?.includes('800w'));
  assert.equal(attrs.src.includes('thumbhash=1'), false, '<img> src must not waste Worker CPU with thumbhash=1');
  assert.equal(attrs.srcSet?.includes('thumbhash=1'), false, '<img> srcSet must not waste Worker CPU with thumbhash=1');

  const prioAttrs = resolveResponsiveImage({
    src: 'https://example.com/hero.jpg',
    cdnUrl: 'https://cdn.test',
    width: 800,
    priority: true,
  });
  assert.equal(prioAttrs.loading, 'eager');
  assert.equal(prioAttrs.decoding, 'auto');
  assert.equal(prioAttrs.fetchPriority, 'high');
});

test('imageMetaQueryOptions aligns prefetch defaults (120/70) with <Image> and includes quality in queryKey', () => {
  const qPrefetch = imageMetaQueryOptions({
    src: 'https://example.com/pic.jpg',
    cdnUrl: 'https://cdn.test',
    format: 'webp',
  });
  const qImage = imageMetaQueryOptions({
    src: 'https://example.com/pic.jpg',
    cdnUrl: 'https://cdn.test',
    width: DEFAULT_META_WIDTH,
    quality: DEFAULT_META_QUALITY,
    format: 'webp',
  });
  assert.deepEqual(qPrefetch.queryKey, qImage.queryKey, 'prefetchImageMeta defaults must match <Image> queryKey 100%');
  assert.deepEqual(qPrefetch.queryKey, [
    'wasmshake-image-meta',
    'https://cdn.test',
    'https://example.com/pic.jpg',
    120,
    70,
    'webp',
  ]);

  const q80 = imageMetaQueryOptions({
    src: 'https://example.com/pic.jpg',
    cdnUrl: 'https://cdn.test',
    width: 160,
    quality: 80,
    format: 'webp',
  });
  const q50 = imageMetaQueryOptions({
    src: 'https://example.com/pic.jpg',
    cdnUrl: 'https://cdn.test',
    width: 160,
    quality: 50,
    format: 'webp',
  });

  assert.notDeepEqual(q80.queryKey, q50.queryKey);
  assert.ok(q80.queryKey.includes(80));
  assert.ok(q50.queryKey.includes(50));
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
  let seed = 0x51a7f00d;
  const nextByte = () => (seed = (seed * 1664525 + 1013904223) >>> 0) & 255;
  for (let k = 0; k < 40; k++) {
    const hash = new Uint8Array(28);
    for (let i = 0; i < hash.length; i++) hash[i] = nextByte();
    // Cover all 4 combinations of (hasAlpha, isLandscape)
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
  const opaqueB64 = Buffer.from(opaque).toString('base64');
  const opaqueUri = thumbHashToDataURL(opaqueB64);
  assert.ok(opaqueUri.startsWith('data:image/png;base64,'));
  const opaquePng = base64ToBytes(opaqueUri.slice('data:image/png;base64,'.length));
  assert.equal(opaquePng[25], 2, 'opaque ThumbHash PNG must use colorType=2 (RGB)');
  const opaqueDv = new DataView(opaquePng.buffer, opaquePng.byteOffset, opaquePng.byteLength);
  const ow = opaqueDv.getUint32(16, false);
  const oh = opaqueDv.getUint32(20, false);
  const opaqueIdatLen = opaqueDv.getUint32(33, false);
  const inflatedOpaque = inflateSync(opaquePng.subarray(41, 41 + opaqueIdatLen));
  assert.equal(inflatedOpaque.length, oh * (ow * 3 + 1), 'inflated RGB scanlines must match w*3+1 per row');

  const alpha = makeHeaderHash({ hasAlpha: true, isLandscape: true, minorDim: 4 });
  alpha[0] = 0x2a;
  alpha[5] = 0x48;
  const alphaB64 = Buffer.from(alpha).toString('base64');
  const alphaUri = thumbHashToDataURL(alphaB64);
  const alphaPng = base64ToBytes(alphaUri.slice('data:image/png;base64,'.length));
  assert.equal(alphaPng[25], 6, 'alpha ThumbHash PNG must use colorType=6 (RGBA)');
  const alphaDv = new DataView(alphaPng.buffer, alphaPng.byteOffset, alphaPng.byteLength);
  const aw = alphaDv.getUint32(16, false);
  const ah = alphaDv.getUint32(20, false);
  const alphaIdatLen = alphaDv.getUint32(33, false);
  const inflatedAlpha = inflateSync(alphaPng.subarray(41, 41 + alphaIdatLen));
  assert.equal(inflatedAlpha.length, ah * (aw * 4 + 1), 'inflated RGBA scanlines must match w*4+1 per row');
});
