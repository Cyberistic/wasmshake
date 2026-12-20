// 06. @imagemagick/magick-wasm — call ONLY `resize()` + `grayscale()` out of 14,216 C++ funcs & 2.76 MB .data!
//   15.65 MB -> 3.05 MB (v0.3 PGO) -> 224 KB (-98.5%, v0.4 Extreme!)
import type { MagickModule } from './env.d.ts';

export async function magickResizeGray(
  mg: MagickModule,
  wasmBytes: Uint8Array,
  rgba: Uint8Array,
  width: number,
  height: number,
  targetW: number,
  targetH: number,
): Promise<Uint8Array> {
  await mg.initializeImageMagick(wasmBytes);
  const settings = new mg.MagickReadSettings();
  settings.width = width;
  settings.height = height;
  settings.format = mg.MagickFormat.Rgba;

  let result = new Uint8Array(0);
  mg.ImageMagick.read(rgba, settings, (img) => {
    img.resize(targetW, targetH);
    img.grayscale();
    img.write(mg.MagickFormat.Rgba, (out) => {
      result = new Uint8Array(out);
    });
  });
  return result;
}
