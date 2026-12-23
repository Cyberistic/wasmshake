package wasmshake_tests

import "core:bytes"
import "core:testing"
import wasm "../src/wasm"

// Layer 1 (Plan 007): Exhaustive Small-Scope & Combinatorial Odin Assurance Suite.
// Deterministically covers finite/combinatorial Wasm binary & bytecode spaces:
//   1. All 5 LEB128 codecs: boundaries, valid non-minimal padded encodings, all 256
//      final-byte overflow masks, overlong sequences, and truncated prefixes.
//   2. Combinatorial elem (0..7) x data (0..2) x limits (0..7, shared/min>max) +
//      table init_expr + all 14x14 section ordering pairs + unknown sections.
//   3. Exhaustive opcode decoder/rewriter sweep across core 0x00..0xFF, 0xFC, 0xFD
//      (including explicit SIMD allow-list), and 0xFE (both valid round-trips and
//      unassigned .Unsupported_Opcode fail-closed checks).
//   4. Exhaustive 2-3 instruction micro-function peephole + e-graph enumerator
//      verifying round-trip parse, byte-size monotonicity (out <= in), and 0 leaks.

@(private = "file")
encode_uleb_padded :: proc(buf: ^[dynamic]u8, val: u64, width: int) {
	v := val
	for i in 0 ..< width {
		b := u8(v & 0x7f)
		v >>= 7
		if i + 1 < width {
			b |= 0x80
		}
		append(buf, b)
	}
}

@(private = "file")
encode_sleb_padded :: proc(buf: ^[dynamic]u8, val: i64, width: int) {
	v := val
	for i in 0 ..< width {
		b := u8(v & 0x7f)
		v >>= 7
		if i + 1 < width {
			b |= 0x80
		}
		append(buf, b)
	}
}

