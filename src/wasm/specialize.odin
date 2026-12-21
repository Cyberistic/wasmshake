package wasm

// Binary Supercompilation / Partial Evaluation (Futamura Projection #1 directly on raw .wasm).
//
// Specializes exported functions on constant i32/i64/f32/f64 arguments:
//   - Abstract constant propagation through locals, immutable globals, arithmetic/bitwise/
//     comparison/conversion ops, select, br_if, if/else, and br_table.
//   - Sound read-only linear memory .data folding when active .data is provably never written.
//   - Dead branch & dead switch-arm elimination (collapsing constant if/br_if/br_table).
//   - Bounded transitive specialization of internal direct callees.
//   - Optional narrowed signature (drops bound params) or --keep-signature (drop-in ABI).
//   - Followed by post-specialize reachability DCE + --opt + --icf=safe + --trim-data-zeros + --reorder-funcs.

import "core:bytes"
import "core:math"
import "core:math/bits"
import "core:strconv"

Spec_Arg :: struct {
	arg_idx: u32,
	raw_val: string,
}

Spec_Target :: struct {
	export_name: string,
	args:        []Spec_Arg,
}

Specialize_Options :: struct {
	targets:        []Spec_Target,
	keep_signature: bool, // if false (default), removes bound params from exported signature
	run_opt:        bool, // run post-specialize shake + opt + icf=safe + trim-data-zeros + reorder
	closed_tables:  bool, // treat imported/exported tables as closed during post-specialize shake
	strip_custom:   bool,
}

Specialize_Report :: struct {
	orig_bytes:           int,
	out_bytes:            int,
	orig_funcs:           int,
	kept_funcs:           int,
	targets_specialized:  int,
	clones_created:       int,
	constants_folded:     int,
	loads_folded:         int,
	ifs_folded:           int,
	switches_folded:      int,
	dead_arms_eliminated: int,
	ro_memory_enabled:    bool,
}

@(private="file")
Aval_Kind :: enum u8 {
	Unknown = 0,
	I32,
	I64,
	F32,
	F64,
}

@(private="file")
Aval :: struct {
	kind: Aval_Kind,
	i32v: i32,
	i64v: i64,
	f32b: u32,
	f64b: u64,
}

@(private="file")
aval_unknown :: proc() -> Aval { return Aval{} }
@(private="file")
aval_i32 :: proc(v: i32) -> Aval { return Aval{kind = .I32, i32v = v} }
@(private="file")
aval_i64 :: proc(v: i64) -> Aval { return Aval{kind = .I64, i64v = v} }
@(private="file")
aval_f32 :: proc(v: f32) -> Aval { return Aval{kind = .F32, f32b = transmute(u32)v} }
@(private="file")
aval_f64 :: proc(v: f64) -> Aval { return Aval{kind = .F64, f64b = transmute(u64)v} }

@(private="file")
aval_zero_for_valtype :: proc(vt: u8) -> Aval {
	switch vt {
	case 0x7F: return aval_i32(0)
	case 0x7E: return aval_i64(0)
	case 0x7D: return Aval{kind = .F32, f32b = 0}
	case 0x7C: return Aval{kind = .F64, f64b = 0}
	}
	return aval_unknown()
}

@(private="file")
parse_spec_aval :: proc(vt: u8, raw: string) -> (Aval, bool) {
	switch vt {
	case 0x7F: // i32
		if v, ok := strconv.parse_i64(raw); ok {
			return aval_i32(i32(v)), true
		}
		if uv, ok := strconv.parse_u64(raw); ok {
			return aval_i32(i32(u32(uv))), true
		}
		return aval_unknown(), false
	case 0x7E: // i64
		if v, ok := strconv.parse_i64(raw); ok {
			return aval_i64(v), true
		}
		if uv, ok := strconv.parse_u64(raw); ok {
			return aval_i64(i64(uv)), true
		}
		return aval_unknown(), false
	case 0x7D: // f32
		if v, ok := strconv.parse_f64(raw); ok {
			return aval_f32(f32(v)), true
		}
		return aval_unknown(), false
	case 0x7C: // f64
		if v, ok := strconv.parse_f64(raw); ok {
			return aval_f64(v), true
		}
		return aval_unknown(), false
	}
	return aval_unknown(), false
}

@(private="file")
emit_aval_const :: proc(out: ^[dynamic]u8, a: Aval) {
	switch a.kind {
	case .I32:
		write_byte(out, 0x41)
		write_sleb32(out, a.i32v)
	case .I64:
		write_byte(out, 0x42)
		write_sleb64(out, a.i64v)
	case .F32:
		write_byte(out, 0x43)
		b := transmute([4]u8)a.f32b
		write_bytes(out, b[:])
	case .F64:
		write_byte(out, 0x44)
		b := transmute([8]u8)a.f64b
		write_bytes(out, b[:])
	case .Unknown:
	}
}

@(private="file")
eval_const_global_aval :: proc(expr: []u8) -> Aval {
	if v, ok := eval_const_i32_expr(expr); ok {
		return aval_i32(v)
	}
	r := reader_init(expr)
	op, err := read_byte(&r)
	if err != .None { return aval_unknown() }
	switch op {
	case 0x42: // i64.const
		v, e1 := read_sleb64(&r)
		end_b, e2 := read_byte(&r)
		if e1 == .None && e2 == .None && end_b == 0x0B && r.pos == len(expr) {
			return aval_i64(v)
		}
	case 0x43: // f32.const
		bs, e1 := read_bytes(&r, 4)
		end_b, e2 := read_byte(&r)
		if e1 == .None && e2 == .None && end_b == 0x0B && r.pos == len(expr) {
			arr := [4]u8{bs[0], bs[1], bs[2], bs[3]}
			return Aval{kind = .F32, f32b = transmute(u32)arr}
		}
	case 0x44: // f64.const
		bs, e1 := read_bytes(&r, 8)
		end_b, e2 := read_byte(&r)
		if e1 == .None && e2 == .None && end_b == 0x0B && r.pos == len(expr) {
			arr := [8]u8{bs[0], bs[1], bs[2], bs[3], bs[4], bs[5], bs[6], bs[7]}
			return Aval{kind = .F64, f64b = transmute(u64)arr}
		}
	}
	return aval_unknown()
}

@(private="file")
Ro_Seg :: struct {
	start: u64,
	bytes: []u8,
}

@(private="file")
Ro_Memory :: struct {
	enabled: bool,
	segs:    [dynamic]Ro_Seg,
}

@(private="file")
analyze_ro_memory :: proc(m: ^Module) -> Ro_Memory {
	ro: Ro_Memory
	if m.n_memory_imports > 0 || !m.has_memory {
		return ro
	}
	// Conservative soundness check: verify NO instruction in the module writes to linear memory.
	for body in m.codes {
		off, err := skip_locals(body)
		if err != .None { return ro }
		r := reader_init(body[off:])
		for reader_remaining(&r) > 0 {
			istart := r.pos
			op, serr := step_instruction(&r)
			if serr != .None { return ro }
			switch op {
			case 0x36 ..= 0x3E: // scalar stores
				return ro
			case 0x40: // memory.grow (could alias or signal dynamic heap)
				return ro
			case 0xFC:
				sr := reader_init(body[off + istart + 1 : off + r.pos])
				if sub, e := read_uleb32(&sr); e == .None {
					if sub == 8 || sub == 10 || sub == 11 { // memory.init/copy/fill
						return ro
					}
				}
			case 0xFD:
				sr := reader_init(body[off + istart + 1 : off + r.pos])
				if sub, e := read_uleb32(&sr); e == .None {
					if sub == 0x0B || (sub >= 0x58 && sub <= 0x5B) { // v128.store*
						return ro
					}
				}
			case 0xFE:
				sr := reader_init(body[off + istart + 1 : off + r.pos])
				if sub, e := read_uleb32(&sr); e == .None {
					if sub >= 0x17 && sub <= 0x4E { // atomic store / rmw / cmpxchg
						return ro
					}
				}
			}
		}
	}

	for d in m.datas {
		if d.flags == 0 || (d.flags == 2 && d.mem_idx == 0) {
			if off, ok := eval_const_i32_expr(d.offset_expr); ok && off >= 0 {
				append(&ro.segs, Ro_Seg{start = u64(u32(off)), bytes = d.bytes})
			} else {
				delete(ro.segs)
				ro.segs = nil
				return ro
			}
		}
	}
	ro.enabled = len(ro.segs) > 0
	return ro
}

@(private="file")
ro_mem_read :: proc(ro: ^Ro_Memory, addr: u64, width: int) -> ([8]u8, bool) {
	out: [8]u8
	if !ro.enabled || width <= 0 || width > 8 { return out, false }
	// Read byte-by-byte from the LAST active segment covering each byte (matches Wasm init semantics).
	for k in 0 ..< width {
		a := addr + u64(k)
		found := false
		for i := len(ro.segs) - 1; i >= 0; i -= 1 {
			s := ro.segs[i]
			if a >= s.start && a < s.start + u64(len(s.bytes)) {
				out[k] = s.bytes[int(a - s.start)]
				found = true
				break
			}
		}
		if !found { return out, false }
	}
	return out, true
}

