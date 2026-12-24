package jpeg_fast

// Pure-Odin Freestanding Wasm SIMD128 Baseline 4:2:0 JPEG Encoder
// - Operates zero-copy directly on RGBA buffers inside `jpeg_fast.wasm` linear memory!
// - SIMD128 BT.601 RGBA -> level-shifted 4:2:0 Y/Cb/Cr (8 pixels per vector op, zero overflow)
// - SIMD128 8x8 IJG Loeffler-Ligtenberg-Moschytz Forward DCT (4 lanes parallel `#simd[4]i32`)
// - Exact 0-error branchless SIMD128 reciprocal quantization (`((|v| + 4*q) >> 3) * recip >> 20`)
// - 64-bit register-pinned Huffman bit-writer with SWAR 4-byte 0xFF-free fast flush
// - Standard ITU-T T.81 Annex K quantization & Huffman tables (single-scan interleaved baseline SOF0)

import "base:intrinsics"
import "core:simd"

Huff_Code :: struct {
	code: u16,
	len:  u8,
}

Bit_Writer :: struct {
	out:     [^]u8,
	out_ptr: u32,
	pos:     u32,
	cap:     u32,
	buf:     u64,
	bits:    u32,
	oom:     bool,
}

g_enc_out_len: u32

// Standard ITU-T T.81 Annex K quantization tables (in natural 8x8 row-major order!)
STD_LUMA_QT := [64]u8{
	16, 11, 10, 16,  24,  40,  51,  61,
	12, 12, 14, 19,  26,  58,  60,  55,
	14, 13, 16, 24,  40,  57,  69,  56,
	14, 17, 22, 29,  51,  87,  80,  62,
	18, 22, 37, 56,  68, 109, 103,  77,
	24, 35, 55, 64,  81, 104, 113,  92,
	49, 64, 78, 87, 103, 121, 120, 101,
	72, 92, 95, 98, 112, 100, 103,  99,
}

STD_CHROMA_QT := [64]u8{
	17, 18, 24, 47, 99, 99, 99, 99,
	18, 21, 26, 66, 99, 99, 99, 99,
	24, 26, 56, 99, 99, 99, 99, 99,
	47, 66, 99, 99, 99, 99, 99, 99,
	99, 99, 99, 99, 99, 99, 99, 99,
	99, 99, 99, 99, 99, 99, 99, 99,
	99, 99, 99, 99, 99, 99, 99, 99,
	99, 99, 99, 99, 99, 99, 99, 99,
}

// Standard ITU-T T.81 Annex K Huffman table specifications
STD_DC_LUMA_BITS := [16]u8{0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0}
STD_DC_LUMA_VALS := [12]u8{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11}

STD_DC_CHROMA_BITS := [16]u8{0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0}
STD_DC_CHROMA_VALS := [12]u8{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11}

STD_AC_LUMA_BITS := [16]u8{0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 125}
STD_AC_LUMA_VALS := [162]u8{
	0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12,
	0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
	0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08,
	0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
	0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16,
	0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
	0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39,
	0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
	0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59,
	0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
	0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79,
	0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
	0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98,
	0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
	0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6,
	0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
	0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4,
	0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
	0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea,
	0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
	0xf9, 0xfa,
}

STD_AC_CHROMA_BITS := [16]u8{0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 119}
STD_AC_CHROMA_VALS := [162]u8{
	0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21,
	0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
	0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91,
	0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0,
	0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34,
	0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
	0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38,
	0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
	0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58,
	0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
	0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78,
	0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
	0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96,
	0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
	0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4,
	0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
	0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2,
	0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
	0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9,
	0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
	0xf9, 0xfa,
}

g_enc_tables_ready: bool
g_enc_dc_y: [12]Huff_Code
g_enc_dc_c: [12]Huff_Code
g_enc_ac_y: [256]Huff_Code
g_enc_ac_c: [256]Huff_Code

// Precomputed quantization tables (natural 8x8 order)
g_enc_q_y_u8: [64]u8
g_enc_q_c_u8: [64]u8
g_enc_q_y_bias: [64]i32
g_enc_q_y_recip: [64]i32
g_enc_q_c_bias: [64]i32
g_enc_q_c_recip: [64]i32
g_enc_last_q: u32

// 16x16 MCU work buffers (level-shifted i16 in [-128, 127])
g_enc_y: [256]i16
g_enc_cb: [64]i16
g_enc_cr: [64]i16

@(export)
jpeg_encode_len :: proc "c" () -> u32 { return g_enc_out_len }

@(private="file")
build_enc_huff :: proc "contextless" (bits: [^]u8, vals: [^]u8, out: [^]Huff_Code) {
	code: u32 = 0
	idx: u32 = 0
	for blen in u32(1) ..= 16 {
		cnt := u32(bits[blen - 1])
		for _ in u32(0) ..< cnt {
			sym := vals[idx]
			out[sym] = Huff_Code{code = u16(code), len = u8(blen)}
			code += 1
			idx += 1
		}
		code <<= 1
	}
}

@(private="file")
init_enc_huff_tables :: proc "contextless" () {
	if g_enc_tables_ready { return }
	build_enc_huff(&STD_DC_LUMA_BITS[0], &STD_DC_LUMA_VALS[0], &g_enc_dc_y[0])
	build_enc_huff(&STD_DC_CHROMA_BITS[0], &STD_DC_CHROMA_VALS[0], &g_enc_dc_c[0])
	build_enc_huff(&STD_AC_LUMA_BITS[0], &STD_AC_LUMA_VALS[0], &g_enc_ac_y[0])
	build_enc_huff(&STD_AC_CHROMA_BITS[0], &STD_AC_CHROMA_VALS[0], &g_enc_ac_c[0])
	g_enc_tables_ready = true
}