@(test)
test_exhaustive_leb128_all_codecs_and_overflow_masks :: proc(t: ^testing.T) {
	buf := make([dynamic]u8)
	defer delete(buf)

	// --- 1A. uleb32 boundaries + padded valid encodings (lengths min..5) ---
	u32_bounds := [?]u32{
		0, 1, 63, 64, 127, 128,
		(1 << 13) - 1, 1 << 13, (1 << 14) - 1, 1 << 14,
		(1 << 20) - 1, 1 << 20, (1 << 21) - 1, 1 << 21,
		(1 << 27) - 1, 1 << 27, (1 << 28) - 1, 1 << 28,
		0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFE, 0xFFFF_FFFF,
	}
	for v in u32_bounds {
		clear(&buf)
		wasm.write_uleb32(&buf, v)
		min_len := len(buf)
		testing.expect(t, min_len >= 1 && min_len <= 5, "uleb32 canonical length out of range")
		r := wasm.reader_init(buf[:])
		got, err := wasm.read_uleb32(&r)
		testing.expect_value(t, err, wasm.Error.None)
		testing.expect_value(t, got, v)
		testing.expect_value(t, r.pos, min_len)

		// Valid non-minimal padded encodings up to 5 bytes.
		for w in min_len ..= 5 {
			clear(&buf)
			encode_uleb_padded(&buf, u64(v), w)
			rp := wasm.reader_init(buf[:])
			pgot, perr := wasm.read_uleb32(&rp)
			testing.expect_value(t, perr, wasm.Error.None)
			testing.expect_value(t, pgot, v)
			testing.expect_value(t, rp.pos, w)
		}
	}

	// --- 1B. uleb64 boundaries + padded valid encodings (lengths min..10) ---
	u64_bounds := [?]u64{
		0, 1, 63, 64, 127, 128,
		(1 << 14) - 1, 1 << 14, (1 << 21) - 1, 1 << 21,
		(1 << 28) - 1, 1 << 28, (1 << 32) - 1, 1 << 32,
		(1 << 49) - 1, 1 << 49, (1 << 56) - 1, 1 << 56,
		(1 << 63) - 1, 1 << 63, 0xFFFF_FFFF_FFFF_FFFE, 0xFFFF_FFFF_FFFF_FFFF,
	}
	for v in u64_bounds {
		clear(&buf)
		wasm.write_uleb64(&buf, v)
		min_len := len(buf)
		testing.expect(t, min_len >= 1 && min_len <= 10, "uleb64 canonical length out of range")
		r := wasm.reader_init(buf[:])
		got, err := wasm.read_uleb64(&r)
		testing.expect_value(t, err, wasm.Error.None)
		testing.expect_value(t, got, v)
		testing.expect_value(t, r.pos, min_len)

		for w in min_len ..= 10 {
			clear(&buf)
			encode_uleb_padded(&buf, v, w)
			rp := wasm.reader_init(buf[:])
			pgot, perr := wasm.read_uleb64(&rp)
			testing.expect_value(t, perr, wasm.Error.None)
			testing.expect_value(t, pgot, v)
			testing.expect_value(t, rp.pos, w)
		}
	}

	// --- 1C. sleb32 boundaries + padded valid encodings ---
	s32_bounds := [?]i32{
		min(i32), min(i32) + 1, -(1 << 28), -(1 << 27) - 1, -(1 << 27),
		-(1 << 21), -(1 << 20), -(1 << 14), -(1 << 13),
		-128, -127, -65, -64, -63, -2, -1, 0, 1, 2, 63, 64, 65, 127, 128,
		(1 << 13) - 1, 1 << 13, (1 << 14) - 1, 1 << 14,
		(1 << 20) - 1, 1 << 20, (1 << 21) - 1, 1 << 21,
		(1 << 27) - 1, 1 << 27, (1 << 28) - 1, 1 << 28,
		max(i32) - 1, max(i32),
	}
	for v in s32_bounds {
		clear(&buf)
		wasm.write_sleb32(&buf, v)
		min_len := len(buf)
		testing.expect(t, min_len >= 1 && min_len <= 5, "sleb32 canonical length out of range")
		r := wasm.reader_init(buf[:])
		got, err := wasm.read_sleb32(&r)
		testing.expect_value(t, err, wasm.Error.None)
		testing.expect_value(t, got, v)
		testing.expect_value(t, r.pos, min_len)

		for w in min_len ..= 5 {
			clear(&buf)
			encode_sleb_padded(&buf, i64(v), w)
			rp := wasm.reader_init(buf[:])
			pgot, perr := wasm.read_sleb32(&rp)
			testing.expect_value(t, perr, wasm.Error.None)
			testing.expect_value(t, pgot, v)
			testing.expect_value(t, rp.pos, w)
		}
	}

	// --- 1D. sleb33 boundaries + padded valid encodings ---
	s33_bounds := [?]i64{
		-(1 << 32), -(1 << 32) + 1, -(1 << 31), -(1 << 28), -(1 << 27),
		-(1 << 21), -(1 << 14), -128, -127, -65, -64, -63, -17, -16, -5, -4, -3, -2, -1,
		0, 1, 63, 64, 65, 127, 128, (1 << 14) - 1, 1 << 14, (1 << 21) - 1, 1 << 21,
		(1 << 28) - 1, 1 << 28, (1 << 31) - 1, 1 << 31, (1 << 32) - 2, (1 << 32) - 1,
	}
	for v in s33_bounds {
		clear(&buf)
		wasm.write_sleb33(&buf, v)
		min_len := len(buf)
		testing.expect(t, min_len >= 1 && min_len <= 5, "sleb33 canonical length out of range")
		r := wasm.reader_init(buf[:])
		got, err := wasm.read_sleb33(&r)
		testing.expect_value(t, err, wasm.Error.None)
		testing.expect_value(t, got, v)
		testing.expect_value(t, r.pos, min_len)

		for w in min_len ..= 5 {
			clear(&buf)
			encode_sleb_padded(&buf, v, w)
			rp := wasm.reader_init(buf[:])
			pgot, perr := wasm.read_sleb33(&rp)
			testing.expect_value(t, perr, wasm.Error.None)
			testing.expect_value(t, pgot, v)
			testing.expect_value(t, rp.pos, w)
		}
	}

	// --- 1E. sleb64 boundaries + padded valid encodings ---
	s64_bounds := [?]i64{
		min(i64), min(i64) + 1, -(1 << 56), -(1 << 49), -(1 << 32), -(1 << 31),
		-(1 << 28), -(1 << 21), -(1 << 14), -128, -127, -64, -63, -1,
		0, 1, 63, 64, 127, 128, (1 << 14) - 1, 1 << 14, (1 << 28) - 1, 1 << 28,
		(1 << 31) - 1, 1 << 31, (1 << 32) - 1, 1 << 32, (1 << 49), (1 << 56),
		max(i64) - 1, max(i64),
	}
	for v in s64_bounds {
		clear(&buf)
		wasm.write_sleb64(&buf, v)
		min_len := len(buf)
		testing.expect(t, min_len >= 1 && min_len <= 10, "sleb64 canonical length out of range")
		r := wasm.reader_init(buf[:])
		got, err := wasm.read_sleb64(&r)
		testing.expect_value(t, err, wasm.Error.None)
		testing.expect_value(t, got, v)
		testing.expect_value(t, r.pos, min_len)

		for w in min_len ..= 10 {
			clear(&buf)
			encode_sleb_padded(&buf, v, w)
			rp := wasm.reader_init(buf[:])
			pgot, perr := wasm.read_sleb64(&rp)
			testing.expect_value(t, perr, wasm.Error.None)
			testing.expect_value(t, pgot, v)
			testing.expect_value(t, rp.pos, w)
		}
	}

	// --- 1F. Exhaustive 256 final-byte overflow mask sweep across ALL 5 codecs ---
	for b_int in 0 ..< 256 {
		b := u8(b_int)

		// uleb32 byte 5: valid iff (b & 0xF0) == 0 (i.e. b <= 0x0F).
		seq5 := [5]u8{0x80, 0x80, 0x80, 0x80, b}
		r_u32 := wasm.reader_init(seq5[:])
		val_u32, err_u32 := wasm.read_uleb32(&r_u32)
		if (b & 0xF0) == 0 {
			testing.expect_value(t, err_u32, wasm.Error.None)
			testing.expect_value(t, val_u32, u32(b) << 28)
		} else {
			testing.expect_value(t, err_u32, wasm.Error.LEB_Overflow)
		}

		// sleb32 byte 5: valid iff (b & 0x80) == 0 && ((b & 0x78) == 0x00 || (b & 0x78) == 0x78).
		r_s32 := wasm.reader_init(seq5[:])
		val_s32, err_s32 := wasm.read_sleb32(&r_s32)
		s32_ok := (b & 0x80) == 0 && ((b & 0x78) == 0x00 || (b & 0x78) == 0x78)
		if s32_ok {
			testing.expect_value(t, err_s32, wasm.Error.None)
			expected_s32 := i32(u32(b & 0x0F) << 28)
			testing.expect_value(t, val_s32, expected_s32)
		} else {
			testing.expect_value(t, err_s32, wasm.Error.LEB_Overflow)
		}

		// sleb33 byte 5: valid iff (b & 0x80) == 0 && ((b & 0x70) == 0x00 || (b & 0x70) == 0x70).
		r_s33 := wasm.reader_init(seq5[:])
		val_s33, err_s33 := wasm.read_sleb33(&r_s33)
		s33_ok := (b & 0x80) == 0 && ((b & 0x70) == 0x00 || (b & 0x70) == 0x70)
		if s33_ok {
			testing.expect_value(t, err_s33, wasm.Error.None)
			expected_s33 := i64(b & 0x7F) << 28
			if (b & 0x40) != 0 {
				expected_s33 |= ~i64(0) << 35
			}
			testing.expect_value(t, val_s33, expected_s33)
		} else {
			testing.expect_value(t, err_s33, wasm.Error.LEB_Overflow)
		}

		// uleb64 byte 10: valid iff (b & 0xFE) == 0 (i.e. b == 0x00 || b == 0x01).
		seq10 := [10]u8{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, b}
		r_u64 := wasm.reader_init(seq10[:])
		val_u64, err_u64 := wasm.read_uleb64(&r_u64)
		if (b & 0xFE) == 0 {
			testing.expect_value(t, err_u64, wasm.Error.None)
			testing.expect_value(t, val_u64, u64(b) << 63)
		} else {
			testing.expect_value(t, err_u64, wasm.Error.LEB_Overflow)
		}

		// sleb64 byte 10: valid iff b == 0x00 || b == 0x7F.
		r_s64 := wasm.reader_init(seq10[:])
		val_s64, err_s64 := wasm.read_sleb64(&r_s64)
		if b == 0x00 || b == 0x7F {
			testing.expect_value(t, err_s64, wasm.Error.None)
			expected_s64: i64 = 0 if b == 0x00 else min(i64)
			testing.expect_value(t, val_s64, expected_s64)
		} else {
			testing.expect_value(t, err_s64, wasm.Error.LEB_Overflow)
		}
	}

	// --- 1G. Overlong (6-byte / 11-byte) and every truncated prefix ---
	overlong6 := [6]u8{0x80, 0x80, 0x80, 0x80, 0x80, 0x00}
	r6a := wasm.reader_init(overlong6[:]); _, e6a := wasm.read_uleb32(&r6a); testing.expect_value(t, e6a, wasm.Error.LEB_Overflow)
	r6b := wasm.reader_init(overlong6[:]); _, e6b := wasm.read_sleb32(&r6b); testing.expect_value(t, e6b, wasm.Error.LEB_Overflow)
	r6c := wasm.reader_init(overlong6[:]); _, e6c := wasm.read_sleb33(&r6c); testing.expect_value(t, e6c, wasm.Error.LEB_Overflow)

	overlong11 := [11]u8{0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00}
	r11a := wasm.reader_init(overlong11[:]); _, e11a := wasm.read_uleb64(&r11a); testing.expect_value(t, e11a, wasm.Error.LEB_Overflow)
	r11b := wasm.reader_init(overlong11[:]); _, e11b := wasm.read_sleb64(&r11b); testing.expect_value(t, e11b, wasm.Error.LEB_Overflow)

	for k in 0 ..= 4 {
		rta := wasm.reader_init(overlong6[:k]); _, eta := wasm.read_uleb32(&rta); testing.expect_value(t, eta, wasm.Error.Unexpected_EOF)
		rtb := wasm.reader_init(overlong6[:k]); _, etb := wasm.read_sleb32(&rtb); testing.expect_value(t, etb, wasm.Error.Unexpected_EOF)
		rtc := wasm.reader_init(overlong6[:k]); _, etc := wasm.read_sleb33(&rtc); testing.expect_value(t, etc, wasm.Error.Unexpected_EOF)
	}
	for k in 0 ..= 9 {
		rtd := wasm.reader_init(overlong11[:k]); _, etd := wasm.read_uleb64(&rtd); testing.expect_value(t, etd, wasm.Error.Unexpected_EOF)
		rte := wasm.reader_init(overlong11[:k]); _, ete := wasm.read_sleb64(&rte); testing.expect_value(t, ete, wasm.Error.Unexpected_EOF)
	}
}

