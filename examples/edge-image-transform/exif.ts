// Zero-Dependency JPEG APP1 EXIF Orientation Parser & Exact RGBA Transformer
// Supports all 8 EXIF orientations (1..8) and both little-endian ('II') and big-endian ('MM') TIFF headers.

export type ExifOrientation = 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8;

export interface OrientedRgba {
  readonly rgba: Uint8Array;
  readonly width: number;
  readonly height: number;
  readonly orientation: ExifOrientation;
}

function readU16(bytes: Uint8Array, off: number, littleEndian: boolean): number {
  const b0 = bytes[off] ?? 0;
  const b1 = bytes[off + 1] ?? 0;
  return littleEndian ? b0 | (b1 << 8) : (b0 << 8) | b1;
}

function readU32(bytes: Uint8Array, off: number, littleEndian: boolean): number {
  const b0 = bytes[off] ?? 0;
  const b1 = bytes[off + 1] ?? 0;
  const b2 = bytes[off + 2] ?? 0;
  const b3 = bytes[off + 3] ?? 0;
  if (littleEndian) {
    return (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)) >>> 0;
  }
  return ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3) >>> 0;
}

/**
 * Parse EXIF Orientation tag (0x0112) from a JPEG byte buffer.
 * Returns 1 (normal) if no valid EXIF APP1 Orientation tag is present.
 */
export function parseJpegExifOrientation(bytes: Uint8Array): ExifOrientation {
  if (bytes.length < 12 || bytes[0] !== 0xff || bytes[1] !== 0xd8) {
    return 1;
  }

  let pos = 2;
  while (pos + 4 <= bytes.length) {
    if (bytes[pos] !== 0xff) break;
    // Skip padding 0xFF bytes
    while (pos < bytes.length && bytes[pos] === 0xff) pos += 1;
    if (pos >= bytes.length) break;
    const marker = bytes[pos] ?? 0;
    pos += 1;

    // SOS (0xDA) or EOI (0xD9) -> stop scanning headers
    if (marker === 0xda || marker === 0xd9) break;
    // Standalone markers without length
    if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd8)) continue;

    if (pos + 2 > bytes.length) break;
    const segLen = readU16(bytes, pos, false);
    if (segLen < 2 || pos + segLen > bytes.length) break;

    // APP1 (0xE1) with "Exif\0\0"
    if (
      marker === 0xe1 &&
      segLen >= 16 &&
      bytes[pos + 2] === 0x45 && // E
      bytes[pos + 3] === 0x78 && // x
      bytes[pos + 4] === 0x69 && // i
      bytes[pos + 5] === 0x66 && // f
      bytes[pos + 6] === 0x00 &&
      bytes[pos + 7] === 0x00
    ) {
      const tiffStart = pos + 8;
      const segEnd = pos + segLen;
      if (tiffStart + 8 > segEnd) return 1;

      const e0 = bytes[tiffStart] ?? 0;
      const e1 = bytes[tiffStart + 1] ?? 0;
      let littleEndian: boolean;
      if (e0 === 0x49 && e1 === 0x49) {
        littleEndian = true; // 'II' Intel little-endian
      } else if (e0 === 0x4d && e1 === 0x4d) {
        littleEndian = false; // 'MM' Motorola big-endian
      } else {
        return 1;
      }

      if (readU16(bytes, tiffStart + 2, littleEndian) !== 0x002a) {
        return 1;
      }
      const ifd0Offset = readU32(bytes, tiffStart + 4, littleEndian);
      const ifd0Pos = tiffStart + ifd0Offset;
      if (ifd0Pos + 2 > segEnd) return 1;

      const entryCount = readU16(bytes, ifd0Pos, littleEndian);
      for (let i = 0; i < entryCount; i += 1) {
        const entryPos = ifd0Pos + 2 + i * 12;
        if (entryPos + 12 > segEnd) break;
        const tag = readU16(bytes, entryPos, littleEndian);
        if (tag === 0x0112) {
          const type = readU16(bytes, entryPos + 2, littleEndian);
          const count = readU32(bytes, entryPos + 4, littleEndian);
          if (type === 3 && count >= 1) {
            const val = readU16(bytes, entryPos + 8, littleEndian);
            if (val >= 1 && val <= 8) {
              return val as ExifOrientation;
            }
          }
          return 1;
        }
      }
      return 1;
    }

    pos += segLen;
  }

  return 1;
}

/**
 * Transform an RGBA pixel buffer according to EXIF Orientation (1..8).
 * Orientations 5, 6, 7, 8 transpose axes (swapping width <-> height).
 */
export function applyExifOrientationRgba(
  rgba: Uint8Array,
  width: number,
  height: number,
  orientation: ExifOrientation,
): OrientedRgba {
  if (orientation === 1) {
    return { rgba, width, height, orientation };
  }

  const swapAxes = orientation >= 5;
  const outW = swapAxes ? height : width;
  const outH = swapAxes ? width : height;
  const out = new Uint8Array(outW * outH * 4);

  for (let y = 0; y < height; y += 1) {
    const srcRow = y * width;
    for (let x = 0; x < width; x += 1) {
      let dx: number;
      let dy: number;
      switch (orientation) {
        case 2: // Flip horizontal
          dx = width - 1 - x;
          dy = y;
          break;
        case 3: // Rotate 180°
          dx = width - 1 - x;
          dy = height - 1 - y;
          break;
        case 4: // Flip vertical
          dx = x;
          dy = height - 1 - y;
          break;
        case 5: // Transpose (flip horizontal + rotate 270° CW)
          dx = y;
          dy = x;
          break;
        case 6: // Rotate 90° CW
          dx = height - 1 - y;
          dy = x;
          break;
        case 7: // Transverse (flip horizontal + rotate 90° CW)
          dx = height - 1 - y;
          dy = width - 1 - x;
          break;
        case 8: // Rotate 270° CW (90° CCW)
          dx = y;
          dy = width - 1 - x;
          break;
      }
      const si = (srcRow + x) * 4;
      const di = (dy * outW + dx) * 4;
      out[di] = rgba[si] ?? 0;
      out[di + 1] = rgba[si + 1] ?? 0;
      out[di + 2] = rgba[si + 2] ?? 0;
      out[di + 3] = rgba[si + 3] ?? 255;
    }
  }

  return { rgba: out, width: outW, height: outH, orientation };
}