@(private="file")
fold_ro_load :: proc(ro: ^Ro_Memory, op: u8, ma: Memarg, base: i32) -> (Aval, bool) {
	if !ro.enabled || ma.mem_idx != 0 { return aval_unknown(), false }
	addr := u64(u32(base)) + ma.offset
	if addr > 0xFFFFFFFF { return aval_unknown(), false }
	switch op {
	case 0x28: // i32.load
		bs, ok := ro_mem_read(ro, addr, 4)
		if !ok { return aval_unknown(), false }
		arr := [4]u8{bs[0], bs[1], bs[2], bs[3]}
		return aval_i32(transmute(i32)arr), true
	case 0x29: // i64.load
		bs, ok := ro_mem_read(ro, addr, 8)
		if !ok { return aval_unknown(), false }
		return aval_i64(transmute(i64)bs), true
	case 0x2A: // f32.load
		bs, ok := ro_mem_read(ro, addr, 4)
		if !ok { return aval_unknown(), false }
		arr := [4]u8{bs[0], bs[1], bs[2], bs[3]}
		return Aval{kind = .F32, f32b = transmute(u32)arr}, true
	case 0x2B: // f64.load
		bs, ok := ro_mem_read(ro, addr, 8)
		if !ok { return aval_unknown(), false }
		return Aval{kind = .F64, f64b = transmute(u64)bs}, true
	case 0x2C: // i32.load8_s
		bs, ok := ro_mem_read(ro, addr, 1)
		if !ok { return aval_unknown(), false }
		return aval_i32(i32(i8(bs[0]))), true
	case 0x2D: // i32.load8_u
		bs, ok := ro_mem_read(ro, addr, 1)
		if !ok { return aval_unknown(), false }
		return aval_i32(i32(bs[0])), true
	case 0x2E: // i32.load16_s
		bs, ok := ro_mem_read(ro, addr, 2)
		if !ok { return aval_unknown(), false }
		arr := [2]u8{bs[0], bs[1]}
		return aval_i32(i32(transmute(i16)arr)), true
	case 0x2F: // i32.load16_u
		bs, ok := ro_mem_read(ro, addr, 2)
		if !ok { return aval_unknown(), false }
		arr := [2]u8{bs[0], bs[1]}
		return aval_i32(i32(transmute(u16)arr)), true
	case 0x30: // i64.load8_s
		bs, ok := ro_mem_read(ro, addr, 1)
		if !ok { return aval_unknown(), false }
		return aval_i64(i64(i8(bs[0]))), true
	case 0x31: // i64.load8_u
		bs, ok := ro_mem_read(ro, addr, 1)
		if !ok { return aval_unknown(), false }
		return aval_i64(i64(bs[0])), true
	case 0x32: // i64.load16_s
		bs, ok := ro_mem_read(ro, addr, 2)
		if !ok { return aval_unknown(), false }
		arr := [2]u8{bs[0], bs[1]}
		return aval_i64(i64(transmute(i16)arr)), true
	case 0x33: // i64.load16_u
		bs, ok := ro_mem_read(ro, addr, 2)
		if !ok { return aval_unknown(), false }
		arr := [2]u8{bs[0], bs[1]}
		return aval_i64(i64(transmute(u16)arr)), true
	case 0x34: // i64.load32_s
		bs, ok := ro_mem_read(ro, addr, 4)
		if !ok { return aval_unknown(), false }
		arr := [4]u8{bs[0], bs[1], bs[2], bs[3]}
		return aval_i64(i64(transmute(i32)arr)), true
	case 0x35: // i64.load32_u
		bs, ok := ro_mem_read(ro, addr, 4)
		if !ok { return aval_unknown(), false }
		arr := [4]u8{bs[0], bs[1], bs[2], bs[3]}
		return aval_i64(i64(transmute(u32)arr)), true
	}
	return aval_unknown(), false
}

@(private="file")
fold_unary :: proc(op: u8, a: Aval) -> (Aval, bool) {
	switch op {
	case 0x45: // i32.eqz
		if a.kind == .I32 { return aval_i32(1 if a.i32v == 0 else 0), true }
	case 0x50: // i64.eqz
		if a.kind == .I64 { return aval_i32(1 if a.i64v == 0 else 0), true }
	case 0x67: // i32.clz
		if a.kind == .I32 { return aval_i32(i32(bits.count_leading_zeros(u32(a.i32v)))), true }
	case 0x68: // i32.ctz
		if a.kind == .I32 { return aval_i32(i32(bits.count_trailing_zeros(u32(a.i32v)))), true }
	case 0x69: // i32.popcnt
		if a.kind == .I32 { return aval_i32(i32(bits.count_ones(u32(a.i32v)))), true }
	case 0x79: // i64.clz
		if a.kind == .I64 { return aval_i64(i64(bits.count_leading_zeros(u64(a.i64v)))), true }
	case 0x7A: // i64.ctz
		if a.kind == .I64 { return aval_i64(i64(bits.count_trailing_zeros(u64(a.i64v)))), true }
	case 0x7B: // i64.popcnt
		if a.kind == .I64 { return aval_i64(i64(bits.count_ones(u64(a.i64v)))), true }
	case 0x8B: // f32.abs
		if a.kind == .F32 { return Aval{kind = .F32, f32b = a.f32b & 0x7FFFFFFF}, true }
	case 0x8C: // f32.neg
		if a.kind == .F32 { return Aval{kind = .F32, f32b = a.f32b ~ 0x80000000}, true }
	case 0x99: // f64.abs
		if a.kind == .F64 { return Aval{kind = .F64, f64b = a.f64b & 0x7FFFFFFFFFFFFFFF}, true }
	case 0x9A: // f64.neg
		if a.kind == .F64 { return Aval{kind = .F64, f64b = a.f64b ~ 0x8000000000000000}, true }
	case 0xA7: // i32.wrap_i64
		if a.kind == .I64 { return aval_i32(i32(u32(u64(a.i64v)))), true }
	case 0xAC: // i64.extend_i32_s
		if a.kind == .I32 { return aval_i64(i64(a.i32v)), true }
	case 0xAD: // i64.extend_i32_u
		if a.kind == .I32 { return aval_i64(i64(u64(u32(a.i32v)))), true }
	case 0xB2: // f32.convert_i32_s
		if a.kind == .I32 { return aval_f32(f32(a.i32v)), true }
	case 0xB3: // f32.convert_i32_u
		if a.kind == .I32 { return aval_f32(f32(u32(a.i32v))), true }
	case 0xB4: // f32.convert_i64_s
		if a.kind == .I64 { return aval_f32(f32(a.i64v)), true }
	case 0xB5: // f32.convert_i64_u
		if a.kind == .I64 { return aval_f32(f32(u64(a.i64v))), true }
	case 0xB6: // f32.demote_f64
		if a.kind == .F64 {
			v := transmute(f64)a.f64b
			if !math.is_nan(v) { return aval_f32(f32(v)), true }
		}
	case 0xB7: // f64.convert_i32_s
		if a.kind == .I32 { return aval_f64(f64(a.i32v)), true }
	case 0xB8: // f64.convert_i32_u
		if a.kind == .I32 { return aval_f64(f64(u32(a.i32v))), true }
	case 0xB9: // f64.convert_i64_s
		if a.kind == .I64 { return aval_f64(f64(a.i64v)), true }
	case 0xBA: // f64.convert_i64_u
		if a.kind == .I64 { return aval_f64(f64(u64(a.i64v))), true }
	case 0xBB: // f64.promote_f32
		if a.kind == .F32 {
			v := transmute(f32)a.f32b
			if !math.is_nan(v) { return aval_f64(f64(v)), true }
		}
	case 0xBC: // i32.reinterpret_f32
		if a.kind == .F32 { return aval_i32(i32(a.f32b)), true }
	case 0xBD: // i64.reinterpret_f64
		if a.kind == .F64 { return aval_i64(i64(a.f64b)), true }
	case 0xBE: // f32.reinterpret_i32
		if a.kind == .I32 { return Aval{kind = .F32, f32b = u32(a.i32v)}, true }
	case 0xBF: // f64.reinterpret_i64
		if a.kind == .I64 { return Aval{kind = .F64, f64b = u64(a.i64v)}, true }
	case 0xC0: // i32.extend8_s
		if a.kind == .I32 { return aval_i32(i32(i8(a.i32v))), true }
	case 0xC1: // i32.extend16_s
		if a.kind == .I32 { return aval_i32(i32(i16(a.i32v))), true }
	case 0xC2: // i64.extend8_s
		if a.kind == .I64 { return aval_i64(i64(i8(a.i64v))), true }
	case 0xC3: // i64.extend16_s
		if a.kind == .I64 { return aval_i64(i64(i16(a.i64v))), true }
	case 0xC4: // i64.extend32_s
		if a.kind == .I64 { return aval_i64(i64(i32(a.i64v))), true }
	}
	return aval_unknown(), false
}

