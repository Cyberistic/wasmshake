package jpeg_fast

// Fused Freestanding Odin Wasm SIMD128 Pixel Ops:
// 1. Vertical-first SIMD128 Area-Box Downscaler (>= 2x downscale, L1 single-row streaming)
// 2. Vertical-first SIMD128 Separable Lanczos3 Resizer (< 2x downscale / upscale, 4-px unrolled f32x4)
// 3. SIMD128 & 16x16-tiled 4x4-SIMD-transposed EXIF Orientation 1..8

import "base:intrinsics"
import "core:simd"

g_px_out_w: u32
g_px_out_h: u32

@(export)
pixel_prepare_buffer :: proc "c" (byte_len: u32) -> u32 {
	if g_heap_base == 0 {
		g_heap_base = u32(intrinsics.wasm_memory_size(0)) * 65536
	}
	if !ensure_mem(g_heap_base + byte_len + 64) { return 0 }
	return g_heap_base
}

@(export)
pixel_out_width :: proc "c" () -> u32 { return g_px_out_w }
@(export)
pixel_out_height :: proc "c" () -> u32 { return g_px_out_h }

@(private="file")
align16 :: #force_inline proc "contextless" (n: u32) -> u32 {
	return (n + 15) & ~u32(15)
}

// Fast float32 sin(pi * x) for x >= 0, accurate to < 1e-6 (zero core:math import!)
@(private="file")
sin_pi_f32 :: #force_inline proc "contextless" (x: f32) -> f32 {
	PI :: f32(3.14159265358979323846)
	k := i32(x + 0.5)
	t := x - f32(k)
	u := t * PI
	u2 := u * u
	s := u * (1.0 + u2 * (-0.16666667 + u2 * (0.0083333315 + u2 * (-0.0001984090 + u2 * 0.0000027526))))
	return (k & 1) != 0 ? -s : s
}

@(private="file")
lanczos3_weight :: #force_inline proc "contextless" (x: f32) -> f32 {
	PI :: f32(3.14159265358979323846)
	ax := x < 0 ? -x : x
	if ax < 1e-5 { return 1.0 }
	if ax >= 3.0 { return 0.0 }
	px := PI * ax
	s1 := sin_pi_f32(ax) / px
	s2 := sin_pi_f32(ax * (1.0 / 3.0)) / (px * (1.0 / 3.0))
	return s1 * s2
}