@(private = "file")
append_limits_bytes :: proc(buf: ^[dynamic]u8, flags: u8, min_v: u64, max_v: u64) {
	wasm.write_byte(buf, flags)
	is64 := (flags & 0x04) != 0
	has_max := (flags & 0x01) != 0
	if is64 {
		wasm.write_uleb64(buf, min_v)
		if has_max { wasm.write_uleb64(buf, max_v) }
	} else {
		wasm.write_uleb32(buf, u32(min_v))
		if has_max { wasm.write_uleb32(buf, u32(max_v)) }
	}
}

@(private = "file")
append_elem_seg :: proc(buf: ^[dynamic]u8, flags: u32, n_items: int) {
	wasm.write_uleb32(buf, flags)
	if flags == 2 || flags == 6 {
		wasm.write_uleb32(buf, 0) // table_idx = 0
	}
	if flags == 0 || flags == 2 || flags == 4 || flags == 6 {
		wasm.write_bytes(buf, []u8{0x41, 0x00, 0x0B}) // i32.const 0; end
	}
	if flags == 1 || flags == 2 || flags == 3 {
		wasm.write_byte(buf, 0x00) // elemkind funcref
	} else if flags == 5 || flags == 6 || flags == 7 {
		wasm.write_byte(buf, 0x70) // reftype funcref
	}
	wasm.write_uleb32(buf, u32(n_items))
	if flags <= 3 {
		for _ in 0 ..< n_items {
			wasm.write_uleb32(buf, 0) // funcidx 0
		}
	} else {
		for i in 0 ..< n_items {
			if i % 2 == 0 {
				wasm.write_bytes(buf, []u8{0xD2, 0x00, 0x0B}) // ref.func 0; end
			} else {
				wasm.write_bytes(buf, []u8{0xD0, 0x70, 0x0B}) // ref.null func; end
			}
		}
	}
}

@(private = "file")
append_data_seg :: proc(buf: ^[dynamic]u8, flags: u32) {
	wasm.write_uleb32(buf, flags)
	if flags == 2 {
		wasm.write_uleb32(buf, 0) // mem_idx = 0
	}
	if flags == 0 || flags == 2 {
		wasm.write_bytes(buf, []u8{0x41, 0x00, 0x0B}) // i32.const 0; end
	}
	wasm.write_uleb32(buf, 2)
	wasm.write_bytes(buf, []u8{0xAA, 0x55})
}

