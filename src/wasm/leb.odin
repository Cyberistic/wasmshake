package wasm

// Checked WebAssembly binary reader and canonical LEB128 writer.
// Enforces strict bounds and WebAssembly spec LEB128 max byte widths:
// u32/s32/s33 <= 5 bytes, u64/s64 <= 10 bytes.

Error :: enum {
	None = 0,
	Unexpected_EOF,
	Invalid_Magic,
	Unsupported_Version,
	LEB_Overflow,
	Invalid_Section_Order,
	Duplicate_Section,
	Section_Size_Mismatch,
	Func_Code_Count_Mismatch,
	DataCount_Mismatch,
	Unsupported_Opcode,
	Unsupported_Section,
	Invalid_Elem_Flags,
	Invalid_Data_Flags,
	Invalid_Export_Kind,
	Invalid_Import_Kind,
	Invalid_Limits,
	Invalid_Type,
	Unexpected_End,
	Unknown_Export,
	Invalid_Profile,
	Invalid_Snapshot,
	Verify_Failed,
}

Reader :: struct {
	data: []u8,
	pos:  int,
}

reader_init :: proc(data: []u8) -> Reader {
	return Reader{data = data, pos = 0}
}

reader_remaining :: proc(r: ^Reader) -> int {
	return len(r.data) - r.pos
}

read_byte :: proc(r: ^Reader) -> (u8, Error) {
	if r.pos < 0 || r.pos >= len(r.data) {
		return 0, .Unexpected_EOF
	}
	b := r.data[r.pos]
	r.pos += 1
	return b, .None
}

read_bytes :: proc(r: ^Reader, n: int) -> ([]u8, Error) {
	if r.pos < 0 || n < 0 || r.pos > len(r.data) || n > len(r.data) - r.pos {
		return nil, .Unexpected_EOF
	}
	s := r.data[r.pos : r.pos + n]
	r.pos += n
	return s, .None
}

read_uleb32 :: proc(r: ^Reader) -> (u32, Error) {
	result: u32 = 0
	shift: u32 = 0
	for i in 0 ..< 5 {
		b, err := read_byte(r)
		if err != .None { return 0, err }
		if i == 4 && (b & 0xf0) != 0 {
			return 0, .LEB_Overflow
		}
		result |= u32(b & 0x7f) << shift
		if (b & 0x80) == 0 {
			return result, .None
		}
		shift += 7
	}
	return 0, .LEB_Overflow
}

read_uleb64 :: proc(r: ^Reader) -> (u64, Error) {
	result: u64 = 0
	shift: u64 = 0
	for i in 0 ..< 10 {
		b, err := read_byte(r)
		if err != .None { return 0, err }
		if i == 9 && (b & 0xfe) != 0 {
			return 0, .LEB_Overflow
		}
		result |= u64(b & 0x7f) << shift
		if (b & 0x80) == 0 {
			return result, .None
		}
		shift += 7
	}
	return 0, .LEB_Overflow
}

read_sleb32 :: proc(r: ^Reader) -> (i32, Error) {
	result: i64 = 0
	shift: u32 = 0
	for i in 0 ..< 5 {
		b, err := read_byte(r)
		if err != .None { return 0, err }
		result |= i64(b & 0x7f) << shift
		shift += 7
		if (b & 0x80) == 0 {
			if i == 4 {
				// 5th byte: bits 3..6 must all match sign bit (bit 3).
				sign_bits := b & 0x78
				if sign_bits != 0x00 && sign_bits != 0x78 {
					return 0, .LEB_Overflow
				}
			}
			if shift < 64 && (b & 0x40) != 0 {
				result |= ~i64(0) << shift
			}
			return i32(result), .None
		}
	}
	return 0, .LEB_Overflow
}