@(private="file")
init_enc_quant_tables :: proc "contextless" (quality: u32) {
	q := quality
	if q < 1 { q = 1 } else if q > 100 { q = 100 }
	if g_enc_last_q == q { return }
	scale := q < 50 ? (5000 / q) : (200 - 2 * q)
	for i in 0 ..< 64 {
		qy := (u32(STD_LUMA_QT[i]) * scale + 50) / 100
		if qy < 1 { qy = 1 } else if qy > 255 { qy = 255 }
		g_enc_q_y_u8[i] = u8(qy)
		g_enc_q_y_bias[i] = i32(4 * qy)
		g_enc_q_y_recip[i] = i32(((u32(1) << 20) + qy - 1) / qy)

		qc := (u32(STD_CHROMA_QT[i]) * scale + 50) / 100
		if qc < 1 { qc = 1 } else if qc > 255 { qc = 255 }
		g_enc_q_c_u8[i] = u8(qc)
		g_enc_q_c_bias[i] = i32(4 * qc)
		g_enc_q_c_recip[i] = i32(((u32(1) << 20) + qc - 1) / qc)
	}
	g_enc_last_q = q
}

@(private="file")
bw_ensure :: proc "contextless" (bw: ^Bit_Writer, need: u32) -> bool {
	if bw.pos + need <= bw.cap { return true }
	new_cap := bw.cap * 2
	if new_cap < bw.pos + need + 65536 {
		new_cap = bw.pos + need + 65536
	}
	if !ensure_mem(bw.out_ptr + new_cap + 64) {
		bw.oom = true
		return false
	}
	bw.cap = new_cap
	return true
}

@(private="file")
bw_put_u8 :: #force_inline proc "contextless" (bw: ^Bit_Writer, b: u8) {
	bw.out[bw.pos] = b
	bw.pos += 1
}

@(private="file")
bw_put_be16 :: #force_inline proc "contextless" (bw: ^Bit_Writer, v: u32) {
	bw.out[bw.pos] = u8(v >> 8)
	bw.out[bw.pos + 1] = u8(v & 0xFF)
	bw.pos += 2
}

// Flush top 32 bits of bit_buf with SWAR 0xFF-free 4-byte fast store!
@(private="file")
bw_flush32 :: #force_inline proc "contextless" (out: [^]u8, pos_in: u32, buf_in: u64, bits_in: u32) -> (u32, u64, u32) {
	pos := pos_in
	w := u32(buf_in >> 32)
	z := ~w
	if ((z - 0x01010101) & w & 0x80808080) == 0 {
		intrinsics.unaligned_store(cast(^u32)(&out[pos]), intrinsics.byte_swap(w))
		pos += 4
	} else {
		b0 := u8(w >> 24); out[pos] = b0; pos += 1; if b0 == 0xFF { out[pos] = 0; pos += 1 }
		b1 := u8(w >> 16); out[pos] = b1; pos += 1; if b1 == 0xFF { out[pos] = 0; pos += 1 }
		b2 := u8(w >> 8);  out[pos] = b2; pos += 1; if b2 == 0xFF { out[pos] = 0; pos += 1 }
		b3 := u8(w);       out[pos] = b3; pos += 1; if b3 == 0xFF { out[pos] = 0; pos += 1 }
	}
	return pos, buf_in << 32, bits_in - 32
}

