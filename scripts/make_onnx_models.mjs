#!/usr/bin/env node
// Pure-JS zero-dependency ONNX IR v7 / Opset 13 protobuf generator.
// Generates two real, distinct neural-network models with deterministic float32 weights:
//   1. Model A (Vision CNN):       Conv -> Relu -> MaxPool -> Flatten -> Gemm -> Softmax
//   2. Model B (Transformer Block): LayerNorm(ReduceMean/Sub/Mul/Add/Sqrt/Div) -> MatMul -> Tanh/Sigmoid -> MatMul -> Softmax

import fs from 'node:fs';
import path from 'node:path';

// --- Minimal Protobuf wire encoder ---
function varint(v) {
  let n = BigInt(v);
  if (n < 0n) n = BigInt.asUintN(64, n);
  const out = [];
  do {
    let b = Number(n & 0x7fn);
    n >>= 7n;
    if (n !== 0n) b |= 0x80;
    out.push(b);
  } while (n !== 0n);
  return Uint8Array.from(out);
}

function concatBytes(parts) {
  let total = 0;
  for (const p of parts) total += p.length;
  const out = new Uint8Array(total);
  let off = 0;
  for (const p of parts) {
    out.set(p, off);
    off += p.length;
  }
  return out;
}

function fieldVarint(fieldNum, val) {
  return concatBytes([varint((fieldNum << 3) | 0), varint(val)]);
}

function fieldBytes(fieldNum, bytes) {
  const b = typeof bytes === 'string' ? new TextEncoder().encode(bytes) : bytes;
  return concatBytes([varint((fieldNum << 3) | 2), varint(b.length), b]);
}

function fieldFloat(fieldNum, val) {
  const buf = new ArrayBuffer(4);
  new DataView(buf).setFloat32(0, val, true);
  return concatBytes([varint((fieldNum << 3) | 5), new Uint8Array(buf)]);
}

// --- ONNX Protobuf constructors ---
const ONNX_FLOAT = 1; // TensorProto.DataType.FLOAT
const ATTR_FLOAT = 1;
const ATTR_INT = 2;
const ATTR_INTS = 7;

function attrInt(name, i) {
  return concatBytes([
    fieldBytes(1, name),      // name
    fieldVarint(3, i),        // i
    fieldVarint(20, ATTR_INT) // type = INT
  ]);
}

function attrFloat(name, f) {
  return concatBytes([
    fieldBytes(1, name),
    fieldFloat(2, f),
    fieldVarint(20, ATTR_FLOAT)
  ]);
}

function attrInts(name, ints) {
  const parts = [fieldBytes(1, name), fieldVarint(20, ATTR_INTS)];
  for (const v of ints) parts.push(fieldVarint(8, v)); // repeated int64 ints = 8
  return concatBytes(parts);
}

function makeNode(opType, inputs, outputs, attrs = [], name = '') {
  const parts = [];
  for (const inp of inputs) parts.push(fieldBytes(1, inp));
  for (const out of outputs) parts.push(fieldBytes(2, out));
  if (name) parts.push(fieldBytes(3, name));
  parts.push(fieldBytes(4, opType));
  for (const a of attrs) parts.push(fieldBytes(5, a));
  return concatBytes(parts);
}

function makeTensor(name, dims, floatValues) {
  const f32 = floatValues instanceof Float32Array ? floatValues : Float32Array.from(floatValues);
  const raw = new Uint8Array(f32.buffer, f32.byteOffset, f32.byteLength);
  const parts = [];
  for (const d of dims) parts.push(fieldVarint(1, d));       // repeated int64 dims = 1
  parts.push(fieldVarint(2, ONNX_FLOAT));                    // data_type = 2
  parts.push(fieldBytes(8, name));                           // name = 8
  parts.push(fieldBytes(9, raw));                            // raw_data = 9
  return concatBytes(parts);
}

