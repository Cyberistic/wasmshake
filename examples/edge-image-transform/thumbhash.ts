// Zero-dependency strict TypeScript implementation of Evan Wallace's ThumbHash algorithm.
// Works identically in Cloudflare Workers (workerd), browsers, and Node.js.
// Passes `tsc --noEmit --strict --noUncheckedIndexedAccess --exactOptionalPropertyTypes`.

const B64_ALPHA = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

export function bytesToBase64(bytes: Uint8Array): string {
  let out = '';
  const n = bytes.length;
  for (let i = 0; i < n; i += 3) {
    const b0 = bytes[i] ?? 0;
    const has1 = i + 1 < n;
    const has2 = i + 2 < n;
    const b1 = has1 ? (bytes[i + 1] ?? 0) : 0;
    const b2 = has2 ? (bytes[i + 2] ?? 0) : 0;
    const triple = (b0 << 16) | (b1 << 8) | b2;
    out += B64_ALPHA[(triple >> 18) & 63] ?? '';
    out += B64_ALPHA[(triple >> 12) & 63] ?? '';
    out += has1 ? (B64_ALPHA[(triple >> 6) & 63] ?? '') : '=';
    out += has2 ? (B64_ALPHA[triple & 63] ?? '') : '=';
  }
  return out;
}

export function base64ToBytes(b64: string): Uint8Array {
  const clean = b64.replace(/=+$/, '');
  const out = new Uint8Array((clean.length * 3) >> 2);
  let oi = 0;
  for (let i = 0; i < clean.length; i += 4) {
    const c0 = B64_ALPHA.indexOf(clean[i] ?? 'A');
    const c1 = B64_ALPHA.indexOf(clean[i + 1] ?? 'A');
    const c2 = i + 2 < clean.length ? B64_ALPHA.indexOf(clean[i + 2] ?? 'A') : 0;
    const c3 = i + 3 < clean.length ? B64_ALPHA.indexOf(clean[i + 3] ?? 'A') : 0;
    const triple = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
    if (oi < out.length) out[oi++] = (triple >> 16) & 255;
    if (oi < out.length) out[oi++] = (triple >> 8) & 255;
    if (oi < out.length) out[oi++] = triple & 255;
  }
  return out;
}

/** Downsample RGBA into <= 100x100 (preserving aspect ratio) if larger than ThumbHash max size. */
function fitThumbHashSize(
  w: number,
  h: number,
  rgba: Uint8Array,
): { readonly w: number; readonly h: number; readonly rgba: Uint8Array } {
  if (w <= 100 && h <= 100) return { w, h, rgba };
  const scale = Math.min(100 / w, 100 / h);
  const nw = Math.max(1, Math.min(100, Math.round(w * scale)));
  const nh = Math.max(1, Math.min(100, Math.round(h * scale)));
  const dst = new Uint8Array(nw * nh * 4);
  for (let y = 0; y < nh; y++) {
    const sy = Math.min(h - 1, Math.floor((y * h) / nh));
    for (let x = 0; x < nw; x++) {
      const sx = Math.min(w - 1, Math.floor((x * w) / nw));
      const si = (sy * w + sx) * 4;
      const di = (y * nw + x) * 4;
      dst[di] = rgba[si] ?? 0;
      dst[di + 1] = rgba[si + 1] ?? 0;
      dst[di + 2] = rgba[si + 2] ?? 0;
      dst[di + 3] = rgba[si + 3] ?? 255;
    }
  }
  return { w: nw, h: nh, rgba: dst };
}