@(private="file")
fold_binary :: proc(op: u8, a: Aval, b: Aval) -> (Aval, bool) {
	if a.kind != b.kind || a.kind == .Unknown { return aval_unknown(), false }
	switch a.kind {
	case .I32:
		x, y := a.i32v, b.i32v
		ux, uy := u32(x), u32(y)
		switch op {
		case 0x46: return aval_i32(1 if x == y else 0), true
		case 0x47: return aval_i32(1 if x != y else 0), true
		case 0x48: return aval_i32(1 if x < y else 0), true
		case 0x49: return aval_i32(1 if ux < uy else 0), true
		case 0x4A: return aval_i32(1 if x > y else 0), true
		case 0x4B: return aval_i32(1 if ux > uy else 0), true
		case 0x4C: return aval_i32(1 if x <= y else 0), true
		case 0x4D: return aval_i32(1 if ux <= uy else 0), true
		case 0x4E: return aval_i32(1 if x >= y else 0), true
		case 0x4F: return aval_i32(1 if ux >= uy else 0), true
		case 0x6A: return aval_i32(i32(ux + uy)), true
		case 0x6B: return aval_i32(i32(ux - uy)), true
		case 0x6C: return aval_i32(i32(ux * uy)), true
		case 0x6D: // div_s
			if y == 0 || (x == min(i32) && y == -1) { return aval_unknown(), false }
			return aval_i32(x / y), true
		case 0x6E: // div_u
			if uy == 0 { return aval_unknown(), false }
			return aval_i32(i32(ux / uy)), true
		case 0x6F: // rem_s
			if y == 0 || (x == min(i32) && y == -1) { return aval_unknown(), false }
			return aval_i32(x % y), true
		case 0x70: // rem_u
			if uy == 0 { return aval_unknown(), false }
			return aval_i32(i32(ux % uy)), true
		case 0x71: return aval_i32(i32(ux & uy)), true
		case 0x72: return aval_i32(i32(ux | uy)), true
		case 0x73: return aval_i32(i32(ux ~ uy)), true
		case 0x74: return aval_i32(i32(ux << (uy & 31))), true
		case 0x75: return aval_i32(x >> (uy & 31)), true
		case 0x76: return aval_i32(i32(ux >> (uy & 31))), true
		case 0x77: return aval_i32(i32(bits.rotate_left32(ux, int(uy & 31)))), true
		case 0x78: return aval_i32(i32(bits.rotate_left32(ux, int((32 - (uy & 31)) & 31)))), true
		}
	case .I64:
		x, y := a.i64v, b.i64v
		ux, uy := u64(x), u64(y)
		switch op {
		case 0x51: return aval_i32(1 if x == y else 0), true
		case 0x52: return aval_i32(1 if x != y else 0), true
		case 0x53: return aval_i32(1 if x < y else 0), true
		case 0x54: return aval_i32(1 if ux < uy else 0), true
		case 0x55: return aval_i32(1 if x > y else 0), true
		case 0x56: return aval_i32(1 if ux > uy else 0), true
		case 0x57: return aval_i32(1 if x <= y else 0), true
		case 0x58: return aval_i32(1 if ux <= uy else 0), true
		case 0x59: return aval_i32(1 if x >= y else 0), true
		case 0x5A: return aval_i32(1 if ux >= uy else 0), true
		case 0x7C: return aval_i64(i64(ux + uy)), true
		case 0x7D: return aval_i64(i64(ux - uy)), true
		case 0x7E: return aval_i64(i64(ux * uy)), true
		case 0x7F:
			if y == 0 || (x == min(i64) && y == -1) { return aval_unknown(), false }
			return aval_i64(x / y), true
		case 0x80:
			if uy == 0 { return aval_unknown(), false }
			return aval_i64(i64(ux / uy)), true
		case 0x81:
			if y == 0 || (x == min(i64) && y == -1) { return aval_unknown(), false }
			return aval_i64(x % y), true
		case 0x82:
			if uy == 0 { return aval_unknown(), false }
			return aval_i64(i64(ux % uy)), true
		case 0x83: return aval_i64(i64(ux & uy)), true
		case 0x84: return aval_i64(i64(ux | uy)), true
		case 0x85: return aval_i64(i64(ux ~ uy)), true
		case 0x86: return aval_i64(i64(ux << (uy & 63))), true
		case 0x87: return aval_i64(x >> (uy & 63)), true
		case 0x88: return aval_i64(i64(ux >> (uy & 63))), true
		case 0x89: return aval_i64(i64(bits.rotate_left64(ux, int(uy & 63)))), true
		case 0x8A: return aval_i64(i64(bits.rotate_left64(ux, int((64 - (uy & 63)) & 63)))), true
		}
	case .F32:
		x := transmute(f32)a.f32b
		y := transmute(f32)b.f32b
		switch op {
		case 0x5B: return aval_i32(1 if x == y else 0), true
		case 0x5C: return aval_i32(1 if x != y else 0), true
		case 0x5D: return aval_i32(1 if x < y else 0), true
		case 0x5E: return aval_i32(1 if x > y else 0), true
		case 0x5F: return aval_i32(1 if x <= y else 0), true
		case 0x60: return aval_i32(1 if x >= y else 0), true
		case 0x92: r := x + y; if !math.is_nan(r) { return aval_f32(r), true }
		case 0x93: r := x - y; if !math.is_nan(r) { return aval_f32(r), true }
		case 0x94: r := x * y; if !math.is_nan(r) { return aval_f32(r), true }
		case 0x95: r := x / y; if !math.is_nan(r) { return aval_f32(r), true }
		}
	case .F64:
		x := transmute(f64)a.f64b
		y := transmute(f64)b.f64b
		switch op {
		case 0x61: return aval_i32(1 if x == y else 0), true
		case 0x62: return aval_i32(1 if x != y else 0), true
		case 0x63: return aval_i32(1 if x < y else 0), true
		case 0x64: return aval_i32(1 if x > y else 0), true
		case 0x65: return aval_i32(1 if x <= y else 0), true
		case 0x66: return aval_i32(1 if x >= y else 0), true
		case 0xA0: r := x + y; if !math.is_nan(r) { return aval_f64(r), true }
		case 0xA1: r := x - y; if !math.is_nan(r) { return aval_f64(r), true }
		case 0xA2: r := x * y; if !math.is_nan(r) { return aval_f64(r), true }
		case 0xA3: r := x / y; if !math.is_nan(r) { return aval_f64(r), true }
		}
	case .Unknown:
	}
	return aval_unknown(), false
}

@(private="file")
is_unary_op :: proc(op: u8) -> bool {
	switch op {
	case 0x45, 0x50, 0x67..=0x69, 0x79..=0x7B, 0x8B..=0x91, 0x99..=0x9F, 0xA7..=0xC4:
		return true
	}
	return false
}

@(private="file")
is_binary_op :: proc(op: u8) -> bool {
	switch op {
	case 0x46..=0x4F, 0x51..=0x66, 0x6A..=0x78, 0x7C..=0x8A, 0x92..=0x98, 0xA0..=0xA6:
		return true
	}
	return false
}

@(private="file")
Spec_Inst :: struct {
	start: int,
	end:   int,
	op:    u8,
}

@(private="file")
Spec_Frame_Meta :: struct {
	op:       u8,
	start_i:  int,
	else_i:   int,
	end_i:    int,
	written:  [dynamic]u32, // local indices written inside this frame
}

@(private="file")
Spec_VSlot :: struct {
	val:        Aval,
	emit_start: int,
	emit_end:   int,
	can_elide:  bool,
}

@(private="file")
Spec_Ctrl_Frame :: struct {
	meta_idx:      int,
	op:            u8,
	stack_base:    int,
	n_results:     int,
	end_reachable: bool,
	folded_if:     bool, // true if original `if` was collapsed to `block <taken> end`
	saved_locals:  []Aval,
}

@(private="file")
Spec_Env :: struct {
	mod:           ^Module,
	ro_mem:        ^Ro_Memory,
	const_globals: []Aval,
	report:        ^Specialize_Report,
	alloc_bufs:    ^[dynamic][]u8,
	// Interprocedural specialization cache: key "orig_fidx|arg0=...|arg1=..." -> new_fidx
	clone_cache:   map[string]u32,
	active_stack:  map[u32]bool, // recursion cycle guard
	max_clones:    int,
	depth:         int,
}

@(private="file")
decode_blocktype_arity :: proc(m: ^Module, bt: i64) -> (n_params: int, n_results: int) {
	if bt == -64 { return 0, 0 }
	if bt < 0 { return 0, 1 }
	ti := int(bt)
	if ti >= 0 && ti < len(m.types) {
		ft := m.types[ti]
		r := reader_init(ft.raw[1:])
		np, e1 := read_uleb32(&r)
		if e1 != .None { return 0, 0 }
		for _ in 0 ..< np { _ = skip_valtype(&r) }
		nr, e2 := read_uleb32(&r)
		if e2 != .None { return int(np), 0 }
		return int(np), int(nr)
	}
	return 0, 0
}

@(private="file")
func_type_arity :: proc(ft: Func_Type) -> (n_params: int, n_results: int) {
	if len(ft.raw) < 3 || ft.raw[0] != 0x60 { return 0, 0 }
	r := reader_init(ft.raw[1:])
	np, e1 := read_uleb32(&r)
	if e1 != .None { return 0, 0 }
	for _ in 0 ..< np { _ = skip_valtype(&r) }
	nr, e2 := read_uleb32(&r)
	if e2 != .None { return int(np), 0 }
	return int(np), int(nr)
}

