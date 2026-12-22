// Zero-dependency ThumbHash decoder + pure-TS PNG Data URL encoder (works in SSR & browsers!).
// Decodes Evan Wallace's ThumbHash format directly into a crisp `data:image/png;base64,...` URI
// using uncompressed stored-DEFLATE PNG chunks — zero `<canvas>`, zero DOM, zero dependencies.

const B64_ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

export function base64ToBytes(b64: string): Uint8Array {
  const clean = b64.replace(/=+$/, "");
  const out = new Uint8Array((clean.length * 3) >> 2);
  let oi = 0;
  for (let i = 0; i < clean.length; i += 4) {
    const c0 = B64_ALPHA.indexOf(clean[i] ?? "A");
    const c1 = B64_ALPHA.indexOf(clean[i + 1] ?? "A");
    const c2 = i + 2 < clean.length ? B64_ALPHA.indexOf(clean[i + 2] ?? "A") : 0;
    const c3 = i + 3 < clean.length ? B64_ALPHA.indexOf(clean[i + 3] ?? "A") : 0;
    const triple = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
    if (oi < out.length) out[oi++] = (triple >> 16) & 255;
    if (oi < out.length) out[oi++] = (triple >> 8) & 255;
    if (oi < out.length) out[oi++] = triple & 255;
  }
  return out;
}

function bytesToBase64(bytes: Uint8Array): string {
  let out = "";
  const n = bytes.length;
  for (let i = 0; i < n; i += 3) {
    const b0 = bytes[i] ?? 0;
    const has1 = i + 1 < n;
    const has2 = i + 2 < n;
    const b1 = has1 ? (bytes[i + 1] ?? 0) : 0;
    const b2 = has2 ? (bytes[i + 2] ?? 0) : 0;
    const triple = (b0 << 16) | (b1 << 8) | b2;
    out += B64_ALPHA[(triple >> 18) & 63] ?? "";
    out += B64_ALPHA[(triple >> 12) & 63] ?? "";
    out += has1 ? (B64_ALPHA[(triple >> 6) & 63] ?? "") : "=";
    out += has2 ? (B64_ALPHA[triple & 63] ?? "") : "=";
  }
  return out;
}

export function thumbHashToApproximateAspectRatio(hash: Uint8Array): number {
  const header = hash[3] ?? 0;
  const hasAlpha = ((hash[2] ?? 0) & 0x80) !== 0;
  const isLandscape = (header & 0x80) !== 0;
  const lx = isLandscape ? (hasAlpha ? 5 : 7) : header & 7;
  const ly = isLandscape ? header & 7 : (hasAlpha ? 5 : 7);
  return lx / Math.max(1, ly);
}