/** Encode an RGBA image to a compact binary ThumbHash (Evan Wallace spec). */
export function rgbaToThumbHash(rawW: number, rawH: number, rawRgba: Uint8Array): Uint8Array {
  const { w, h, rgba } = fitThumbHashSize(rawW, rawH, rawRgba);
  const { PI, round, max, cos, abs } = Math;

  let avgR = 0;
  let avgG = 0;
  let avgB = 0;
  let avgA = 0;
  for (let i = 0, j = 0; i < w * h; i++, j += 4) {
    const alpha = (rgba[j + 3] ?? 255) / 255;
    avgR += (alpha / 255) * (rgba[j] ?? 0);
    avgG += (alpha / 255) * (rgba[j + 1] ?? 0);
    avgB += (alpha / 255) * (rgba[j + 2] ?? 0);
    avgA += alpha;
  }
  if (avgA > 0) {
    avgR /= avgA;
    avgG /= avgA;
    avgB /= avgA;
  }

  const hasAlpha = avgA < w * h;
  const lLimit = hasAlpha ? 5 : 7;
  const lx = max(1, round((lLimit * w) / max(w, h)));
  const ly = max(1, round((lLimit * h) / max(w, h)));

  const l = new Float32Array(w * h);
  const p = new Float32Array(w * h);
  const q = new Float32Array(w * h);
  const a = new Float32Array(w * h);

  for (let i = 0, j = 0; i < w * h; i++, j += 4) {
    const alpha = (rgba[j + 3] ?? 255) / 255;
    const r = avgR * (1 - alpha) + (alpha / 255) * (rgba[j] ?? 0);
    const g = avgG * (1 - alpha) + (alpha / 255) * (rgba[j + 1] ?? 0);
    const b = avgB * (1 - alpha) + (alpha / 255) * (rgba[j + 2] ?? 0);
    l[i] = (r + g + b) / 3;
    p[i] = (r + g) / 2 - b;
    q[i] = r - g;
    a[i] = alpha;
  }

  const encodeChannel = (
    channel: Float32Array,
    nx: number,
    ny: number,
  ): readonly [number, number[], number] => {
    let dc = 0;
    const ac: number[] = [];
    let scale = 0;
    const fx = new Float32Array(w);
    for (let cy = 0; cy < ny; cy++) {
      let cx = 0;
      for (; cx * ny < nx * (ny - cy); cx++) {
        let f = 0;
        for (let x = 0; x < w; x++) fx[x] = cos((PI / w) * cx * (x + 0.5));
        for (let y = 0; y < h; y++) {
          const fy = cos((PI / h) * cy * (y + 0.5));
          for (let x = 0; x < w; x++) {
            f += (channel[x + y * w] ?? 0) * (fx[x] ?? 0) * fy;
          }
        }
        f /= w * h;
        if (cx > 0 || cy > 0) {
          ac.push(f);
          scale = max(scale, abs(f));
        } else {
          dc = f;
        }
      }
    }
    if (scale > 0) {
      for (let i = 0; i < ac.length; i++) {
        ac[i] = 0.5 + (0.5 / scale) * (ac[i] ?? 0);
      }
    }
    return [dc, ac, scale] as const;
  };

  const [lDC, lAC, lScale] = encodeChannel(l, max(3, lx), max(3, ly));
  const [pDC, pAC, pScale] = encodeChannel(p, 3, 3);
  const [qDC, qAC, qScale] = encodeChannel(q, 3, 3);
  const [aDC, aAC, aScale] = hasAlpha ? encodeChannel(a, 5, 5) : ([1, [], 0] as const);

  const isLandscape = w > h;
  const header24 =
    round(63 * lDC) |
    (round(31.5 + 31.5 * pDC) << 6) |
    (round(31.5 + 31.5 * qDC) << 12) |
    (round(31 * lScale) << 18) |
    ((hasAlpha ? 1 : 0) << 23);
  const header16 =
    (isLandscape ? ly : lx) |
    (round(63 * pScale) << 3) |
    (round(63 * qScale) << 9) |
    ((isLandscape ? 1 : 0) << 15);

  const hash: number[] = [
    header24 & 255,
    (header24 >> 8) & 255,
    (header24 >> 16) & 255,
    header16 & 255,
    (header16 >> 8) & 255,
  ];
  const acStart = hasAlpha ? 6 : 5;
  let acIndex = 0;
  if (hasAlpha) {
    hash.push(round(15 * aDC) | (round(15 * aScale) << 4));
  }
  for (const ac of hasAlpha ? [lAC, pAC, qAC, aAC] : [lAC, pAC, qAC]) {
    for (const f of ac) {
      const byteIdx = acStart + (acIndex >> 1);
      while (hash.length <= byteIdx) hash.push(0);
      hash[byteIdx] = (hash[byteIdx] ?? 0) | (round(15 * f) << ((acIndex & 1) * 4));
      acIndex++;
    }
  }
  return new Uint8Array(hash);
}