@(private="file")
decode_func_local_types :: proc(m: ^Module, def_idx: int, allocator := context.allocator) -> (params: [dynamic]u8, locals: [dynamic]u8, expr_off: int, err: Error) {
	ft := m.types[m.func_types[def_idx]]
	body := m.codes[def_idx]

	pr := reader_init(ft.params)
	params = make([dynamic]u8, 0, len(ft.params), allocator)
	for reader_remaining(&pr) > 0 {
		b, e := read_byte(&pr)
		if e != .None { delete(params); return nil, nil, 0, e }
		if b == 0x63 || b == 0x64 {
			_, he := read_sleb33(&pr)
			if he != .None { delete(params); return nil, nil, 0, he }
		}
		append(&params, b)
	}

	r := reader_init(body)
	n_groups, ge := read_uleb32(&r)
	if ge != .None { delete(params); return nil, nil, 0, ge }
	locals = make([dynamic]u8, 0, 16, allocator)
	for _ in 0 ..< n_groups {
		cnt, ce := read_uleb32(&r)
		if ce != .None { delete(params); delete(locals); return nil, nil, 0, ce }
		b, be := read_byte(&r)
		if be != .None { delete(params); delete(locals); return nil, nil, 0, be }
		if b == 0x63 || b == 0x64 {
			_, he := read_sleb33(&r)
			if he != .None { delete(params); delete(locals); return nil, nil, 0, he }
		}
		for _ in 0 ..< cnt {
			append(&locals, b)
		}
	}
	return params, locals, r.pos, .None
}

@(private="file")
build_clone_key :: proc(orig_fidx: u32, bound: []Aval) -> string {
	b := make([dynamic]u8, 0, 64)
	spec_append_u64(&b, u64(orig_fidx))
	for a, i in bound {
		if a.kind == .Unknown { continue }
		append(&b, '|')
		spec_append_u64(&b, u64(i))
		append(&b, ':')
		append(&b, u8('0') + u8(a.kind))
		append(&b, '=')
		switch a.kind {
		case .I32: spec_append_u64(&b, u64(u32(a.i32v)))
		case .I64: spec_append_u64(&b, u64(a.i64v))
		case .F32: spec_append_u64(&b, u64(a.f32b))
		case .F64: spec_append_u64(&b, a.f64b)
		case .Unknown:
		}
	}
	return string(b[:])
}

@(private="file")
spec_append_u64 :: proc(b: ^[dynamic]u8, v: u64) {
	if v == 0 { append(b, '0'); return }
	n := v
	tmp: [24]u8
	k := 0
	for n > 0 {
		tmp[k] = u8('0' + (n % 10))
		n /= 10
		k += 1
	}
	for j := k - 1; j >= 0; j -= 1 { append(b, tmp[j]) }
}

// Check if `def_idx` reads any of the bound param indices (otherwise cloning is pointless).
@(private="file")
func_uses_any_bound_param :: proc(expr: []u8, bound: []Aval) -> bool {
	r := reader_init(expr)
	for reader_remaining(&r) > 0 {
		s := r.pos
		op, err := step_instruction(&r)
		if err != .None { return false }
		if op == 0x20 { // local.get
			sr := reader_init(expr[s + 1 : r.pos])
			if li, e := read_uleb32(&sr); e == .None {
				if int(li) < len(bound) && bound[li].kind != .Unknown {
					return true
				}
			}
		}
	}
	return false
}