@(test)
test_exhaustive_descriptor_cartesian_product :: proc(t: ^testing.T) {
	// --- 2A. Limits flags 0..7 + invalid flags (8, 0xFF) + shared-without-max + min > max ---
	lbuf := make([dynamic]u8)
	defer delete(lbuf)

	for fl in u8(0) ..= u8(7) {
		shared_no_max := (fl & 0x02) != 0 && (fl & 0x01) == 0
		has_max := (fl & 0x01) != 0

		// min < max (or no max)
		clear(&lbuf)
		append_limits_bytes(&lbuf, fl, 1, 4)
		r := wasm.reader_init(lbuf[:])
		gf, gmin, gmax, ghmax, err := wasm.read_limits(&r)
		if shared_no_max {
			testing.expect_value(t, err, wasm.Error.Invalid_Limits)
		} else {
			testing.expect_value(t, err, wasm.Error.None)
			testing.expect_value(t, gf, fl)
			testing.expect_value(t, gmin, u64(1))
			testing.expect_value(t, ghmax, has_max)
			if has_max { testing.expect_value(t, gmax, u64(4)) }
		}

		if has_max && !shared_no_max {
			// min == max (valid)
			clear(&lbuf)
			append_limits_bytes(&lbuf, fl, 3, 3)
			r_eq := wasm.reader_init(lbuf[:])
			_, gmin_eq, gmax_eq, _, err_eq := wasm.read_limits(&r_eq)
			testing.expect_value(t, err_eq, wasm.Error.None)
			testing.expect_value(t, gmin_eq, u64(3))
			testing.expect_value(t, gmax_eq, u64(3))

			// min > max (invalid)
			clear(&lbuf)
			append_limits_bytes(&lbuf, fl, 5, 2)
			r_bad := wasm.reader_init(lbuf[:])
			_, _, _, _, err_bad := wasm.read_limits(&r_bad)
			testing.expect_value(t, err_bad, wasm.Error.Invalid_Limits)
		}
	}
	for bad_fl in ([?]u8{8, 0x0F, 0x80, 0xFF}) {
		clear(&lbuf)
		wasm.write_bytes(&lbuf, []u8{bad_fl, 0x01, 0x02})
		r_inv := wasm.reader_init(lbuf[:])
		_, _, _, _, err_inv := wasm.read_limits(&r_inv)
		testing.expect_value(t, err_inv, wasm.Error.Invalid_Limits)
	}

	// --- 2B. Cartesian product: elem flags 0..7 x data flags 0..2 x valid limits {0,1,3,4,5,7} ---
	valid_limits := [?]u8{0, 1, 3, 4, 5, 7}
	mod_buf := make([dynamic]u8)
	defer delete(mod_buf)
	sec := make([dynamic]u8)
	defer delete(sec)

	for ef in u32(0) ..= u32(7) {
		for df in u32(0) ..= u32(2) {
			for lf in valid_limits {
				clear(&mod_buf)
				wasm.write_bytes(&mod_buf, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})

				// Type: 1 type () -> ()
				clear(&sec)
				wasm.write_bytes(&sec, []u8{0x01, 0x60, 0x00, 0x00})
				wasm.write_section(&mod_buf, wasm.SECTION_TYPE, sec[:])

				// Import: 1 imported memory with limits flag `lf`
				clear(&sec)
				wasm.write_uleb32(&sec, 1)
				wasm.write_name(&sec, "env")
				wasm.write_name(&sec, "mem")
				wasm.write_byte(&sec, u8(wasm.Export_Kind.Memory))
				append_limits_bytes(&sec, lf, 1, 4)
				wasm.write_section(&mod_buf, wasm.SECTION_IMPORT, sec[:])

				// Function: 1 func of type 0
				clear(&sec)
				wasm.write_bytes(&sec, []u8{0x01, 0x00})
				wasm.write_section(&mod_buf, wasm.SECTION_FUNCTION, sec[:])

				// Table: 1 funcref table (alternate plain vs has_init 0x40 0x00)
				clear(&sec)
				wasm.write_uleb32(&sec, 1)
				if (ef + df) % 2 == 1 {
					wasm.write_bytes(&sec, []u8{0x40, 0x00, 0x70, 0x00, 0x04, 0xD0, 0x70, 0x0B})
				} else {
					wasm.write_bytes(&sec, []u8{0x70, 0x00, 0x04})
				}
				wasm.write_section(&mod_buf, wasm.SECTION_TABLE, sec[:])

				// Element: flag `ef` with 0, 1, or 2 items
				clear(&sec)
				wasm.write_uleb32(&sec, 1)
				append_elem_seg(&sec, ef, int((ef + df) % 3))
				wasm.write_section(&mod_buf, wasm.SECTION_ELEMENT, sec[:])

				// DataCount: 1
				clear(&sec)
				wasm.write_uleb32(&sec, 1)
				wasm.write_section(&mod_buf, wasm.SECTION_DATA_COUNT, sec[:])

				// Code: 1 empty func body
				clear(&sec)
				wasm.write_bytes(&sec, []u8{0x01, 0x02, 0x00, 0x0B})
				wasm.write_section(&mod_buf, wasm.SECTION_CODE, sec[:])

				// Data: flag `df`
				clear(&sec)
				wasm.write_uleb32(&sec, 1)
				append_data_seg(&sec, df)
				wasm.write_section(&mod_buf, wasm.SECTION_DATA, sec[:])

				m1, err1 := wasm.parse_module(mod_buf[:])
				testing.expect_value(t, err1, wasm.Error.None)
				testing.expect_value(t, len(m1.elems), 1)
				testing.expect_value(t, m1.elems[0].flags, ef)
				testing.expect_value(t, len(m1.datas), 1)
				testing.expect_value(t, m1.datas[0].flags, df)

				enc := wasm.encode_module(&m1)
				m2, err2 := wasm.parse_module(enc)
				testing.expect_value(t, err2, wasm.Error.None)
				testing.expect_value(t, len(m2.elems), 1)
				testing.expect_value(t, m2.elems[0].flags, ef)
				testing.expect_value(t, len(m2.datas), 1)
				testing.expect_value(t, m2.datas[0].flags, df)
				testing.expect_value(t, len(m2.tables), 1)
				testing.expect_value(t, m2.tables[0].has_init, (ef + df) % 2 == 1)

				wasm.module_destroy(&m2)
				delete(enc)
				wasm.module_destroy(&m1)
			}
		}
	}

	// Invalid elem flags (8, 255) and invalid data flags (3, 255)
	for bad_ef in ([?]u32{8, 255}) {
		clear(&mod_buf)
		wasm.write_bytes(&mod_buf, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
		clear(&sec)
		wasm.write_uleb32(&sec, 1)
		wasm.write_uleb32(&sec, bad_ef)
		wasm.write_section(&mod_buf, wasm.SECTION_ELEMENT, sec[:])
		_, e := wasm.parse_module(mod_buf[:])
		testing.expect_value(t, e, wasm.Error.Invalid_Elem_Flags)
	}
	for bad_df in ([?]u32{3, 255}) {
		clear(&mod_buf)
		wasm.write_bytes(&mod_buf, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
		clear(&sec)
		wasm.write_uleb32(&sec, 1)
		wasm.write_uleb32(&sec, bad_df)
		wasm.write_section(&mod_buf, wasm.SECTION_DATA, sec[:])
		_, e := wasm.parse_module(mod_buf[:])
		testing.expect_value(t, e, wasm.Error.Invalid_Data_Flags)
	}

	// --- 2C. All 14 x 14 section ordering pairs (0..13 x 0..13) + unknown section IDs ---
	custom_payload := [2]u8{0x01, 'c'}
	empty_vec_payload := [1]u8{0x00}

	for s1 in u8(0) ..= u8(13) {
		for s2 in u8(0) ..= u8(13) {
			clear(&mod_buf)
			wasm.write_bytes(&mod_buf, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
			p1 := custom_payload[:] if s1 == wasm.SECTION_CUSTOM else empty_vec_payload[:]
			p2 := custom_payload[:] if s2 == wasm.SECTION_CUSTOM else empty_vec_payload[:]
			wasm.write_section(&mod_buf, s1, p1)
			wasm.write_section(&mod_buf, s2, p2)

			m, err := wasm.parse_module(mod_buf[:])
			if s1 == wasm.SECTION_CUSTOM || s2 == wasm.SECTION_CUSTOM {
				testing.expect_value(t, err, wasm.Error.None)
			} else if s1 == s2 {
				testing.expect_value(t, err, wasm.Error.Duplicate_Section)
			} else if wasm.section_order_rank(s1) < wasm.section_order_rank(s2) {
				testing.expect_value(t, err, wasm.Error.None)
			} else {
				testing.expect_value(t, err, wasm.Error.Invalid_Section_Order)
			}
			if err == .None {
				wasm.module_destroy(&m)
			}
		}
	}

	for bad_sec in ([?]u8{14, 15, 64, 255}) {
		clear(&mod_buf)
		wasm.write_bytes(&mod_buf, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
		wasm.write_section(&mod_buf, bad_sec, []u8{0x00})
		_, err := wasm.parse_module(mod_buf[:])
		testing.expect_value(t, err, wasm.Error.Unsupported_Section)
	}
}

@(private = "file")
is_valid_simd_no_imm :: proc(sub: u32) -> bool {
	switch sub {
	case 0x0E ..= 0x14,
	     0x23 ..= 0x53,
	     0x5E ..= 0x99,
	     0x9B ..= 0xA1,
	     0xA3 ..= 0xA4,
	     0xA7 ..= 0xAE,
	     0xB1,
	     0xB5 ..= 0xBA,
	     0xBC ..= 0xC1,
	     0xC3 ..= 0xC4,
	     0xC7 ..= 0xCE,
	     0xD1,
	     0xD5 ..= 0xE1,
	     0xE3 ..= 0xED,
	     0xEF ..= 0x113:
		return true
	}
	return false
}

@(test)
test_exhaustive_all_opcodes_and_unassigned_fail_closed :: proc(t: ^testing.T) {
	id4 := [4]u32{0, 1, 2, 3}
	remap := wasm.Index_Remap{
		func_map   = id4[:],
		type_map   = id4[:],
		global_map = id4[:],
		tag_map    = id4[:],
		data_map   = id4[:],
		elem_map   = id4[:],
		mem_map    = id4[:],
		table_map  = id4[:],
	}

	inst := make([dynamic]u8)
	defer delete(inst)
	expr := make([dynamic]u8)
	defer delete(expr)
	out := make([dynamic]u8)
	defer delete(out)

	// Helper: verify single instruction parses via step_instruction and round-trips via walk_expr.
	check_valid_expr :: proc(t: ^testing.T, expr_bytes: []u8, remap: ^wasm.Index_Remap, out: ^[dynamic]u8) {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		r := wasm.reader_init(expr_bytes)
		err := wasm.walk_expr(&r, &refs, nil, nil)
		testing.expect_value(t, err, wasm.Error.None)
		testing.expect_value(t, r.pos, len(expr_bytes))

		clear(out)
		rw := wasm.reader_init(expr_bytes)
		err2 := wasm.walk_expr(&rw, nil, remap, out)
		testing.expect_value(t, err2, wasm.Error.None)
		testing.expect_value(t, rw.pos, len(expr_bytes))
		testing.expect(t, bytes.equal(out[:], expr_bytes), "identity rewrite did not round-trip opcode")
	}

	// --- 3A. Core 1-byte opcodes 0x00..=0xFF ---
	for op_int in 0 ..< 256 {
		op := u8(op_int)
		if op == 0xFB || op == 0xFC || op == 0xFD || op == 0xFE { continue }

		clear(&inst)
		clear(&expr)
		supported := true
		opens_block := false
		closes_block := false

		switch op {
		case 0x00, 0x01, 0x05, 0x0A, 0x0F, 0x19, 0x1A, 0x1B, 0x45 ..= 0xC4, 0xD1, 0xD3, 0xD4:
			wasm.write_byte(&inst, op)
		case 0x0B:
			wasm.write_byte(&inst, op)
			closes_block = true
		case 0x02, 0x03, 0x04, 0x06:
			wasm.write_byte(&inst, op)
			wasm.write_sleb33(&inst, 0) // type idx 0
			opens_block = true
		case 0xD0:
			wasm.write_byte(&inst, op)
			wasm.write_sleb33(&inst, -16) // funcref
		case 0x18: // delegate
			wasm.write_byte(&inst, op)
			wasm.write_uleb32(&inst, 0)
			closes_block = true
		case 0x07, 0x08, 0x09, 0x0C, 0x0D, 0x10, 0x12, 0x14, 0x15,
		     0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x3F, 0x40, 0xD2, 0xD5, 0xD6:
			wasm.write_byte(&inst, op)
			wasm.write_uleb32(&inst, 0)
		case 0x0E: // br_table
			wasm.write_bytes(&inst, []u8{0x0E, 0x02, 0x00, 0x01, 0x00})
		case 0x11, 0x13: // call_indirect, return_call_indirect
			wasm.write_bytes(&inst, []u8{op, 0x00, 0x00})
		case 0x1C: // typed select with i32, (ref null 0), (ref 0)
			wasm.write_bytes(&inst, []u8{0x1C, 0x03, 0x7F, 0x63, 0x00, 0x64, 0x00})
		case 0x1F: // try_table with all 4 catch kinds (0..3)
			wasm.write_bytes(&inst, []u8{
				0x1F, 0x40, 0x04,
				0x00, 0x00, 0x00, // catch tag 0 -> label 0
				0x01, 0x01, 0x00, // catch_ref tag 1 -> label 0
				0x02, 0x00,       // catch_all -> label 0
				0x03, 0x00,       // catch_all_ref -> label 0
			})
			opens_block = true
		case 0x28 ..= 0x3E: // memory load/store (standard memarg)
			wasm.write_bytes(&inst, []u8{op, 0x02, 0x00})
		case 0x41:
			wasm.write_byte(&inst, op); wasm.write_sleb32(&inst, -42)
		case 0x42:
			wasm.write_byte(&inst, op); wasm.write_sleb64(&inst, -1234567890)
		case 0x43:
			wasm.write_bytes(&inst, []u8{op, 0, 0, 0x80, 0x3F})
		case 0x44:
			wasm.write_bytes(&inst, []u8{op, 0, 0, 0, 0, 0, 0, 0xF0, 0x3F})
		case 0xE0, 0xE2: // Stack Switching: cont.new <typeidx>, suspend <tagidx>
			wasm.write_bytes(&inst, []u8{op, 0x00})
		case 0xE1, 0xE6: // Stack Switching: cont.bind <t1> <t2>, switch <tidx> <tagidx>
			wasm.write_bytes(&inst, []u8{op, 0x00, 0x00})
		case 0xE3, 0xE5: // Stack Switching: resume / resume_throw_ref <tidx> <vec(handler)>
			wasm.write_bytes(&inst, []u8{op, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00})
		case 0xE4: // Stack Switching: resume_throw <tidx> <tagidx> <vec(handler)>
			wasm.write_bytes(&inst, []u8{op, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00})
		case:
			supported = false
			wasm.write_bytes(&inst, []u8{op, 0x00, 0x00, 0x00})
		}

		rs := wasm.reader_init(inst[:])
		got_op, serr := wasm.step_instruction(&rs)
		if supported {
			testing.expect_value(t, serr, wasm.Error.None)
			testing.expect_value(t, got_op, op)
			testing.expect_value(t, rs.pos, len(inst))

			if closes_block {
				wasm.write_bytes(&expr, []u8{0x06, 0x40}) // try (void)
				wasm.write_bytes(&expr, inst[:])
				wasm.write_byte(&expr, 0x0B) // end func
			} else if opens_block {
				wasm.write_bytes(&expr, inst[:])
				wasm.write_bytes(&expr, []u8{0x0B, 0x0B}) // end block, end func
			} else {
				wasm.write_bytes(&expr, inst[:])
				wasm.write_byte(&expr, 0x0B)
			}
			check_valid_expr(t, expr[:], &remap, &out)
		} else {
			testing.expect_value(t, serr, wasm.Error.Unsupported_Opcode)
			wasm.write_bytes(&expr, inst[:])
			wasm.write_byte(&expr, 0x0B)
			rw := wasm.reader_init(expr[:])
			werr := wasm.walk_expr(&rw, nil, nil, nil)
			testing.expect_value(t, werr, wasm.Error.Unsupported_Opcode)
		}
	}

	// Also verify multi-memory memarg (align | 0x40, memidx=1, offset=16) on loads/stores.
	for op in u8(0x28) ..= u8(0x3E) {
		clear(&expr)
		wasm.write_bytes(&expr, []u8{op, 0x42, 0x01, 0x10, 0x0B})
		check_valid_expr(t, expr[:], &remap, &out)
	}
	// Invalid try_table catch kind (0x04) must fail closed.
	{
		bad_tt := []u8{0x1F, 0x40, 0x01, 0x04, 0x00, 0x0B, 0x0B}
		r1 := wasm.reader_init(bad_tt); _, e1 := wasm.step_instruction(&r1); testing.expect_value(t, e1, wasm.Error.Unsupported_Opcode)
		r2 := wasm.reader_init(bad_tt); e2 := wasm.walk_expr(&r2); testing.expect_value(t, e2, wasm.Error.Unsupported_Opcode)
	}

	// --- 3B. 0xFC prefix sweep (0..=52, 0xFF, 0x1000) ---
	fc_subs := make([dynamic]u32)
	defer delete(fc_subs)
	for s in u32(0) ..= u32(52) { append(&fc_subs, s) }
	append(&fc_subs, 0xFF, 0x1000)

	for sub in fc_subs {
		clear(&inst)
		clear(&expr)
		wasm.write_byte(&inst, 0xFC)
		wasm.write_uleb32(&inst, sub)
		supported := true
		switch sub {
		case 0 ..= 7, 19 ..= 22:
		case 8, 10, 12, 14:
			wasm.write_bytes(&inst, []u8{0x00, 0x00})
		case 9, 11, 13, 15, 16, 17:
			wasm.write_byte(&inst, 0x00)
		case 48, 49:
			wasm.write_bytes(&inst, []u8{0x01, 0x00})
		case:
			supported = false
		}
		rs := wasm.reader_init(inst[:])
		_, serr := wasm.step_instruction(&rs)
		if supported {
			testing.expect_value(t, serr, wasm.Error.None)
			testing.expect_value(t, rs.pos, len(inst))
			wasm.write_bytes(&expr, inst[:])
			wasm.write_byte(&expr, 0x0B)
			check_valid_expr(t, expr[:], &remap, &out)
		} else {
			testing.expect_value(t, serr, wasm.Error.Unsupported_Opcode)
			wasm.write_bytes(&expr, inst[:])
			wasm.write_byte(&expr, 0x0B)
			rw := wasm.reader_init(expr[:])
			testing.expect_value(t, wasm.walk_expr(&rw), wasm.Error.Unsupported_Opcode)
		}
	}

	// --- 3C. 0xFD SIMD & Relaxed-SIMD sweep (0x00..=0x130, 0x200, 0xFFFF) ---
	fd_subs := make([dynamic]u32)
	defer delete(fd_subs)
	for s in u32(0) ..= u32(0x130) { append(&fd_subs, s) }
	append(&fd_subs, 0x200, 0xFFFF)

	for sub in fd_subs {
		clear(&inst)
		clear(&expr)
		wasm.write_byte(&inst, 0xFD)
		wasm.write_uleb32(&inst, sub)
		supported := true
		switch sub {
		case 0x00 ..= 0x0B, 0x5C, 0x5D:
			wasm.write_bytes(&inst, []u8{0x42, 0x01, 0x08}) // multi-memory memarg
		case 0x0C, 0x0D:
			for b in u8(0) ..< u8(16) { wasm.write_byte(&inst, b) }
		case 0x15 ..= 0x22:
			wasm.write_byte(&inst, 0x00)
		case 0x54 ..= 0x5B:
			wasm.write_bytes(&inst, []u8{0x42, 0x01, 0x08, 0x00}) // multi-memory memarg + lane
		case:
			if !is_valid_simd_no_imm(sub) {
				supported = false
			}
		}
		rs := wasm.reader_init(inst[:])
		_, serr := wasm.step_instruction(&rs)
		if supported {
			testing.expect_value(t, serr, wasm.Error.None)
			testing.expect_value(t, rs.pos, len(inst))
			wasm.write_bytes(&expr, inst[:])
			wasm.write_byte(&expr, 0x0B)
			check_valid_expr(t, expr[:], &remap, &out)
		} else {
			testing.expect_value(t, serr, wasm.Error.Unsupported_Opcode)
			wasm.write_bytes(&expr, inst[:])
			wasm.write_byte(&expr, 0x0B)
			rw := wasm.reader_init(expr[:])
			testing.expect_value(t, wasm.walk_expr(&rw), wasm.Error.Unsupported_Opcode)
		}
	}

	// --- 3D. 0xFE Atomics sweep (0x00..=0x60, 0xFF) ---
	fe_subs := make([dynamic]u32)
	defer delete(fe_subs)
	for s in u32(0) ..= u32(0x60) { append(&fe_subs, s) }
	append(&fe_subs, 0xFF)

	for sub in fe_subs {
		clear(&inst)
		clear(&expr)
		wasm.write_byte(&inst, 0xFE)
		wasm.write_uleb32(&inst, sub)
		supported := true
		switch sub {
		case 0x03:
			wasm.write_byte(&inst, 0x00)
		case 0x00 ..= 0x02, 0x10 ..= 0x4E:
			wasm.write_bytes(&inst, []u8{0x02, 0x00})
		case:
			supported = false
		}
		rs := wasm.reader_init(inst[:])
		_, serr := wasm.step_instruction(&rs)
		if supported {
			testing.expect_value(t, serr, wasm.Error.None)
			testing.expect_value(t, rs.pos, len(inst))
			wasm.write_bytes(&expr, inst[:])
			wasm.write_byte(&expr, 0x0B)
			check_valid_expr(t, expr[:], &remap, &out)
		} else {
			testing.expect_value(t, serr, wasm.Error.Unsupported_Opcode)
			wasm.write_bytes(&expr, inst[:])
			wasm.write_byte(&expr, 0x0B)
			rw := wasm.reader_init(expr[:])
			testing.expect_value(t, wasm.walk_expr(&rw), wasm.Error.Unsupported_Opcode)
		}
	}
}

@(private = "file")
build_micro_module :: proc(type_raw: []u8, bodies: [][]u8, allocator := context.allocator) -> []u8 {
	context.allocator = allocator
	out := make([dynamic]u8, 0, 4096)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})

	sec := make([dynamic]u8)
	defer delete(sec)

	// Type section: 1 signature
	wasm.write_uleb32(&sec, 1)
	wasm.write_bytes(&sec, type_raw)
	wasm.write_section(&out, wasm.SECTION_TYPE, sec[:])

	// Function section: all funcs share type 0
	clear(&sec)
	wasm.write_uleb32(&sec, u32(len(bodies)))
	for _ in bodies { wasm.write_uleb32(&sec, 0) }
	wasm.write_section(&out, wasm.SECTION_FUNCTION, sec[:])

	// Export section: export every func so opt/superopt preserves all bodies
	clear(&sec)
	wasm.write_uleb32(&sec, u32(len(bodies)))
	name_buf: [12]u8
	for i in 0 ..< len(bodies) {
		n := 0
		name_buf[n] = 'f'; n += 1
		v := i
		if v == 0 {
			name_buf[n] = '0'; n += 1
		} else {
			rev_start := n
			for v > 0 {
				name_buf[n] = u8('0' + (v % 10)); n += 1
				v /= 10
			}
			for l, r := rev_start, n - 1; l < r; l, r = l + 1, r - 1 {
				name_buf[l], name_buf[r] = name_buf[r], name_buf[l]
			}
		}
		wasm.write_name(&sec, string(name_buf[:n]))
		wasm.write_byte(&sec, u8(wasm.Export_Kind.Func))
		wasm.write_uleb32(&sec, u32(i))
	}
	wasm.write_section(&out, wasm.SECTION_EXPORT, sec[:])

	// Code section
	clear(&sec)
	wasm.write_uleb32(&sec, u32(len(bodies)))
	for b in bodies {
		wasm.write_uleb32(&sec, u32(len(b)))
		wasm.write_bytes(&sec, b)
	}
	wasm.write_section(&out, wasm.SECTION_CODE, sec[:])

	return out[:]
}

@(private = "file")
verify_opt_and_superopt_batch :: proc(
	t: ^testing.T,
	type_raw: []u8,
	bodies: [][]u8,
	total_runs_rewritten: ^int,
	total_peephole_hits: ^int,
) {
	raw := build_micro_module(type_raw, bodies)
	defer delete(raw)

	m, perr := wasm.parse_module(raw)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&m)

	// 1. opt_module: round-trip parse + monotonic size (out <= in)
	opt_out, opt_rep, oerr := wasm.opt_module(&m, .None, false)
	testing.expect_value(t, oerr, wasm.Error.None)
	defer delete(opt_out)
	testing.expect(t, len(opt_out) <= len(raw), "opt_module increased binary size on micro-function batch")
	total_peephole_hits^ += opt_rep.peephole_nops + opt_rep.peephole_drops + opt_rep.peephole_elses + opt_rep.peephole_blocks + opt_rep.peephole_ifs

	m_opt, perr_opt := wasm.parse_module(opt_out)
	testing.expect_value(t, perr_opt, wasm.Error.None)
	defer wasm.module_destroy(&m_opt)
	testing.expect_value(t, len(m_opt.codes), len(bodies))

	// 2. superopt_module directly on original: round-trip parse + monotonic size (out <= in)
	sup_out, sup_rep, serr := wasm.superopt_module(&m)
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(sup_out)
	testing.expect(t, len(sup_out) <= len(raw), "superopt_module increased binary size on micro-function batch")
	total_runs_rewritten^ += sup_rep.runs_rewritten

	m_sup, perr_sup := wasm.parse_module(sup_out)
	testing.expect_value(t, perr_sup, wasm.Error.None)
	defer wasm.module_destroy(&m_sup)
	testing.expect_value(t, len(m_sup.codes), len(bodies))

	// 3. Combined pipeline: superopt(opt(m)) <= opt(m) <= raw
	comb_out, comb_rep, cerr := wasm.superopt_module(&m_opt)
	testing.expect_value(t, cerr, wasm.Error.None)
	defer delete(comb_out)
	testing.expect(t, len(comb_out) <= len(opt_out), "superopt(opt(m)) increased binary size")
	total_runs_rewritten^ += comb_rep.runs_rewritten

	m_comb, perr_comb := wasm.parse_module(comb_out)
	testing.expect_value(t, perr_comb, wasm.Error.None)
	defer wasm.module_destroy(&m_comb)
	testing.expect_value(t, len(m_comb.codes), len(bodies))
}