function makeValueInfo(name, dims) {
  const shapeParts = dims.map((d) => fieldBytes(1, fieldVarint(1, d))); // TensorShapeProto.Dimension.dim_value = 1
  const tensorType = concatBytes([
    fieldVarint(1, ONNX_FLOAT),               // elem_type = 1
    fieldBytes(2, concatBytes(shapeParts))    // shape = 2
  ]);
  const typeProto = fieldBytes(1, tensorType); // TypeProto.tensor_type = 1
  return concatBytes([
    fieldBytes(1, name),      // name = 1
    fieldBytes(2, typeProto)  // type = 2
  ]);
}

function makeModel(graphName, nodes, initializers, inputs, outputs, opset = 13) {
  const graphParts = [];
  for (const n of nodes) graphParts.push(fieldBytes(1, n));
  graphParts.push(fieldBytes(2, graphName));
  for (const init of initializers) graphParts.push(fieldBytes(5, init));
  for (const inp of inputs) graphParts.push(fieldBytes(11, inp));
  for (const out of outputs) graphParts.push(fieldBytes(12, out));
  const graph = concatBytes(graphParts);

  const opsetImport = concatBytes([
    fieldBytes(1, ''),       // default ai.onnx domain
    fieldVarint(2, opset)
  ]);

  return concatBytes([
    fieldVarint(1, 7),               // ir_version = 7
    fieldBytes(2, 'wasmshake-bench'),// producer_name
    fieldBytes(3, '0.3.0'),          // producer_version
    fieldBytes(7, graph),            // graph
    fieldBytes(8, opsetImport)       // opset_import
  ]);
}

// Deterministic xorshift32 PRNG for repeatable weights.
function seededWeights(n, seed, scale = 0.25) {
  let s = seed >>> 0;
  const out = new Float32Array(n);
  for (let i = 0; i < n; i++) {
    s ^= s << 13;
    s ^= s >>> 17;
    s ^= s << 5;
    out[i] = (((s >>> 0) / 0xffffffff) * 2 - 1) * scale;
  }
  return out;
}

// Model A: Vision CNN Classifier (Conv -> Relu -> MaxPool -> Flatten -> Gemm -> Softmax)
export function buildVisionCnnOnnx() {
  const convW = makeTensor('conv_w', [4, 1, 3, 3], seededWeights(4 * 1 * 3 * 3, 0x12345678, 0.4));
  const convB = makeTensor('conv_b', [4], seededWeights(4, 0x23456789, 0.1));
  const fcW = makeTensor('fc_w', [64, 10], seededWeights(64 * 10, 0x3456789a, 0.2));
  const fcB = makeTensor('fc_b', [10], seededWeights(10, 0x456789ab, 0.05));

  const nodes = [
    makeNode('Conv', ['x', 'conv_w', 'conv_b'], ['c1'], [
      attrInts('kernel_shape', [3, 3]),
      attrInts('pads', [1, 1, 1, 1]),
      attrInts('strides', [1, 1]),
    ], 'conv1'),
    makeNode('Relu', ['c1'], ['r1'], [], 'relu1'),
    makeNode('MaxPool', ['r1'], ['p1'], [
      attrInts('kernel_shape', [2, 2]),
      attrInts('strides', [2, 2]),
    ], 'pool1'),
    makeNode('Flatten', ['p1'], ['f1'], [attrInt('axis', 1)], 'flat1'),
    makeNode('Gemm', ['f1', 'fc_w', 'fc_b'], ['logits'], [
      attrFloat('alpha', 1.0),
      attrFloat('beta', 1.0),
      attrInt('transA', 0),
      attrInt('transB', 0),
    ], 'gemm1'),
    makeNode('Softmax', ['logits'], ['probs'], [attrInt('axis', 1)], 'softmax1'),
  ];

  return makeModel(
    'vision_cnn',
    nodes,
    [convW, convB, fcW, fcB],
    [makeValueInfo('x', [1, 1, 8, 8])],
    [makeValueInfo('probs', [1, 10])],
    13,
  );
}