// 1D 8-point IJG Loeffler-Ligtenberg-Moschytz Forward DCT on 4 parallel lanes (#simd[4]i32).
// Pass 1: PASS1_BITS=2 (even_shift_l=2, prod_shift_r=11, bias=1024).
// Pass 2: PASS1_BITS=2 (even_shift_r=2, bias_e=2; prod_shift_r=15, bias_o=16384).
@(private="file")
fdct8_1d_pass1_simd4 :: #force_inline proc "contextless" (
	x0, x1, x2, x3, x4, x5, x6, x7: #simd[4]i32,
) -> (
	#simd[4]i32, #simd[4]i32, #simd[4]i32, #simd[4]i32,
	#simd[4]i32, #simd[4]i32, #simd[4]i32, #simd[4]i32,
) {
	tmp0 := simd.add(x0, x7)
	tmp7 := simd.sub(x0, x7)
	tmp1 := simd.add(x1, x6)
	tmp6 := simd.sub(x1, x6)
	tmp2 := simd.add(x2, x5)
	tmp5 := simd.sub(x2, x5)
	tmp3 := simd.add(x3, x4)
	tmp4 := simd.sub(x3, x4)

	// Even part (PASS1_BITS = 2)
	tmp10 := simd.add(tmp0, tmp3)
	tmp13 := simd.sub(tmp0, tmp3)
	tmp11 := simd.add(tmp1, tmp2)
	tmp12 := simd.sub(tmp1, tmp2)

	sh2 := #simd[4]u32{2, 2, 2, 2}
	b11 := #simd[4]i32{1024, 1024, 1024, 1024}
	sh11 := #simd[4]u32{11, 11, 11, 11}

	o0 := simd.shl(simd.add(tmp10, tmp11), sh2)
	o4 := simd.shl(simd.sub(tmp10, tmp11), sh2)

	ez1 := simd.mul(simd.add(tmp12, tmp13), #simd[4]i32{4433, 4433, 4433, 4433})
	o2 := simd.shr(simd.add(simd.add(ez1, simd.mul(tmp13, #simd[4]i32{6270, 6270, 6270, 6270})), b11), sh11)
	o6 := simd.shr(simd.add(simd.sub(ez1, simd.mul(tmp12, #simd[4]i32{15137, 15137, 15137, 15137})), b11), sh11)

	// Odd part (exact IJG jfdctint.c constants)
	z1 := simd.add(tmp4, tmp7)
	z2 := simd.add(tmp5, tmp6)
	z3 := simd.add(tmp4, tmp6)
	z4 := simd.add(tmp5, tmp7)
	z5 := simd.mul(simd.add(z3, z4), #simd[4]i32{9633, 9633, 9633, 9633})

	t4 := simd.mul(tmp4, #simd[4]i32{2446, 2446, 2446, 2446})
	t5 := simd.mul(tmp5, #simd[4]i32{16819, 16819, 16819, 16819})
	t6 := simd.mul(tmp6, #simd[4]i32{25172, 25172, 25172, 25172})
	t7 := simd.mul(tmp7, #simd[4]i32{12299, 12299, 12299, 12299})

	z1 = simd.mul(z1, #simd[4]i32{-7373, -7373, -7373, -7373})
	z2 = simd.mul(z2, #simd[4]i32{-20995, -20995, -20995, -20995})
	z3 = simd.add(simd.mul(z3, #simd[4]i32{-16069, -16069, -16069, -16069}), z5)
	z4 = simd.add(simd.mul(z4, #simd[4]i32{-3196, -3196, -3196, -3196}), z5)

	o7 := simd.shr(simd.add(simd.add(t4, simd.add(z1, z3)), b11), sh11)
	o5 := simd.shr(simd.add(simd.add(t5, simd.add(z2, z4)), b11), sh11)
	o3 := simd.shr(simd.add(simd.add(t6, simd.add(z2, z3)), b11), sh11)
	o1 := simd.shr(simd.add(simd.add(t7, simd.add(z1, z4)), b11), sh11)
	return o0, o1, o2, o3, o4, o5, o6, o7
}

@(private="file")
fdct8_1d_pass2_simd4 :: #force_inline proc "contextless" (
	x0, x1, x2, x3, x4, x5, x6, x7: #simd[4]i32,
) -> (
	#simd[4]i32, #simd[4]i32, #simd[4]i32, #simd[4]i32,
	#simd[4]i32, #simd[4]i32, #simd[4]i32, #simd[4]i32,
) {
	tmp0 := simd.add(x0, x7)
	tmp7 := simd.sub(x0, x7)
	tmp1 := simd.add(x1, x6)
	tmp6 := simd.sub(x1, x6)
	tmp2 := simd.add(x2, x5)
	tmp5 := simd.sub(x2, x5)
	tmp3 := simd.add(x3, x4)
	tmp4 := simd.sub(x3, x4)

	tmp10 := simd.add(tmp0, tmp3)
	tmp13 := simd.sub(tmp0, tmp3)
	tmp11 := simd.add(tmp1, tmp2)
	tmp12 := simd.sub(tmp1, tmp2)

	b2 := #simd[4]i32{2, 2, 2, 2}
	sh2 := #simd[4]u32{2, 2, 2, 2}
	b15 := #simd[4]i32{16384, 16384, 16384, 16384}
	sh15 := #simd[4]u32{15, 15, 15, 15}

	o0 := simd.shr(simd.add(simd.add(tmp10, tmp11), b2), sh2)
	o4 := simd.shr(simd.add(simd.sub(tmp10, tmp11), b2), sh2)

	ez1 := simd.mul(simd.add(tmp12, tmp13), #simd[4]i32{4433, 4433, 4433, 4433})
	o2 := simd.shr(simd.add(simd.add(ez1, simd.mul(tmp13, #simd[4]i32{6270, 6270, 6270, 6270})), b15), sh15)
	o6 := simd.shr(simd.add(simd.sub(ez1, simd.mul(tmp12, #simd[4]i32{15137, 15137, 15137, 15137})), b15), sh15)

	z1 := simd.add(tmp4, tmp7)
	z2 := simd.add(tmp5, tmp6)
	z3 := simd.add(tmp4, tmp6)
	z4 := simd.add(tmp5, tmp7)
	z5 := simd.mul(simd.add(z3, z4), #simd[4]i32{9633, 9633, 9633, 9633})

	t4 := simd.mul(tmp4, #simd[4]i32{2446, 2446, 2446, 2446})
	t5 := simd.mul(tmp5, #simd[4]i32{16819, 16819, 16819, 16819})
	t6 := simd.mul(tmp6, #simd[4]i32{25172, 25172, 25172, 25172})
	t7 := simd.mul(tmp7, #simd[4]i32{12299, 12299, 12299, 12299})

	z1 = simd.mul(z1, #simd[4]i32{-7373, -7373, -7373, -7373})
	z2 = simd.mul(z2, #simd[4]i32{-20995, -20995, -20995, -20995})
	z3 = simd.add(simd.mul(z3, #simd[4]i32{-16069, -16069, -16069, -16069}), z5)
	z4 = simd.add(simd.mul(z4, #simd[4]i32{-3196, -3196, -3196, -3196}), z5)

	o7 := simd.shr(simd.add(simd.add(t4, simd.add(z1, z3)), b15), sh15)
	o5 := simd.shr(simd.add(simd.add(t5, simd.add(z2, z4)), b15), sh15)
	o3 := simd.shr(simd.add(simd.add(t6, simd.add(z2, z3)), b15), sh15)
	o1 := simd.shr(simd.add(simd.add(t7, simd.add(z1, z4)), b15), sh15)
	return o0, o1, o2, o3, o4, o5, o6, o7
}

// Branchless 0-error exact SIMD128 quantization: round(v / (8*q)) == ((|v| + 4*q) >> 3) * recip >> 20
@(private="file")
quant_simd4 :: #force_inline proc "contextless" (v: #simd[4]i32, q_bias: #simd[4]i32, q_recip: #simd[4]i32) -> #simd[4]i32 {
	sign := simd.shr(v, #simd[4]u32{31, 31, 31, 31})
	abs_v := simd.sub(simd.bit_xor(v, sign), sign)
	m := simd.shr(simd.add(abs_v, q_bias), #simd[4]u32{3, 3, 3, 3})
	q_abs := simd.shr(simd.mul(m, q_recip), #simd[4]u32{20, 20, 20, 20})
	return simd.sub(simd.bit_xor(q_abs, sign), sign)
}

// Load 8 level-shifted i16 samples and split into two #simd[4]i32 vectors
@(private="file")
load_row_i16_to_i32x4_pair :: #force_inline proc "contextless" (p: [^]i16) -> (#simd[4]i32, #simd[4]i32) {
	v8 := intrinsics.unaligned_load(cast(^#simd[8]i16)p)
	lo := cast(#simd[4]i32)simd.shuffle(v8, v8, 0, 1, 2, 3)
	hi := cast(#simd[4]i32)simd.shuffle(v8, v8, 4, 5, 6, 7)
	return lo, hi
}

// Full 8x8 SIMD128 FDCT + exact reciprocal quantization -> stores quantized natural-order [64]i32!
@(private="file")
fdct_quant_8x8_simd :: proc "contextless" (
	src: [^]i16,
	stride: u32,
	q_bias: ^[64]i32,
	q_recip: ^[64]i32,
	qblk: ^[64]i32,
) {
	l0, h0 := load_row_i16_to_i32x4_pair(src[0 * stride:])
	l1, h1 := load_row_i16_to_i32x4_pair(src[1 * stride:])
	l2, h2 := load_row_i16_to_i32x4_pair(src[2 * stride:])
	l3, h3 := load_row_i16_to_i32x4_pair(src[3 * stride:])
	l4, h4 := load_row_i16_to_i32x4_pair(src[4 * stride:])
	l5, h5 := load_row_i16_to_i32x4_pair(src[5 * stride:])
	l6, h6 := load_row_i16_to_i32x4_pair(src[6 * stride:])
	l7, h7 := load_row_i16_to_i32x4_pair(src[7 * stride:])

	// Pass 1: column FDCT on cols 0..3 and cols 4..7
	a0, a1, a2, a3, a4, a5, a6, a7 := fdct8_1d_pass1_simd4(l0, l1, l2, l3, l4, l5, l6, l7)
	b0, b1, b2, b3, b4, b5, b6, b7 := fdct8_1d_pass1_simd4(h0, h1, h2, h3, h4, h5, h6, h7)

	qb := cast([^]#simd[4]i32)q_bias
	qr := cast([^]#simd[4]i32)q_recip
	qo := cast([^]#simd[4]i32)qblk

	// Pass 2 (rows 0..3): transpose 4x8 -> 8 column vectors -> row FDCT -> transpose back -> quantize!
	tl0, tl1, tl2, tl3 := transpose_4x4_i32(a0, a1, a2, a3)
	th0, th1, th2, th3 := transpose_4x4_i32(b0, b1, b2, b3)
	p0, p1, p2, p3, p4, p5, p6, p7 := fdct8_1d_pass2_simd4(tl0, tl1, tl2, tl3, th0, th1, th2, th3)
	rl0, rl1, rl2, rl3 := transpose_4x4_i32(p0, p1, p2, p3)
	rh0, rh1, rh2, rh3 := transpose_4x4_i32(p4, p5, p6, p7)
	qo[0] = quant_simd4(rl0, qb[0], qr[0]); qo[1] = quant_simd4(rh0, qb[1], qr[1])
	qo[2] = quant_simd4(rl1, qb[2], qr[2]); qo[3] = quant_simd4(rh1, qb[3], qr[3])
	qo[4] = quant_simd4(rl2, qb[4], qr[4]); qo[5] = quant_simd4(rh2, qb[5], qr[5])
	qo[6] = quant_simd4(rl3, qb[6], qr[6]); qo[7] = quant_simd4(rh3, qb[7], qr[7])

	// Pass 2 (rows 4..7)
	bl0, bl1, bl2, bl3 := transpose_4x4_i32(a4, a5, a6, a7)
	bh0, bh1, bh2, bh3 := transpose_4x4_i32(b4, b5, b6, b7)
	c0, c1, c2, c3, c4, c5, c6, c7 := fdct8_1d_pass2_simd4(bl0, bl1, bl2, bl3, bh0, bh1, bh2, bh3)
	rl4, rl5, rl6, rl7 := transpose_4x4_i32(c0, c1, c2, c3)
	rh4, rh5, rh6, rh7 := transpose_4x4_i32(c4, c5, c6, c7)
	qo[8]  = quant_simd4(rl4, qb[8],  qr[8]);  qo[9]  = quant_simd4(rh4, qb[9],  qr[9])
	qo[10] = quant_simd4(rl5, qb[10], qr[10]); qo[11] = quant_simd4(rh5, qb[11], qr[11])
	qo[12] = quant_simd4(rl6, qb[12], qr[12]); qo[13] = quant_simd4(rh6, qb[13], qr[13])
	qo[14] = quant_simd4(rl7, qb[14], qr[14]); qo[15] = quant_simd4(rh7, qb[15], qr[15])
}

// Huffman-encode one quantized 8x8 block using register-pinned 64-bit Bit_Writer!
@(private="file")
huff_encode_block :: proc "contextless" (
	bw: ^Bit_Writer,
	qblk: ^[64]i32,
	dc_pred: ^i32,
	dc_tbl: ^[12]Huff_Code,
	ac_tbl: ^[256]Huff_Code,
) {
	out := bw.out
	pos := bw.pos
	buf := bw.buf
	bits := bw.bits

	// 1. DC differential encoding
	dc := qblk[0]
	diff := dc - dc_pred^
	dc_pred^ = dc

	if diff == 0 {
		hc := dc_tbl[0]
		nb := u32(hc.len)
		buf |= u64(hc.code) << u32(64 - bits - nb)
		bits += nb
	} else {
		av := diff < 0 ? u32(-diff) : u32(diff)
		cat := 32 - intrinsics.count_leading_zeros(av)
		if cat > 11 { cat = 11 }
		hc := dc_tbl[cat]
		val_bits := diff < 0 ? (u32(diff - 1) & ((u32(1) << cat) - 1)) : av
		comb := (u32(hc.code) << cat) | val_bits
		nb := u32(hc.len) + cat
		buf |= u64(comb) << u32(64 - bits - nb)
		bits += nb
	}
	if bits >= 32 {
		pos, buf, bits = bw_flush32(out, pos, buf, bits)
	}

	// 2. AC run-length + Huffman encoding (zigzag scan)
	// Find last non-zero AC index first? Scanning forward with zero-run counter is already branch-friendly and avoids touching qblk twice!
	zrl := ac_tbl[0xF0]
	zrl_code := u64(zrl.code)
	zrl_len := u32(zrl.len)
	run: u32 = 0

	for k in u32(1) ..< 64 {
		v := qblk[ZIGZAG[k]]
		if v == 0 {
			run += 1
			continue
		}
		for run >= 16 {
			buf |= zrl_code << u32(64 - bits - zrl_len)
			bits += zrl_len
			if bits >= 32 {
				pos, buf, bits = bw_flush32(out, pos, buf, bits)
			}
			run -= 16
		}
		av := v < 0 ? u32(-v) : u32(v)
		cat := 32 - intrinsics.count_leading_zeros(av)
		if cat > 10 { cat = 10 }
		hc := ac_tbl[(run << 4) | cat]
		val_bits := v < 0 ? (u32(v - 1) & ((u32(1) << cat) - 1)) : av
		comb := (u32(hc.code) << cat) | val_bits
		nb := u32(hc.len) + cat
		buf |= u64(comb) << u32(64 - bits - nb)
		bits += nb
		if bits >= 32 {
			pos, buf, bits = bw_flush32(out, pos, buf, bits)
		}
		run = 0
	}

	if run > 0 {
		eob := ac_tbl[0x00]
		nb := u32(eob.len)
		buf |= u64(eob.code) << u32(64 - bits - nb)
		bits += nb
		if bits >= 32 {
			pos, buf, bits = bw_flush32(out, pos, buf, bits)
		}
	}

	bw.pos = pos
	bw.buf = buf
	bw.bits = bits
}

// SIMD128 RGBA -> level-shifted 4:2:0 Y (16x16) + Cb (8x8) + Cr (8x8) for interior 16x16 MCU!
@(private="file")
rgba_to_ycbcr420_mcu_interior :: proc "contextless" (src: [^]u8, stride_bytes: u32) {
	z16 := #simd[16]u8{}
	c128_u16 := #simd[8]u16{128, 128, 128, 128, 128, 128, 128, 128}
	c128_i16 := #simd[8]i16{128, 128, 128, 128, 128, 128, 128, 128}
	c127_i16 := #simd[8]i16{127, 127, 127, 127, 127, 127, 127, 127}
	c2_u16 := #simd[8]u16{2, 2, 2, 2, 2, 2, 2, 2}
	sh8 := #simd[8]u16{8, 8, 8, 8, 8, 8, 8, 8}
	sh2 := #simd[8]u16{2, 2, 2, 2, 2, 2, 2, 2}
	sh7 := #simd[8]u16{7, 7, 7, 7, 7, 7, 7, 7}
	w_yr := #simd[8]u16{77, 77, 77, 77, 77, 77, 77, 77}
	w_yg := #simd[8]u16{150, 150, 150, 150, 150, 150, 150, 150}
	w_yb := #simd[8]u16{29, 29, 29, 29, 29, 29, 29, 29}
	w_cbr := #simd[8]i16{-43, -43, -43, -43, -43, -43, -43, -43}
	w_cbg := #simd[8]i16{-85, -85, -85, -85, -85, -85, -85, -85}
	w_crg := #simd[8]i16{-107, -107, -107, -107, -107, -107, -107, -107}
	w_crb := #simd[8]i16{-21, -21, -21, -21, -21, -21, -21, -21}

	for cy in u32(0) ..< 8 {
		ry := cy * 2
		r0 := src[ry * stride_bytes:]
		r1 := src[(ry + 1) * stride_bytes:]

		// Left 8 pixels of rows ry and ry+1
		p0a := intrinsics.unaligned_load(cast(^#simd[16]u8)(&r0[0]))
		p0b := intrinsics.unaligned_load(cast(^#simd[16]u8)(&r0[16]))
		rg0 := simd.shuffle(p0a, p0b, 0,4,8,12, 16,20,24,28, 1,5,9,13, 17,21,25,29)
		bb0 := simd.shuffle(p0a, p0b, 2,6,10,14, 18,22,26,30, 0,0,0,0, 0,0,0,0)
		R0L := transmute(#simd[8]u16)simd.shuffle(rg0, z16, 0,16, 1,17, 2,18, 3,19, 4,20, 5,21, 6,22, 7,23)
		G0L := transmute(#simd[8]u16)simd.shuffle(rg0, z16, 8,24, 9,25, 10,26, 11,27, 12,28, 13,29, 14,30, 15,31)
		B0L := transmute(#simd[8]u16)simd.shuffle(bb0, z16, 0,16, 1,17, 2,18, 3,19, 4,20, 5,21, 6,22, 7,23)
		Y0L := simd.sub(transmute(#simd[8]i16)simd.shr(simd.add(simd.add(simd.mul(R0L, w_yr), simd.mul(G0L, w_yg)), simd.add(simd.mul(B0L, w_yb), c128_u16)), sh8), c128_i16)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&g_enc_y[ry * 16 + 0]), Y0L)

		p1a := intrinsics.unaligned_load(cast(^#simd[16]u8)(&r1[0]))
		p1b := intrinsics.unaligned_load(cast(^#simd[16]u8)(&r1[16]))
		rg1 := simd.shuffle(p1a, p1b, 0,4,8,12, 16,20,24,28, 1,5,9,13, 17,21,25,29)
		bb1 := simd.shuffle(p1a, p1b, 2,6,10,14, 18,22,26,30, 0,0,0,0, 0,0,0,0)
		R1L := transmute(#simd[8]u16)simd.shuffle(rg1, z16, 0,16, 1,17, 2,18, 3,19, 4,20, 5,21, 6,22, 7,23)
		G1L := transmute(#simd[8]u16)simd.shuffle(rg1, z16, 8,24, 9,25, 10,26, 11,27, 12,28, 13,29, 14,30, 15,31)
		B1L := transmute(#simd[8]u16)simd.shuffle(bb1, z16, 0,16, 1,17, 2,18, 3,19, 4,20, 5,21, 6,22, 7,23)
		Y1L := simd.sub(transmute(#simd[8]i16)simd.shr(simd.add(simd.add(simd.mul(R1L, w_yr), simd.mul(G1L, w_yg)), simd.add(simd.mul(B1L, w_yb), c128_u16)), sh8), c128_i16)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&g_enc_y[(ry + 1) * 16 + 0]), Y1L)

		// Right 8 pixels of rows ry and ry+1
		p0c := intrinsics.unaligned_load(cast(^#simd[16]u8)(&r0[32]))
		p0d := intrinsics.unaligned_load(cast(^#simd[16]u8)(&r0[48]))
		rg2 := simd.shuffle(p0c, p0d, 0,4,8,12, 16,20,24,28, 1,5,9,13, 17,21,25,29)
		bb2 := simd.shuffle(p0c, p0d, 2,6,10,14, 18,22,26,30, 0,0,0,0, 0,0,0,0)
		R0R := transmute(#simd[8]u16)simd.shuffle(rg2, z16, 0,16, 1,17, 2,18, 3,19, 4,20, 5,21, 6,22, 7,23)
		G0R := transmute(#simd[8]u16)simd.shuffle(rg2, z16, 8,24, 9,25, 10,26, 11,27, 12,28, 13,29, 14,30, 15,31)
		B0R := transmute(#simd[8]u16)simd.shuffle(bb2, z16, 0,16, 1,17, 2,18, 3,19, 4,20, 5,21, 6,22, 7,23)
		Y0R := simd.sub(transmute(#simd[8]i16)simd.shr(simd.add(simd.add(simd.mul(R0R, w_yr), simd.mul(G0R, w_yg)), simd.add(simd.mul(B0R, w_yb), c128_u16)), sh8), c128_i16)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&g_enc_y[ry * 16 + 8]), Y0R)

		p1c := intrinsics.unaligned_load(cast(^#simd[16]u8)(&r1[32]))
		p1d := intrinsics.unaligned_load(cast(^#simd[16]u8)(&r1[48]))
		rg3 := simd.shuffle(p1c, p1d, 0,4,8,12, 16,20,24,28, 1,5,9,13, 17,21,25,29)
		bb3 := simd.shuffle(p1c, p1d, 2,6,10,14, 18,22,26,30, 0,0,0,0, 0,0,0,0)
		R1R := transmute(#simd[8]u16)simd.shuffle(rg3, z16, 0,16, 1,17, 2,18, 3,19, 4,20, 5,21, 6,22, 7,23)
		G1R := transmute(#simd[8]u16)simd.shuffle(rg3, z16, 8,24, 9,25, 10,26, 11,27, 12,28, 13,29, 14,30, 15,31)
		B1R := transmute(#simd[8]u16)simd.shuffle(bb3, z16, 0,16, 1,17, 2,18, 3,19, 4,20, 5,21, 6,22, 7,23)
		Y1R := simd.sub(transmute(#simd[8]i16)simd.shr(simd.add(simd.add(simd.mul(R1R, w_yr), simd.mul(G1R, w_yg)), simd.add(simd.mul(B1R, w_yb), c128_u16)), sh8), c128_i16)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&g_enc_y[(ry + 1) * 16 + 8]), Y1R)

		// 2x2 box-averaged 8 chroma samples (left 4 + right 4 -> single #simd[8]i16!)
		RsL := simd.add(R0L, R1L); RsR := simd.add(R0R, R1R)
		GsL := simd.add(G0L, G1L); GsR := simd.add(G0R, G1R)
		BsL := simd.add(B0L, B1L); BsR := simd.add(B0R, B1R)

		Re := simd.shuffle(RsL, RsR, 0, 2, 4, 6, 8, 10, 12, 14)
		Ro := simd.shuffle(RsL, RsR, 1, 3, 5, 7, 9, 11, 13, 15)
		Ge := simd.shuffle(GsL, GsR, 0, 2, 4, 6, 8, 10, 12, 14)
		Go := simd.shuffle(GsL, GsR, 1, 3, 5, 7, 9, 11, 13, 15)
		Be := simd.shuffle(BsL, BsR, 0, 2, 4, 6, 8, 10, 12, 14)
		Bo := simd.shuffle(BsL, BsR, 1, 3, 5, 7, 9, 11, 13, 15)

		Rc := transmute(#simd[8]i16)simd.shr(simd.add(simd.add(Re, Ro), c2_u16), sh2)
		Gc := transmute(#simd[8]i16)simd.shr(simd.add(simd.add(Ge, Go), c2_u16), sh2)
		Bc := transmute(#simd[8]i16)simd.shr(simd.add(simd.add(Be, Bo), c2_u16), sh2)

		// Level-shifted Cb & Cr in [-128, 127] (exact Q8, zero i16 overflow!)
		cb := simd.shr(simd.add(simd.add(simd.shl(Bc, sh7), simd.add(simd.mul(Rc, w_cbr), simd.mul(Gc, w_cbg))), c127_i16), sh8)
		cr := simd.shr(simd.add(simd.add(simd.shl(Rc, sh7), simd.add(simd.mul(Gc, w_crg), simd.mul(Bc, w_crb))), c127_i16), sh8)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&g_enc_cb[cy * 8]), cb)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&g_enc_cr[cy * 8]), cr)
	}
}

// Edge-clamped RGBA -> level-shifted 4:2:0 Y/Cb/Cr for boundary MCUs (width/height not multiple of 16)
@(private="file")
rgba_to_ycbcr420_mcu_edge :: proc "contextless" (src: [^]u8, width: u32, height: u32, bx: u32, by: u32) {
	stride := width * 4
	for cy in u32(0) ..< 8 {
		ry0 := by + cy * 2
		ry1 := ry0 + 1
		if ry0 >= height { ry0 = height - 1 }
		if ry1 >= height { ry1 = height - 1 }
		row0 := src[ry0 * stride:]
		row1 := src[ry1 * stride:]
		for cx in u32(0) ..< 8 {
			rx0 := bx + cx * 2
			rx1 := rx0 + 1
			if rx0 >= width { rx0 = width - 1 }
			if rx1 >= width { rx1 = width - 1 }

			p00 := rx0 * 4; p01 := rx1 * 4
			r00 := i32(row0[p00]); g00 := i32(row0[p00 + 1]); b00 := i32(row0[p00 + 2])
			r01 := i32(row0[p01]); g01 := i32(row0[p01 + 1]); b01 := i32(row0[p01 + 2])
			r10 := i32(row1[p00]); g10 := i32(row1[p00 + 1]); b10 := i32(row1[p00 + 2])
			r11 := i32(row1[p01]); g11 := i32(row1[p01 + 1]); b11 := i32(row1[p01 + 2])

			g_enc_y[(cy * 2 + 0) * 16 + (cx * 2 + 0)] = i16(((77 * r00 + 150 * g00 + 29 * b00 + 128) >> 8) - 128)
			g_enc_y[(cy * 2 + 0) * 16 + (cx * 2 + 1)] = i16(((77 * r01 + 150 * g01 + 29 * b01 + 128) >> 8) - 128)
			g_enc_y[(cy * 2 + 1) * 16 + (cx * 2 + 0)] = i16(((77 * r10 + 150 * g10 + 29 * b10 + 128) >> 8) - 128)
			g_enc_y[(cy * 2 + 1) * 16 + (cx * 2 + 1)] = i16(((77 * r11 + 150 * g11 + 29 * b11 + 128) >> 8) - 128)

			ra := (r00 + r01 + r10 + r11 + 2) >> 2
			ga := (g00 + g01 + g10 + g11 + 2) >> 2
			ba := (b00 + b01 + b10 + b11 + 2) >> 2
			g_enc_cb[cy * 8 + cx] = i16((128 * ba - 43 * ra - 85 * ga + 127) >> 8)
			g_enc_cr[cy * 8 + cx] = i16((128 * ra - 107 * ga - 21 * ba + 127) >> 8)
		}
	}
}

@(private="file")
write_dqt :: proc "contextless" (bw: ^Bit_Writer, tid: u8, qt_natural: ^[64]u8) {
	bw_put_u8(bw, 0xFF); bw_put_u8(bw, 0xDB)
	bw_put_be16(bw, 67)
	bw_put_u8(bw, tid)
	for k in 0 ..< 64 {
		bw_put_u8(bw, qt_natural[ZIGZAG[k]])
	}
}

@(private="file")
write_dht :: proc "contextless" (bw: ^Bit_Writer, class_id: u8, bits: [^]u8, vals: [^]u8, nvals: u32) {
	bw_put_u8(bw, 0xFF); bw_put_u8(bw, 0xC4)
	bw_put_be16(bw, 19 + nvals)
	bw_put_u8(bw, class_id)
	for i in u32(0) ..< 16 { bw_put_u8(bw, bits[i]) }
	for i in u32(0) ..< nvals { bw_put_u8(bw, vals[i]) }
}

// Encode RGBA8 in-place from linear memory to Baseline 4:2:0 JPEG!
// Returns linear-memory pointer to output JPEG bytes (length in `jpeg_encode_len()`), or 0 on error.
@(export)
jpeg_encode_rgba :: proc "c" (rgba_ptr: u32, width: u32, height: u32, quality: u32) -> u32 {
	if rgba_ptr == 0 || width == 0 || height == 0 || width > 65535 || height > 65535 {
		g_enc_out_len = 0
		return 0
	}
	init_enc_huff_tables()
	init_enc_quant_tables(quality)

	src_bytes := width * height * 4
	out_ptr := (rgba_ptr + src_bytes + 15) & ~u32(15)
	init_cap := width * height
	if init_cap < 65536 { init_cap = 65536 }
	init_cap += 16384
	if !ensure_mem(out_ptr + init_cap + 64) {
		g_enc_out_len = 0
		return 0
	}

	bw := Bit_Writer{
		out = transmute([^]u8)(uintptr(out_ptr)),
		out_ptr = out_ptr,
		pos = 0,
		cap = init_cap,
	}

	// SOI
	bw_put_u8(&bw, 0xFF); bw_put_u8(&bw, 0xD8)

	// APP0 (JFIF 1.01)
	bw_put_u8(&bw, 0xFF); bw_put_u8(&bw, 0xE0)
	bw_put_be16(&bw, 16)
	bw_put_u8(&bw, 'J'); bw_put_u8(&bw, 'F'); bw_put_u8(&bw, 'I'); bw_put_u8(&bw, 'F'); bw_put_u8(&bw, 0)
	bw_put_u8(&bw, 1); bw_put_u8(&bw, 1) // v1.01
	bw_put_u8(&bw, 0)                     // aspect ratio units
	bw_put_be16(&bw, 1); bw_put_be16(&bw, 1)
	bw_put_u8(&bw, 0); bw_put_u8(&bw, 0) // no thumbnail

	// DQT (Luma=0, Chroma=1)
	write_dqt(&bw, 0, &g_enc_q_y_u8)
	write_dqt(&bw, 1, &g_enc_q_c_u8)

	// SOF0 (Baseline DCT, 8-bit, 3 components 4:2:0)
	bw_put_u8(&bw, 0xFF); bw_put_u8(&bw, 0xC0)
	bw_put_be16(&bw, 17)
	bw_put_u8(&bw, 8)
	bw_put_be16(&bw, height)
	bw_put_be16(&bw, width)
	bw_put_u8(&bw, 3)
	bw_put_u8(&bw, 1); bw_put_u8(&bw, 0x22); bw_put_u8(&bw, 0) // Y:  2x2, QT 0
	bw_put_u8(&bw, 2); bw_put_u8(&bw, 0x11); bw_put_u8(&bw, 1) // Cb: 1x1, QT 1
	bw_put_u8(&bw, 3); bw_put_u8(&bw, 0x11); bw_put_u8(&bw, 1) // Cr: 1x1, QT 1

	// DHT (DC0, AC0, DC1, AC1)
	write_dht(&bw, 0x00, &STD_DC_LUMA_BITS[0], &STD_DC_LUMA_VALS[0], 12)
	write_dht(&bw, 0x10, &STD_AC_LUMA_BITS[0], &STD_AC_LUMA_VALS[0], 162)
	write_dht(&bw, 0x01, &STD_DC_CHROMA_BITS[0], &STD_DC_CHROMA_VALS[0], 12)
	write_dht(&bw, 0x11, &STD_AC_CHROMA_BITS[0], &STD_AC_CHROMA_VALS[0], 162)

	// SOS (single interleaved baseline scan)
	bw_put_u8(&bw, 0xFF); bw_put_u8(&bw, 0xDA)
	bw_put_be16(&bw, 12)
	bw_put_u8(&bw, 3)
	bw_put_u8(&bw, 1); bw_put_u8(&bw, 0x00) // Y:  DC0/AC0
	bw_put_u8(&bw, 2); bw_put_u8(&bw, 0x11) // Cb: DC1/AC1
	bw_put_u8(&bw, 3); bw_put_u8(&bw, 0x11) // Cr: DC1/AC1
	bw_put_u8(&bw, 0); bw_put_u8(&bw, 63); bw_put_u8(&bw, 0)

	src := transmute([^]u8)(uintptr(rgba_ptr))
	stride_bytes := width * 4
	mcus_x := (width + 15) >> 4
	mcus_y := (height + 15) >> 4
	full_x := width >> 4
	full_y := height >> 4

	dc_y: i32 = 0
	dc_cb: i32 = 0
	dc_cr: i32 = 0
	qblk: [64]i32

	for my in u32(0) ..< mcus_y {
		by := my << 4
		y_interior := my < full_y
		// Ensure plenty of space for an entire MCU row (~2 KiB max per MCU)
		if !bw_ensure(&bw, mcus_x * 2048 + 4096) {
			g_enc_out_len = 0
			return 0
		}
		for mx in u32(0) ..< mcus_x {
			bx := mx << 4
			if y_interior && mx < full_x {
				rgba_to_ycbcr420_mcu_interior(src[by * stride_bytes + bx * 4:], stride_bytes)
			} else {
				rgba_to_ycbcr420_mcu_edge(src, width, height, bx, by)
			}

			// 4 Y blocks (TL, TR, BL, BR)
			fdct_quant_8x8_simd(&g_enc_y[0], 16, &g_enc_q_y_bias, &g_enc_q_y_recip, &qblk)
			huff_encode_block(&bw, &qblk, &dc_y, &g_enc_dc_y, &g_enc_ac_y)

			fdct_quant_8x8_simd(&g_enc_y[8], 16, &g_enc_q_y_bias, &g_enc_q_y_recip, &qblk)
			huff_encode_block(&bw, &qblk, &dc_y, &g_enc_dc_y, &g_enc_ac_y)

			fdct_quant_8x8_simd(&g_enc_y[128], 16, &g_enc_q_y_bias, &g_enc_q_y_recip, &qblk)
			huff_encode_block(&bw, &qblk, &dc_y, &g_enc_dc_y, &g_enc_ac_y)

			fdct_quant_8x8_simd(&g_enc_y[136], 16, &g_enc_q_y_bias, &g_enc_q_y_recip, &qblk)
			huff_encode_block(&bw, &qblk, &dc_y, &g_enc_dc_y, &g_enc_ac_y)

			// Cb & Cr blocks
			fdct_quant_8x8_simd(&g_enc_cb[0], 8, &g_enc_q_c_bias, &g_enc_q_c_recip, &qblk)
			huff_encode_block(&bw, &qblk, &dc_cb, &g_enc_dc_c, &g_enc_ac_c)

			fdct_quant_8x8_simd(&g_enc_cr[0], 8, &g_enc_q_c_bias, &g_enc_q_c_recip, &qblk)
			huff_encode_block(&bw, &qblk, &dc_cr, &g_enc_dc_c, &g_enc_ac_c)
		}
	}

	// Pad remaining partial byte with 1-bits per ITU-T T.81 §F.1.2.3
	if bw.bits > 0 {
		pad := (8 - (bw.bits & 7)) & 7
		if pad > 0 {
			bw.buf |= ((u64(1) << pad) - 1) << u32(64 - bw.bits - pad)
			bw.bits += pad
		}
		for bw.bits >= 8 {
			b := u8(bw.buf >> 56)
			bw_put_u8(&bw, b)
			if b == 0xFF { bw_put_u8(&bw, 0x00) }
			bw.buf <<= 8
			bw.bits -= 8
		}
	}

	// EOI
	bw_put_u8(&bw, 0xFF); bw_put_u8(&bw, 0xD9)

	g_enc_out_len = bw.pos
	return out_ptr
}
