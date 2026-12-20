package nn_kernels

import "core:math"

// Static multi-op ML inference library compiled with `--emit-relocs` to demonstrate
// coupled 3-way CODE <-> DATA <-> TABLE relocation GC (`wasmshake --gc-relocs`):
// Shaking to `run_vision_cnn` statically drops Transformer/LLM ops (Attention, RoPE,
// RMSNorm, GELU, SiLU, Q8_0 Dequant, BPE Tokenizer) AND their static `.rodata` LUTs/vocab!

@(rodata)
GELU_LUT := [2048]f32{
	0 = 0.0, 1 = 0.001, 2 = 0.002, 512 = 0.25, 1024 = 0.5, 1536 = 0.8413, 2047 = 1.0,
}

@(rodata)
ROPE_COS_SIN_LUT := [4096]f32{
	0 = 1.0, 1 = 0.0, 2 = 0.9999, 3 = 0.01, 2048 = -1.0, 4095 = 0.5,
}

@(rodata)
BPE_VOCAB_TABLE := [8192]u8{
	0 = 'h', 1 = 'e', 2 = 'l', 3 = 'l', 4 = 'o',
	1024 = 'w', 1025 = 'a', 1026 = 's', 1027 = 'm',
	4096 = 't', 4097 = 'r', 4098 = 'a', 4099 = 'n', 4100 = 's',
	8191 = '!',
}

@(rodata)
Q8_SCALE_TABLE := [1024]f32{
	0 = 0.0078125, 1 = 0.015625, 512 = 0.03125, 1023 = 0.0625,
}

@(rodata)
CNN_FILTER_WEIGHTS := [36]f32{
	 0.25, -0.10,  0.15,  0.30,  0.50, -0.20,  0.10,  0.05, -0.15,
	-0.20,  0.40,  0.10,  0.15, -0.35,  0.25,  0.30,  0.10,  0.05,
	 0.10,  0.20, -0.30,  0.45,  0.15,  0.05, -0.10,  0.25,  0.20,
	 0.05, -0.15,  0.35, -0.20,  0.40,  0.10,  0.15, -0.05,  0.30,
}

Op_Fn :: proc "contextless" (dst: [^]f32, src: [^]f32, n: i32)

// Operator kernel vtables (live only for exported model family via 3-way reloc GC!).
@(rodata)
VISION_OPS := [4]Op_Fn{op_relu, op_maxpool_2x2, op_softmax, op_relu}

@(rodata)
TRANSFORMER_OPS := [6]Op_Fn{op_layernorm, op_rmsnorm, op_gelu, op_silu, op_rope, op_q8_dequant}

@(rodata)
TOKENIZER_OPS := [2]Op_Fn{op_bpe_encode, op_attention_head}

g_buf_a: [256]f32
g_buf_b: [256]f32
g_buf_c: [256]f32

op_relu :: proc "contextless" (dst: [^]f32, src: [^]f32, n: i32) {
	for i in 0 ..< n {
		v := src[i]
		dst[i] = v if v > 0 else 0
	}
}

op_maxpool_2x2 :: proc "contextless" (dst: [^]f32, src: [^]f32, n: i32) {
	// Pools 4 channels of 8x8 -> 4x4 (n = 4 channels)
	for c in 0 ..< n {
		for y in 0 ..< i32(4) {
			for x in 0 ..< i32(4) {
				base := c * 64 + (y * 2) * 8 + (x * 2)
				m := src[base]
				if src[base + 1] > m { m = src[base + 1] }
				if src[base + 8] > m { m = src[base + 8] }
				if src[base + 9] > m { m = src[base + 9] }
				dst[c * 16 + y * 4 + x] = m
			}
		}
	}
}

op_softmax :: proc "contextless" (dst: [^]f32, src: [^]f32, n: i32) {
	if n <= 0 { return }
	mx := src[0]
	for i in 1 ..< n {
		if src[i] > mx { mx = src[i] }
	}
	sum: f32 = 0
	for i in 0 ..< n {
		e := math.exp_f32(src[i] - mx)
		dst[i] = e
		sum += e
	}
	inv := f32(1.0) / sum
	for i in 0 ..< n {
		dst[i] *= inv
	}
}

op_conv2d_3x3 :: proc "contextless" (dst: [^]f32, src: [^]f32) {
	for oc in 0 ..< i32(4) {
		for y in 0 ..< i32(8) {
			for x in 0 ..< i32(8) {
				acc: f32 = 0.05 * f32(oc + 1)
				for ky in -1 ..= 1 {
					iy := y + i32(ky)
					if iy < 0 || iy >= 8 { continue }
					for kx in -1 ..= 1 {
						ix := x + i32(kx)
						if ix < 0 || ix >= 8 { continue }
						w := CNN_FILTER_WEIGHTS[oc * 9 + (i32(ky) + 1) * 3 + (i32(kx) + 1)]
						acc += src[iy * 8 + ix] * w
					}
				}
				dst[oc * 64 + y * 8 + x] = acc
			}
		}
	}
}