// Model B: Transformer Block (ReduceMean/Sub/Mul/Add/Sqrt/Div LayerNorm -> MatMul -> Tanh*Sigmoid GLU -> MatMul -> Softmax)
export function buildTransformerBlockOnnx() {
  const eps = makeTensor('eps', [1], [1e-5]);
  const gamma = makeTensor('gamma', [16], new Float32Array(16).fill(1.0));
  const beta = makeTensor('beta', [16], new Float32Array(16).fill(0.0));
  const w1 = makeTensor('w1', [16, 32], seededWeights(16 * 32, 0x55aa1122, 0.3));
  const b1 = makeTensor('b1', [32], seededWeights(32, 0x66bb2233, 0.05));
  const wg = makeTensor('wg', [16, 32], seededWeights(16 * 32, 0x77cc3344, 0.3));
  const w2 = makeTensor('w2', [32, 8], seededWeights(32 * 8, 0x88dd4455, 0.25));
  const b2 = makeTensor('b2', [8], seededWeights(8, 0x99ee5566, 0.05));

  const nodes = [
    makeNode('ReduceMean', ['x'], ['mean'], [attrInts('axes', [-1]), attrInt('keepdims', 1)], 'ln_mean'),
    makeNode('Sub', ['x', 'mean'], ['diff'], [], 'ln_sub'),
    makeNode('Mul', ['diff', 'diff'], ['sq'], [], 'ln_sq'),
    makeNode('ReduceMean', ['sq'], ['var'], [attrInts('axes', [-1]), attrInt('keepdims', 1)], 'ln_var'),
    makeNode('Add', ['var', 'eps'], ['var_eps'], [], 'ln_eps'),
    makeNode('Sqrt', ['var_eps'], ['std'], [], 'ln_sqrt'),
    makeNode('Div', ['diff', 'std'], ['norm0'], [], 'ln_div'),
    makeNode('Mul', ['norm0', 'gamma'], ['norm1'], [], 'ln_scale'),
    makeNode('Add', ['norm1', 'beta'], ['norm'], [], 'ln_shift'),
    makeNode('MatMul', ['norm', 'w1'], ['h1_mm'], [], 'ffn_mm1'),
    makeNode('Add', ['h1_mm', 'b1'], ['h1'], [], 'ffn_b1'),
    makeNode('Tanh', ['h1'], ['act1'], [], 'ffn_tanh'),
    makeNode('MatMul', ['norm', 'wg'], ['h2'], [], 'ffn_gate_mm'),
    makeNode('Sigmoid', ['h2'], ['gate'], [], 'ffn_sigmoid'),
    makeNode('Mul', ['act1', 'gate'], ['gated'], [], 'ffn_glu'),
    makeNode('MatMul', ['gated', 'w2'], ['out_mm'], [], 'ffn_mm2'),
    makeNode('Add', ['out_mm', 'b2'], ['logits'], [], 'ffn_b2'),
    makeNode('Softmax', ['logits'], ['probs'], [attrInt('axis', -1)], 'out_softmax'),
  ];

  return makeModel(
    'transformer_block',
    nodes,
    [eps, gamma, beta, w1, b1, wg, w2, b2],
    [makeValueInfo('x', [1, 4, 16])],
    [makeValueInfo('probs', [1, 4, 8])],
    13,
  );
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const outDir = process.argv[2] || path.resolve('corpus/ml/models');
  fs.mkdirSync(outDir, { recursive: true });
  const cnn = buildVisionCnnOnnx();
  const tr = buildTransformerBlockOnnx();
  fs.writeFileSync(path.join(outDir, 'vision_cnn.onnx'), cnn);
  fs.writeFileSync(path.join(outDir, 'transformer_block.onnx'), tr);
  console.log(`Generated ${path.join(outDir, 'vision_cnn.onnx')} (${cnn.length} B)`);
  console.log(`Generated ${path.join(outDir, 'transformer_block.onnx')} (${tr.length} B)`);
}