// Partially evaluate `def_idx` given initial `bound_params` (length == n_params, .Unknown for unbound).
// Returns the new expression bytes (instructions only, ending with matching `0x0B`), leaving locals prefix intact.
@(private="file")
specialize_expr :: proc(
	env: ^Spec_Env,
	def_idx: int,
	param_types: []u8,
	local_types: []u8,
	expr: []u8,
	bound_params: []Aval,
	local_remap: []u32, // optional: old_local -> new_local (empty = identity)
	allocator := context.allocator,
) -> ([]u8, Error) {
	n_params := len(param_types)
	n_total_locals := n_params + len(local_types)

	// 1. Parse instruction spans.
	insts := make([dynamic]Spec_Inst, 0, max(len(expr) / 3, 16))
	defer delete(insts)
	{
		r := reader_init(expr)
		for reader_remaining(&r) > 0 {
			s := r.pos
			op, err := step_instruction(&r)
			if err != .None { return nil, err }
			append(&insts, Spec_Inst{start = s, end = r.pos, op = op})
		}
	}

	// 2. Build frame structure & per-frame written-local sets.
	metas := make([dynamic]Spec_Frame_Meta, 0, 16)
	defer {
		for &fm in metas { delete(fm.written) }
		delete(metas)
	}
	meta_by_start := make([]int, len(insts))
	defer delete(meta_by_start)
	for i in 0 ..< len(meta_by_start) { meta_by_start[i] = -1 }

	append(&metas, Spec_Frame_Meta{op = 0x00, start_i = -1, else_i = -1, end_i = len(insts) - 1})
	mstack := make([dynamic]int, 0, 16)
	defer delete(mstack)
	append(&mstack, 0)

	has_legacy_eh := false
	for sp, i in insts {
		switch sp.op {
		case 0x02, 0x03, 0x04, 0x06, 0x1F:
			if sp.op == 0x06 { has_legacy_eh = true }
			mi := len(metas)
			append(&metas, Spec_Frame_Meta{op = sp.op, start_i = i, else_i = -1, end_i = -1})
			meta_by_start[i] = mi
			append(&mstack, mi)
		case 0x05:
			if len(mstack) > 0 {
				metas[mstack[len(mstack) - 1]].else_i = i
			}
		case 0x07, 0x18, 0x19:
			has_legacy_eh = true
			if sp.op == 0x18 && len(mstack) > 0 {
				top := pop(&mstack)
				metas[top].end_i = i
			}
		case 0x0B:
			if len(mstack) > 0 {
				top := pop(&mstack)
				metas[top].end_i = i
			}
		case 0x21, 0x22: // local.set, local.tee
			sr := reader_init(expr[sp.start + 1 : sp.end])
			if lidx, e := read_uleb32(&sr); e == .None {
				for fi in mstack {
					append(&metas[fi].written, lidx)
				}
			}
		}
	}

	// 3. Initialize abstract locals state.
	locals_val := make([]Aval, n_total_locals)
	defer delete(locals_val)
	for i in 0 ..< n_params {
		if i < len(bound_params) {
			locals_val[i] = bound_params[i]
		}
	}
	for i in 0 ..< len(local_types) {
		locals_val[n_params + i] = aval_zero_for_valtype(local_types[i])
	}

	out := make([dynamic]u8, 0, len(expr), allocator)

	// Emit explicit init for any bound param that IS written later in the function body,
	// OR if --keep-signature / narrowed local needs initial value when local is reassigned inside a loop.
	bound_written := make([]bool, n_params)
	defer delete(bound_written)
	for li in metas[0].written {
		if int(li) < n_params {
			bound_written[li] = true
		}
	}
	for i in 0 ..< n_params {
		if i < len(bound_params) && bound_params[i].kind != .Unknown && bound_written[i] {
			emit_aval_const(&out, bound_params[i])
			write_byte(&out, 0x21) // local.set
			dst := local_remap[i] if len(local_remap) > 0 else u32(i)
			write_uleb32(&out, dst)
		}
	}

	vstack := make([dynamic]Spec_VSlot, 0, 32)
	defer delete(vstack)

	_, fn_n_res := func_type_arity(env.mod.types[env.mod.func_types[def_idx]])
	frames := make([dynamic]Spec_Ctrl_Frame, 0, 16)
	defer {
		for &fr in frames { delete(fr.saved_locals) }
		delete(frames)
	}
	append(&frames, Spec_Ctrl_Frame{meta_idx = 0, op = 0x00, stack_base = 0, n_results = fn_n_res})

	pop_slot :: proc(vstack: ^[dynamic]Spec_VSlot, base: int) -> Spec_VSlot {
		if len(vstack^) > base {
			return pop(vstack)
		}
		return Spec_VSlot{}
	}
	push_unk :: proc(vstack: ^[dynamic]Spec_VSlot) {
		append(vstack, Spec_VSlot{})
	}
	mark_branch_target :: proc(frames: ^[dynamic]Spec_Ctrl_Frame, rel_depth: u32) {
		idx := len(frames^) - 1 - int(rel_depth)
		if idx >= 0 && idx < len(frames^) {
			if frames[idx].op != 0x03 { // branching to loop jumps to header, not end
				frames[idx].end_reachable = true
			}
		}
	}

	curr_reachable := true
	skip_depth := 0

	i := 0
	for i < len(insts) {
		sp := insts[i]

		// --- Dead-code skipping mode ---
		if !curr_reachable {
			if skip_depth > 0 {
				switch sp.op {
				case 0x02, 0x03, 0x04, 0x06, 0x1F:
					skip_depth += 1
				case 0x0B, 0x18:
					skip_depth -= 1
				}
				i += 1
				continue
			}

			// skip_depth == 0: check if this token closes or resumes our current control frame.
			switch sp.op {
			case 0x02, 0x03, 0x04, 0x06, 0x1F:
				skip_depth = 1
				i += 1
				continue
			case 0x05: // else of enclosing `if`!
				if len(frames) > 1 {
					top := &frames[len(frames) - 1]
					if top.folded_if {
						// Folded `if` whose taken THEN arm ended unreachable: close the emitted `block`
						// and skip the dead ELSE arm straight to `end_i + 1`!
						fm := metas[top.meta_idx]
						write_byte(&out, 0x0B)
						closed := pop(&frames)
						delete(closed.saved_locals)
						resize(&vstack, closed.stack_base)
						for _ in 0 ..< closed.n_results { push_unk(&vstack) }
						if closed.end_reachable {
							curr_reachable = true
						} else {
							write_byte(&out, 0x00)
							env.report.dead_arms_eliminated += 1
							curr_reachable = false
						}
						i = fm.end_i + 1
						continue
					} else {
						write_byte(&out, 0x05)
						resize(&vstack, top.stack_base)
						if len(top.saved_locals) == len(locals_val) {
							copy(locals_val, top.saved_locals)
						} else {
							for k in 0 ..< len(locals_val) { locals_val[k] = aval_unknown() }
						}
						curr_reachable = true
					}
				}
				i += 1
				continue
			case 0x07, 0x19: // catch / catch_all (legacy EH): becomes live again!
				write_bytes(&out, expr[sp.start:sp.end])
				if len(frames) > 0 {
					resize(&vstack, frames[len(frames) - 1].stack_base)
				}
				for k in 0 ..< len(locals_val) { locals_val[k] = aval_unknown() }
				curr_reachable = true
				i += 1
				continue
			case 0x0B: // end of current frame
				write_byte(&out, 0x0B)
				if len(frames) <= 1 {
					// End of function!
					return out[:], .None
				}
				closed := pop(&frames)
				defer delete(closed.saved_locals)
				resize(&vstack, closed.stack_base)
				for _ in 0 ..< closed.n_results { push_unk(&vstack) }
				// Invalidate any locals written inside the closed block
				if !closed.folded_if && closed.meta_idx >= 0 && closed.meta_idx < len(metas) {
					for li in metas[closed.meta_idx].written {
						if int(li) < len(locals_val) { locals_val[li] = aval_unknown() }
					}
				}
				if closed.end_reachable {
					curr_reachable = true
				} else {
					// Still dead in enclosing block! Emit 1-byte `unreachable` so Wasm validator
					// treats remaining instructions of enclosing block as stack-polymorphic!
					write_byte(&out, 0x00)
					env.report.dead_arms_eliminated += 1
					curr_reachable = false
				}
				i += 1
				continue
			case:
				// Skip dead instruction!
				i += 1
				continue
			}
		}

		// --- Live instruction processing ---
		sbase := frames[len(frames) - 1].stack_base
		raw := expr[sp.start:sp.end]

		switch sp.op {
		case 0x00: // unreachable
			write_byte(&out, 0x00)
			if !has_legacy_eh { curr_reachable = false }

		case 0x01: // nop
			// drop nop immediately

		case 0x02, 0x03, 0x06, 0x1F: // block, loop, try, try_table
			mi := meta_by_start[i]
			sr := reader_init(raw[1:])
			bt, _ := read_sleb33(&sr)
			np, nr := decode_blocktype_arity(env.mod, bt)
			if sp.op == 0x1F {
				// Mark try_table catch labels as reachable targets
				nc, _ := read_uleb32(&sr)
				for _ in 0 ..< nc {
					kind, _ := read_byte(&sr)
					if kind == 0x00 || kind == 0x01 {
						_, _ = read_uleb32(&sr)
						lbl, _ := read_uleb32(&sr)
						mark_branch_target(&frames, lbl)
					} else {
						lbl, _ := read_uleb32(&sr)
						mark_branch_target(&frames, lbl)
					}
				}
			}
			for _ in 0 ..< np { _ = pop_slot(&vstack, sbase) }
			if sp.op == 0x03 && mi >= 0 && mi < len(metas) {
				// Entering loop: invalidate any local written inside the loop!
				for li in metas[mi].written {
					if int(li) < len(locals_val) { locals_val[li] = aval_unknown() }
				}
			}
			write_bytes(&out, raw)
			new_base := len(vstack)
			for _ in 0 ..< np { push_unk(&vstack) }
			append(&frames, Spec_Ctrl_Frame{
				meta_idx   = mi,
				op         = sp.op,
				stack_base = new_base,
				n_results  = nr,
			})

		case 0x04: // if <bt>
			mi := meta_by_start[i]
			sr := reader_init(raw[1:])
			bt, _ := read_sleb33(&sr)
			np, nr := decode_blocktype_arity(env.mod, bt)
			cond := pop_slot(&vstack, sbase)
			for _ in 0 ..< np { _ = pop_slot(&vstack, sbase) }

			if cond.val.kind == .I32 && mi >= 0 && mi < len(metas) && metas[mi].end_i > i {
				// CONSTANT CONDITION IF! Collapse directly to taken arm!
				if cond.can_elide && cond.emit_end == len(out) {
					resize(&out, cond.emit_start)
				} else {
					write_byte(&out, 0x1A) // drop cond
				}
				env.report.ifs_folded += 1
				env.report.dead_arms_eliminated += 1
				fm := metas[mi]
				taken_then := (cond.val.i32v != 0)
				if taken_then {
					// Emit `block <bt>` instead of `if <bt>` — preserves exact label depth & blocktype!
					write_byte(&out, 0x02)
					write_bytes(&out, raw[1:])
					new_base := len(vstack)
					for _ in 0 ..< np { push_unk(&vstack) }
					append(&frames, Spec_Ctrl_Frame{
						meta_idx   = mi,
						op         = 0x02,
						stack_base = new_base,
						n_results  = nr,
						folded_if  = true,
					})
					i += 1
					continue
				} else {
					if fm.else_i >= 0 {
						// Emit `block <bt>` and jump directly into the `else` arm!
						write_byte(&out, 0x02)
						write_bytes(&out, raw[1:])
						new_base := len(vstack)
						for _ in 0 ..< np { push_unk(&vstack) }
						append(&frames, Spec_Ctrl_Frame{
							meta_idx   = mi,
							op         = 0x02,
							stack_base = new_base,
							n_results  = nr,
							folded_if  = true,
						})
						i = fm.else_i + 1
						continue
					} else {
						// Void `if` with no `else` and condition == 0 -> delete entire `if ... end`!
						i = fm.end_i + 1
						continue
					}
				}
			}

			// Non-constant `if`: emit normally and snapshot locals for `else`.
			// If there is no `else` arm, `cond == 0` always falls through to `end`!
			no_else := mi < 0 || mi >= len(metas) || metas[mi].else_i < 0
			write_bytes(&out, raw)
			saved := make([]Aval, len(locals_val))
			copy(saved, locals_val)
			new_base := len(vstack)
			for _ in 0 ..< np { push_unk(&vstack) }
			append(&frames, Spec_Ctrl_Frame{
				meta_idx      = mi,
				op            = 0x04,
				stack_base    = new_base,
				n_results     = nr,
				end_reachable = no_else,
				saved_locals  = saved,
			})

		case 0x05: // else
			top := &frames[len(frames) - 1]
			if top.folded_if {
				// We just finished executing the taken THEN arm of a folded `if`!
				// Skip the entire dead ELSE arm straight to `end`!
				fm := metas[top.meta_idx]
				top.end_reachable = true // normal fallthrough reached end of taken arm!
				write_byte(&out, 0x0B)
				closed := pop(&frames)
				delete(closed.saved_locals)
				resize(&vstack, closed.stack_base)
				for _ in 0 ..< closed.n_results { push_unk(&vstack) }
				i = fm.end_i + 1
				continue
			}
			// Normal `if`: then arm fell through to `else`, so `end` is reachable from `then`.
			top.end_reachable = true
			write_byte(&out, 0x05)
			resize(&vstack, top.stack_base)
			if len(top.saved_locals) == len(locals_val) {
				copy(locals_val, top.saved_locals)
			} else {
				for k in 0 ..< len(locals_val) { locals_val[k] = aval_unknown() }
			}

		case 0x0B: // end
			write_byte(&out, 0x0B)
			if len(frames) <= 1 {
				return out[:], .None
			}
			closed := pop(&frames)
			defer delete(closed.saved_locals)
			resize(&vstack, closed.stack_base)
			for _ in 0 ..< closed.n_results { push_unk(&vstack) }
			if !closed.folded_if && closed.meta_idx >= 0 && closed.meta_idx < len(metas) {
				for li in metas[closed.meta_idx].written {
					if int(li) < len(locals_val) { locals_val[li] = aval_unknown() }
				}
			}

		case 0x0C: // br <depth>
			sr := reader_init(raw[1:])
			d, _ := read_uleb32(&sr)
			mark_branch_target(&frames, d)
			write_bytes(&out, raw)
			if !has_legacy_eh { curr_reachable = false }

		case 0x0D: // br_if <depth>
			sr := reader_init(raw[1:])
			d, _ := read_uleb32(&sr)
			cond := pop_slot(&vstack, sbase)
			if cond.val.kind == .I32 {
				if cond.can_elide && cond.emit_end == len(out) {
					resize(&out, cond.emit_start)
				} else {
					write_byte(&out, 0x1A)
				}
				env.report.ifs_folded += 1
				if cond.val.i32v == 0 {
					// Never branches! Delete br_if completely.
				} else {
					// Always branches! Replace with unconditional `br d` + dead-tail skip!
					mark_branch_target(&frames, d)
					write_byte(&out, 0x0C)
					write_uleb32(&out, d)
					if !has_legacy_eh { curr_reachable = false }
				}
				i += 1
				continue
			}
			mark_branch_target(&frames, d)
			write_bytes(&out, raw)

		case 0x0E: // br_table
			idx_slot := pop_slot(&vstack, sbase)
			sr := reader_init(raw[1:])
			cnt, _ := read_uleb32(&sr)
			targets := make([]u32, int(cnt))
			defer delete(targets)
			for k in 0 ..< int(cnt) {
				targets[k], _ = read_uleb32(&sr)
			}
			def_lbl, _ := read_uleb32(&sr)

			if idx_slot.val.kind == .I32 {
				// CONSTANT SWITCH INDEX! Collapse br_table directly to single `br target`!
				if idx_slot.can_elide && idx_slot.emit_end == len(out) {
					resize(&out, idx_slot.emit_start)
				} else {
					write_byte(&out, 0x1A)
				}
				u := u32(idx_slot.val.i32v)
				chosen := targets[u] if u < cnt else def_lbl
				mark_branch_target(&frames, chosen)
				write_byte(&out, 0x0C)
				write_uleb32(&out, chosen)
				env.report.switches_folded += 1
				if !has_legacy_eh { curr_reachable = false }
				i += 1
				continue
			}

			for t in targets { mark_branch_target(&frames, t) }
			mark_branch_target(&frames, def_lbl)
			write_bytes(&out, raw)
			if !has_legacy_eh { curr_reachable = false }

		case 0x0F: // return
			write_byte(&out, 0x0F)
			if !has_legacy_eh { curr_reachable = false }

		case 0x10, 0x12: // call, return_call
			sr := reader_init(raw[1:])
			callee, _ := read_uleb32(&sr)
			c_ti, c_ok := func_type_index(env.mod, callee)
			c_np, c_nr := 0, 0
			if c_ok && int(c_ti) < len(env.mod.types) {
				c_np, c_nr = func_type_arity(env.mod.types[c_ti])
			}

			// Collect argument slots from vstack (in parameter order 0..c_np-1).
			args := make([]Aval, c_np)
			defer delete(args)
			has_const_arg := false
			for k := c_np - 1; k >= 0; k -= 1 {
				sl := pop_slot(&vstack, sbase)
				args[k] = sl.val
				if sl.val.kind != .Unknown { has_const_arg = true }
			}

			target_callee := callee
			// Transitive interprocedural specialization of internal direct callees!
			if (has_const_arg || env.ro_mem.enabled) && callee >= env.mod.n_func_imports && env.depth < 6 && env.report.clones_created < env.max_clones {
				if !env.active_stack[callee] {
					callee_def := int(callee - env.mod.n_func_imports)
					if callee_def >= 0 && callee_def < len(env.mod.codes) && len(env.mod.codes[callee_def]) <= 32768 {
						key := build_clone_key(callee, args)
						if cached, exists := env.clone_cache[key]; exists {
							delete(key)
							target_callee = cached
						} else {
							// Check if callee actually reads any of the bound args (or RO memory loads can fold).
							c_off, cerr := skip_locals(env.mod.codes[callee_def])
							if cerr == .None && (env.ro_mem.enabled || func_uses_any_bound_param(env.mod.codes[callee_def][c_off:], args)) {
								if cloned_fidx, cok := create_internal_clone(env, callee, args); cok {
									env.clone_cache[key] = cloned_fidx
									target_callee = cloned_fidx
								} else {
									delete(key)
								}
							} else {
								delete(key)
							}
						}
					}
				}
			}

			write_byte(&out, sp.op)
			write_uleb32(&out, target_callee)
			if sp.op == 0x12 {
				if !has_legacy_eh { curr_reachable = false }
			} else {
				for _ in 0 ..< c_nr { push_unk(&vstack) }
			}

		case 0x11, 0x13: // call_indirect, return_call_indirect
			sr := reader_init(raw[1:])
			tidx, _ := read_uleb32(&sr)
			_ = pop_slot(&vstack, sbase) // table index
			c_np, c_nr := 0, 0
			if int(tidx) < len(env.mod.types) {
				c_np, c_nr = func_type_arity(env.mod.types[tidx])
			}
			for _ in 0 ..< c_np { _ = pop_slot(&vstack, sbase) }
			write_bytes(&out, raw)
			if sp.op == 0x13 {
				if !has_legacy_eh { curr_reachable = false }
			} else {
				for _ in 0 ..< c_nr { push_unk(&vstack) }
			}

		case 0x1A: // drop
			sl := pop_slot(&vstack, sbase)
			if sl.can_elide && sl.emit_end == len(out) {
				resize(&out, sl.emit_start)
			} else {
				write_byte(&out, 0x1A)
			}

		case 0x1B, 0x1C: // select / typed select
			c := pop_slot(&vstack, sbase)
			v2 := pop_slot(&vstack, sbase)
			v1 := pop_slot(&vstack, sbase)
			if c.val.kind == .I32 && v1.can_elide && v2.can_elide && c.can_elide &&
			   v1.emit_end == v2.emit_start && v2.emit_end == c.emit_start && c.emit_end == len(out) {
				chosen := v1.val if c.val.i32v != 0 else v2.val
				if chosen.kind != .Unknown {
					resize(&out, v1.emit_start)
					es := len(out)
					emit_aval_const(&out, chosen)
					append(&vstack, Spec_VSlot{val = chosen, emit_start = es, emit_end = len(out), can_elide = true})
					env.report.constants_folded += 1
					i += 1
					continue
				}
			}
			write_bytes(&out, raw)
			push_unk(&vstack)

		case 0x20: // local.get
			sr := reader_init(raw[1:])
			lidx, _ := read_uleb32(&sr)
			if int(lidx) < len(locals_val) && locals_val[lidx].kind != .Unknown {
				a := locals_val[lidx]
				es := len(out)
				emit_aval_const(&out, a)
				append(&vstack, Spec_VSlot{val = a, emit_start = es, emit_end = len(out), can_elide = true})
				env.report.constants_folded += 1
			} else {
				es := len(out)
				write_byte(&out, 0x20)
				dst := local_remap[lidx] if len(local_remap) > 0 else lidx
				write_uleb32(&out, dst)
				append(&vstack, Spec_VSlot{val = aval_unknown(), emit_start = es, emit_end = len(out), can_elide = true})
			}

		case 0x21: // local.set
			sr := reader_init(raw[1:])
			lidx, _ := read_uleb32(&sr)
			sl := pop_slot(&vstack, sbase)
			if int(lidx) < len(locals_val) {
				locals_val[lidx] = sl.val
			}
			write_byte(&out, 0x21)
			dst := local_remap[lidx] if len(local_remap) > 0 else lidx
			write_uleb32(&out, dst)

		case 0x22: // local.tee
			sr := reader_init(raw[1:])
			lidx, _ := read_uleb32(&sr)
			sl := pop_slot(&vstack, sbase)
			if int(lidx) < len(locals_val) {
				locals_val[lidx] = sl.val
			}
			write_byte(&out, 0x22)
			dst := local_remap[lidx] if len(local_remap) > 0 else lidx
			write_uleb32(&out, dst)
			// Value remains known on stack, but side effect (local write) is NOT elidable!
			append(&vstack, Spec_VSlot{val = sl.val, can_elide = false})

		case 0x23: // global.get
			sr := reader_init(raw[1:])
			gidx, _ := read_uleb32(&sr)
			if int(gidx) < len(env.const_globals) && env.const_globals[gidx].kind != .Unknown {
				a := env.const_globals[gidx]
				es := len(out)
				emit_aval_const(&out, a)
				append(&vstack, Spec_VSlot{val = a, emit_start = es, emit_end = len(out), can_elide = true})
				env.report.constants_folded += 1
			} else {
				es := len(out)
				write_bytes(&out, raw)
				append(&vstack, Spec_VSlot{val = aval_unknown(), emit_start = es, emit_end = len(out), can_elide = true})
			}

		case 0x24: // global.set
			_ = pop_slot(&vstack, sbase)
			write_bytes(&out, raw)

		case 0x28 ..= 0x35: // scalar loads (fold if RO memory & constant address!)
			addr_sl := pop_slot(&vstack, sbase)
			sr := reader_init(raw[1:])
			ma, merr := read_memarg(&sr)
			if merr == .None && addr_sl.val.kind == .I32 && env.ro_mem.enabled {
				if folded, ok := fold_ro_load(env.ro_mem, sp.op, ma, addr_sl.val.i32v); ok {
					if addr_sl.can_elide && addr_sl.emit_end == len(out) {
						resize(&out, addr_sl.emit_start)
					} else {
						write_byte(&out, 0x1A)
					}
					es := len(out)
					emit_aval_const(&out, folded)
					append(&vstack, Spec_VSlot{val = folded, emit_start = es, emit_end = len(out), can_elide = true})
					env.report.loads_folded += 1
					i += 1
					continue
				}
			}
			write_bytes(&out, raw)
			push_unk(&vstack)

		case 0x36 ..= 0x3E: // scalar stores
			_ = pop_slot(&vstack, sbase) // val
			_ = pop_slot(&vstack, sbase) // addr
			write_bytes(&out, raw)

		case 0x3F: // memory.size
			write_bytes(&out, raw)
			push_unk(&vstack)

		case 0x40: // memory.grow
			_ = pop_slot(&vstack, sbase)
			write_bytes(&out, raw)
			push_unk(&vstack)

		case 0x41: // i32.const
			sr := reader_init(raw[1:])
			v, _ := read_sleb32(&sr)
			es := len(out)
			write_bytes(&out, raw)
			append(&vstack, Spec_VSlot{val = aval_i32(v), emit_start = es, emit_end = len(out), can_elide = true})

		case 0x42: // i64.const
			sr := reader_init(raw[1:])
			v, _ := read_sleb64(&sr)
			es := len(out)
			write_bytes(&out, raw)
			append(&vstack, Spec_VSlot{val = aval_i64(v), emit_start = es, emit_end = len(out), can_elide = true})

		case 0x43: // f32.const
			es := len(out)
			write_bytes(&out, raw)
			arr := [4]u8{raw[1], raw[2], raw[3], raw[4]}
			append(&vstack, Spec_VSlot{val = Aval{kind = .F32, f32b = transmute(u32)arr}, emit_start = es, emit_end = len(out), can_elide = true})

		case 0x44: // f64.const
			es := len(out)
			write_bytes(&out, raw)
			arr := [8]u8{raw[1], raw[2], raw[3], raw[4], raw[5], raw[6], raw[7], raw[8]}
			append(&vstack, Spec_VSlot{val = Aval{kind = .F64, f64b = transmute(u64)arr}, emit_start = es, emit_end = len(out), can_elide = true})

		case 0xD0, 0xD2: // ref.null, ref.func
			es := len(out)
			write_bytes(&out, raw)
			append(&vstack, Spec_VSlot{val = aval_unknown(), emit_start = es, emit_end = len(out), can_elide = true})

		case 0xD1: // ref.is_null
			_ = pop_slot(&vstack, sbase)
			write_bytes(&out, raw)
			push_unk(&vstack)

		case 0xD5, 0xD6: // br_on_null, br_on_non_null
			sr := reader_init(raw[1:])
			d, _ := read_uleb32(&sr)
			mark_branch_target(&frames, d)
			write_bytes(&out, raw)

		case 0xFC, 0xFD, 0xFE:
			// Conservative stack clear within current frame for bulk/SIMD/atomic ops.
			resize(&vstack, sbase)
			write_bytes(&out, raw)

		case:
			if is_unary_op(sp.op) {
				a := pop_slot(&vstack, sbase)
				if a.val.kind != .Unknown && a.can_elide && a.emit_end == len(out) {
					if folded, ok := fold_unary(sp.op, a.val); ok {
						resize(&out, a.emit_start)
						es := len(out)
						emit_aval_const(&out, folded)
						append(&vstack, Spec_VSlot{val = folded, emit_start = es, emit_end = len(out), can_elide = true})
						env.report.constants_folded += 1
						i += 1
						continue
					}
				}
				write_bytes(&out, raw)
				push_unk(&vstack)
			} else if is_binary_op(sp.op) {
				b := pop_slot(&vstack, sbase)
				a := pop_slot(&vstack, sbase)
				if a.val.kind != .Unknown && b.val.kind != .Unknown &&
				   a.can_elide && b.can_elide && a.emit_end == b.emit_start && b.emit_end == len(out) {
					if folded, ok := fold_binary(sp.op, a.val, b.val); ok {
						resize(&out, a.emit_start)
						es := len(out)
						emit_aval_const(&out, folded)
						append(&vstack, Spec_VSlot{val = folded, emit_start = es, emit_end = len(out), can_elide = true})
						env.report.constants_folded += 1
						i += 1
						continue
					}
				}
				write_bytes(&out, raw)
				push_unk(&vstack)
			} else {
				// Any other opcode (e.g. table.get/set, call_ref, throw): clear current frame vstack conservatively.
				resize(&vstack, sbase)
				write_bytes(&out, raw)
			}
		}

		i += 1
	}

	return out[:], .None
}