op_gemm_64x10 :: proc "contextless" (dst: [^]f32, src: [^]f32) {
	for o in 0 ..< i32(10) {
		acc: f32 = 0.01 * f32(o)
		for k in 0 ..< i32(64) {
			w := f32(((o * 31 + k * 17) % 23) - 11) * 0.03
			acc += src[k] * w
		}
		dst[o] = acc
	}
}

op_layernorm :: proc "contextless" (dst: [^]f32, src: [^]f32, n: i32) {
	mean: f32 = 0
	for i in 0 ..< n { mean += src[i] }
	mean /= f32(n)
	var_v: f32 = 0
	for i in 0 ..< n {
		d := src[i] - mean
		var_v += d * d
	}
	inv := f32(1.0) / math.sqrt_f32(var_v / f32(n) + 1e-5)
	for i in 0 ..< n {
		dst[i] = (src[i] - mean) * inv
	}
}

op_rmsnorm :: proc "contextless" (dst: [^]f32, src: [^]f32, n: i32) {
	ss: f32 = 0
	for i in 0 ..< n { ss += src[i] * src[i] }
	inv := f32(1.0) / math.sqrt_f32(ss / f32(n) + 1e-5)
	for i in 0 ..< n { dst[i] = src[i] * inv }
}

op_gelu :: proc "contextless" (dst: [^]f32, src: [^]f32, n: i32) {
	for i in 0 ..< n {
		idx := i32((src[i] + 4.0) * 256.0)
		if idx < 0 { idx = 0 }
		if idx > 2047 { idx = 2047 }
		dst[i] = src[i] * GELU_LUT[idx]
	}
}

op_silu :: proc "contextless" (dst: [^]f32, src: [^]f32, n: i32) {
	for i in 0 ..< n {
		x := src[i]
		dst[i] = x / (1.0 + math.exp_f32(-x))
	}
}

op_rope :: proc "contextless" (dst: [^]f32, src: [^]f32, n: i32) {
	for i := i32(0); i + 1 < n; i += 2 {
		c := ROPE_COS_SIN_LUT[(i * 2) & 4095]
		s := ROPE_COS_SIN_LUT[(i * 2 + 1) & 4095]
		dst[i] = src[i] * c - src[i + 1] * s
		dst[i + 1] = src[i] * s + src[i + 1] * c
	}
}

op_q8_dequant :: proc "contextless" (dst: [^]f32, src: [^]f32, n: i32) {
	for i in 0 ..< n {
		dst[i] = src[i] * Q8_SCALE_TABLE[i & 1023]
	}
}

op_bpe_encode :: proc "contextless" (dst: [^]f32, src: [^]f32, n: i32) {
	for i in 0 ..< n {
		b := BPE_VOCAB_TABLE[(i32(src[i]) * 13) & 8191]
		dst[i] = f32(b) / 255.0
	}
}

op_attention_head :: proc "contextless" (dst: [^]f32, src: [^]f32, n: i32) {
	// Scaled dot-product self-attention on n/4 tokens of dim 4
	seq := n / 4
	for t in 0 ..< seq {
		for d in 0 ..< i32(4) {
			acc: f32 = 0
			for s in 0 ..< seq {
				dot: f32 = 0
				for k in 0 ..< i32(4) {
					dot += src[t * 4 + k] * src[s * 4 + k]
				}
				w := math.exp_f32(dot * 0.5)
				acc += w * src[s * 4 + d]
			}
			dst[t * 4 + d] = acc / f32(seq)
		}
	}
}

@(export)
get_io_ptr :: proc "c" () -> [^]f32 {
	return &g_buf_a[0]
}

@(export)
get_out_ptr :: proc "c" () -> [^]f32 {
	return &g_buf_c[0]
}

@(export)
run_vision_cnn :: proc "c" (mode: i32) -> f32 {
	op_conv2d_3x3(&g_buf_b[0], &g_buf_a[0])
	// Dynamic dispatch through VISION_OPS vtable (forces indirect table slots for 3-way reloc GC!)
	VISION_OPS[mode & 3](&g_buf_b[0], &g_buf_b[0], 256)
	VISION_OPS[(mode + 1) & 3](&g_buf_a[0], &g_buf_b[0], 4)
	op_gemm_64x10(&g_buf_b[0], &g_buf_a[0])
	VISION_OPS[(mode + 2) & 3](&g_buf_c[0], &g_buf_b[0], 10)
	return g_buf_c[0]
}

@(export)
run_transformer_block :: proc "c" (start_op: i32, n: i32) -> f32 {
	for k in start_op ..< i32(len(TRANSFORMER_OPS)) {
		TRANSFORMER_OPS[k](&g_buf_b[0], &g_buf_a[0], n)
	}
	for k in i32(0) ..< i32(len(TOKENIZER_OPS)) {
		TOKENIZER_OPS[k](&g_buf_c[0], &g_buf_b[0], n)
	}
	return g_buf_c[0]
}