/** Decode a ThumbHash back to RGBA pixels + approximate dimensions (for client-side placeholders & verification). */
export function thumbHashToRGBA(hash: Uint8Array): { readonly w: number; readonly h: number; readonly rgba: Uint8Array } {
  const { PI, min, max, cos, round } = Math;
  const header24 = (hash[0] ?? 0) | ((hash[1] ?? 0) << 8) | ((hash[2] ?? 0) << 16);
  const header16 = (hash[3] ?? 0) | ((hash[4] ?? 0) << 8);
  const lDC = (header24 & 63) / 63;
  const pDC = ((header24 >> 6) & 63) / 31.5 - 1;
  const qDC = ((header24 >> 12) & 63) / 31.5 - 1;
  const lScale = ((header24 >> 18) & 31) / 31;
  const hasAlpha = (header24 >> 23) !== 0;
  const pScale = ((header16 >> 3) & 63) / 63;
  const qScale = ((header16 >> 9) & 63) / 63;
  const isLandscape = (header16 >> 15) !== 0;
  const lx = max(3, isLandscape ? (hasAlpha ? 5 : 7) : header16 & 7);
  const ly = max(3, isLandscape ? header16 & 7 : hasAlpha ? 5 : 7);
  const aDC = hasAlpha ? ((hash[5] ?? 0) & 15) / 15 : 1;
  const aScale = hasAlpha ? ((hash[5] ?? 0) >> 4) / 15 : 0;

  const acStart = hasAlpha ? 6 : 5;
  let acIndex = 0;
  const decodeChannel = (nx: number, ny: number, scale: number): number[] => {
    const ac: number[] = [];
    for (let cy = 0; cy < ny; cy++) {
      for (let cx = cy > 0 ? 0 : 1; cx * ny < nx * (ny - cy); cx++) {
        const nibble = ((hash[acStart + (acIndex >> 1)] ?? 0) >> ((acIndex & 1) * 4)) & 15;
        ac.push((nibble / 7.5 - 1) * scale);
        acIndex++;
      }
    }
    return ac;
  };

  const lAC = decodeChannel(lx, ly, lScale);
  const pAC = decodeChannel(3, 3, pScale * 1.25);
  const qAC = decodeChannel(3, 3, qScale * 1.25);
  const aAC = hasAlpha ? decodeChannel(5, 5, aScale) : [];

  const ratio = thumbHashToApproximateAspectRatio(hash);
  const w = round(ratio > 1 ? 32 : 32 * ratio);
  const h = round(ratio > 1 ? 32 / ratio : 32);
  const rgba = new Uint8Array(w * h * 4);
  const fx: number[] = [];
  const fy: number[] = [];

  for (let y = 0, i = 0; y < h; y++) {
    for (let x = 0; x < w; x++, i += 4) {
      let l = lDC;
      let p = pDC;
      let q = qDC;
      let a = aDC;
      for (let cx = 0, n = max(lx, hasAlpha ? 5 : 3); cx < n; cx++) fx[cx] = cos((PI / w) * (x + 0.5) * cx);
      for (let cy = 0, n = max(ly, hasAlpha ? 5 : 3); cy < n; cy++) fy[cy] = cos((PI / h) * (y + 0.5) * cy);

      for (let cy = 0, j = 0; cy < ly; cy++) {
        const fy2 = (fy[cy] ?? 0) * 2;
        for (let cx = cy > 0 ? 0 : 1; cx * ly < lx * (ly - cy); cx++, j++) {
          l += (lAC[j] ?? 0) * (fx[cx] ?? 0) * fy2;
        }
      }
      for (let cy = 0, j = 0; cy < 3; cy++) {
        const fy2 = (fy[cy] ?? 0) * 2;
        for (let cx = cy > 0 ? 0 : 1; cx < 3 - cy; cx++, j++) {
          const f = (fx[cx] ?? 0) * fy2;
          p += (pAC[j] ?? 0) * f;
          q += (qAC[j] ?? 0) * f;
        }
      }
      if (hasAlpha) {
        for (let cy = 0, j = 0; cy < 5; cy++) {
          const fy2 = (fy[cy] ?? 0) * 2;
          for (let cx = cy > 0 ? 0 : 1; cx < 5 - cy; cx++, j++) {
            a += (aAC[j] ?? 0) * (fx[cx] ?? 0) * fy2;
          }
        }
      }
      const b = l - (2 / 3) * p;
      const r = (3 * l - b + q) / 2;
      const g = r - q;
      rgba[i] = max(0, min(255, round(r * 255)));
      rgba[i + 1] = max(0, min(255, round(g * 255)));
      rgba[i + 2] = max(0, min(255, round(b * 255)));
      rgba[i + 3] = max(0, min(255, round(a * 255)));
    }
  }
  return { w, h, rgba };
}

export function thumbHashToApproximateAspectRatio(hash: Uint8Array): number {
  const header = hash[3] ?? 0;
  const hasAlpha = ((hash[2] ?? 0) & 0x80) !== 0;
  const isLandscape = ((hash[4] ?? 0) & 0x80) !== 0;
  const lx = isLandscape ? (hasAlpha ? 5 : 7) : header & 7;
  const ly = isLandscape ? header & 7 : hasAlpha ? 5 : 7;
  return lx / ly;
}