// Signed 33-bit LEB128 used for WebAssembly blocktype (block/loop/if) and heaptype (ref.null).
// Encodes:
//   -64 (0x40)      => empty block
//   negative (-1..) => valtype (0x7f=-1 i32, 0x7e=-2 i64, 0x7d=-3 f32, 0x7c=-4 f64, 0x7b=-5 v128, 0x70=-16 funcref, 0x6f=-17 externref)
//   >= 0            => type index (0 .. 2^32-1)
read_sleb33 :: proc(r: ^Reader) -> (i64, Error) {
	result: i64 = 0
	shift: u32 = 0
	for i in 0 ..< 5 {
		b, err := read_byte(r)
		if err != .None { return 0, err }
		result |= i64(b & 0x7f) << shift
		shift += 7
		if (b & 0x80) == 0 {
			if i == 4 {
				// 5th byte holds bits 28..32 (5 bits), bits 4..6 must match sign bit (bit 4).
				sign_bits := b & 0x70
				if sign_bits != 0x00 && sign_bits != 0x70 {
					return 0, .LEB_Overflow
				}
			}
			if shift < 64 && (b & 0x40) != 0 {
				result |= ~i64(0) << shift
			}
			return result, .None
		}
	}
	return 0, .LEB_Overflow
}

read_sleb64 :: proc(r: ^Reader) -> (i64, Error) {
	result: u64 = 0
	shift: u32 = 0
	for i in 0 ..< 10 {
		b, err := read_byte(r)
		if err != .None { return 0, err }
		result |= u64(b & 0x7f) << shift
		shift += 7
		if (b & 0x80) == 0 {
			if i == 9 {
				// 10th byte holds bit 63 (sign bit); bits 0..6 must be 0x00 or 0x7f.
				if b != 0x00 && b != 0x7f {
					return 0, .LEB_Overflow
				}
			}
			if shift < 64 && (b & 0x40) != 0 {
				result |= ~u64(0) << shift
			}
			return i64(result), .None
		}
	}
	return 0, .LEB_Overflow
}

read_name :: proc(r: ^Reader) -> (string, Error) {
	n, err := read_uleb32(r)
	if err != .None { return "", err }
	b, err2 := read_bytes(r, int(n))
	if err2 != .None { return "", err2 }
	return string(b), .None
}

// --- Canonical LEB128 writers ---

write_byte :: proc(buf: ^[dynamic]u8, b: u8) {
	append(buf, b)
}

write_bytes :: proc(buf: ^[dynamic]u8, data: []u8) {
	append(buf, ..data)
}

write_uleb32 :: proc(buf: ^[dynamic]u8, val: u32) {
	v := val
	for {
		b := u8(v & 0x7f)
		v >>= 7
		if v != 0 {
			b |= 0x80
		}
		append(buf, b)
		if v == 0 { break }
	}
}

write_uleb64 :: proc(buf: ^[dynamic]u8, val: u64) {
	v := val
	for {
		b := u8(v & 0x7f)
		v >>= 7
		if v != 0 {
			b |= 0x80
		}
		append(buf, b)
		if v == 0 { break }
	}
}

write_sleb32 :: proc(buf: ^[dynamic]u8, val: i32) {
	write_sleb64(buf, i64(val))
}

write_sleb33 :: proc(buf: ^[dynamic]u8, val: i64) {
	write_sleb64(buf, val)
}

write_sleb64 :: proc(buf: ^[dynamic]u8, val: i64) {
	v := val
	for {
		b := u8(v & 0x7f)
		v >>= 7
		done := (v == 0 && (b & 0x40) == 0) || (v == -1 && (b & 0x40) != 0)
		if !done {
			b |= 0x80
		}
		append(buf, b)
		if done { break }
	}
}

write_name :: proc(buf: ^[dynamic]u8, s: string) {
	write_uleb32(buf, u32(len(s)))
	write_bytes(buf, transmute([]u8)s)
}

write_section :: proc(out: ^[dynamic]u8, id: u8, payload: []u8) {
	write_byte(out, id)
	write_uleb32(out, u32(len(payload)))
	write_bytes(out, payload)
}