// Create a specialized internal clone of `orig_fidx` (keeping its original type so callsites just swap funcidx,
// letting post-pass `--opt` DAE strip unused constant parameters cleanly!).
// Profitability-gated: only commits the clone if specialization folded control flow / loads or shrank the body.
@(private="file")
create_internal_clone :: proc(env: ^Spec_Env, orig_fidx: u32, bound: []Aval) -> (u32, bool) {
	def_idx := int(orig_fidx - env.mod.n_func_imports)
	if def_idx < 0 || def_idx >= len(env.mod.codes) { return 0, false }

	params, locals, expr_off, derr := decode_func_local_types(env.mod, def_idx)
	if derr != .None { return 0, false }
	defer delete(params)
	defer delete(locals)

	orig_expr := env.mod.codes[def_idx][expr_off:]
	ifs_before := env.report.ifs_folded
	sw_before := env.report.switches_folded
	loads_before := env.report.loads_folded
	dead_before := env.report.dead_arms_eliminated
	clones_before := env.report.clones_created

	env.active_stack[orig_fidx] = true
	env.depth += 1
	spec_expr, serr := specialize_expr(env, def_idx, params[:], locals[:], orig_expr, bound, nil)
	env.depth -= 1
	delete_key(&env.active_stack, orig_fidx)
	if serr != .None { return 0, false }
	defer delete(spec_expr)

	folded_cfg := (env.report.ifs_folded > ifs_before) ||
	              (env.report.switches_folded > sw_before) ||
	              (env.report.loads_folded > loads_before) ||
	              (env.report.dead_arms_eliminated > dead_before) ||
	              (env.report.clones_created > clones_before)
	if !folded_cfg && len(spec_expr) >= len(orig_expr) {
		return 0, false
	}

	// Reassemble full body: original locals prefix + specialized expr.
	full_body := make([dynamic]u8, 0, expr_off + len(spec_expr))
	write_bytes(&full_body, env.mod.codes[def_idx][:expr_off])
	write_bytes(&full_body, spec_expr)
	append(env.alloc_bufs, full_body[:])

	new_fidx := total_func_count(env.mod)
	append(&env.mod.func_types, env.mod.func_types[def_idx])
	append(&env.mod.codes, full_body[:])
	env.report.clones_created += 1
	return new_fidx, true
}

