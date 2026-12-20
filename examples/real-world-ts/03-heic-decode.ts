// 03. libheif-js — decode real `.heic` photos to RGBA and watch AVIF/x265/encoders disappear!
//   1.46 MB -> 469 KB (v0.3 PGO) -> 272 KB (-80.9%, v0.4 Extreme!)
import type { LibHeifModule } from './env.d.ts';

export interface DecodedRgba {
  width: number;
  height: number;
  rgba: Uint8ClampedArray;
}

export async function decodeHeicToRgba(
  libheif: LibHeifModule,
  heicBytes: Uint8Array,
): Promise<DecodedRgba> {
  const decoder = new libheif.HeifDecoder();
  const images = decoder.decode(heicBytes);
  if (images.length === 0) throw new Error('No images found in HEIC stream');

  const img = images[0];
  const width = img.get_width();
  const height = img.get_height();
  const rgba = new Uint8ClampedArray(width * height * 4);

  await new Promise<void>((resolve, reject) => {
    img.display({ data: rgba, width, height }, (out) =>
      out ? resolve() : reject(new Error('HEIC RGBA decode failed')),
    );
  });
  return { width, height, rgba };
}
