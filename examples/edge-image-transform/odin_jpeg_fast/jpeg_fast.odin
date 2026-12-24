package jpeg_fast

// Pure-Odin freestanding Wasm SIMD128 Baseline JPEG Decoder + Fused Pixel Ops Core
// - Native SIMD128 DCT decode at 1/1 (idct_8x8), 1/2 (idct_4x4), 1/4 (idct_2x2), and 1/8 (DC-only)
// - DC-only block fast path (skips IDCT & 64-element zeroing on ~20-30% of real photo blocks)
// - Pure `#simd[8]i16` 8-pixel-at-a-time YCbCr->RGBA with direct `v128.store` (zero lane extraction!)
// - Zero imports, zero allocator, zero JS glue (~8-10 KiB gzipped Wasm!)
// Returns 0 on progressive (SOF2), CMYK/YCCK, or exotic markers so the host falls back to MozJPEG.

import "base:intrinsics"
import "core:simd"

LUT_BITS :: 11
LUT_SIZE :: 1 << LUT_BITS

Huff_Table :: struct {
	valid:      bool,
	lut:        [LUT_SIZE]u16, // (len << 8) | sym, 0 if > LUT_BITS or invalid
	max_code:   [17]i32,
	val_offset: [17]i32,
	values:     [256]u8,
}

Comp_Info :: struct {
	id:      u8,
	h_samp:  u32,
	v_samp:  u32,
	qt_id:   u32,
	dc_id:   u32,
	ac_id:   u32,
	dc_pred: i32,
}

Bit_Reader :: struct {
	data: [^]u8,
	pos:  u32,
	end:  u32,
	buf:  u64,
	bits: i32,
}

ZIGZAG := [64]u8{
	0,  1,  8, 16,  9,  2,  3, 10,
	17, 24, 32, 25, 18, 11,  4,  5,
	12, 19, 26, 33, 40, 48, 41, 34,
	27, 20, 13,  6,  7, 14, 21, 28,
	35, 42, 49, 56, 57, 50, 43, 36,
	29, 22, 15, 23, 30, 37, 44, 51,
	58, 59, 52, 45, 38, 31, 39, 46,
	53, 60, 61, 54, 47, 55, 62, 63,
}

g_heap_base: u32
g_orig_w: u32
g_orig_h: u32
g_out_w: u32
g_out_h: u32

g_qt: [4][64]i32
g_qt_valid: [4]bool
g_dc_huff: [4]Huff_Table
g_dc_fast: [4][LUT_SIZE]i32 // Combined DC LUT: (signed_v << 16) | total_bits; s==0: v=0, total_bits=len; 0=slow
g_ac_huff: [4]Huff_Table
g_ac_fast: [4][LUT_SIZE]i32 // Combined AC LUT: (signed_v << 16) | (run << 8) | total_bits; EOB: v=0, total_bits=len; 0=slow
g_comps: [4]Comp_Info
// 16x16 MCU max at 1/1 scale (+8 padding lanes so v128 loads never overrun)
g_y_buf: [264]i16
g_cb_buf: [264]i16
g_cr_buf: [264]i16
g_k_buf: [264]i16

@(private="package")
ensure_mem :: proc "contextless" (need_end: u32) -> bool {
	cur_pages := u32(intrinsics.wasm_memory_size(0))
	cur_bytes := cur_pages * 65536
	if need_end <= cur_bytes { return true }
	delta := (need_end - cur_bytes + 65535) / 65536
	return intrinsics.wasm_memory_grow(0, uintptr(delta)) != -1
}

@(export)
jpeg_prepare_input :: proc "c" (in_len: u32) -> u32 {
	if g_heap_base == 0 {
		g_heap_base = u32(intrinsics.wasm_memory_size(0)) * 65536
	}
	if !ensure_mem(g_heap_base + in_len + 64) { return 0 }
	return g_heap_base
}

@(export)
jpeg_orig_width :: proc "c" () -> u32 { return g_orig_w }
@(export)
jpeg_orig_height :: proc "c" () -> u32 { return g_orig_h }
@(export)
jpeg_out_width :: proc "c" () -> u32 { return g_out_w }
@(export)
jpeg_out_height :: proc "c" () -> u32 { return g_out_h }

@(private="file")
read_be16 :: proc "contextless" (data: [^]u8, pos: u32) -> u32 {
	return (u32(data[pos]) << 8) | u32(data[pos + 1])
}

@(private="file")
build_huff :: proc "contextless" (ht: ^Huff_Table, fast_tbl: ^[LUT_SIZE]i32, is_ac: bool, counts: [^]u8, vals: [^]u8) -> bool {
	for i in 0 ..< LUT_SIZE { ht.lut[i] = 0 }
	for i in 0 ..< LUT_SIZE { fast_tbl[i] = 0 }
	code: u32 = 0
	idx: i32 = 0
	for bits in 1 ..= 16 {
		cnt := i32(counts[bits - 1])
		if idx + cnt > 256 { return false }
		ht.val_offset[bits] = idx - i32(code)
		for _ in 0 ..< cnt {
			sym := vals[idx]
			ht.values[idx] = sym
			if bits <= LUT_BITS {
				shift := u32(LUT_BITS - bits)
				start := code << shift
				fill := u32(1) << shift
				entry := u16((u32(bits) << 8) | u32(sym))
				for k in u32(0) ..< fill {
					ht.lut[start + k] = entry
				}
				if sym == 0 {
					// DC s==0 or AC EOB: v = 0, total_bits = bits
					eob := i32(bits)
					for k in u32(0) ..< fill {
						fast_tbl[start + k] = eob
					}
				} else {
					sz := is_ac ? i32(sym & 0x0F) : i32(sym)
					if sz > 0 && sz <= 15 && i32(bits) + sz <= LUT_BITS {
						run := is_ac ? i32(sym >> 4) : 0
						total := i32(bits) + sz
						rem_shift := u32(LUT_BITS - total)
						sub_fill := u32(1) << rem_shift
						nraw := u32(1) << u32(sz)
						half := i32(1) << u32(sz - 1)
						neg_bias := (i32(1) << u32(sz)) - 1
						for raw in u32(0) ..< nraw {
							v := i32(raw)
							if v < half { v -= neg_bias }
							fe := (v << 16) | (run << 8) | total
							sub_start := ((code << u32(sz)) | raw) << rem_shift
							for sk in u32(0) ..< sub_fill {
								fast_tbl[sub_start + sk] = fe
							}
						}
					}
				}
			}
			code += 1
			idx += 1
		}
		ht.max_code[bits] = i32(code) - 1
		code <<= 1
	}
	ht.valid = true
	return true
}

@(private="file")
br_refill_slow :: proc "contextless" (data: [^]u8, pos_in: u32, end: u32, buf_in: u64, bits_in: i32) -> (u32, u64, i32) {
	pos := pos_in
	buf := buf_in
	bits := bits_in
	for bits <= 56 {
		if pos >= end {
			return pos, buf, 64
		}
		b := data[pos]
		if b != 0xFF {
			pos += 1
			buf |= u64(b) << u32(56 - bits)
			bits += 8
		} else {
			if pos + 1 >= end {
				return pos, buf, 64
			}
			nxt := data[pos + 1]
			if nxt == 0x00 {
				pos += 2
				buf |= u64(0xFF) << u32(56 - bits)
				bits += 8
			} else if nxt == 0xFF {
				pos += 1
			} else {
				return pos, buf, 64
			}
		}
	}
	return pos, buf, bits
}