@(private="file")
encode_locals_prefix :: proc(local_types: []u8, allocator := context.allocator) -> []u8 {
	buf := make([dynamic]u8, 0, 16, allocator)
	if len(local_types) == 0 {
		write_byte(&buf, 0x00)
		return buf[:]
	}
	// Run-length encode contiguous identical valtypes.
	Group :: struct { cnt: u32, vt: u8 }
	groups := make([dynamic]Group, 0, 8)
	defer delete(groups)
	for vt in local_types {
		if len(groups) > 0 && groups[len(groups) - 1].vt == vt {
			groups[len(groups) - 1].cnt += 1
		} else {
			append(&groups, Group{cnt = 1, vt = vt})
		}
	}
	write_uleb32(&buf, u32(len(groups)))
	for g in groups {
		write_uleb32(&buf, g.cnt)
		write_byte(&buf, g.vt)
	}
	return buf[:]
}

@(private="file")
find_or_add_func_type :: proc(m: ^Module, params: []u8, results: []u8, alloc_bufs: ^[dynamic][]u8) -> u32 {
	raw := make([dynamic]u8, 0, 3 + len(params) + len(results))
	write_byte(&raw, 0x60)
	write_uleb32(&raw, u32(len(params)))
	pstart := len(raw)
	write_bytes(&raw, params)
	pend := len(raw)
	write_uleb32(&raw, u32(len(results)))
	rstart := len(raw)
	write_bytes(&raw, results)
	rend := len(raw)

	for t, idx in m.types {
		if bytes.equal(t.raw, raw[:]) {
			delete(raw)
			return u32(idx)
		}
	}
	slice := raw[:]
	append(alloc_bufs, slice)
	ti := u32(len(m.types))
	append(&m.types, Func_Type{
		raw     = slice,
		params  = slice[pstart:pend],
		results = slice[rstart:rend],
	})
	return ti
}