export function thumbHashToRGBA(hash: Uint8Array): {
  readonly w: number;
  readonly h: number;
  readonly rgba: Uint8Array;
} {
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
  const decodeChannel = (nx: number, ny: number, scale: number): number[] => {
    const ac: number[] = [];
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

  const ratio = thumbHashToApproximateAspectRatio(hash);
  const w = round(ratio > 1 ? 32 : 32 * ratio);
  const h = round(ratio > 1 ? 32 / ratio : 32);
  const rgba = new Uint8Array(w * h * 4);
  const fx = new Float32Array(max(lx, 5));
  const fy = new Float32Array(max(ly, 5));

  for (let y = 0, i = 0; y < h; y++) {
    for (let x = 0; x < w; x++, i += 4) {
      let l = lDc;
      let p = pDc;
      let q = qDc;
      let a = aDc;
      for (let cx = 0; cx < max(lx, 5); cx++) fx[cx] = cos((PI / w) * (x + 0.5) * cx);
      for (let cy = 0; cy < max(ly, 5); cy++) fy[cy] = cos((PI / h) * (y + 0.5) * cy);

      for (let cy = 0, j = 0; cy < ly; cy++) {
        const fy2 = (fy[cy] ?? 0) * 2;
        for (let cx = cy > 0 ? 0 : 1; cx * ly < lx * (ly - cy); cx++, j++) {
          l += (lAc[j] ?? 0) * (fx[cx] ?? 0) * fy2;
        }
      }
      for (let cy = 0, j = 0; cy < 3; cy++) {
        const fy2 = (fy[cy] ?? 0) * 2;
        for (let cx = cy > 0 ? 0 : 1; cx * 3 < 3 * (3 - cy); cx++, j++) {
          const f = (fx[cx] ?? 0) * fy2;
          p += (pAc[j] ?? 0) * f;
          q += (qAc[j] ?? 0) * f;
        }
      }
      if (hasAlpha) {
        for (let cy = 0, j = 0; cy < 5; cy++) {
          const fy2 = (fy[cy] ?? 0) * 2;
          for (let cx = cy > 0 ? 0 : 1; cx * 5 < 5 * (5 - cy); cx++, j++) {
            a += (aAc[j] ?? 0) * (fx[cx] ?? 0) * fy2;
          }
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

function rgbaToPngDataURL(w: number, h: number, rgba: Uint8Array): string {
  const row = w * 4 + 1;
  const idat = 6 + h * (5 + row);
  const bytes = new Uint8Array(8 + 25 + 12 + idat + 12);
  const view = new DataView(bytes.buffer);
  const write32 = (off: number, v: number) => view.setUint32(off, v, false);

  bytes.set([137, 80, 78, 71, 13, 10, 26, 10], 0); // PNG signature
  write32(8, 13);
  bytes.set([73, 72, 68, 82], 12); // IHDR
  write32(16, w);
  write32(20, h);
  bytes[24] = 8;
  bytes[25] = 6; // RGBA

  write32(33, idat);
  bytes.set([73, 68, 65, 84], 37); // IDAT
  bytes[41] = 0x78;
  bytes[42] = 0x01; // zlib header

  let p = 43;
  let s1 = 1;
  let s2 = 0;
  for (let y = 0; y < h; y++) {
    bytes[p++] = y === h - 1 ? 1 : 0; // final stored block flag
    bytes[p++] = row & 255;
    bytes[p++] = row >> 8;
    bytes[p++] = ~row & 255;
    bytes[p++] = (~row >> 8) & 255;
    bytes[p++] = 0; // filter None
    s1 = (s1 + 0) % 65521;
    s2 = (s2 + s1) % 65521;
    for (let x = 0; x < w * 4; x++) {
      const v = rgba[y * w * 4 + x] ?? 0;
      bytes[p++] = v;
      s1 = (s1 + v) % 65521;
      s2 = (s2 + s1) % 65521;
    }
  }
  write32(p, ((s2 << 16) | s1) >>> 0);
  p += 4;

  // CRC32 helper for IHDR, IDAT, IEND
  const crc = (start: number, len: number): number => {
    let c = 0xffffffff;
    for (let i = start; i < start + len; i++) {
      c ^= bytes[i] ?? 0;
      for (let k = 0; k < 8; k++) c = (c >>> 1) ^ (0xedb88320 & -(c & 1));
    }
    return (c ^ 0xffffffff) >>> 0;
  };
  write32(29, crc(12, 17));
  write32(p, crc(37, 4 + idat));
  p += 4;

  write32(p, 0);
  bytes.set([73, 69, 78, 68], p + 4); // IEND
  write32(p + 8, crc(p + 4, 4));

  return `data:image/png;base64,${bytesToBase64(bytes)}`;
}

const dataUrlCache = new Map<string, string>();

/** Decode a Base64 ThumbHash string into a cached `data:image/png;base64,...` URI (SSR-safe!). */
export function thumbHashToDataURL(thumbhashB64: string): string {
  const hit = dataUrlCache.get(thumbhashB64);
  if (hit !== undefined) return hit;
  const bytes = base64ToBytes(thumbhashB64);
  const { w, h, rgba } = thumbHashToRGBA(bytes);
  const uri = rgbaToPngDataURL(w, h, rgba);
  if (dataUrlCache.size > 512) dataUrlCache.clear();
  dataUrlCache.set(thumbhashB64, uri);
  return uri;
}