// Pack low 4 lanes of #simd[8]i16 (clamped to [0, 255]) into a single RGBA u32!
@(private="file")
pack_i16x4_to_rgba32 :: #force_inline proc "contextless" (v: #simd[8]i16) -> u32 {
	b := transmute(#simd[16]u8)v
	packed := transmute(#simd[4]u32)simd.shuffle(b, b, 0, 2, 4, 6, 0, 2, 4, 6, 0, 2, 4, 6, 0, 2, 4, 6)
	return simd.extract(packed, 0)
}

// Pack #simd[4]f32 into a single RGBA u32 (used by box downscaler)
@(private="file")
pack_f32x4_to_rgba32 :: #force_inline proc "contextless" (v: #simd[4]f32) -> u32 {
	c := simd.clamp(simd.add(v, #simd[4]f32{0.5, 0.5, 0.5, 0.5}), #simd[4]f32{0, 0, 0, 0}, #simd[4]f32{255, 255, 255, 255})
	u := cast(#simd[4]u32)c
	b := transmute(#simd[16]u8)u
	packed := transmute(#simd[4]u32)simd.shuffle(b, b, 0, 4, 8, 12, 0, 4, 8, 12, 0, 4, 8, 12, 0, 4, 8, 12)
	return simd.extract(packed, 0)
}

// Quantize f32 filter weights to exact Q7 signed i16 (sum == 128 exactly -> bit-exact on all solid colors!)
@(private="file")
quantize_weights_q7 :: #force_inline proc "contextless" (wf: [^]f32, wi: [^]i16, n: u32) {
	sum: i32 = 0
	peak_idx: u32 = 0
	peak_val: f32 = -1.0
	for t in u32(0) ..< n {
		f := wf[t] * 128.0
		q := f >= 0 ? i32(f + 0.5) : i32(f - 0.5)
		wi[t] = i16(q)
		sum += q
		if wf[t] > peak_val {
			peak_val = wf[t]
			peak_idx = t
		}
	}
	if sum != 128 && n > 0 {
		wi[peak_idx] += i16(128 - sum)
	}
}

// Vertical-first SIMD128 Area-Box Downscaler (for >= 2x downscale on both axes)
// Streams contiguous rows into a single L1-hot row accumulator (4 RGBA pixels = 16 bytes per v128.load!)
@(private="file")
resize_box_simd :: proc "contextless" (
	src: [^]u8,
	src_w: u32,
	crop_x: u32,
	crop_y: u32,
	crop_w: u32,
	crop_h: u32,
	dst32: [^]u32,
	dst_w: u32,
	dst_h: u32,
	scratch_ptr: u32,
) {
	// Scratch layout: row_acc (crop_w * 4 * u32, 16-byte aligned) + x0[dst_w] + x1[dst_w]
	row_acc32 := transmute([^]u32)(uintptr(scratch_ptr))
	row_acc16 := transmute([^]u16)(uintptr(scratch_ptr))
	x0_arr := transmute([^]u32)(uintptr(align16(scratch_ptr + crop_w * 16)))
	x1_arr := transmute([^]u32)(uintptr(align16(scratch_ptr + crop_w * 16) + align16(dst_w * 4)))

	for dx in u32(0) ..< dst_w {
		sx0 := u32((u64(dx) * u64(crop_w)) / u64(dst_w))
		sx1 := u32((u64(dx + 1) * u64(crop_w)) / u64(dst_w))
		if sx1 <= sx0 { sx1 = sx0 + 1 }
		if sx1 > crop_w { sx1 = crop_w }
		x0_arr[dx] = sx0
		x1_arr[dx] = sx1
	}

	z16 := #simd[16]u8{}
	z8 := #simd[8]u16{}
	src_stride_bytes := src_w * 4
	crop_x_bytes := crop_x * 4

	for dy in u32(0) ..< dst_h {
		sy0 := crop_y + u32((u64(dy) * u64(crop_h)) / u64(dst_h))
		sy1 := crop_y + u32((u64(dy + 1) * u64(crop_h)) / u64(dst_h))
		if sy1 <= sy0 { sy1 = sy0 + 1 }
		if sy1 > crop_y + crop_h { sy1 = crop_y + crop_h }
		rows := sy1 - sy0
		dst_row := dst32[dy * dst_w:]

		if rows <= 255 {
			// Fast path: vertical sum fits in u16 (max 255*255 = 65025 <= 65535), 2x SIMD throughput!
			// First row initializes row_acc16 directly (no zero-fill needed!)
			first_src := src[sy0 * src_stride_bytes + crop_x_bytes:]
			x: u32 = 0
			for ; x + 4 <= crop_w; x += 4 {
				v := intrinsics.unaligned_load(cast(^#simd[16]u8)(&first_src[x * 4]))
				lo16 := transmute(#simd[8]u16)simd.shuffle(v, z16, 0,16, 1,17, 2,18, 3,19, 4,20, 5,21, 6,22, 7,23)
				hi16 := transmute(#simd[8]u16)simd.shuffle(v, z16, 8,24, 9,25, 10,26, 11,27, 12,28, 13,29, 14,30, 15,31)
				intrinsics.unaligned_store(cast(^#simd[8]u16)(&row_acc16[x * 4]), lo16)
				intrinsics.unaligned_store(cast(^#simd[8]u16)(&row_acc16[x * 4 + 8]), hi16)
			}
			for ; x < crop_w; x += 1 {
				p := x * 4
				row_acc16[p + 0] = u16(first_src[p + 0])
				row_acc16[p + 1] = u16(first_src[p + 1])
				row_acc16[p + 2] = u16(first_src[p + 2])
				row_acc16[p + 3] = u16(first_src[p + 3])
			}

			// Remaining vertical rows accumulate into row_acc16
			for sy in sy0 + 1 ..< sy1 {
				srow := src[sy * src_stride_bytes + crop_x_bytes:]
				rx: u32 = 0
				for ; rx + 4 <= crop_w; rx += 4 {
					v := intrinsics.unaligned_load(cast(^#simd[16]u8)(&srow[rx * 4]))
					lo16 := transmute(#simd[8]u16)simd.shuffle(v, z16, 0,16, 1,17, 2,18, 3,19, 4,20, 5,21, 6,22, 7,23)
					hi16 := transmute(#simd[8]u16)simd.shuffle(v, z16, 8,24, 9,25, 10,26, 11,27, 12,28, 13,29, 14,30, 15,31)
					a0 := intrinsics.unaligned_load(cast(^#simd[8]u16)(&row_acc16[rx * 4]))
					a1 := intrinsics.unaligned_load(cast(^#simd[8]u16)(&row_acc16[rx * 4 + 8]))
					intrinsics.unaligned_store(cast(^#simd[8]u16)(&row_acc16[rx * 4]), simd.add(a0, lo16))
					intrinsics.unaligned_store(cast(^#simd[8]u16)(&row_acc16[rx * 4 + 8]), simd.add(a1, hi16))
				}
				for ; rx < crop_w; rx += 1 {
					p := rx * 4
					row_acc16[p + 0] += u16(srow[p + 0])
					row_acc16[p + 1] += u16(srow[p + 1])
					row_acc16[p + 2] += u16(srow[p + 2])
					row_acc16[p + 3] += u16(srow[p + 3])
				}
			}

			// Horizontal reduction over L1-hot row_acc16 using SIMD128 u32x4 + reciprocal f32x4 multiply!
			for dx in u32(0) ..< dst_w {
				sx0 := x0_arr[dx]
				sx1 := x1_arr[dx]
				count := rows * (sx1 - sx0)
				acc := #simd[4]u32{0, 0, 0, 0}
				cx := sx0
				for ; cx + 2 <= sx1; cx += 2 {
					v8 := intrinsics.unaligned_load(cast(^#simd[8]u16)(&row_acc16[cx * 4]))
					lo32 := transmute(#simd[4]u32)simd.shuffle(v8, z8, 0,8, 1,9, 2,10, 3,11)
					hi32 := transmute(#simd[4]u32)simd.shuffle(v8, z8, 4,12, 5,13, 6,14, 7,15)
					acc = simd.add(acc, simd.add(lo32, hi32))
				}
				if cx < sx1 {
					p := cx * 4
					acc = simd.add(acc, #simd[4]u32{u32(row_acc16[p]), u32(row_acc16[p+1]), u32(row_acc16[p+2]), u32(row_acc16[p+3])})
				}
				inv := f32(1.0) / f32(count)
				dst_row[dx] = pack_f32x4_to_rgba32(simd.mul(cast(#simd[4]f32)acc, #simd[4]f32{inv, inv, inv, inv}))
			}
		} else {
			// Wide u32 vertical accumulator for extreme > 255x vertical downscale
			for i in u32(0) ..< crop_w * 4 { row_acc32[i] = 0 }
			for sy in sy0 ..< sy1 {
				srow := src[sy * src_stride_bytes + crop_x_bytes:]
				for rx in u32(0) ..< crop_w {
					p := rx * 4
					row_acc32[p + 0] += u32(srow[p + 0])
					row_acc32[p + 1] += u32(srow[p + 1])
					row_acc32[p + 2] += u32(srow[p + 2])
					row_acc32[p + 3] += u32(srow[p + 3])
				}
			}
			for dx in u32(0) ..< dst_w {
				sx0 := x0_arr[dx]
				sx1 := x1_arr[dx]
				count := rows * (sx1 - sx0)
				acc := #simd[4]u32{0, 0, 0, 0}
				for cx in sx0 ..< sx1 {
					acc = simd.add(acc, intrinsics.unaligned_load(cast(^#simd[4]u32)(&row_acc32[cx * 4])))
				}
				inv := f32(1.0) / f32(count)
				dst_row[dx] = pack_f32x4_to_rgba32(simd.mul(cast(#simd[4]f32)acc, #simd[4]f32{inv, inv, inv, inv}))
			}
		}
	}
}

// Vertical-first Separable SIMD128 Q7-i16x8 Lanczos3 Resizer:
// - Vertical pass: XOR-0x80 signed-bias + i16x8.extend_low/high_i8x16_s processes 4 RGBA pixels in 2 i16x8 regs!
// - Horizontal pass: processes 2 Lanczos3 taps simultaneously per v128.load + i16x8.mul + i16x8.add!
// - Bit-exact on all solid colors (0..255) with zero i16 overflow possible.
@(private="file")
resize_lanczos3_simd :: proc "contextless" (
	src: [^]u8,
	src_w: u32,
	crop_x: u32,
	crop_y: u32,
	crop_w: u32,
	crop_h: u32,
	dst32: [^]u32,
	dst_w: u32,
	dst_h: u32,
	scratch_ptr: u32,
	max_htaps: u32,
) {
	// Scratch layout:
	// - row_i16:    [(crop_w + 4) * 4]i16 (8 bytes/pixel, fits in L1 cache!)
	// - hx_start:   [dst_w]u32
	// - hx_pairs:   [dst_w]u32
	// - hx_weights: [dst_w * max_hpairs]#simd[8]i16 (pre-splatted 2-tap weight vectors!)
	max_hpairs := (max_htaps + 1) >> 1
	row_i16 := transmute([^]i16)(uintptr(scratch_ptr))
	off := align16(scratch_ptr + (crop_w + 4) * 8)
	hx_start := transmute([^]u32)(uintptr(off))
	off = align16(off + dst_w * 4)
	hx_pairs := transmute([^]u32)(uintptr(off))
	off = align16(off + dst_w * 4)
	hx_wvec := transmute([^]#simd[8]i16)(uintptr(off))

	scale_x := f32(crop_w) / f32(dst_w)
	inv_sx := scale_x > 1.0 ? 1.0 / scale_x : 1.0
	support_x := scale_x > 1.0 ? 3.0 * scale_x : 3.0

	MAX_TAPS :: u32(64)
	tmp_wf: [MAX_TAPS]f32
	tmp_wi: [MAX_TAPS + 2]i16

	// Precompute normalized Q7 horizontal Lanczos3 weight vectors ONCE for all rows
	for dx in u32(0) ..< dst_w {
		center := (f32(dx) + 0.5) * scale_x - 0.5
		left := i32(center - support_x + 1.0)
		right := i32(center + support_x)
		if left < 0 { left = 0 }
		if right >= i32(crop_w) { right = i32(crop_w) - 1 }
		if right < left { right = left }
		tlen := u32(right - left + 1)
		if tlen > max_htaps {
			trim := (tlen - max_htaps) / 2
			left += i32(trim)
			tlen = max_htaps
		}
		hx_start[dx] = u32(left)
		wsum: f32 = 0.0
		for t in u32(0) ..< tlen {
			d := (f32(left + i32(t)) - center) * inv_sx
			w := lanczos3_weight(d)
			tmp_wf[t] = w
			wsum += w
		}
		if wsum != 0.0 {
			inv_sum := 1.0 / wsum
			for t in u32(0) ..< tlen { tmp_wf[t] *= inv_sum }
			quantize_weights_q7(&tmp_wf[0], &tmp_wi[0], tlen)
		} else {
			tlen = 1
			tmp_wi[0] = 128
		}
		// Pad odd tap count with 0 weight so horizontal loop ALWAYS runs exact 2-tap v128 pairs!
		if (tlen & 1) != 0 {
			tmp_wi[tlen] = 0
			tlen += 1
		}
		np := tlen >> 1
		hx_pairs[dx] = np
		wbase := dx * max_hpairs
		for p in u32(0) ..< np {
			wa := tmp_wi[p * 2]
			wb := tmp_wi[p * 2 + 1]
			hx_wvec[wbase + p] = #simd[8]i16{wa, wa, wa, wa, wb, wb, wb, wb}
		}
	}

	// Zero trailing padding pixels in row_i16 once
	for i in u32(0) ..< 16 { row_i16[crop_w * 4 + i] = 0 }

	scale_y := f32(crop_h) / f32(dst_h)
	inv_sy := scale_y > 1.0 ? 1.0 / scale_y : 1.0
	support_y := scale_y > 1.0 ? 3.0 * scale_y : 3.0
	vy_wi: [MAX_TAPS]i16
	src_stride_bytes := src_w * 4
	crop_x_bytes := crop_x * 4

	xor80 := #simd[16]u8{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80}
	bias64 := #simd[8]i16{64, 64, 64, 64, 64, 64, 64, 64}
	sh7 := #simd[8]u16{7, 7, 7, 7, 7, 7, 7, 7}
	v_lo := #simd[8]i16{-140, -140, -140, -140, -140, -140, -140, -140}
	v_hi := #simd[8]i16{140, 140, 140, 140, 140, 140, 140, 140}
	c128 := #simd[8]i16{128, 128, 128, 128, 128, 128, 128, 128}
	zero16 := #simd[8]i16{0, 0, 0, 0, 0, 0, 0, 0}
	v255 := #simd[8]i16{255, 255, 255, 255, 255, 255, 255, 255}

	for dy in u32(0) ..< dst_h {
		center := (f32(dy) + 0.5) * scale_y - 0.5
		top := i32(center - support_y + 1.0)
		bot := i32(center + support_y)
		if top < 0 { top = 0 }
		if bot >= i32(crop_h) { bot = i32(crop_h) - 1 }
		if bot < top { bot = top }
		vlen := u32(bot - top + 1)
		if vlen > MAX_TAPS {
			trim := (vlen - MAX_TAPS) / 2
			top += i32(trim)
			vlen = MAX_TAPS
		}
		vsum: f32 = 0.0
		for t in u32(0) ..< vlen {
			d := (f32(top + i32(t)) - center) * inv_sy
			w := lanczos3_weight(d)
			tmp_wf[t] = w
			vsum += w
		}
		if vsum != 0.0 {
			inv_vsum := 1.0 / vsum
			for t in u32(0) ..< vlen { tmp_wf[t] *= inv_vsum }
			quantize_weights_q7(&tmp_wf[0], &vy_wi[0], vlen)
		} else {
			vlen = 1
			vy_wi[0] = 128
		}

		// Vertical pass: 4 RGBA pixels (16 bytes) in ONLY TWO #simd[8]i16 registers across all vlen taps!
		base_row_byte := (crop_y + u32(top)) * src_stride_bytes + crop_x_bytes
		w0 := vy_wi[0]
		wv0 := #simd[8]i16{w0, w0, w0, w0, w0, w0, w0, w0}
		x: u32 = 0
		for ; x + 4 <= crop_w; x += 4 {
			p := base_row_byte + x * 4
			v0 := transmute(#simd[16]i8)simd.bit_xor(intrinsics.unaligned_load(cast(^#simd[16]u8)(&src[p])), xor80)
			lo0 := cast(#simd[8]i16)simd.shuffle(v0, v0, 0, 1, 2, 3, 4, 5, 6, 7)
			hi0 := cast(#simd[8]i16)simd.shuffle(v0, v0, 8, 9, 10, 11, 12, 13, 14, 15)
			acc_lo := simd.mul(lo0, wv0)
			acc_hi := simd.mul(hi0, wv0)
			p += src_stride_bytes
			for t in u32(1) ..< vlen {
				w := vy_wi[t]
				wv := #simd[8]i16{w, w, w, w, w, w, w, w}
				vt := transmute(#simd[16]i8)simd.bit_xor(intrinsics.unaligned_load(cast(^#simd[16]u8)(&src[p])), xor80)
				lot := cast(#simd[8]i16)simd.shuffle(vt, vt, 0, 1, 2, 3, 4, 5, 6, 7)
				hit := cast(#simd[8]i16)simd.shuffle(vt, vt, 8, 9, 10, 11, 12, 13, 14, 15)
				acc_lo = simd.add(acc_lo, simd.mul(lot, wv))
				acc_hi = simd.add(acc_hi, simd.mul(hit, wv))
				p += src_stride_bytes
			}
			out_lo := simd.clamp(simd.shr(simd.add(acc_lo, bias64), sh7), v_lo, v_hi)
			out_hi := simd.clamp(simd.shr(simd.add(acc_hi, bias64), sh7), v_lo, v_hi)
			intrinsics.unaligned_store(cast(^#simd[8]i16)(&row_i16[x * 4]), out_lo)
			intrinsics.unaligned_store(cast(^#simd[8]i16)(&row_i16[x * 4 + 8]), out_hi)
		}
		for ; x < crop_w; x += 1 {
			p := base_row_byte + x * 4
			a0, a1, a2, a3: i32 = 0, 0, 0, 0
			for t in u32(0) ..< vlen {
				w := i32(vy_wi[t])
				a0 += (i32(src[p + 0]) - 128) * w
				a1 += (i32(src[p + 1]) - 128) * w
				a2 += (i32(src[p + 2]) - 128) * w
				a3 += (i32(src[p + 3]) - 128) * w
				p += src_stride_bytes
			}
			r0 := (a0 + 64) >> 7; if r0 < -140 { r0 = -140 } else if r0 > 140 { r0 = 140 }
			r1 := (a1 + 64) >> 7; if r1 < -140 { r1 = -140 } else if r1 > 140 { r1 = 140 }
			r2 := (a2 + 64) >> 7; if r2 < -140 { r2 = -140 } else if r2 > 140 { r2 = 140 }
			r3 := (a3 + 64) >> 7; if r3 < -140 { r3 = -140 } else if r3 > 140 { r3 = 140 }
			row_i16[x * 4 + 0] = i16(r0)
			row_i16[x * 4 + 1] = i16(r1)
			row_i16[x * 4 + 2] = i16(r2)
			row_i16[x * 4 + 3] = i16(r3)
		}

		// Horizontal pass: 2 Lanczos3 taps per v128.load + i16x8.mul + i16x8.add!
		dst_row := dst32[dy * dst_w:]
		for dx in u32(0) ..< dst_w {
			s0 := hx_start[dx]
			np := hx_pairs[dx]
			wbase := dx * max_hpairs
			acc := #simd[8]i16{0, 0, 0, 0, 0, 0, 0, 0}
			rp := s0 * 4
			for p in u32(0) ..< np {
				px2 := intrinsics.unaligned_load(cast(^#simd[8]i16)(&row_i16[rp]))
				acc = simd.add(acc, simd.mul(px2, hx_wvec[wbase + p]))
				rp += 8
			}
			sum4 := simd.add(acc, simd.shuffle(acc, acc, 4, 5, 6, 7, 4, 5, 6, 7))
			px := simd.clamp(simd.add(simd.shr(simd.add(sum4, bias64), sh7), c128), zero16, v255)
			dst_row[dx] = pack_i16x4_to_rgba32(px)
		}
	}
}

// 4x4 #simd[4]u32 matrix transpose (used inside 16x16 tiled EXIF orientations 5..8!)
@(private="file")
transpose_4x4_u32 :: #force_inline proc "contextless" (
	r0, r1, r2, r3: #simd[4]u32,
) -> (#simd[4]u32, #simd[4]u32, #simd[4]u32, #simd[4]u32) {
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

// SIMD128 + 16x16-tiled EXIF Orientation 2..8 RGBA Transformer (matches exif.ts bit-for-bit!)
@(private="file")
exif_orient_rgba_impl :: proc "contextless" (src32: [^]u32, dst32: [^]u32, w: u32, h: u32, orientation: u32) {
	TILE :: u32(16)
	switch orientation {
	case 2: // Flip horizontal: (x, y) -> (w - 1 - x, y)
		for y in u32(0) ..< h {
			srow := src32[y * w:]
			drow := dst32[y * w:]
			x: u32 = 0
			for ; x + 4 <= w; x += 4 {
				v := intrinsics.unaligned_load(cast(^#simd[4]u32)(&srow[x]))
				rev := simd.shuffle(v, v, 3, 2, 1, 0)
				intrinsics.unaligned_store(cast(^#simd[4]u32)(&drow[w - x - 4]), rev)
			}
			for ; x < w; x += 1 {
				drow[w - 1 - x] = srow[x]
			}
		}

	case 3: // Rotate 180°: (x, y) -> (w - 1 - x, h - 1 - y)
		for y in u32(0) ..< h {
			srow := src32[y * w:]
			drow := dst32[(h - 1 - y) * w:]
			x: u32 = 0
			for ; x + 4 <= w; x += 4 {
				v := intrinsics.unaligned_load(cast(^#simd[4]u32)(&srow[x]))
				rev := simd.shuffle(v, v, 3, 2, 1, 0)
				intrinsics.unaligned_store(cast(^#simd[4]u32)(&drow[w - x - 4]), rev)
			}
			for ; x < w; x += 1 {
				drow[w - 1 - x] = srow[x]
			}
		}

	case 4: // Flip vertical: (x, y) -> (x, h - 1 - y)
		row_bytes := uintptr(w * 4)
		for y in u32(0) ..< h {
			intrinsics.mem_copy_non_overlapping(&dst32[(h - 1 - y) * w], &src32[y * w], row_bytes)
		}

	case 5: // Transpose: (x, y) -> (y, x), outW = h, outH = w
		for by := u32(0); by < h; by += TILE {
			y_end := min(by + TILE, h)
			for bx := u32(0); bx < w; bx += TILE {
				x_end := min(bx + TILE, w)
				y := by
				for ; y + 4 <= y_end; y += 4 {
					x := bx
					for ; x + 4 <= x_end; x += 4 {
						r0 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 0) * w + x]))
						r1 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 1) * w + x]))
						r2 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 2) * w + x]))
						r3 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 3) * w + x]))
						c0, c1, c2, c3 := transpose_4x4_u32(r0, r1, r2, r3)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(x + 0) * h + y]), c0)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(x + 1) * h + y]), c1)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(x + 2) * h + y]), c2)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(x + 3) * h + y]), c3)
					}
					for ; x < x_end; x += 1 {
						for yy in y ..< y + 4 { dst32[x * h + yy] = src32[yy * w + x] }
					}
				}
				for ; y < y_end; y += 1 {
					for x in bx ..< x_end { dst32[x * h + y] = src32[y * w + x] }
				}
			}
		}

	case 6: // Rotate 90° CW: (x, y) -> (h - 1 - y, x), outW = h, outH = w
		for by := u32(0); by < h; by += TILE {
			y_end := min(by + TILE, h)
			for bx := u32(0); bx < w; bx += TILE {
				x_end := min(bx + TILE, w)
				y := by
				for ; y + 4 <= y_end; y += 4 {
					dx := h - y - 4
					x := bx
					for ; x + 4 <= x_end; x += 4 {
						// Load 4 rows in reverse order so transpose directly gives [y+3, y+2, y+1, y+0]!
						r0 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 3) * w + x]))
						r1 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 2) * w + x]))
						r2 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 1) * w + x]))
						r3 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 0) * w + x]))
						c0, c1, c2, c3 := transpose_4x4_u32(r0, r1, r2, r3)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(x + 0) * h + dx]), c0)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(x + 1) * h + dx]), c1)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(x + 2) * h + dx]), c2)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(x + 3) * h + dx]), c3)
					}
					for ; x < x_end; x += 1 {
						for yy in y ..< y + 4 { dst32[x * h + (h - 1 - yy)] = src32[yy * w + x] }
					}
				}
				for ; y < y_end; y += 1 {
					dx := h - 1 - y
					for x in bx ..< x_end { dst32[x * h + dx] = src32[y * w + x] }
				}
			}
		}

	case 7: // Transverse: (x, y) -> (h - 1 - y, w - 1 - x), outW = h, outH = w
		for by := u32(0); by < h; by += TILE {
			y_end := min(by + TILE, h)
			for bx := u32(0); bx < w; bx += TILE {
				x_end := min(bx + TILE, w)
				y := by
				for ; y + 4 <= y_end; y += 4 {
					dx := h - y - 4
					x := bx
					for ; x + 4 <= x_end; x += 4 {
						r0 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 3) * w + x]))
						r1 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 2) * w + x]))
						r2 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 1) * w + x]))
						r3 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 0) * w + x]))
						c0, c1, c2, c3 := transpose_4x4_u32(r0, r1, r2, r3)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(w - 1 - (x + 0)) * h + dx]), c0)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(w - 1 - (x + 1)) * h + dx]), c1)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(w - 1 - (x + 2)) * h + dx]), c2)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(w - 1 - (x + 3)) * h + dx]), c3)
					}
					for ; x < x_end; x += 1 {
						dy := w - 1 - x
						for yy in y ..< y + 4 { dst32[dy * h + (h - 1 - yy)] = src32[yy * w + x] }
					}
				}
				for ; y < y_end; y += 1 {
					dx := h - 1 - y
					for x in bx ..< x_end { dst32[(w - 1 - x) * h + dx] = src32[y * w + x] }
				}
			}
		}

	case 8: // Rotate 270° CW (90° CCW): (x, y) -> (y, w - 1 - x), outW = h, outH = w
		for by := u32(0); by < h; by += TILE {
			y_end := min(by + TILE, h)
			for bx := u32(0); bx < w; bx += TILE {
				x_end := min(bx + TILE, w)
				y := by
				for ; y + 4 <= y_end; y += 4 {
					x := bx
					for ; x + 4 <= x_end; x += 4 {
						r0 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 0) * w + x]))
						r1 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 1) * w + x]))
						r2 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 2) * w + x]))
						r3 := intrinsics.unaligned_load(cast(^#simd[4]u32)(&src32[(y + 3) * w + x]))
						c0, c1, c2, c3 := transpose_4x4_u32(r0, r1, r2, r3)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(w - 1 - (x + 0)) * h + y]), c0)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(w - 1 - (x + 1)) * h + y]), c1)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(w - 1 - (x + 2)) * h + y]), c2)
						intrinsics.unaligned_store(cast(^#simd[4]u32)(&dst32[(w - 1 - (x + 3)) * h + y]), c3)
					}
					for ; x < x_end; x += 1 {
						dy := w - 1 - x
						for yy in y ..< y + 4 { dst32[dy * h + yy] = src32[yy * w + x] }
					}
				}
				for ; y < y_end; y += 1 {
					for x in bx ..< x_end { dst32[(w - 1 - x) * h + y] = src32[y * w + x] }
				}
			}
		}
	}
}

