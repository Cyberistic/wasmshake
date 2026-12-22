package jpeg_fast

// Pure-Odin freestanding Wasm SIMD128 Baseline JPEG Decoder with Native DCT Shrink-on-Load
// (`1/2`, `1/4`, `1/8` scaled IDCT matching ITU-T T.81 box-averaged basis + SIMD128 YCbCr->RGBA).
// Zero imports, zero allocator, zero JS glue (~5 KiB gzipped Wasm!).
// Returns 0 on progressive (SOF2), CMYK/YCCK, or exotic markers so the host falls back to MozJPEG.

import "base:intrinsics"
import "core:simd"

LUT_BITS :: 10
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
g_ac_huff: [4]Huff_Table
g_comps: [3]Comp_Info
g_y_buf: [64]i32  // up to 8x8 (for 2x2 MCU of 4x4 blocks at 1/2 scale)
g_cb_buf: [64]i32
g_cr_buf: [64]i32

@(private="file")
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
build_huff :: proc "contextless" (ht: ^Huff_Table, counts: [^]u8, vals: [^]u8) -> bool {
	for i in 0 ..< LUT_SIZE { ht.lut[i] = 0 }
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
clamp_u8 :: proc "contextless" (v: i32) -> i32 {
	if v < 0 { return 0 }
	if v > 255 { return 255 }
	return v
}

// Decode one 8x8 Huffman block with register-pinned 64-bit bit buffer + SWAR 8-byte refill!
@(private="file")
decode_block :: proc "contextless" (
	br: ^Bit_Reader,
	comp: ^Comp_Info,
	dc_ht: ^Huff_Table,
	ac_ht: ^Huff_Table,
	qt: ^[64]i32,
	blk: ^[64]i32,
	dc_only: bool,
) -> bool {
	if !dc_only {
		z := #simd[4]i32{0, 0, 0, 0}
		p := cast([^]#simd[4]i32)blk
		for i in 0 ..< 16 { p[i] = z }
	}

	data := br.data
	pos := br.pos
	end := br.end
	buf := br.buf
	bits := br.bits

	// DC coefficient (single refill check covers 16-bit code + 15-bit extend = 31 bits!)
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
	if s < 0 || s > 15 { return false }
	if s != 0 {
		if bits < s { pos, buf, bits = br_refill_fast(data, pos, end, buf, bits) }
		v := i32(buf >> u32(64 - s))
		buf <<= u32(s)
		bits -= s
		if v < (i32(1) << u32(s - 1)) { v -= (i32(1) << u32(s)) - 1 }
		comp.dc_pred += v
	}
	blk[0] = comp.dc_pred * qt[0]

	// AC coefficients
	k: i32 = 1
	ac_lut := &ac_ht.lut
	if dc_only {
		for k < 64 {
			if bits < 26 {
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
				if rs < 0 { return false }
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
		return true
	}

	for k < 64 {
		if bits < 26 {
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
			if rs < 0 { return false }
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
			v := i32(buf >> u32(64 - sz))
			buf <<= u32(sz)
			bits -= sz
			if v < (i32(1) << u32(sz - 1)) { v -= (i32(1) << u32(sz)) - 1 }
			blk[ZIGZAG[k]] = v * qt[k]
			k += 1
		}
	}
	br.pos = pos; br.buf = buf; br.bits = bits
	return true
}

// Exact ITU-T T.81 box-averaged 8x8 -> 4x4 (1/2 scale) IDCT using Q13 constants + SIMD128 column pass!
// Mathematically identical to full 8x8 IDCT followed by 2x2 box averaging.
@(private="file")
idct_4x4 :: proc "contextless" (blk: ^[64]i32, dst: [^]i32, dst_stride: u32) {
	// Row pass: rows 0,1,2,3,5,6,7 (row 4 has identically 0 weight in 8->4 column pass!)
	tmp: [8][4]i32
	for r in 0 ..< 8 {
		if r == 4 { continue }
		b := r * 8
		c0 := blk[b + 0]; c1 := blk[b + 1]; c2 := blk[b + 2]; c3 := blk[b + 3]
		c5 := blk[b + 5]; c6 := blk[b + 6]; c7 := blk[b + 7]
		if (c1 | c2 | c3 | c5 | c6 | c7) == 0 {
			dc := (2896 * c0 + 1024) >> 11 // Q13 >> 11 = Q2
			tmp[r][0] = dc; tmp[r][1] = dc; tmp[r][2] = dc; tmp[r][3] = dc
		} else {
			dc := 2896 * c0
			ev := 2676 * c2 - 1108 * c6
			e0 := dc + ev
			e1 := dc - ev
			o0 := 3711 * c1 + 1303 * c3 - 871 * c5 - 738 * c7
			o1 := 1537 * c1 - 3146 * c3 + 2102 * c5 - 306 * c7
			tmp[r][0] = (e0 + o0 + 1024) >> 11
			tmp[r][1] = (e1 + o1 + 1024) >> 11
			tmp[r][2] = (e1 - o1 + 1024) >> 11
			tmp[r][3] = (e0 - o0 + 1024) >> 11
		}
	}
	// Column pass: process all 4 columns simultaneously in one #simd[4]i32 register!
	v0 := simd.from_array(tmp[0])
	v1 := simd.from_array(tmp[1])
	v2 := simd.from_array(tmp[2])
	v3 := simd.from_array(tmp[3])
	v5 := simd.from_array(tmp[5])
	v6 := simd.from_array(tmp[6])
	v7 := simd.from_array(tmp[7])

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

	bias := #simd[4]i32{16384 + (128 << 15), 16384 + (128 << 15), 16384 + (128 << 15), 16384 + (128 << 15)}
	zero := #simd[4]i32{0, 0, 0, 0}
	v255 := #simd[4]i32{255, 255, 255, 255}
	sh15 := #simd[4]u32{15, 15, 15, 15}

	r0 := simd.to_array(simd.clamp(simd.shr(simd.add(simd.add(e0, o0), bias), sh15), zero, v255))
	r1 := simd.to_array(simd.clamp(simd.shr(simd.add(simd.add(e1, o1), bias), sh15), zero, v255))
	r2 := simd.to_array(simd.clamp(simd.shr(simd.add(simd.sub(e1, o1), bias), sh15), zero, v255))
	r3 := simd.to_array(simd.clamp(simd.shr(simd.add(simd.sub(e0, o0), bias), sh15), zero, v255))

	for c in u32(0) ..< 4 {
		dst[0 * dst_stride + c] = r0[c]
		dst[1 * dst_stride + c] = r1[c]
		dst[2 * dst_stride + c] = r2[c]
		dst[3 * dst_stride + c] = r3[c]
	}
}

// Exact ITU-T T.81 box-averaged 8x8 -> 2x2 (1/4 scale) IDCT: ONLY rows {0,1,3,5,7} & cols {0,1,3,5,7}!
@(private="file")
idct_2x2 :: proc "contextless" (blk: ^[64]i32, dst: [^]i32, dst_stride: u32) {
	t0: [5]i32
	t1: [5]i32
	rows := [5]int{0, 1, 3, 5, 7}
	for idx in 0 ..< 5 {
		b := rows[idx] * 8
		e := 2896 * blk[b + 0]
		o := 2624 * blk[b + 1] - 922 * blk[b + 3] + 616 * blk[b + 5] - 522 * blk[b + 7]
		t0[idx] = (e + o + 1024) >> 11
		t1[idx] = (e - o + 1024) >> 11
	}
	// Column 0
	e0 := 2896 * t0[0]
	o0 := 2624 * t0[1] - 922 * t0[2] + 616 * t0[3] - 522 * t0[4]
	dst[0 * dst_stride + 0] = clamp_u8(((e0 + o0 + 16384) >> 15) + 128)
	dst[1 * dst_stride + 0] = clamp_u8(((e0 - o0 + 16384) >> 15) + 128)
	// Column 1
	e1 := 2896 * t1[0]
	o1 := 2624 * t1[1] - 922 * t1[2] + 616 * t1[3] - 522 * t1[4]
	dst[0 * dst_stride + 1] = clamp_u8(((e1 + o1 + 16384) >> 15) + 128)
	dst[1 * dst_stride + 1] = clamp_u8(((e1 - o1 + 16384) >> 15) + 128)
}

@(private="file")
emit_ycbcr_row_simd4 :: proc "contextless" (
	y4: #simd[4]i32,
	cb4: #simd[4]i32,
	cr4: #simd[4]i32,
	out32: [^]u32,
) {
	c128 := #simd[4]i32{128, 128, 128, 128}
	cb := simd.sub(cb4, c128)
	cr := simd.sub(cr4, c128)
	bias := #simd[4]i32{8192, 8192, 8192, 8192}
	sh14 := #simd[4]u32{14, 14, 14, 14}
	zero := #simd[4]i32{0, 0, 0, 0}
	v255 := #simd[4]i32{255, 255, 255, 255}

	r := simd.clamp(simd.add(y4, simd.shr(simd.add(simd.mul(cr, #simd[4]i32{22970, 22970, 22970, 22970}), bias), sh14)), zero, v255)
	g := simd.clamp(simd.add(y4, simd.shr(simd.add(simd.add(simd.mul(cb, #simd[4]i32{-5638, -5638, -5638, -5638}), simd.mul(cr, #simd[4]i32{-11700, -11700, -11700, -11700})), bias), sh14)), zero, v255)
	b := simd.clamp(simd.add(y4, simd.shr(simd.add(simd.mul(cb, #simd[4]i32{29032, 29032, 29032, 29032}), bias), sh14)), zero, v255)

	ra := simd.to_array(r)
	ga := simd.to_array(g)
	ba := simd.to_array(b)
	for i in 0 ..< 4 {
		out32[i] = u32(ra[i]) | (u32(ga[i]) << 8) | (u32(ba[i]) << 16) | 0xFF000000
	}
}

@(private="file")
ycbcr_to_rgba32 :: proc "contextless" (y, cb, cr: i32) -> u32 {
	dcb := cb - 128
	dcr := cr - 128
	r := clamp_u8(y + ((22970 * dcr + 8192) >> 14))
	g := clamp_u8(y + ((-5638 * dcb - 11700 * dcr + 8192) >> 14))
	b := clamp_u8(y + ((29032 * dcb + 8192) >> 14))
	return u32(r) | (u32(g) << 8) | (u32(b) << 16) | 0xFF000000
}

// Decode Baseline JPEG (SOF0) directly at 1/2 (scale_shift=1), 1/4 (2), or 1/8 (3) DCT scale!
// Returns linear-memory byte pointer to output RGBA (out_w * out_h * 4), or 0 to fallback to MozJPEG.
@(export)
jpeg_decode_scaled :: proc "c" (in_ptr: u32, in_len: u32, scale_shift: u32) -> u32 {
	if scale_shift < 1 || scale_shift > 3 || in_len < 16 { return 0 }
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
				if !build_huff(ht, counts, data[p:]) { return 0 }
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
			if width == 0 || height == 0 || (ncomp != 1 && ncomp != 3) { return 0 }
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
				// Require scan order matching SOF component order (99.9% of JPEGs).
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
	if ncomp == 3 {
		if g_comps[0].h_samp != h_max || g_comps[0].v_samp != v_max { return 0 }
		if g_comps[1].h_samp != g_comps[2].h_samp || g_comps[1].v_samp != g_comps[2].v_samp { return 0 }
		if g_comps[1].h_samp != 1 && g_comps[1].h_samp != h_max { return 0 }
		if g_comps[1].v_samp != 1 && g_comps[1].v_samp != v_max { return 0 }
	}

	b_size := u32(8) >> scale_shift // 4, 2, or 1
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
	ch_shift_x: u32 = (ncomp == 3 && g_comps[1].h_samp < h_max) ? 1 : 0
	ch_shift_y: u32 = (ncomp == 3 && g_comps[1].v_samp < v_max) ? 1 : 0
	ch_stride := (ncomp == 3) ? (g_comps[1].h_samp * b_size) : 1

	br := Bit_Reader{data = data, pos = sos_data_pos, end = in_len}
	dc_only := scale_shift == 3
	blk: [64]i32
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
				br.buf = 0
				br.bits = 0
				// Advance past 0xFF 0xD0..0xD7 marker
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
				ac_ht := &g_ac_huff[comp.ac_id]
				qt := &g_qt[comp.qt_id]
				cbuf: [^]i32 = &g_y_buf[0]
				cstride := mcu_out_w
				if ci == 1 { cbuf = &g_cb_buf[0]; cstride = ch_stride }
				else if ci == 2 { cbuf = &g_cr_buf[0]; cstride = ch_stride }

				for bv in u32(0) ..< comp.v_samp {
					for bh in u32(0) ..< comp.h_samp {
						if !decode_block(&br, comp, dc_ht, ac_ht, qt, &blk, dc_only) { return 0 }
						dst := cbuf[bv * b_size * cstride + bh * b_size:]
						if scale_shift == 3 {
							dst[0] = clamp_u8(((blk[0] + 4) >> 3) + 128)
						} else if scale_shift == 2 {
							idct_2x2(&blk, dst, cstride)
						} else {
							idct_4x4(&blk, dst, cstride)
						}
					}
				}
			}

			// Emit RGBA pixels for this MCU (SIMD128 fast path for 4-pixel spans!)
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
			} else if col_lim >= 4 && (col_lim & 3) == 0 {
				for y in u32(0) ..< row_lim {
					dst_row := out32[(base_y + y) * out_w + base_x:]
					y_row := y * mcu_out_w
					c_row := (y >> ch_shift_y) * ch_stride
					x: u32 = 0
					for ; x < col_lim; x += 4 {
						yv := #simd[4]i32{g_y_buf[y_row+x], g_y_buf[y_row+x+1], g_y_buf[y_row+x+2], g_y_buf[y_row+x+3]}
						cx0 := (x + 0) >> ch_shift_x
						cx1 := (x + 1) >> ch_shift_x
						cx2 := (x + 2) >> ch_shift_x
						cx3 := (x + 3) >> ch_shift_x
						cbv := #simd[4]i32{g_cb_buf[c_row+cx0], g_cb_buf[c_row+cx1], g_cb_buf[c_row+cx2], g_cb_buf[c_row+cx3]}
						crv := #simd[4]i32{g_cr_buf[c_row+cx0], g_cr_buf[c_row+cx1], g_cr_buf[c_row+cx2], g_cr_buf[c_row+cx3]}
						emit_ycbcr_row_simd4(yv, cbv, crv, dst_row[x:])
					}
				}
			} else {
				for y in u32(0) ..< row_lim {
					dst_row := out32[(base_y + y) * out_w + base_x:]
					y_row := y * mcu_out_w
					c_row := (y >> ch_shift_y) * ch_stride
					for x in u32(0) ..< col_lim {
						cx := x >> ch_shift_x
						dst_row[x] = ycbcr_to_rgba32(g_y_buf[y_row + x], g_cb_buf[c_row + cx], g_cr_buf[c_row + cx])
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