@(test)
test_exhaustive_micro_function_peephole_and_egraph :: proc(t: ^testing.T) {
	// Enumerate thousands of valid 2-3 instruction i32 and i64 expression trees +
	// peephole/CFG idioms, verifying opt_module & superopt_module never panic,
	// never leak, always round-trip parse cleanly, and never increase binary size.
	total_runs_rewritten := 0
	total_peephole_hits := 0
	total_funcs := 0

	// --- 4A. i32 micro-functions: (i32, i32) -> i32 ---
	i32_type := []u8{0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F}
	i32_consts := [?]i32{0, 1, -1, 2, 4, 8, 31, 32, min(i32), max(i32)}
	i32_binops := [?]u8{
		0x6A, // add
		0x6B, // sub
		0x6C, // mul
		0x71, // and
		0x72, // or
		0x73, // xor
		0x74, // shl
		0x75, // shr_s
		0x76, // shr_u
		0x77, // rotl
		0x78, // rotr
		0x46, // eq
		0x47, // ne
	}
	i32_unops := [?]u8{0x45, 0x67, 0x68, 0x69} // eqz, clz, ctz, popcnt

	bodies := make([dynamic][]u8)
	defer {
		for b in bodies { delete(b) }
		delete(bodies)
	}

	flush_batch :: proc(
		t: ^testing.T,
		type_raw: []u8,
		bodies: ^[dynamic][]u8,
		total_funcs: ^int,
		total_runs_rewritten: ^int,
		total_peephole_hits: ^int,
	) {
		if len(bodies) == 0 { return }
		total_funcs^ += len(bodies)
		verify_opt_and_superopt_batch(t, type_raw, bodies[:], total_runs_rewritten, total_peephole_hits)
		for b in bodies { delete(b) }
		clear(bodies)
	}

	make_body :: proc(instrs: []u8) -> []u8 {
		b := make([dynamic]u8, 0, len(instrs) + 2)
		wasm.write_byte(&b, 0x00) // 0 local groups
		wasm.write_bytes(&b, instrs)
		wasm.write_byte(&b, 0x0B) // end
		return b[:]
	}

	tmp := make([dynamic]u8)
	defer delete(tmp)

	// (a) (x op c) and (c op x) for all binops x consts: 13 * 10 * 2 = 260 funcs
	for op in i32_binops {
		for c in i32_consts {
			clear(&tmp)
			wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x41}); wasm.write_sleb32(&tmp, c); wasm.write_byte(&tmp, op)
			append(&bodies, make_body(tmp[:]))

			clear(&tmp)
			wasm.write_byte(&tmp, 0x41); wasm.write_sleb32(&tmp, c); wasm.write_bytes(&tmp, []u8{0x20, 0x00, op})
			append(&bodies, make_body(tmp[:]))
		}
	}

	// (b) Same-operand (x op x), unary(x op y), unary(x op c): 13 + 13*4 + 13*4*4 = 273 funcs
	for op in i32_binops {
		clear(&tmp)
		wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x20, 0x00, op})
		append(&bodies, make_body(tmp[:]))

		for uop in i32_unops {
			clear(&tmp)
			wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x20, 0x01, op, uop})
			append(&bodies, make_body(tmp[:]))

			for ci in 0 ..< 4 {
				clear(&tmp)
				wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x41}); wasm.write_sleb32(&tmp, i32_consts[ci])
				wasm.write_bytes(&tmp, []u8{op, uop})
				append(&bodies, make_body(tmp[:]))
			}
		}
	}
	flush_batch(t, i32_type, &bodies, &total_funcs, &total_runs_rewritten, &total_peephole_hits)

	// (c) Nested reassociation / double-shift / constant-fold trees: ((x op1 c1) op2 c2)
	// 8 ops x 8 ops x 3 c1 x 3 c2 = 576 funcs
	reassoc_ops := [?]u8{0x6A, 0x6B, 0x6C, 0x71, 0x72, 0x73, 0x74, 0x76}
	small_c := [?]i32{0, 1, 17}
	for op1 in reassoc_ops {
		for op2 in reassoc_ops {
			for c1 in small_c {
				for c2 in small_c {
					clear(&tmp)
					wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x41}); wasm.write_sleb32(&tmp, c1); wasm.write_byte(&tmp, op1)
					wasm.write_byte(&tmp, 0x41); wasm.write_sleb32(&tmp, c2); wasm.write_byte(&tmp, op2)
					append(&bodies, make_body(tmp[:]))
				}
			}
		}
		if len(bodies) >= 256 {
			flush_batch(t, i32_type, &bodies, &total_funcs, &total_runs_rewritten, &total_peephole_hits)
		}
	}

	// (d) Rotate synthesis idioms ((x << k) |/^ (x >>> (32-k))), select folding, and peephole CFG idioms
	for k in i32(1) ..= i32(31) {
		for comb in ([?]u8{0x72, 0x73}) {
			clear(&tmp)
			wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x41}); wasm.write_sleb32(&tmp, k); wasm.write_byte(&tmp, 0x74)
			wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x41}); wasm.write_sleb32(&tmp, 32 - k); wasm.write_byte(&tmp, 0x76)
			wasm.write_byte(&tmp, comb)
			append(&bodies, make_body(tmp[:]))
		}
	}
	// Select + peephole patterns (nop, local.tee+drop, const+drop, empty if, void block, if unreachable else)
	for c in i32_consts {
		// select(x, x, y)
		append(&bodies, make_body([]u8{0x20, 0x00, 0x20, 0x00, 0x20, 0x01, 0x1B}))
		// select(x, y, c)
		clear(&tmp)
		wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x20, 0x01, 0x41}); wasm.write_sleb32(&tmp, c); wasm.write_byte(&tmp, 0x1B)
		append(&bodies, make_body(tmp[:]))
		// nop; local.get 0; local.tee 0; drop; i32.const c; drop; block(void) local.get 0 end
		clear(&tmp)
		wasm.write_bytes(&tmp, []u8{0x01, 0x20, 0x00, 0x22, 0x00, 0x1A, 0x41}); wasm.write_sleb32(&tmp, c)
		wasm.write_bytes(&tmp, []u8{0x1A, 0x02, 0x40, 0x20, 0x00, 0x21, 0x00, 0x0B, 0x20, 0x00})
		append(&bodies, make_body(tmp[:]))
		// if (void) unreachable else (x + c) end; local.get 0
		clear(&tmp)
		wasm.write_bytes(&tmp, []u8{0x20, 0x01, 0x04, 0x40, 0x00, 0x05, 0x20, 0x00, 0x41}); wasm.write_sleb32(&tmp, c)
		wasm.write_bytes(&tmp, []u8{0x6A, 0x21, 0x00, 0x0B, 0x20, 0x00})
		append(&bodies, make_body(tmp[:]))
		// empty if (void) end + trailing empty else
		append(&bodies, make_body([]u8{0x20, 0x01, 0x04, 0x40, 0x0B, 0x20, 0x01, 0x04, 0x40, 0x01, 0x05, 0x0B, 0x20, 0x00}))
	}
	// Constant folding: (c1 op c2) for 13 binops x 5 x 5 = 325 funcs
	for op in i32_binops {
		for i in 0 ..< 5 {
			for j in 0 ..< 5 {
				clear(&tmp)
				wasm.write_byte(&tmp, 0x41); wasm.write_sleb32(&tmp, i32_consts[i])
				wasm.write_byte(&tmp, 0x41); wasm.write_sleb32(&tmp, i32_consts[j])
				wasm.write_byte(&tmp, op)
				append(&bodies, make_body(tmp[:]))
			}
		}
	}
	flush_batch(t, i32_type, &bodies, &total_funcs, &total_runs_rewritten, &total_peephole_hits)

	// --- 4B. i64 micro-functions: (i64, i64) -> i64 ---
	i64_type := []u8{0x60, 0x02, 0x7E, 0x7E, 0x01, 0x7E}
	i64_consts := [?]i64{0, 1, -1, 2, 8, 63, 64, min(i64), max(i64)}
	i64_binops := [?]u8{
		0x7C, // add
		0x7D, // sub
		0x7E, // mul
		0x83, // and
		0x84, // or
		0x85, // xor
		0x86, // shl
		0x87, // shr_s
		0x88, // shr_u
		0x89, // rotl
		0x8A, // rotr
	}
	i64_unops := [?]u8{0x79, 0x7A, 0x7B} // clz, ctz, popcnt

	// (a) (x op c), (c op x), (x op x), and unary(x op c): 11*9*2 + 11 + 11*3*3 = 308 funcs
	for op in i64_binops {
		for c in i64_consts {
			clear(&tmp)
			wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x42}); wasm.write_sleb64(&tmp, c); wasm.write_byte(&tmp, op)
			append(&bodies, make_body(tmp[:]))

			clear(&tmp)
			wasm.write_byte(&tmp, 0x42); wasm.write_sleb64(&tmp, c); wasm.write_bytes(&tmp, []u8{0x20, 0x00, op})
			append(&bodies, make_body(tmp[:]))
		}
		clear(&tmp)
		wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x20, 0x00, op})
		append(&bodies, make_body(tmp[:]))
		for uop in i64_unops {
			for ci in 0 ..< 3 {
				clear(&tmp)
				wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x42}); wasm.write_sleb64(&tmp, i64_consts[ci])
				wasm.write_bytes(&tmp, []u8{op, uop})
				append(&bodies, make_body(tmp[:]))
			}
		}
	}
	flush_batch(t, i64_type, &bodies, &total_funcs, &total_runs_rewritten, &total_peephole_hits)

	// (b) i64 nested reassociation / double-shifts + 64-bit rotate idioms: 8*8*3*3 + 31*2 = 638 funcs
	reassoc64 := [?]u8{0x7C, 0x7D, 0x7E, 0x83, 0x84, 0x85, 0x86, 0x88}
	small64 := [?]i64{0, 1, 33}
	for op1 in reassoc64 {
		for op2 in reassoc64 {
			for c1 in small64 {
				for c2 in small64 {
					clear(&tmp)
					wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x42}); wasm.write_sleb64(&tmp, c1); wasm.write_byte(&tmp, op1)
					wasm.write_byte(&tmp, 0x42); wasm.write_sleb64(&tmp, c2); wasm.write_byte(&tmp, op2)
					append(&bodies, make_body(tmp[:]))
				}
			}
		}
		if len(bodies) >= 256 {
			flush_batch(t, i64_type, &bodies, &total_funcs, &total_runs_rewritten, &total_peephole_hits)
		}
	}
	for k in i64(1) ..= i64(31) {
		for comb in ([?]u8{0x84, 0x85}) {
			clear(&tmp)
			wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x42}); wasm.write_sleb64(&tmp, k); wasm.write_byte(&tmp, 0x86)
			wasm.write_bytes(&tmp, []u8{0x20, 0x00, 0x42}); wasm.write_sleb64(&tmp, 64 - k); wasm.write_byte(&tmp, 0x88)
			wasm.write_byte(&tmp, comb)
			append(&bodies, make_body(tmp[:]))
		}
	}
	flush_batch(t, i64_type, &bodies, &total_funcs, &total_runs_rewritten, &total_peephole_hits)

	testing.expect(t, total_funcs >= 2000, "expected >= 2000 micro-functions enumerated")
	testing.expect(t, total_runs_rewritten > 500, "expected superopt e-graph to fire on hundreds of micro-functions")
	testing.expect(t, total_peephole_hits > 30, "expected peephole optimizer to fire on CFG/drop/nop patterns")
}
