// 05. @tensorflow/tfjs-backend-wasm — call ONLY `conv2d` + `relu` + `maxPool` out of 153 ops!
//   415 KB -> 70.3 KB (v0.3 PGO) -> 26.6 KB (-93.6%, v0.4 Extreme!)
import type { TfModule } from './env.d.ts';

export function runConv2dBlock(
  tf: TfModule,
  weights: Float32Array,
  inputs: readonly Float32Array[],
): Float32Array[] {
  const filter = tf.tensor4d(weights, [3, 3, 1, 4]);
  return inputs.map((buf) =>
    tf.tidy(() => {
      const x = tf.tensor4d(buf, [1, 8, 8, 1]);
      const conv = tf.conv2d(x, filter, 1, 'same');
      const act = tf.relu(conv);
      const pooled = tf.maxPool(act, 2, 2, 'valid');
      return new Float32Array(pooled.dataSync());
    }),
  );
}