// Specialize exported functions in `m` on constant argument bindings.
specialize_module :: proc(
	m: ^Module,
	opts: Specialize_Options,
	allocator := context.allocator,
) -> ([]u8, Specialize_Report, Error) {
	context.allocator = allocator
	rep := Specialize_Report{
		orig_bytes = m.total_bytes,
		orig_funcs = len(m.codes),
	}
	if len(opts.targets) == 0 {
		out := encode_module(m, allocator)
		rep.out_bytes = len(out)
		rep.kept_funcs = len(m.codes)
		return out, rep, .None
	}

	// Build a shallow mutable clone of `m`'s top-level tables so we never mutate caller's Module.
	wm: Module
	wm.types = make([dynamic]Func_Type, len(m.types))
	copy(wm.types[:], m.types[:])
	wm.imports = make([dynamic]Import, len(m.imports))
	copy(wm.imports[:], m.imports[:])
	wm.imp_func_types = make([dynamic]u32, len(m.imp_func_types))
	copy(wm.imp_func_types[:], m.imp_func_types[:])
	wm.func_types = make([dynamic]u32, len(m.func_types))
	copy(wm.func_types[:], m.func_types[:])
	wm.tables = make([dynamic]Table_Def, len(m.tables))
	copy(wm.tables[:], m.tables[:])
	wm.has_memory = m.has_memory
	wm.memory_raw = m.memory_raw
	wm.tags = make([dynamic]Tag_Def, len(m.tags))
	copy(wm.tags[:], m.tags[:])
	wm.globals = make([dynamic]Global_Def, len(m.globals))
	copy(wm.globals[:], m.globals[:])
	wm.exports = make([dynamic]Export, len(m.exports))
	copy(wm.exports[:], m.exports[:])
	wm.has_start = m.has_start
	wm.start_func = m.start_func
	wm.elems = make([dynamic]Elem_Segment, len(m.elems))
	for e, idx in m.elems {
		ne := e
		if len(e.func_indices) > 0 {
			ne.func_indices = make([dynamic]u32, len(e.func_indices))
			copy(ne.func_indices[:], e.func_indices[:])
		}
		if len(e.exprs) > 0 {
			ne.exprs = make([dynamic][]u8, len(e.exprs))
			copy(ne.exprs[:], e.exprs[:])
		}
		wm.elems[idx] = ne
	}
	wm.has_data_count = m.has_data_count
	wm.data_count = m.data_count
	wm.codes = make([dynamic][]u8, len(m.codes))
	copy(wm.codes[:], m.codes[:])
	wm.datas = make([dynamic]Data_Segment, len(m.datas))
	copy(wm.datas[:], m.datas[:])
	wm.customs = make([dynamic]Custom_Section, len(m.customs))
	copy(wm.customs[:], m.customs[:])
	wm.n_func_imports = m.n_func_imports
	wm.n_table_imports = m.n_table_imports
	wm.n_memory_imports = m.n_memory_imports
	wm.n_global_imports = m.n_global_imports
	wm.n_tag_imports = m.n_tag_imports
	wm.total_bytes = m.total_bytes
	defer module_destroy(&wm)

	alloc_bufs := make([dynamic][]u8)
	defer {
		for b in alloc_bufs { delete(b) }
		delete(alloc_bufs)
	}

	ro := analyze_ro_memory(&wm)
	defer delete(ro.segs)
	rep.ro_memory_enabled = ro.enabled

	// Evaluate immutable globals.
	n_total_globals := int(wm.n_global_imports) + len(wm.globals)
	const_globals := make([]Aval, n_total_globals)
	defer delete(const_globals)
	for g, i in wm.globals {
		if g.mutable == 0 {
			const_globals[int(wm.n_global_imports) + i] = eval_const_global_aval(g.init_expr)
		}
	}

	env := Spec_Env{
		mod           = &wm,
		ro_mem        = &ro,
		const_globals = const_globals,
		report        = &rep,
		alloc_bufs    = &alloc_bufs,
		clone_cache   = make(map[string]u32),
		active_stack  = make(map[u32]bool),
		max_clones    = 64,
	}
	defer {
		for k in env.clone_cache { delete(k) }
		delete(env.clone_cache)
		delete(env.active_stack)
	}

	for tgt in opts.targets {
		exp_idx := -1
		for ex, i in wm.exports {
			if ex.kind == .Func && ex.name == tgt.export_name {
				exp_idx = i
				break
			}
		}
		if exp_idx < 0 {
			return nil, rep, .Unknown_Export
		}
		orig_fidx := wm.exports[exp_idx].index
		if orig_fidx < wm.n_func_imports {
			return nil, rep, .Unknown_Export
		}
		def_idx := int(orig_fidx - wm.n_func_imports)

		params, locals, expr_off, derr := decode_func_local_types(&wm, def_idx)
		if derr != .None { return nil, rep, derr }
		defer delete(params)
		defer delete(locals)

		bound := make([]Aval, len(params))
		defer delete(bound)
		is_bound := make([]bool, len(params))
		defer delete(is_bound)

		for a in tgt.args {
			if int(a.arg_idx) >= len(params) {
				return nil, rep, .Invalid_Type
			}
			av, ok := parse_spec_aval(params[a.arg_idx], a.raw_val)
			if !ok {
				return nil, rep, .Invalid_Type
			}
			bound[a.arg_idx] = av
			is_bound[a.arg_idx] = true
		}

		// Build new signature & local index remap.
		new_params := make([dynamic]u8, 0, len(params))
		defer delete(new_params)
		new_locals := make([dynamic]u8, 0, len(locals) + len(params))
		defer delete(new_locals)
		local_remap := make([]u32, len(params) + len(locals))
		defer delete(local_remap)

		new_ti: u32
		if opts.keep_signature {
			new_ti = wm.func_types[def_idx]
			for k in 0 ..< len(local_remap) { local_remap[k] = u32(k) }
			append(&new_locals, ..locals[:])
		} else {
			// Unbound params first (0 ..< new_n_params), then bound params as locals, then original locals!
			next_p: u32 = 0
			for p, pi in params {
				if !is_bound[pi] {
					local_remap[pi] = next_p
					append(&new_params, p)
					next_p += 1
				}
			}
			next_l := next_p
			for p, pi in params {
				if is_bound[pi] {
					local_remap[pi] = next_l
					append(&new_locals, p)
					next_l += 1
				}
			}
			for l, li in locals {
				local_remap[len(params) + li] = next_l
				append(&new_locals, l)
				next_l += 1
			}
			// Results slice from original Func_Type
			orig_ft := wm.types[wm.func_types[def_idx]]
			results_vec, rerr := decode_valtypes_vec_spec(orig_ft.results)
			if rerr != .None { return nil, rep, rerr }
			defer delete(results_vec)
			new_ti = find_or_add_func_type(&wm, new_params[:], results_vec[:], &alloc_bufs)
		}

		env.active_stack[orig_fidx] = true
		spec_expr, serr := specialize_expr(
			&env, def_idx, params[:], locals[:],
			wm.codes[def_idx][expr_off:], bound,
			nil if opts.keep_signature else local_remap,
		)
		delete_key(&env.active_stack, orig_fidx)
		if serr != .None { return nil, rep, serr }
		defer delete(spec_expr)

		loc_prefix := encode_locals_prefix(new_locals[:])
		defer delete(loc_prefix)

		full_body := make([dynamic]u8, 0, len(loc_prefix) + len(spec_expr))
		write_bytes(&full_body, loc_prefix)
		write_bytes(&full_body, spec_expr)
		append(&alloc_bufs, full_body[:])

		// Append specialized function and redirect export to it!
		new_fidx := total_func_count(&wm)
		append(&wm.func_types, new_ti)
		append(&wm.codes, full_body[:])
		wm.exports[exp_idx].index = new_fidx
		rep.targets_specialized += 1
	}

	// Post-specialize shake + optimize + ICF + trim-data-zeros + reorder!
	if opts.run_opt {
		raw_spec := encode_module(&wm)
		defer delete(raw_spec)
		pm, perr := parse_module(raw_spec)
		if perr != .None { return nil, rep, perr }
		defer module_destroy(&pm)

		sopts := Shake_Options{
			prune_indirect_by_sig = true,
			closed_tables         = opts.closed_tables,
			trim_data_zeros       = true,
			icf_mode              = .Safe,
			keep_memory_export    = true,
			strip_custom          = opts.strip_custom,
			opt                   = true,
			reorder_funcs         = true,
		}
		out_bytes, srep, serr := shake_module(&pm, sopts, allocator)
		if serr != .None { return nil, rep, serr }
		rep.out_bytes = len(out_bytes)
		rep.kept_funcs = srep.kept_funcs
		return out_bytes, rep, .None
	}

	out_bytes := encode_module(&wm, allocator)
	rep.out_bytes = len(out_bytes)
	rep.kept_funcs = len(wm.codes)
	return out_bytes, rep, .None
}

@(private="file")
decode_valtypes_vec_spec :: proc(raw_slice: []u8, allocator := context.allocator) -> ([dynamic]u8, Error) {
	out := make([dynamic]u8, 0, len(raw_slice), allocator)
	r := reader_init(raw_slice)
	for reader_remaining(&r) > 0 {
		b, err := read_byte(&r)
		if err != .None { delete(out); return nil, err }
		if b == 0x63 || b == 0x64 {
			_, herr := read_sleb33(&r)
			if herr != .None { delete(out); return nil, herr }
		}
		append(&out, b)
	}
	return out, .None
}