// Fused Crop + SIMD128 Resize (Area-Box >= 2x | Separable Lanczos3 < 2x) + EXIF Orientation 1..8!
// Operates directly in linear memory (zero-copy after jpeg_decode_scaled, or after pixel_prepare_buffer!).
// Returns byte pointer to final RGBA buffer (pixel_out_width() * pixel_out_height() * 4), or 0 on error.
@(export)
rgba_crop_resize_exif :: proc "c" (
	src_ptr: u32,
	src_w: u32,
	src_h: u32,
	crop_x: u32,
	crop_y: u32,
	crop_w: u32,
	crop_h: u32,
	dst_w: u32,
	dst_h: u32,
	orientation: u32,
) -> u32 {
	if src_ptr == 0 || src_w == 0 || src_h == 0 || crop_w == 0 || crop_h == 0 || dst_w == 0 || dst_h == 0 {
		return 0
	}
	if crop_x + crop_w > src_w || crop_y + crop_h > src_h { return 0 }
	orient := (orientation >= 1 && orientation <= 8) ? orientation : 1

	final_w := orient >= 5 ? dst_h : dst_w
	final_h := orient >= 5 ? dst_w : dst_h
	g_px_out_w = final_w
	g_px_out_h = final_h

	is_identity := crop_x == 0 && crop_y == 0 && crop_w == src_w && crop_h == src_h && dst_w == src_w && dst_h == src_h
	if is_identity && orient == 1 {
		return src_ptr
	}

	src_bytes := src_w * src_h * 4
	mid_bytes := dst_w * dst_h * 4
	src_end := align16(src_ptr + src_bytes)

	mid_ptr: u32
	after_mid: u32
	if is_identity {
		mid_ptr = src_ptr
		after_mid = src_end
	} else {
		mid_ptr = src_end
		after_mid = align16(mid_ptr + mid_bytes)
	}

	final_ptr := orient == 1 ? mid_ptr : after_mid
	scratch_ptr := orient == 1 ? after_mid : align16(final_ptr + mid_bytes)

	// Calculate scratch bytes needed for box vs Lanczos3
	use_box := !is_identity && crop_w != dst_w && crop_h != dst_h && crop_w >= dst_w * 2 && crop_h >= dst_h * 2
	is_crop_only := !is_identity && crop_w == dst_w && crop_h == dst_h
	scratch_bytes: u32 = 0
	max_htaps: u32 = 16
	if use_box {
		scratch_bytes = align16(crop_w * 16) + align16(dst_w * 4) * 2 + 64
	} else if !is_identity && !is_crop_only {
		scale_x := f32(crop_w) / f32(dst_w)
		support_x := scale_x > 1.0 ? 3.0 * scale_x : 3.0
		t := u32(support_x * 2.0) + 4
		if t > 64 { t = 64 }
		max_htaps = t
		max_hpairs := (max_htaps + 1) >> 1
		scratch_bytes = align16((crop_w + 4) * 8) + align16(dst_w * 4) * 2 + align16(dst_w * max_hpairs * 16) + 64
	}

	if !ensure_mem(scratch_ptr + scratch_bytes + 64) { return 0 }

	if !is_identity {
		src_u8 := transmute([^]u8)(uintptr(src_ptr))
		mid32 := transmute([^]u32)(uintptr(mid_ptr))
		if is_crop_only {
			src32 := transmute([^]u32)(uintptr(src_ptr))
			row_bytes := uintptr(crop_w * 4)
			for y in u32(0) ..< crop_h {
				intrinsics.mem_copy_non_overlapping(&mid32[y * dst_w], &src32[(crop_y + y) * src_w + crop_x], row_bytes)
			}
		} else if use_box {
			resize_box_simd(src_u8, src_w, crop_x, crop_y, crop_w, crop_h, mid32, dst_w, dst_h, scratch_ptr)
		} else {
			resize_lanczos3_simd(src_u8, src_w, crop_x, crop_y, crop_w, crop_h, mid32, dst_w, dst_h, scratch_ptr, max_htaps)
		}
	}

	if orient != 1 {
		mid32 := transmute([^]u32)(uintptr(mid_ptr))
		final32 := transmute([^]u32)(uintptr(final_ptr))
		exif_orient_rgba_impl(mid32, final32, dst_w, dst_h, orient)
	}

	return final_ptr
}