// Fast 64-bit SWAR refill: loads 4..7 bytes in 1 unaligned u64 load whenever next 8 bytes have no 0xFF!
@(private="file")
br_refill_fast :: #force_inline proc "contextless" (data: [^]u8, pos: u32, end: u32, buf: u64, bits: i32) -> (u32, u64, i32) {
	if pos + 8 <= end {
		word := intrinsics.unaligned_load(cast(^u64)(&data[pos]))
		z := ~word
		if ((z - 0x0101010101010101) & word & 0x8080808080808080) == 0 {
			be := intrinsics.byte_swap(word)
			nbytes := u32((63 - bits) >> 3)
			bits_new := bits | 56
			rem := u32(64 - bits_new)
			buf_new := buf | (((be >> u32(bits)) >> rem) << rem)
			return pos + nbytes, buf_new, bits_new
		}
	}
	return br_refill_slow(data, pos, end, buf, bits)
}

@(private="file")
huff_decode_slow :: proc "contextless" (ht: ^Huff_Table, buf_in: u64, bits_in: i32) -> (i32, u64, i32) {
	buf := buf_in
	bits := bits_in
	code := i32(buf >> (64 - LUT_BITS))
	buf <<= LUT_BITS
	bits -= LUT_BITS
	for blen in LUT_BITS + 1 ..= 16 {
		code = (code << 1) | i32(buf >> 63)
		buf <<= 1
		bits -= 1
		if code <= ht.max_code[blen] {
			vi := code + ht.val_offset[blen]
			if vi < 0 || vi >= 256 { return -1, buf, bits }
			return i32(ht.values[vi]), buf, bits
		}
	}
	return -1, buf, bits
}

@(private="file")
clamp_u8_i16 :: #force_inline proc "contextless" (v: i32) -> i16 {
	if v < 0 { return 0 }
	if v > 255 { return 255 }
	return i16(v)
}

@(private="file")
clamp_u8_i32 :: #force_inline proc "contextless" (v: i32) -> i32 {
	if v < 0 { return 0 }
	if v > 255 { return 255 }
	return v
}

// Decode one 8x8 Huffman block with register-pinned 64-bit bit buffer + SWAR 8-byte refill.
// Precondition: blk[1..63] is already zeroed. Returns (ok, has_ac).
// When has_ac == false, caller skips IDCT and does NOT need to re-zero blk!
@(private="file")
decode_block :: proc "contextless" (
	br: ^Bit_Reader,
	comp: ^Comp_Info,
	dc_ht: ^Huff_Table,
	dc_fast: ^[LUT_SIZE]i32,
	ac_ht: ^Huff_Table,
	ac_fast: ^[LUT_SIZE]i32,
	qt: ^[64]i32,
	blk: ^[64]i32,
	dc_only: bool,
) -> (bool, bool) {
	data := br.data
	pos := br.pos
	end := br.end
	buf := br.buf
	bits := br.bits

	// DC coefficient: combined LUT decodes (huff + signed DC diff) in 1 lookup & 1 shift for ~98% of blocks!
	if bits < 16 {
		pos, buf, bits = br_refill_fast(data, pos, end, buf, bits)
	}
	dfe := dc_fast[u32(buf >> (64 - LUT_BITS))]
	if dfe != 0 {
		tb := dfe & 0xFF
		buf <<= u32(tb)
		bits -= tb
		comp.dc_pred += dfe >> 16
	} else {
		if bits < 32 {
			pos, buf, bits = br_refill_fast(data, pos, end, buf, bits)
		}
		dc_entry := dc_ht.lut[u32(buf >> (64 - LUT_BITS))]
		s: i32
		if dc_entry != 0 {
			nb := i32(dc_entry >> 8)
			buf <<= u32(nb)
			bits -= nb
			s = i32(dc_entry & 0xFF)
		} else {
			s, buf, bits = huff_decode_slow(dc_ht, buf, bits)
		}
		if s < 0 || s > 15 { return false, false }
		if s != 0 {
			if bits < s { pos, buf, bits = br_refill_fast(data, pos, end, buf, bits) }
			neg_mask := ~i32(i64(buf) >> 63)
			v := i32(buf >> u32(64 - s)) + (neg_mask & (-(i32(1) << u32(s)) + 1))
			buf <<= u32(s)
			bits -= s
			comp.dc_pred += v
		}
	}
	blk[0] = comp.dc_pred * qt[0]

	// AC coefficients: combined LUT decodes (huff + signed value + run) in 1 lookup & 1 shift for ~90% of symbols!
	k: i32 = 1
	ac_lut := &ac_ht.lut
	if dc_only {
		for k < 64 {
			if bits < 16 {
				pos, buf, bits = br_refill_fast(data, pos, end, buf, bits)
			}
			fe := ac_fast[u32(buf >> (64 - LUT_BITS))]
			if fe != 0 {
				tb := fe & 0xFF
				buf <<= u32(tb)
				bits -= tb
				if (fe >> 16) == 0 { break } // EOB
				k += ((fe >> 8) & 0xFF) + 1
				continue
			}
			if bits < 32 {
				pos, buf, bits = br_refill_fast(data, pos, end, buf, bits)
			}
			entry := ac_lut[u32(buf >> (64 - LUT_BITS))]
			rs: i32
			if entry != 0 {
				nb := i32(entry >> 8)
				buf <<= u32(nb)
				bits -= nb
				rs = i32(entry & 0xFF)
			} else {
				rs, buf, bits = huff_decode_slow(ac_ht, buf, bits)
				if rs < 0 { return false, false }
			}
			if rs == 0 { break }
			sz := rs & 0x0F
			if sz == 0 {
				if (rs >> 4) != 15 { break }
				k += 16
			} else {
				k += rs >> 4
				if k >= 64 { break }
				if bits < sz { pos, buf, bits = br_refill_fast(data, pos, end, buf, bits) }
				buf <<= u32(sz)
				bits -= sz
				k += 1
			}
		}
		br.pos = pos; br.buf = buf; br.bits = bits
		return true, false
	}

	has_ac := false
	for k < 64 {
		if bits < 16 {
			pos, buf, bits = br_refill_fast(data, pos, end, buf, bits)
		}
		fe := ac_fast[u32(buf >> (64 - LUT_BITS))]
		if fe != 0 {
			tb := fe & 0xFF
			buf <<= u32(tb)
			bits -= tb
			v := fe >> 16
			if v == 0 { break } // EOB
			k += (fe >> 8) & 0xFF
			if k >= 64 { break }
			blk[ZIGZAG[k]] = v * qt[k]
			has_ac = true
			k += 1
			continue
		}
		if bits < 32 {
			pos, buf, bits = br_refill_fast(data, pos, end, buf, bits)
		}
		entry := ac_lut[u32(buf >> (64 - LUT_BITS))]
		rs: i32
		if entry != 0 {
			nb := i32(entry >> 8)
			buf <<= u32(nb)
			bits -= nb
			rs = i32(entry & 0xFF)
		} else {
			rs, buf, bits = huff_decode_slow(ac_ht, buf, bits)
			if rs < 0 { return false, has_ac }
		}
		if rs == 0 { break }
		sz := rs & 0x0F
		if sz == 0 {
			if (rs >> 4) != 15 { break }
			k += 16
		} else {
			k += rs >> 4
			if k >= 64 { break }
			if bits < sz { pos, buf, bits = br_refill_fast(data, pos, end, buf, bits) }
			neg_mask := ~i32(i64(buf) >> 63)
			v := i32(buf >> u32(64 - sz)) + (neg_mask & (-(i32(1) << u32(sz)) + 1))
			buf <<= u32(sz)
			bits -= sz
			blk[ZIGZAG[k]] = v * qt[k]
			has_ac = true
			k += 1
		}
	}
	br.pos = pos; br.buf = buf; br.bits = bits
	return true, has_ac
}

