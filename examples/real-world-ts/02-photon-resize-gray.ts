// 02. @silvia-odwyer/photon-node — call ONLY `resize()` + `grayscale()` out of 191 exports!
//   1.88 MB -> 578 KB (static AST) -> 358 KB (v0.3 PGO) -> 16.2 KB (-99.1%, v0.4 Extreme!)
import type { PhotonModule } from './env.d.ts';

export function resizeAndGrayscale(
  photon: PhotonModule,
  rgba: Uint8Array,
  width: number,
  height: number,
  targetW: number,
  targetH: number,
): Uint8Array {
  const img = new photon.PhotonImage(rgba, width, height);
  const resized = photon.resize(img, targetW, targetH, 1);
  photon.grayscale(resized);
  const pixels = new Uint8Array(resized.get_raw_pixels());
  img.free();
  resized.free();
  return pixels;
}
