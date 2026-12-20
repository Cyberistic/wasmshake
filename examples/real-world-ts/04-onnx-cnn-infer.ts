// 04. onnxruntime-web — run ONLY a Vision CNN (Conv+Relu+MaxPool+Gemm+Softmax) out of 17,733 C++ funcs!
//   14.85 MB -> 4.64 MB (v0.3 PGO) -> 2.95 MB (-79.2%, v0.4 Extreme!)
import type { OrtModule } from './env.d.ts';

export async function runVisionCnnInference(
  ort: OrtModule,
  wasmBinary: Uint8Array,
  modelBytes: Uint8Array,
  inputs: readonly Float32Array[],
): Promise<Float32Array[]> {
  ort.env.wasm.numThreads = 1;
  ort.env.wasm.proxy = false;
  ort.env.wasm.wasmBinary = wasmBinary;

  const session = await ort.InferenceSession.create(modelBytes, {
    executionProviders: ['wasm'],
  });

  const outputs: Float32Array[] = [];
  for (const image of inputs) {
    const tensor = new ort.Tensor('float32', image, [1, 1, 8, 8]);
    const res = await session.run({ x: tensor });
    outputs.push(new Float32Array(res.probs.data));
  }
  return outputs;
}