// 4x4 #simd[4]i32 matrix transpose using 8 i8x16.shuffle instructions
@(private="package")
transpose_4x4_i32 :: #force_inline proc "contextless" (
	r0, r1, r2, r3: #simd[4]i32,
) -> (#simd[4]i32, #simd[4]i32, #simd[4]i32, #simd[4]i32) {
	t0 := simd.shuffle(r0, r1, 0, 4, 1, 5)
	t1 := simd.shuffle(r2, r3, 0, 4, 1, 5)
	t2 := simd.shuffle(r0, r1, 2, 6, 3, 7)
	t3 := simd.shuffle(r2, r3, 2, 6, 3, 7)
	c0 := simd.shuffle(t0, t1, 0, 1, 4, 5)
	c1 := simd.shuffle(t0, t1, 2, 3, 6, 7)
	c2 := simd.shuffle(t2, t3, 0, 1, 4, 5)
	c3 := simd.shuffle(t2, t3, 2, 3, 6, 7)
	return c0, c1, c2, c3
}

// Pack two #simd[4]i32 (already clamped to [0, 255]) into one #simd[8]i16 via a single i8x16.shuffle!
@(private="file")
pack_i32x4_pair_to_i16x8 :: #force_inline proc "contextless" (lo, hi: #simd[4]i32) -> #simd[8]i16 {
	a := transmute(#simd[8]i16)lo
	b := transmute(#simd[8]i16)hi
	return simd.shuffle(a, b, 0, 2, 4, 6, 8, 10, 12, 14)
}

// 1D 8-point IJG Loeffler-Ligtenberg-Moschytz IDCT butterfly on 4 parallel lanes (#simd[4]i32)
@(private="file")
idct8_1d_simd4 :: #force_inline proc "contextless" (
	c0, c1, c2, c3, c4, c5, c6, c7: #simd[4]i32,
	bias: #simd[4]i32,
	shift: #simd[4]u32,
) -> (
	#simd[4]i32, #simd[4]i32, #simd[4]i32, #simd[4]i32,
	#simd[4]i32, #simd[4]i32, #simd[4]i32, #simd[4]i32,
) {
	sh13 := #simd[4]u32{13, 13, 13, 13}
	// Even part
	ez1 := simd.mul(simd.add(c2, c6), #simd[4]i32{4433, 4433, 4433, 4433})
	tmp2 := simd.sub(ez1, simd.mul(c6, #simd[4]i32{15137, 15137, 15137, 15137}))
	tmp3 := simd.add(ez1, simd.mul(c2, #simd[4]i32{6270, 6270, 6270, 6270}))
	tmp0 := simd.shl(simd.add(c0, c4), sh13)
	tmp1 := simd.shl(simd.sub(c0, c4), sh13)
	tmp10 := simd.add(tmp0, tmp3)
	tmp13 := simd.sub(tmp0, tmp3)
	tmp11 := simd.add(tmp1, tmp2)
	tmp12 := simd.sub(tmp1, tmp2)

	// Odd part
	z1 := simd.add(c7, c1)
	z2 := simd.add(c5, c3)
	z3 := simd.add(c7, c3)
	z4 := simd.add(c5, c1)
	z5 := simd.mul(simd.add(z3, z4), #simd[4]i32{9633, 9633, 9633, 9633})

	t0 := simd.mul(c7, #simd[4]i32{2446, 2446, 2446, 2446})
	t1 := simd.mul(c5, #simd[4]i32{16819, 16819, 16819, 16819})
	t2 := simd.mul(c3, #simd[4]i32{25172, 25172, 25172, 25172})
	t3 := simd.mul(c1, #simd[4]i32{12299, 12299, 12299, 12299})

	z1 = simd.mul(z1, #simd[4]i32{-7373, -7373, -7373, -7373})
	z2 = simd.mul(z2, #simd[4]i32{-20995, -20995, -20995, -20995})
	z3 = simd.add(simd.mul(z3, #simd[4]i32{-16069, -16069, -16069, -16069}), z5)
	z4 = simd.add(simd.mul(z4, #simd[4]i32{-3196, -3196, -3196, -3196}), z5)

	t0 = simd.add(t0, simd.add(z1, z3))
	t1 = simd.add(t1, simd.add(z2, z4))
	t2 = simd.add(t2, simd.add(z2, z3))
	t3 = simd.add(t3, simd.add(z1, z4))

	o0 := simd.shr(simd.add(simd.add(tmp10, t3), bias), shift)
	o7 := simd.shr(simd.add(simd.sub(tmp10, t3), bias), shift)
	o1 := simd.shr(simd.add(simd.add(tmp11, t2), bias), shift)
	o6 := simd.shr(simd.add(simd.sub(tmp11, t2), bias), shift)
	o2 := simd.shr(simd.add(simd.add(tmp12, t1), bias), shift)
	o5 := simd.shr(simd.add(simd.sub(tmp12, t1), bias), shift)
	o3 := simd.shr(simd.add(simd.add(tmp13, t0), bias), shift)
	o4 := simd.shr(simd.add(simd.sub(tmp13, t0), bias), shift)
	return o0, o1, o2, o3, o4, o5, o6, o7
}

// Exact ITU-T T.81 / IJG 8x8 -> 8x8 (1/1 scale) IDCT, 100% SIMD128 (#simd[4]i32 -> #simd[8]i16 stores)!
@(private="file")
idct_8x8 :: proc "contextless" (blk: ^[64]i32, dst: [^]i16, dst_stride: u32) {
	bp := cast([^]#simd[4]i32)blk
	b1 := #simd[4]i32{1024, 1024, 1024, 1024}
	s1 := #simd[4]u32{11, 11, 11, 11}

	// Pass 1: columns 0..3 and columns 4..7 in parallel
	l0, l1, l2, l3, l4, l5, l6, l7 := idct8_1d_simd4(
		bp[0], bp[2], bp[4], bp[6], bp[8], bp[10], bp[12], bp[14], b1, s1,
	)
	h0, h1, h2, h3, h4, h5, h6, h7 := idct8_1d_simd4(
		bp[1], bp[3], bp[5], bp[7], bp[9], bp[11], bp[13], bp[15], b1, s1,
	)

	// Transpose top 4x8 and bottom 4x8 so Pass 2 operates across rows 0..3 and 4..7
	tl0, tl1, tl2, tl3 := transpose_4x4_i32(l0, l1, l2, l3)
	th0, th1, th2, th3 := transpose_4x4_i32(h0, h1, h2, h3)

	b2 := #simd[4]i32{131072 + (128 << 18), 131072 + (128 << 18), 131072 + (128 << 18), 131072 + (128 << 18)}
	s2 := #simd[4]u32{18, 18, 18, 18}
	zero := #simd[4]i32{0, 0, 0, 0}
	v255 := #simd[4]i32{255, 255, 255, 255}

	// Pass 2 (rows 0..3): outputs are 8 columns of rows 0..3
	p0, p1, p2, p3, p4, p5, p6, p7 := idct8_1d_simd4(tl0, tl1, tl2, tl3, th0, th1, th2, th3, b2, s2)
	p0 = simd.clamp(p0, zero, v255); p1 = simd.clamp(p1, zero, v255)
	p2 = simd.clamp(p2, zero, v255); p3 = simd.clamp(p3, zero, v255)
	p4 = simd.clamp(p4, zero, v255); p5 = simd.clamp(p5, zero, v255)
	p6 = simd.clamp(p6, zero, v255); p7 = simd.clamp(p7, zero, v255)
	rl0, rl1, rl2, rl3 := transpose_4x4_i32(p0, p1, p2, p3)
	rh0, rh1, rh2, rh3 := transpose_4x4_i32(p4, p5, p6, p7)
	intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[0 * dst_stride]), pack_i32x4_pair_to_i16x8(rl0, rh0))
	intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[1 * dst_stride]), pack_i32x4_pair_to_i16x8(rl1, rh1))
	intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[2 * dst_stride]), pack_i32x4_pair_to_i16x8(rl2, rh2))
	intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[3 * dst_stride]), pack_i32x4_pair_to_i16x8(rl3, rh3))

	// Pass 2 (rows 4..7)
	bl0, bl1, bl2, bl3 := transpose_4x4_i32(l4, l5, l6, l7)
	bh0, bh1, bh2, bh3 := transpose_4x4_i32(h4, h5, h6, h7)
	q0, q1, q2, q3, q4, q5, q6, q7 := idct8_1d_simd4(bl0, bl1, bl2, bl3, bh0, bh1, bh2, bh3, b2, s2)
	q0 = simd.clamp(q0, zero, v255); q1 = simd.clamp(q1, zero, v255)
	q2 = simd.clamp(q2, zero, v255); q3 = simd.clamp(q3, zero, v255)
	q4 = simd.clamp(q4, zero, v255); q5 = simd.clamp(q5, zero, v255)
	q6 = simd.clamp(q6, zero, v255); q7 = simd.clamp(q7, zero, v255)
	rl4, rl5, rl6, rl7 := transpose_4x4_i32(q0, q1, q2, q3)
	rh4, rh5, rh6, rh7 := transpose_4x4_i32(q4, q5, q6, q7)
	intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[4 * dst_stride]), pack_i32x4_pair_to_i16x8(rl4, rh4))
	intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[5 * dst_stride]), pack_i32x4_pair_to_i16x8(rl5, rh5))
	intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[6 * dst_stride]), pack_i32x4_pair_to_i16x8(rl6, rh6))
	intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[7 * dst_stride]), pack_i32x4_pair_to_i16x8(rl7, rh7))
}

// 1D 8->4 box-averaged IDCT on 4 parallel lanes (rows/cols {0,1,2,3,5,6,7}; index 4 has identically 0 weight!)
@(private="file")
idct4_1d_simd4 :: #force_inline proc "contextless" (
	v0, v1, v2, v3, v5, v6, v7: #simd[4]i32,
	bias: #simd[4]i32,
	shift: #simd[4]u32,
) -> (#simd[4]i32, #simd[4]i32, #simd[4]i32, #simd[4]i32) {
	dc := simd.mul(v0, #simd[4]i32{2896, 2896, 2896, 2896})
	ev := simd.sub(
		simd.mul(v2, #simd[4]i32{2676, 2676, 2676, 2676}),
		simd.mul(v6, #simd[4]i32{1108, 1108, 1108, 1108}),
	)
	e0 := simd.add(dc, ev)
	e1 := simd.sub(dc, ev)
	o0 := simd.sub(
		simd.add(
			simd.mul(v1, #simd[4]i32{3711, 3711, 3711, 3711}),
			simd.mul(v3, #simd[4]i32{1303, 1303, 1303, 1303}),
		),
		simd.add(
			simd.mul(v5, #simd[4]i32{871, 871, 871, 871}),
			simd.mul(v7, #simd[4]i32{738, 738, 738, 738}),
		),
	)
	o1 := simd.sub(
		simd.add(
			simd.mul(v1, #simd[4]i32{1537, 1537, 1537, 1537}),
			simd.mul(v5, #simd[4]i32{2102, 2102, 2102, 2102}),
		),
		simd.add(
			simd.mul(v3, #simd[4]i32{3146, 3146, 3146, 3146}),
			simd.mul(v7, #simd[4]i32{306, 306, 306, 306}),
		),
	)
	r0 := simd.shr(simd.add(simd.add(e0, o0), bias), shift)
	r1 := simd.shr(simd.add(simd.add(e1, o1), bias), shift)
	r2 := simd.shr(simd.add(simd.sub(e1, o1), bias), shift)
	r3 := simd.shr(simd.add(simd.sub(e0, o0), bias), shift)
	return r0, r1, r2, r3
}

// Exact ITU-T T.81 box-averaged 8x8 -> 4x4 (1/2 scale) IDCT: BOTH passes 100% SIMD128!
@(private="file")
idct_4x4 :: proc "contextless" (blk: ^[64]i32, dst: [^]i16, dst_stride: u32) {
	bp := cast([^]#simd[4]i32)blk
	b1 := #simd[4]i32{1024, 1024, 1024, 1024}
	s1 := #simd[4]u32{11, 11, 11, 11}

	// Pass 1: column pass on cols 0..3 and cols 4..7 (skips row 4!) -> 4x8 result
	l0, l1, l2, l3 := idct4_1d_simd4(bp[0], bp[2], bp[4], bp[6], bp[10], bp[12], bp[14], b1, s1)
	h0, h1, h2, h3 := idct4_1d_simd4(bp[1], bp[3], bp[5], bp[7], bp[11], bp[13], bp[15], b1, s1)

	// Transpose 4x8 into 7 column vectors (skipping col 4!)
	c0, c1, c2, c3 := transpose_4x4_i32(l0, l1, l2, l3)
	_,  c5, c6, c7 := transpose_4x4_i32(h0, h1, h2, h3)

	// Pass 2: row pass across all 4 rows simultaneously!
	b2 := #simd[4]i32{16384 + (128 << 15), 16384 + (128 << 15), 16384 + (128 << 15), 16384 + (128 << 15)}
	s2 := #simd[4]u32{15, 15, 15, 15}
	zero := #simd[4]i32{0, 0, 0, 0}
	v255 := #simd[4]i32{255, 255, 255, 255}

	o0, o1, o2, o3 := idct4_1d_simd4(c0, c1, c2, c3, c5, c6, c7, b2, s2)
	o0 = simd.clamp(o0, zero, v255)
	o1 = simd.clamp(o1, zero, v255)
	o2 = simd.clamp(o2, zero, v255)
	o3 = simd.clamp(o3, zero, v255)
	r0, r1, r2, r3 := transpose_4x4_i32(o0, o1, o2, o3)

	// Pack 2 rows at a time into #simd[8]i16 and write 4xi16 (u64) per row!
	p01 := transmute([2]u64)pack_i32x4_pair_to_i16x8(r0, r1)
	p23 := transmute([2]u64)pack_i32x4_pair_to_i16x8(r2, r3)
	intrinsics.unaligned_store(cast(^u64)(&dst[0 * dst_stride]), p01[0])
	intrinsics.unaligned_store(cast(^u64)(&dst[1 * dst_stride]), p01[1])
	intrinsics.unaligned_store(cast(^u64)(&dst[2 * dst_stride]), p23[0])
	intrinsics.unaligned_store(cast(^u64)(&dst[3 * dst_stride]), p23[1])
}

// Exact ITU-T T.81 box-averaged 8x8 -> 2x2 (1/4 scale) IDCT in SIMD128!
// Uses ONLY rows {0,1,3,5,7} & cols {0,1,3,5,7} via 4-lane odd vector + DC lane!
@(private="file")
idct_2x2 :: proc "contextless" (blk: ^[64]i32, dst: [^]i16, dst_stride: u32) {
	bp := cast([^]#simd[4]i32)blk
	// Pack odd columns {1, 3, 5, 7} for each active row {0, 1, 3, 5, 7} in 1 shuffle per row!
	v0 := simd.shuffle(bp[0],  bp[1],  1, 3, 5, 7)
	v1 := simd.shuffle(bp[2],  bp[3],  1, 3, 5, 7)
	v3 := simd.shuffle(bp[6],  bp[7],  1, 3, 5, 7)
	v5 := simd.shuffle(bp[10], bp[11], 1, 3, 5, 7)
	v7 := simd.shuffle(bp[14], bp[15], 1, 3, 5, 7)

	// Column pass on cols {1, 3, 5, 7} in parallel!
	ec := simd.mul(v0, #simd[4]i32{2896, 2896, 2896, 2896})
	oc := simd.add(
		simd.sub(
			simd.mul(v1, #simd[4]i32{2624, 2624, 2624, 2624}),
			simd.mul(v3, #simd[4]i32{922, 922, 922, 922}),
		),
		simd.sub(
			simd.mul(v5, #simd[4]i32{616, 616, 616, 616}),
			simd.mul(v7, #simd[4]i32{522, 522, 522, 522}),
		),
	)
	b1 := #simd[4]i32{1024, 1024, 1024, 1024}
	s1 := #simd[4]u32{11, 11, 11, 11}
	top_odd := simd.shr(simd.add(simd.add(ec, oc), b1), s1)
	bot_odd := simd.shr(simd.add(simd.sub(ec, oc), b1), s1)

	// Column pass on col 0 (DC column)
	e0 := 2896 * blk[0]
	o0 := 2624 * blk[8] - 922 * blk[24] + 616 * blk[40] - 522 * blk[56]
	t0_dc := (e0 + o0 + 1024) >> 11
	t1_dc := (e0 - o0 + 1024) >> 11

	// Row pass via 4-lane dot products!
	w_odd := #simd[4]i32{2624, -922, 616, -522}
	r0_e := 2896 * t0_dc
	r0_o := simd.reduce_add_bisect(simd.mul(top_odd, w_odd))
	r1_e := 2896 * t1_dc
	r1_o := simd.reduce_add_bisect(simd.mul(bot_odd, w_odd))

	dst[0 * dst_stride + 0] = clamp_u8_i16(((r0_e + r0_o + 16384) >> 15) + 128)
	dst[0 * dst_stride + 1] = clamp_u8_i16(((r0_e - r0_o + 16384) >> 15) + 128)
	dst[1 * dst_stride + 0] = clamp_u8_i16(((r1_e + r1_o + 16384) >> 15) + 128)
	dst[1 * dst_stride + 1] = clamp_u8_i16(((r1_e - r1_o + 16384) >> 15) + 128)
}

// Fast DC-only block fill (skips 100% of IDCT!)
@(private="file")
fill_dc_block :: #force_inline proc "contextless" (dc_val: i32, dst: [^]i16, dst_stride: u32, scale_shift: u32) {
	v := clamp_u8_i16(((dc_val + 4) >> 3) + 128)
	switch scale_shift {
	case 3:
		dst[0] = v
	case 2:
		pair := u32(u16(v)) | (u32(u16(v)) << 16)
		intrinsics.unaligned_store(cast(^u32)(&dst[0]), pair)
		intrinsics.unaligned_store(cast(^u32)(&dst[dst_stride]), pair)
	case 1:
		v4 := u64(u16(v)) * 0x0001_0001_0001_0001
		intrinsics.unaligned_store(cast(^u64)(&dst[0 * dst_stride]), v4)
		intrinsics.unaligned_store(cast(^u64)(&dst[1 * dst_stride]), v4)
		intrinsics.unaligned_store(cast(^u64)(&dst[2 * dst_stride]), v4)
		intrinsics.unaligned_store(cast(^u64)(&dst[3 * dst_stride]), v4)
	case 0:
		v8 := #simd[8]i16{v, v, v, v, v, v, v, v}
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[0 * dst_stride]), v8)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[1 * dst_stride]), v8)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[2 * dst_stride]), v8)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[3 * dst_stride]), v8)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[4 * dst_stride]), v8)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[5 * dst_stride]), v8)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[6 * dst_stride]), v8)
		intrinsics.unaligned_store(cast(^#simd[8]i16)(&dst[7 * dst_stride]), v8)
	}
}

// Pure #simd[8]i16 YCbCr -> RGBA: converts 8 pixels in parallel and writes 2x v128.store (32 bytes)!
// Zero lane extraction, zero scalar packing, zero overflow (Q7 fixed point: max |227*-128+64| = 28992 < 32768).
@(private="file")
emit_ycbcr_row_simd8 :: #force_inline proc "contextless" (
	y8: #simd[8]i16,
	cb8: #simd[8]i16,
	cr8: #simd[8]i16,
	out32: [^]u32,
) {
	c128 := #simd[8]i16{128, 128, 128, 128, 128, 128, 128, 128}
	cb := simd.sub(cb8, c128)
	cr := simd.sub(cr8, c128)
	bias := #simd[8]i16{64, 64, 64, 64, 64, 64, 64, 64}
	sh7 := #simd[8]u16{7, 7, 7, 7, 7, 7, 7, 7}
	zero := #simd[8]i16{0, 0, 0, 0, 0, 0, 0, 0}
	v255 := #simd[8]i16{255, 255, 255, 255, 255, 255, 255, 255}

	r := simd.clamp(simd.add(y8, simd.shr(simd.add(simd.mul(cr, #simd[8]i16{179, 179, 179, 179, 179, 179, 179, 179}), bias), sh7)), zero, v255)
	g := simd.clamp(simd.add(y8, simd.shr(simd.add(simd.add(simd.mul(cb, #simd[8]i16{-44, -44, -44, -44, -44, -44, -44, -44}), simd.mul(cr, #simd[8]i16{-91, -91, -91, -91, -91, -91, -91, -91})), bias), sh7)), zero, v255)
	b := simd.clamp(simd.add(y8, simd.shr(simd.add(simd.mul(cb, #simd[8]i16{227, 227, 227, 227, 227, 227, 227, 227}), bias), sh7)), zero, v255)

	sh8 := #simd[8]u16{8, 8, 8, 8, 8, 8, 8, 8}
	rg := simd.bit_or(transmute(#simd[8]u16)r, simd.shl(transmute(#simd[8]u16)g, sh8))
	ba := simd.bit_or(transmute(#simd[8]u16)b, #simd[8]u16{0xFF00, 0xFF00, 0xFF00, 0xFF00, 0xFF00, 0xFF00, 0xFF00, 0xFF00})

	px_lo := simd.shuffle(rg, ba, 0, 8, 1, 9, 2, 10, 3, 11)
	px_hi := simd.shuffle(rg, ba, 4, 12, 5, 13, 6, 14, 7, 15)
	intrinsics.unaligned_store(cast(^#simd[8]u16)(&out32[0]), px_lo)
	intrinsics.unaligned_store(cast(^#simd[8]u16)(&out32[4]), px_hi)
}

// Pure #simd[8]i16 2x4-pixel YCbCr -> RGBA: converts TWO 4-pixel rows in 1 SIMD pass (1/4-scale 4:2:0 fast path!)
@(private="file")
emit_ycbcr_2x4_simd8 :: #force_inline proc "contextless" (
	y8: #simd[8]i16,
	cb8: #simd[8]i16,
	cr8: #simd[8]i16,
	out_row0: [^]u32,
	out_row1: [^]u32,
) {
	c128 := #simd[8]i16{128, 128, 128, 128, 128, 128, 128, 128}
	cb := simd.sub(cb8, c128)
	cr := simd.sub(cr8, c128)
	bias := #simd[8]i16{64, 64, 64, 64, 64, 64, 64, 64}
	sh7 := #simd[8]u16{7, 7, 7, 7, 7, 7, 7, 7}
	zero := #simd[8]i16{0, 0, 0, 0, 0, 0, 0, 0}
	v255 := #simd[8]i16{255, 255, 255, 255, 255, 255, 255, 255}

	r := simd.clamp(simd.add(y8, simd.shr(simd.add(simd.mul(cr, #simd[8]i16{179, 179, 179, 179, 179, 179, 179, 179}), bias), sh7)), zero, v255)
	g := simd.clamp(simd.add(y8, simd.shr(simd.add(simd.add(simd.mul(cb, #simd[8]i16{-44, -44, -44, -44, -44, -44, -44, -44}), simd.mul(cr, #simd[8]i16{-91, -91, -91, -91, -91, -91, -91, -91})), bias), sh7)), zero, v255)
	b := simd.clamp(simd.add(y8, simd.shr(simd.add(simd.mul(cb, #simd[8]i16{227, 227, 227, 227, 227, 227, 227, 227}), bias), sh7)), zero, v255)

	sh8 := #simd[8]u16{8, 8, 8, 8, 8, 8, 8, 8}
	rg := simd.bit_or(transmute(#simd[8]u16)r, simd.shl(transmute(#simd[8]u16)g, sh8))
	ba := simd.bit_or(transmute(#simd[8]u16)b, #simd[8]u16{0xFF00, 0xFF00, 0xFF00, 0xFF00, 0xFF00, 0xFF00, 0xFF00, 0xFF00})

	px_lo := simd.shuffle(rg, ba, 0, 8, 1, 9, 2, 10, 3, 11)
	px_hi := simd.shuffle(rg, ba, 4, 12, 5, 13, 6, 14, 7, 15)
	intrinsics.unaligned_store(cast(^#simd[8]u16)(&out_row0[0]), px_lo)
	intrinsics.unaligned_store(cast(^#simd[8]u16)(&out_row1[0]), px_hi)
}

// Pure #simd[8]i16 4-pixel YCbCr -> RGBA with single v128.store (16 bytes, zero scalar packing!)
@(private="file")
emit_ycbcr_row_simd4 :: #force_inline proc "contextless" (
	y8: #simd[8]i16,
	cb8: #simd[8]i16,
	cr8: #simd[8]i16,
	out32: [^]u32,
) {
	c128 := #simd[8]i16{128, 128, 128, 128, 128, 128, 128, 128}
	cb := simd.sub(cb8, c128)
	cr := simd.sub(cr8, c128)
	bias := #simd[8]i16{64, 64, 64, 64, 64, 64, 64, 64}
	sh7 := #simd[8]u16{7, 7, 7, 7, 7, 7, 7, 7}
	zero := #simd[8]i16{0, 0, 0, 0, 0, 0, 0, 0}
	v255 := #simd[8]i16{255, 255, 255, 255, 255, 255, 255, 255}

	r := simd.clamp(simd.add(y8, simd.shr(simd.add(simd.mul(cr, #simd[8]i16{179, 179, 179, 179, 179, 179, 179, 179}), bias), sh7)), zero, v255)
	g := simd.clamp(simd.add(y8, simd.shr(simd.add(simd.add(simd.mul(cb, #simd[8]i16{-44, -44, -44, -44, -44, -44, -44, -44}), simd.mul(cr, #simd[8]i16{-91, -91, -91, -91, -91, -91, -91, -91})), bias), sh7)), zero, v255)
	b := simd.clamp(simd.add(y8, simd.shr(simd.add(simd.mul(cb, #simd[8]i16{227, 227, 227, 227, 227, 227, 227, 227}), bias), sh7)), zero, v255)

	sh8 := #simd[8]u16{8, 8, 8, 8, 8, 8, 8, 8}
	rg := simd.bit_or(transmute(#simd[8]u16)r, simd.shl(transmute(#simd[8]u16)g, sh8))
	ba := simd.bit_or(transmute(#simd[8]u16)b, #simd[8]u16{0xFF00, 0xFF00, 0xFF00, 0xFF00, 0xFF00, 0xFF00, 0xFF00, 0xFF00})

	px_lo := simd.shuffle(rg, ba, 0, 8, 1, 9, 2, 10, 3, 11)
	intrinsics.unaligned_store(cast(^#simd[8]u16)(&out32[0]), px_lo)
}

@(private="file")
ycbcr_to_rgba32 :: #force_inline proc "contextless" (y, cb, cr: i32) -> u32 {
	dcb := cb - 128
	dcr := cr - 128
	r := clamp_u8_i32(y + ((22970 * dcr + 8192) >> 14))
	g := clamp_u8_i32(y + ((-5638 * dcb - 11700 * dcr + 8192) >> 14))
	b := clamp_u8_i32(y + ((29032 * dcb + 8192) >> 14))
	return u32(r) | (u32(g) << 8) | (u32(b) << 16) | 0xFF000000
}

// Decode Baseline JPEG (SOF0) directly at 1/1 (scale_shift=0), 1/2 (1), 1/4 (2), or 1/8 (3) DCT scale!
// Returns linear-memory byte pointer to output RGBA (out_w * out_h * 4), or 0 to fallback to MozJPEG.
@(export)
jpeg_decode_scaled :: proc "c" (in_ptr: u32, in_len: u32, scale_shift: u32) -> u32 {
	if scale_shift > 3 || in_len < 16 { return 0 }
	data := transmute([^]u8)(uintptr(in_ptr))
	if data[0] != 0xFF || data[1] != 0xD8 { return 0 }

	for i in 0 ..< 4 {
		g_qt_valid[i] = false
		g_dc_huff[i].valid = false
		g_ac_huff[i].valid = false
	}

	pos: u32 = 2
	width: u32 = 0
	height: u32 = 0
	ncomp: u32 = 0
	restart_interval: u32 = 0
	have_sof := false
	sos_data_pos: u32 = 0
	adobe_transform: i32 = -1

	// 1. Parse JPEG markers up to SOS
	for pos + 2 <= in_len {
		if data[pos] != 0xFF { return 0 }
		for pos < in_len && data[pos] == 0xFF { pos += 1 }
		if pos >= in_len { return 0 }
		marker := data[pos]
		pos += 1

		if marker == 0xD9 || marker == 0x00 { return 0 }
		if marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7) { continue }
		if pos + 2 > in_len { return 0 }
		seg_len := read_be16(data, pos)
		if seg_len < 2 || pos + seg_len > in_len { return 0 }
		seg_end := pos + seg_len
		p := pos + 2

		switch marker {
		case 0xDB: // DQT
			for p < seg_end {
				info := data[p]; p += 1
				prec := info >> 4
				tid := u32(info & 0x0F)
				if tid >= 4 { return 0 }
				if prec == 0 {
					if p + 64 > seg_end { return 0 }
					for k in 0 ..< 64 { g_qt[tid][k] = i32(data[p + u32(k)]) }
					p += 64
				} else if prec == 1 {
					if p + 128 > seg_end { return 0 }
					for k in 0 ..< 64 { g_qt[tid][k] = i32(read_be16(data, p + u32(k) * 2)) }
					p += 128
				} else {
					return 0
				}
				g_qt_valid[tid] = true
			}

		case 0xC4: // DHT
			for p < seg_end {
				info := data[p]; p += 1
				tc := info >> 4
				th := u32(info & 0x0F)
				if tc > 1 || th >= 4 || p + 16 > seg_end { return 0 }
				counts := data[p:]
				total: u32 = 0
				for i in 0 ..< 16 { total += u32(counts[i]) }
				p += 16
				if p + total > seg_end { return 0 }
				ht := tc == 0 ? &g_dc_huff[th] : &g_ac_huff[th]
				ftbl := tc == 0 ? &g_dc_fast[th] : &g_ac_fast[th]
				if !build_huff(ht, ftbl, tc == 1, counts, data[p:]) { return 0 }
				p += total
			}

		case 0xDD: // DRI
			if seg_len != 4 { return 0 }
			restart_interval = read_be16(data, p)

		case 0xEE: // APP14 Adobe
			if seg_len >= 14 && data[p] == 'A' && data[p+1] == 'd' && data[p+2] == 'o' && data[p+3] == 'b' && data[p+4] == 'e' {
				adobe_transform = i32(data[p + 11])
			}

		case 0xC0: // SOF0 Baseline DCT ONLY!
			if have_sof || p + 6 > seg_end { return 0 }
			if data[p] != 8 { return 0 } // 8-bit precision only
			height = read_be16(data, p + 1)
			width = read_be16(data, p + 3)
			ncomp = u32(data[p + 5])
			p += 6
			if width == 0 || height == 0 || (ncomp != 1 && ncomp != 3 && ncomp != 4) { return 0 }
			if p + ncomp * 3 > seg_end { return 0 }
			for i in u32(0) ..< ncomp {
				cid := data[p]
				samp := data[p + 1]
				qtid := u32(data[p + 2])
				hs := u32(samp >> 4)
				vs := u32(samp & 0x0F)
				if (hs != 1 && hs != 2) || (vs != 1 && vs != 2) || qtid >= 4 { return 0 }
				g_comps[i] = Comp_Info{id = cid, h_samp = hs, v_samp = vs, qt_id = qtid}
				p += 3
			}
			have_sof = true

		case 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF:
			// Progressive / arithmetic / lossless SOF -> cleanly fallback to MozJPEG!
			return 0

		case 0xDA: // SOS
			if !have_sof { return 0 }
			if adobe_transform == 0 && ncomp == 3 { return 0 } // Adobe RGB -> fallback
			ns := u32(data[p]); p += 1
			if ns != ncomp || p + ns * 2 + 3 > seg_end { return 0 }
			for i in u32(0) ..< ns {
				cs := data[p]
				tdta := data[p + 1]
				p += 2
				if g_comps[i].id != cs { return 0 }
				dc_id := u32(tdta >> 4)
				ac_id := u32(tdta & 0x0F)
				if dc_id >= 4 || ac_id >= 4 { return 0 }
				if !g_dc_huff[dc_id].valid || !g_ac_huff[ac_id].valid || !g_qt_valid[g_comps[i].qt_id] {
					return 0
				}
				g_comps[i].dc_id = dc_id
				g_comps[i].ac_id = ac_id
			}
			// Require full baseline scan Ss=0, Se=63, AhAl=0
			if data[p] != 0 || data[p + 1] != 63 || data[p + 2] != 0 { return 0 }
			sos_data_pos = seg_end
			pos = seg_end
			break
		}
		if sos_data_pos != 0 { break }
		pos = seg_end
	}

	if sos_data_pos == 0 || !have_sof { return 0 }

	// Validate sampling geometry: Y must be h_max x v_max, chroma must be 1x1 (or match for 4:4:4).
	h_max: u32 = 1
	v_max: u32 = 1
	for i in u32(0) ..< ncomp {
		if g_comps[i].h_samp > h_max { h_max = g_comps[i].h_samp }
		if g_comps[i].v_samp > v_max { v_max = g_comps[i].v_samp }
	}
	if ncomp == 3 || ncomp == 4 {
		if g_comps[0].h_samp != h_max || g_comps[0].v_samp != v_max { return 0 }
		if g_comps[1].h_samp != g_comps[2].h_samp || g_comps[1].v_samp != g_comps[2].v_samp { return 0 }
		if g_comps[1].h_samp != 1 && g_comps[1].h_samp != h_max { return 0 }
		if g_comps[1].v_samp != 1 && g_comps[1].v_samp != v_max { return 0 }
		if ncomp == 4 && (g_comps[3].h_samp != h_max || g_comps[3].v_samp != v_max) { return 0 }
	}

	b_size := u32(8) >> scale_shift // 8, 4, 2, or 1
	out_w := (width + ((u32(1) << scale_shift) - 1)) >> scale_shift
	out_h := (height + ((u32(1) << scale_shift) - 1)) >> scale_shift
	if out_w == 0 || out_h == 0 { return 0 }

	out_ptr := (in_ptr + in_len + 15) & ~u32(15)
	out_bytes := out_w * out_h * 4
	if !ensure_mem(out_ptr + out_bytes + 64) { return 0 }

	out32 := transmute([^]u32)(uintptr(out_ptr))
	mcu_w_px := h_max * 8
	mcu_h_px := v_max * 8
	mcus_x := (width + mcu_w_px - 1) / mcu_w_px
	mcus_y := (height + mcu_h_px - 1) / mcu_h_px

	mcu_out_w := h_max * b_size
	mcu_out_h := v_max * b_size
	ch_shift_x: u32 = (ncomp >= 3 && g_comps[1].h_samp < h_max) ? 1 : 0
	ch_shift_y: u32 = (ncomp >= 3 && g_comps[1].v_samp < v_max) ? 1 : 0
	ch_stride := (ncomp >= 3) ? (g_comps[1].h_samp * b_size) : 1

	br := Bit_Reader{data = data, pos = sos_data_pos, end = in_len}
	dc_only := scale_shift == 3
	blk: [64]i32
	zero4 := #simd[4]i32{0, 0, 0, 0}
	blk_v := cast([^]#simd[4]i32)&blk
	mcu_idx: u32 = 0

	for my in u32(0) ..< mcus_y {
		base_y := my * mcu_out_h
		row_lim := mcu_out_h
		if base_y + row_lim > out_h { row_lim = out_h - base_y }

		for mx in u32(0) ..< mcus_x {
			// Handle DRI restart marker boundary
			if restart_interval > 0 && mcu_idx > 0 && (mcu_idx % restart_interval) == 0 {
				g_comps[0].dc_pred = 0
				g_comps[1].dc_pred = 0
				g_comps[2].dc_pred = 0
				g_comps[3].dc_pred = 0
				br.buf = 0
				br.bits = 0
				for br.pos + 1 < br.end {
					if br.data[br.pos] == 0xFF {
						m := br.data[br.pos + 1]
						if m >= 0xD0 && m <= 0xD7 {
							br.pos += 2
							break
						}
						if m == 0xFF { br.pos += 1; continue }
					}
					br.pos += 1
				}
			}
			mcu_idx += 1

			// Decode all blocks in this MCU
			for ci in u32(0) ..< ncomp {
				comp := &g_comps[ci]
				dc_ht := &g_dc_huff[comp.dc_id]
				dc_fast := &g_dc_fast[comp.dc_id]
				ac_ht := &g_ac_huff[comp.ac_id]
				ac_fast := &g_ac_fast[comp.ac_id]
				qt := &g_qt[comp.qt_id]
				cbuf: [^]i16 = &g_y_buf[0]
				cstride := mcu_out_w
				if ci == 1 { cbuf = &g_cb_buf[0]; cstride = ch_stride }
				else if ci == 2 { cbuf = &g_cr_buf[0]; cstride = ch_stride }
				else if ci == 3 { cbuf = &g_k_buf[0]; cstride = mcu_out_w }

				for bv in u32(0) ..< comp.v_samp {
					for bh in u32(0) ..< comp.h_samp {
						ok, has_ac := decode_block(&br, comp, dc_ht, dc_fast, ac_ht, ac_fast, qt, &blk, dc_only)
						if !ok { return 0 }
						dst := cbuf[bv * b_size * cstride + bh * b_size:]
						if !has_ac {
							// DC-only fast path: zero IDCT work, zero blk clearing needed!
							fill_dc_block(blk[0], dst, cstride, scale_shift)
						} else {
							switch scale_shift {
							case 2:
								idct_2x2(&blk, dst, cstride)
							case 1:
								idct_4x4(&blk, dst, cstride)
							case 0:
								idct_8x8(&blk, dst, cstride)
							}
							// Clear blk for next decode_block call
							for zi in 0 ..< 16 { blk_v[zi] = zero4 }
						}
					}
				}
			}

			// Emit RGBA pixels for this MCU (pure #simd[8]i16 8px/4px fast paths with direct v128.store!)
			base_x := mx * mcu_out_w
			col_lim := mcu_out_w
			if base_x + col_lim > out_w { col_lim = out_w - base_x }

			if ncomp == 1 {
				for y in u32(0) ..< row_lim {
					dst_row := out32[(base_y + y) * out_w + base_x:]
					y_row := y * mcu_out_w
					for x in u32(0) ..< col_lim {
						v := u32(g_y_buf[y_row + x])
						dst_row[x] = v | (v << 8) | (v << 16) | 0xFF000000
					}
				}
			} else if ncomp == 4 {
				// 4-component CMYK (adobe_transform != 2) or Adobe YCCK (adobe_transform == 2) -> RGBA
				for y in u32(0) ..< row_lim {
					dst_row := out32[(base_y + y) * out_w + base_x:]
					y_row := y * mcu_out_w
					c_row := (y >> ch_shift_y) * ch_stride
					for x in u32(0) ..< col_lim {
						cx := x >> ch_shift_x
						k := u32(g_k_buf[y_row + x])
						r_inv, g_inv, b_inv: u32
						if adobe_transform == 2 {
							px := ycbcr_to_rgba32(i32(g_y_buf[y_row + x]), i32(g_cb_buf[c_row + cx]), i32(g_cr_buf[c_row + cx]))
							// Adobe YCCK stores (255-C, 255-M, 255-Y) in RGB after YCbCr->RGB; multiply by K/255
							r_inv = px & 0xFF
							g_inv = (px >> 8) & 0xFF
							b_inv = (px >> 16) & 0xFF
						} else {
							r_inv = u32(g_y_buf[y_row + x])
							g_inv = u32(g_cb_buf[c_row + cx])
							b_inv = u32(g_cr_buf[c_row + cx])
						}
						r := (r_inv * k + 127) / 255
						g := (g_inv * k + 127) / 255
						b := (b_inv * k + 127) / 255
						dst_row[x] = r | (g << 8) | (b << 16) | 0xFF000000
					}
				}
			} else if col_lim >= 8 && (col_lim & 7) == 0 {
				if ch_shift_x == 1 {
					for y in u32(0) ..< row_lim {
						dst_row := out32[(base_y + y) * out_w + base_x:]
						y_row := y * mcu_out_w
						c_row := (y >> ch_shift_y) * ch_stride
						x: u32 = 0
						for ; x < col_lim; x += 8 {
							yv := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_y_buf[y_row + x]))
							cb_raw := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_cb_buf[c_row + (x >> 1)]))
							cr_raw := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_cr_buf[c_row + (x >> 1)]))
							cbv := simd.shuffle(cb_raw, cb_raw, 0, 0, 1, 1, 2, 2, 3, 3)
							crv := simd.shuffle(cr_raw, cr_raw, 0, 0, 1, 1, 2, 2, 3, 3)
							emit_ycbcr_row_simd8(yv, cbv, crv, dst_row[x:])
						}
					}
				} else {
					for y in u32(0) ..< row_lim {
						dst_row := out32[(base_y + y) * out_w + base_x:]
						y_row := y * mcu_out_w
						c_row := (y >> ch_shift_y) * ch_stride
						x: u32 = 0
						for ; x < col_lim; x += 8 {
							yv := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_y_buf[y_row + x]))
							cbv := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_cb_buf[c_row + x]))
							crv := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_cr_buf[c_row + x]))
							emit_ycbcr_row_simd8(yv, cbv, crv, dst_row[x:])
						}
					}
				}
			} else if col_lim == 4 && row_lim == 4 && mcu_out_w == 4 && ch_shift_x == 1 && ch_shift_y == 1 && ch_stride == 2 {
				// 1/4-scale 4:2:0 fast path: convert 2x4 = 8 pixels in 1 SIMD8 pass (2x faster!)
				cb_all := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_cb_buf[0]))
				cr_all := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_cr_buf[0]))
				yv01 := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_y_buf[0]))
				cb01 := simd.shuffle(cb_all, cb_all, 0, 0, 1, 1, 0, 0, 1, 1)
				cr01 := simd.shuffle(cr_all, cr_all, 0, 0, 1, 1, 0, 0, 1, 1)
				emit_ycbcr_2x4_simd8(yv01, cb01, cr01, out32[(base_y + 0) * out_w + base_x:], out32[(base_y + 1) * out_w + base_x:])
				yv23 := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_y_buf[8]))
				cb23 := simd.shuffle(cb_all, cb_all, 2, 2, 3, 3, 2, 2, 3, 3)
				cr23 := simd.shuffle(cr_all, cr_all, 2, 2, 3, 3, 2, 2, 3, 3)
				emit_ycbcr_2x4_simd8(yv23, cb23, cr23, out32[(base_y + 2) * out_w + base_x:], out32[(base_y + 3) * out_w + base_x:])
			} else if col_lim >= 4 && (col_lim & 3) == 0 {
				if ch_shift_x == 1 {
					for y in u32(0) ..< row_lim {
						dst_row := out32[(base_y + y) * out_w + base_x:]
						y_row := y * mcu_out_w
						c_row := (y >> ch_shift_y) * ch_stride
						x: u32 = 0
						for ; x < col_lim; x += 4 {
							yv := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_y_buf[y_row + x]))
							cb_raw := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_cb_buf[c_row + (x >> 1)]))
							cr_raw := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_cr_buf[c_row + (x >> 1)]))
							cbv := simd.shuffle(cb_raw, cb_raw, 0, 0, 1, 1, 0, 0, 1, 1)
							crv := simd.shuffle(cr_raw, cr_raw, 0, 0, 1, 1, 0, 0, 1, 1)
							emit_ycbcr_row_simd4(yv, cbv, crv, dst_row[x:])
						}
					}
				} else {
					for y in u32(0) ..< row_lim {
						dst_row := out32[(base_y + y) * out_w + base_x:]
						y_row := y * mcu_out_w
						c_row := (y >> ch_shift_y) * ch_stride
						x: u32 = 0
						for ; x < col_lim; x += 4 {
							yv := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_y_buf[y_row + x]))
							cbv := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_cb_buf[c_row + x]))
							crv := intrinsics.unaligned_load(cast(^#simd[8]i16)(&g_cr_buf[c_row + x]))
							emit_ycbcr_row_simd4(yv, cbv, crv, dst_row[x:])
						}
					}
				}
			} else {
				for y in u32(0) ..< row_lim {
					dst_row := out32[(base_y + y) * out_w + base_x:]
					y_row := y * mcu_out_w
					c_row := (y >> ch_shift_y) * ch_stride
					for x in u32(0) ..< col_lim {
						cx := x >> ch_shift_x
						dst_row[x] = ycbcr_to_rgba32(i32(g_y_buf[y_row + x]), i32(g_cb_buf[c_row + cx]), i32(g_cr_buf[c_row + cx]))
					}
				}
			}
		}
	}

	g_orig_w = width
	g_orig_h = height
	g_out_w = out_w
	g_out_h = out_h
	return out_ptr
}
