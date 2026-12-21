package wasm

// Frontier 4 (v0.7.0): Hot Wasm Numeric/SIMD Loop -> WebGPU WGSL Compute Shader Lifter (`wasmshake gpu-lift`).
//
// Parses a self-contained Wasm loop kernel operating over flat linear-memory buffers:
//   - Scalar `f32`/`i32` loops (ReLU, vector scale/add, saxpy, etc.)
//   - `v128` SIMD `f32x4`/`i32x4` vector loops (`v128.load`, `v128.store`, `f32x4.add/sub/mul/div/min/max/splat/abs/neg/sqrt`,
//     `i32x4.add/sub/mul/splat/min_s/max_s`, `v128.const`)
//   - Byte-level RGBA pixel kernels (`i32.load8_u` / `i32.store8` coalesced into race-free `array<u32>` pixel words)
//
// Analyzes pointer induction variables (`base + idx * stride`), extracts the loop body AST,
// rejects non-liftable patterns (calls, call_indirect, memory.grow, loop-carried dependencies),
// and emits:
//   1. Spec-valid WebGPU WGSL `@compute @workgroup_size(64)` shader
//   2. Strictly typed TypeScript WebGPU launcher with transparent CPU-Wasm fallback

import "core:encoding/endian"
import "core:math"
import "core:strings"

Gpu_Elem_Type :: enum u8 {
	F32,
	I32,
	U32,
	Vec4F32,
	Vec4I32,
}

Gpu_Buffer_Desc :: struct {
	binding:    int,
	name:       string,
	is_param:   bool,
	param_idx:  u32,   // valid if is_param
	const_base: u32,   // valid if !is_param (static .bss buffer address)
	writable:   bool,
	elem_type:  Gpu_Elem_Type,
	byte_ops:   bool,  // true when accessed via load8_u / store8 on 4-byte pixel stride
}

Gpu_Uniform_Desc :: struct {
	name:      string,
	param_idx: u32,
	val_type:  u8, // 0x7F=i32, 0x7D=f32
}

Gpu_Lift_Report :: struct {
	func_name:        string,
	func_idx:         u32,
	is_simd:          bool,
	elem_stride:      u32,
	workgroup_size:   int,
	buffer_count:     int,
	uniform_count:    int,
	len_param_idx:    int,
	len_div_factor:   u32, // e.g., 4 if loop steps by 4 elements per vec4 invocation
	out_wgsl_bytes:   int,
	out_ts_bytes:     int,
	error_msg:        string, // owned if non-empty
}

gpu_lift_report_destroy :: proc(r: ^Gpu_Lift_Report) {
	if len(r.error_msg) > 0 {
		delete(r.error_msg)
		r.error_msg = ""
	}
}

@(private="file")
GInst :: struct {
	op:     u8,
	sub:    u32, // for 0xFC / 0xFD
	imm_i:  i64, // sleb32 / uleb32 / blocktype
	imm_u:  u32, // memarg offset / second imm
	imm_f:  f32,
	v128:   [16]u8,
}

@(private="file")
GExpr_Kind :: enum u8 {
	Const_I32,
	Const_F32,
	Const_V128,
	Param,
	Iv,          // normalized workgroup index `idx` (0..len-1)
	Temp,        // loop-local SSA temp
	Load,        // buffer load at `idx`
	Unary,
	Binary,
	Select,
}

@(private="file")
GType :: enum u8 {
	I32,
	U32,
	F32,
	Bool,
	Vec4F32,
	Vec4I32,
}

@(private="file")
GExpr :: struct {
	kind:     GExpr_Kind,
	ty:       GType,
	op:       u8,    // Wasm opcode (or sub-opcode when is_simd_op)
	simd_op:  u32,   // non-zero for 0xFD sub-opcodes
	fc_op:    u32,   // non-zero for 0xFC sub-opcodes
	ival:     i32,
	fval:     f32,
	v128:     [16]u8,
	buf_id:   int,
	byte_off: u32,   // 0..3 for load8_u
	a:        int,   // child expr index
	b:        int,   // child expr index
	c:        int,   // cond expr index for Select
}

@(private="file")
GStmt_Kind :: enum u8 {
	Store,
	Store_Byte,
	Let_Temp,
}

@(private="file")
GStmt :: struct {
	kind:     GStmt_Kind,
	buf_id:   int,
	byte_off: u32,
	temp_id:  int,
	val_expr: int,
}

@(private="file")
g_str :: proc(b: ^[dynamic]u8, s: string) {
	append(b, ..transmute([]u8)s)
}

@(private="file")
g_int :: proc(b: ^[dynamic]u8, v: i64) {
	if v == 0 { append(b, '0'); return }
	n := v
	if n < 0 {
		append(b, '-')
		n = -n
	}
	tmp: [24]u8
	i := 0
	for n > 0 {
		tmp[i] = u8('0' + (n % 10))
		n /= 10
		i += 1
	}
	for j := i - 1; j >= 0; j -= 1 { append(b, tmp[j]) }
}

@(private="file")
g_prefix_int :: proc(prefix: string, v: int) -> string {
	b := make([dynamic]u8, 0, len(prefix) + 12)
	g_str(&b, prefix)
	g_int(&b, i64(v))
	return string(b[:])
}

@(private="file")
g_hex_u32 :: proc(b: ^[dynamic]u8, v: u32) {
	hex := "0123456789abcdef"
	g_str(b, "0x")
	for shift := u32(28); ; shift -= 4 {
		append(b, hex[(v >> shift) & 0xf])
		if shift == 0 { break }
	}
	append(b, 'u')
}

@(private="file")
g_f32_lit :: proc(b: ^[dynamic]u8, v: f32) {
	if math.is_nan(f64(v)) || math.is_inf(f64(v), 0) {
		g_str(b, "0.0f")
		return
	}
	if v == 0 {
		g_str(b, "0.0f")
		return
	}
	av := math.abs(f64(v))
	// Exact integer floats in [-1e7, 1e7]: emit clean `N.0f`.
	if av <= 1e7 && math.floor(av) == av {
		if v < 0 { append(b, '-') }
		g_int(b, i64(av))
		g_str(b, ".0f")
		return
	}
	// Exact bit-preserving WGSL `bitcast<f32>(0x...u)` avoids decimal rounding drift AND zero strconv bloat!
	bits := transmute(u32)v
	g_str(b, "bitcast<f32>(")
	g_hex_u32(b, bits)
	g_str(b, ")")
}

@(private="file")
decode_kernel_insts :: proc(expr: []u8, err_msg: ^string) -> ([dynamic]GInst, Error) {
	insts := make([dynamic]GInst, 0, len(expr) / 2 + 8)
	r := reader_init(expr)
	for reader_remaining(&r) > 0 {
		op, err := read_byte(&r)
		if err != .None { delete(insts); return nil, err }
		gi := GInst{op = op}
		switch op {
		case 0x00, 0x01, 0x05, 0x0B, 0x0F, 0x1A, 0x1B:
		case 0x02, 0x03, 0x04:
			bt, berr := read_sleb33(&r)
			if berr != .None { delete(insts); return nil, berr }
			gi.imm_i = bt
		case 0x0C, 0x0D:
			d, derr := read_uleb32(&r)
			if derr != .None { delete(insts); return nil, derr }
			gi.imm_i = i64(d)
		case 0x0E:
			err_msg^ = strings.clone("gpu-lift: br_table inside kernel is not supported")
			delete(insts); return nil, .Unsupported_Opcode
		case 0x10, 0x12:
			err_msg^ = strings.clone("gpu-lift: function call / recursion inside kernel is not liftable to WGSL")
			delete(insts); return nil, .Unsupported_Opcode
		case 0x11, 0x13:
			err_msg^ = strings.clone("gpu-lift: indirect call (call_indirect) is not liftable to WGSL")
			delete(insts); return nil, .Unsupported_Opcode
		case 0x14, 0x15:
			err_msg^ = strings.clone("gpu-lift: call_ref is not liftable to WGSL")
			delete(insts); return nil, .Unsupported_Opcode
		case 0x1C:
			cnt, cerr := read_uleb32(&r)
			if cerr != .None { delete(insts); return nil, cerr }
			for _ in 0 ..< cnt {
				if serr := skip_valtype(&r); serr != .None { delete(insts); return nil, serr }
			}
		case 0x20, 0x21, 0x22, 0x23:
			idx, ierr := read_uleb32(&r)
			if ierr != .None { delete(insts); return nil, ierr }
			gi.imm_i = i64(idx)
		case 0x24:
			err_msg^ = strings.clone("gpu-lift: global.set side effect is not liftable to WGSL")
			delete(insts); return nil, .Unsupported_Opcode
		case 0x28 ..= 0x3E:
			ma, merr := read_memarg(&r)
			if merr != .None { delete(insts); return nil, merr }
			if ma.mem_idx != 0 {
				err_msg^ = strings.clone("gpu-lift: multi-memory is not liftable to WGSL")
				delete(insts); return nil, .Unsupported_Opcode
			}
			gi.imm_u = u32(ma.offset)
		case 0x3F:
			err_msg^ = strings.clone("gpu-lift: memory.size is not liftable to WGSL")
			delete(insts); return nil, .Unsupported_Opcode
		case 0x40:
			err_msg^ = strings.clone("gpu-lift: memory.grow is not liftable to WGSL")
			delete(insts); return nil, .Unsupported_Opcode
		case 0x41:
			v, verr := read_sleb32(&r)
			if verr != .None { delete(insts); return nil, verr }
			gi.imm_i = i64(v)
		case 0x42:
			v, verr := read_sleb64(&r)
			if verr != .None { delete(insts); return nil, verr }
			gi.imm_i = v
		case 0x43:
			bs, berr := read_bytes(&r, 4)
			if berr != .None { delete(insts); return nil, berr }
			bits, _ := endian.get_u32(bs, .Little)
			gi.imm_f = transmute(f32)bits
		case 0x44:
			err_msg^ = strings.clone("gpu-lift: f64 is not supported in WGSL compute shaders")
			delete(insts); return nil, .Unsupported_Opcode
		case 0x45 ..= 0xC4:
		case 0xFC:
			sub, serr := read_uleb32(&r)
			if serr != .None { delete(insts); return nil, serr }
			if sub > 7 {
				err_msg^ = strings.clone("gpu-lift: bulk memory/table ops are not liftable to WGSL")
				delete(insts); return nil, .Unsupported_Opcode
			}
			gi.sub = sub
		case 0xFD:
			sub, serr := read_uleb32(&r)
			if serr != .None { delete(insts); return nil, serr }
			gi.sub = sub
			switch sub {
			case 0x00, 0x0B: // v128.load, v128.store
				ma, merr := read_memarg(&r)
				if merr != .None { delete(insts); return nil, merr }
				if ma.mem_idx != 0 {
					err_msg^ = strings.clone("gpu-lift: multi-memory SIMD is not liftable")
					delete(insts); return nil, .Unsupported_Opcode
				}
				gi.imm_u = u32(ma.offset)
			case 0x0C: // v128.const
				bs, berr := read_bytes(&r, 16)
				if berr != .None { delete(insts); return nil, berr }
				copy(gi.v128[:], bs)
			case 0x11, 0x13, // i32x4.splat, f32x4.splat
			     0xAE, 0xB1, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9, // i32x4.add, sub, mul, min_s, min_u, max_s, max_u
			     0xE0, 0xE1, 0xE3, 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9, // f32x4.abs, neg, sqrt, add, sub, mul, div, min, max
			     0x6A, 0x6B, 0x6C: // f32x4.ceil, floor, trunc
			case:
				err_msg^ = g_prefix_int("gpu-lift: unsupported SIMD sub-opcode 0xFD:", int(sub))
				delete(insts); return nil, .Unsupported_Opcode
			}
		case 0xFE:
			err_msg^ = strings.clone("gpu-lift: atomics/threads are not liftable to WGSL")
			delete(insts); return nil, .Unsupported_Opcode
		case:
			err_msg^ = g_prefix_int("gpu-lift: unsupported opcode ", int(op))
			delete(insts); return nil, .Unsupported_Opcode
		}
		append(&insts, gi)
	}
	return insts, .None
}

// Linear address decomposition: `base + stride * gid.x + offset`.
@(private="file")
Lin_Addr :: struct {
	valid:      bool,
	is_param:   bool,
	param_idx:  u32,
	const_base: i64,
	iv_coeff:   i64,
}

@(private="file")
lin_add :: proc(a, b: Lin_Addr) -> Lin_Addr {
	if !a.valid || !b.valid { return {} }
	if a.is_param && b.is_param { return {} } // cannot add two pointers
	res := Lin_Addr{
		valid      = true,
		is_param   = a.is_param || b.is_param,
		param_idx  = a.param_idx if a.is_param else b.param_idx,
		const_base = a.const_base + b.const_base,
		iv_coeff   = a.iv_coeff + b.iv_coeff,
	}
	return res
}

@(private="file")
lin_scale :: proc(a: Lin_Addr, k: i64) -> Lin_Addr {
	if !a.valid || a.is_param { return {} }
	return Lin_Addr{
		valid      = true,
		const_base = a.const_base * k,
		iv_coeff   = a.iv_coeff * k,
	}
}

@(private="file")
eval_lin_addr :: proc(exprs: []GExpr, eid: int) -> Lin_Addr {
	if eid < 0 || eid >= len(exprs) { return {} }
	e := exprs[eid]
	switch e.kind {
	case .Const_I32:
		return Lin_Addr{valid = true, const_base = i64(e.ival)}
	case .Param:
		return Lin_Addr{valid = true, is_param = true, param_idx = u32(e.ival)}
	case .Iv:
		return Lin_Addr{valid = true, iv_coeff = 1}
	case .Binary:
		la := eval_lin_addr(exprs, e.a)
		lb := eval_lin_addr(exprs, e.b)
		if !la.valid || !lb.valid { return {} }
		switch e.op {
		case 0x6A: // i32.add
			return lin_add(la, lb)
		case 0x6C: // i32.mul
			if !la.is_param && la.iv_coeff == 0 { return lin_scale(lb, la.const_base) }
			if !lb.is_param && lb.iv_coeff == 0 { return lin_scale(la, lb.const_base) }
		case 0x74: // i32.shl
			if !lb.is_param && lb.iv_coeff == 0 && lb.const_base >= 0 && lb.const_base <= 16 {
				return lin_scale(la, i64(1) << u32(lb.const_base))
			}
		}
	case .Const_F32, .Const_V128, .Temp, .Load, .Unary, .Select:
	}
	return {}
}

@(private="file")
wgsl_elem_type_name :: proc(et: Gpu_Elem_Type) -> string {
	switch et {
	case .F32:     return "f32"
	case .I32:     return "i32"
	case .U32:     return "u32"
	case .Vec4F32: return "vec4<f32>"
	case .Vec4I32: return "vec4<i32>"
	}
	return "f32"
}

@(private="file")
emit_wgsl_expr :: proc(
	out: ^[dynamic]u8,
	exprs: []GExpr,
	eid: int,
	bufs: []Gpu_Buffer_Desc,
	uniforms: []Gpu_Uniform_Desc,
) {
	if eid < 0 || eid >= len(exprs) { g_str(out, "0"); return }
	e := exprs[eid]
	switch e.kind {
	case .Const_I32:
		g_str(out, "i32("); g_int(out, i64(e.ival)); g_str(out, ")")
	case .Const_F32:
		g_f32_lit(out, e.fval)
	case .Const_V128:
		if e.ty == .Vec4F32 {
			g_str(out, "vec4<f32>(")
			for lane in 0 ..< 4 {
				if lane > 0 { g_str(out, ", ") }
				bits, _ := endian.get_u32(e.v128[lane * 4 : lane * 4 + 4], .Little)
				g_f32_lit(out, transmute(f32)bits)
			}
			g_str(out, ")")
		} else {
			g_str(out, "vec4<i32>(")
			for lane in 0 ..< 4 {
				if lane > 0 { g_str(out, ", ") }
				v, _ := endian.get_i32(e.v128[lane * 4 : lane * 4 + 4], .Little)
				g_int(out, i64(v))
			}
			g_str(out, ")")
		}
	case .Param:
		pidx := u32(e.ival)
		for u in uniforms {
			if u.param_idx == pidx {
				g_str(out, "params."); g_str(out, u.name)
				return
			}
		}
		g_str(out, "i32(params.len)")
	case .Iv:
		g_str(out, "i32(idx)")
	case .Temp:
		g_str(out, "t"); g_int(out, i64(e.ival))
	case .Load:
		bname := bufs[e.buf_id].name
		if bufs[e.buf_id].byte_ops {
			g_str(out, "i32((")
			g_str(out, bname); g_str(out, "[idx]")
			if e.byte_off > 0 {
				g_str(out, " >> "); g_int(out, i64(e.byte_off * 8)); g_str(out, "u")
			}
			g_str(out, ") & 0xFFu)")
		} else {
			g_str(out, bname); g_str(out, "[idx]")
		}
	case .Unary:
		if e.simd_op != 0 {
			switch e.simd_op {
			case 0x11: g_str(out, "vec4<i32>("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
			case 0x13: g_str(out, "vec4<f32>("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
			case 0xE0: g_str(out, "abs(");   emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
			case 0xE1: g_str(out, "(-(");    emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, "))")
			case 0xE3: g_str(out, "sqrt(");  emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
			case 0x6A: g_str(out, "ceil(");  emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
			case 0x6B: g_str(out, "floor("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
			case 0x6C: g_str(out, "trunc("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
			}
			return
		}
		if e.fc_op != 0 {
			// trunc_sat
			g_str(out, "i32("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
			return
		}
		switch e.op {
		case 0x45: g_str(out, "select(0, 1, ("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") == 0)")
		case 0x8B: g_str(out, "abs(");   emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
		case 0x8C: g_str(out, "(-(");    emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, "))")
		case 0x8D: g_str(out, "ceil(");  emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
		case 0x8E: g_str(out, "floor("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
		case 0x8F: g_str(out, "trunc("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
		case 0x90: g_str(out, "round("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
		case 0x91: g_str(out, "sqrt(");  emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
		case 0xA8: g_str(out, "i32(");   emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
		case 0xA9: g_str(out, "i32(u32("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, "))")
		case 0xB2: g_str(out, "f32(");   emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
		case 0xB3: g_str(out, "f32(u32("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, "))")
		case 0xBC: g_str(out, "bitcast<i32>("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
		case 0xBE: g_str(out, "bitcast<f32>("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ")")
		case:      emit_wgsl_expr(out, exprs, e.a, bufs, uniforms)
		}
	case .Binary:
		if e.simd_op != 0 {
			switch e.simd_op {
			case 0xAE, 0xE4: g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " + "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
			case 0xB1, 0xE5: g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " - "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
			case 0xB5, 0xE6: g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " * "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
			case 0xE7:       g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " / "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
			case 0xE8, 0xB6: g_str(out, "min("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ", "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
			case 0xE9, 0xB8: g_str(out, "max("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ", "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
			case 0xB7:       g_str(out, "vec4<i32>(min(vec4<u32>("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, "), vec4<u32>("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")))")
			case 0xB9:       g_str(out, "vec4<i32>(max(vec4<u32>("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, "), vec4<u32>("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")))")
			}
			return
		}
		switch e.op {
		case 0x6A, 0x92: g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " + "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
		case 0x6B, 0x93: g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " - "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
		case 0x6C, 0x94: g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " * "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
		case 0x6D, 0x95: g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " / "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
		case 0x6E:       g_str(out, "i32(u32("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") / u32("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, "))")
		case 0x6F:       g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " % "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
		case 0x70:       g_str(out, "i32(u32("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") % u32("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, "))")
		case 0x71:       g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " & "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
		case 0x72:       g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " | "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
		case 0x73:       g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " ^ "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
		case 0x74:       g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " << (u32("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ") & 31u))")
		case 0x75:       g_str(out, "("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, " >> (u32("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ") & 31u))")
		case 0x76:       g_str(out, "i32(u32("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") >> (u32("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ") & 31u))")
		case 0x96:       g_str(out, "min("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ", "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
		case 0x97:       g_str(out, "max("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ", "); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, ")")
		case 0x46, 0x5B: g_str(out, "select(0, 1, ("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") == ("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, "))")
		case 0x47, 0x5C: g_str(out, "select(0, 1, ("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") != ("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, "))")
		case 0x48, 0x5D: g_str(out, "select(0, 1, ("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") < (");  emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, "))")
		case 0x49:       g_str(out, "select(0, 1, u32("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") < u32(");  emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, "))")
		case 0x4A, 0x5E: g_str(out, "select(0, 1, ("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") > (");  emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, "))")
		case 0x4B:       g_str(out, "select(0, 1, u32("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") > u32(");  emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, "))")
		case 0x4C, 0x5F: g_str(out, "select(0, 1, ("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") <= ("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, "))")
		case 0x4D:       g_str(out, "select(0, 1, u32("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") <= u32("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, "))")
		case 0x4E, 0x60: g_str(out, "select(0, 1, ("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") >= ("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, "))")
		case 0x4F:       g_str(out, "select(0, 1, u32("); emit_wgsl_expr(out, exprs, e.a, bufs, uniforms); g_str(out, ") >= u32("); emit_wgsl_expr(out, exprs, e.b, bufs, uniforms); g_str(out, "))")
		}
	case .Select:
		// WGSL `select(falseVal, trueVal, cond)` — NOTE argument order is (false, true, bool)!
		g_str(out, "select(")
		emit_wgsl_expr(out, exprs, e.b, bufs, uniforms)
		g_str(out, ", ")
		emit_wgsl_expr(out, exprs, e.a, bufs, uniforms)
		g_str(out, ", (")
		emit_wgsl_expr(out, exprs, e.c, bufs, uniforms)
		g_str(out, ") != 0)")
	}
}

// Lift an exported Wasm numeric/SIMD loop function into a WGSL compute shader + strict TS launcher.
lift_func_to_wgsl :: proc(
	m: ^Module,
	func_name: string,
	allocator := context.allocator,
) -> (wgsl_out: string, ts_out: string, rep: Gpu_Lift_Report, err: Error) {
	context.allocator = allocator
	rep = Gpu_Lift_Report{
		func_name      = func_name,
		workgroup_size = 64,
		len_param_idx  = -1,
		len_div_factor = 1,
	}

	// 1. Locate exported defined function.
	found := false
	fidx: u32 = 0
	for ex in m.exports {
		if ex.kind == .Func && ex.name == func_name {
			fidx = ex.index
			found = true
			break
		}
	}
	if !found {
		rep.error_msg = strings.concatenate({"gpu-lift: export ", func_name, " not found"})
		return "", "", rep, .Unknown_Export
	}
	if fidx < m.n_func_imports {
		rep.error_msg = strings.concatenate({"gpu-lift: export ", func_name, " is an imported function, not liftable"})
		return "", "", rep, .Unsupported_Opcode
	}
	rep.func_idx = fidx
	def_idx := int(fidx - m.n_func_imports)
	ti := m.func_types[def_idx]
	ft := m.types[ti]
	n_params := len(ft.params)
	body := m.codes[def_idx]

	// Parse local declarations.
	lr := reader_init(body)
	n_groups, gerr := read_uleb32(&lr)
	if gerr != .None { return "", "", rep, gerr }
	local_types := make([dynamic]u8)
	defer delete(local_types)
	for p in ft.params { append(&local_types, p) }
	for _ in 0 ..< n_groups {
		cnt, cerr := read_uleb32(&lr)
		if cerr != .None { return "", "", rep, cerr }
		vt, verr := read_byte(&lr)
		if verr != .None { return "", "", rep, verr }
		for _ in 0 ..< cnt { append(&local_types, vt) }
	}
	n_locals := len(local_types)

	// 2. Decode & pre-validate all instructions (fail-closed on calls/grow/atomics/etc.).
	insts, derr := decode_kernel_insts(body[lr.pos:], &rep.error_msg)
	if derr != .None { return "", "", rep, derr }
	defer delete(insts)

	// 3. Locate the primary `loop` (0x03) and its matching `end` (0x0B).
	loop_start := -1
	loop_end := -1
	for inst, idx in insts {
		if inst.op == 0x03 {
			loop_start = idx
			depth := 1
			for j := idx + 1; j < len(insts); j += 1 {
				jop := insts[j].op
				if jop == 0x02 || jop == 0x03 || jop == 0x04 { depth += 1 }
				else if jop == 0x0B {
					depth -= 1
					if depth == 0 { loop_end = j; break }
				}
			}
			break
		}
	}
	if loop_start < 0 || loop_end < 0 {
		rep.error_msg = strings.clone("gpu-lift: function has no liftable loop")
		return "", "", rep, .Unsupported_Opcode
	}

	// 4. Symbolic pass A: identify pre-loop local initializers and induction variables (IVs).
	exprs := make([dynamic]GExpr, 0, 128)
	defer delete(exprs)
	add_expr :: proc(exprs: ^[dynamic]GExpr, e: GExpr) -> int {
		id := len(exprs^)
		append(exprs, e)
		return id
	}

	// Track pre-loop local values (params start as .Param(k), other locals start as 0).
	pre_locals := make([]int, n_locals)
	defer delete(pre_locals)
	for k in 0 ..< n_locals {
		if k < n_params {
			ty := GType.F32 if local_types[k] == 0x7D else GType.I32
			pre_locals[k] = add_expr(&exprs, GExpr{kind = .Param, ty = ty, ival = i32(k)})
		} else {
			ty := GType.F32 if local_types[k] == 0x7D else GType.I32
			pre_locals[k] = add_expr(&exprs, GExpr{kind = .Const_I32, ty = ty, ival = 0})
		}
	}

	// Scan pre-loop assignments (simple `const; local.set` or `local.get p; local.set k`).
	{
		st := make([dynamic]int)
		defer delete(st)
		for idx in 0 ..< loop_start {
			gi := insts[idx]
			switch gi.op {
			case 0x41: append(&st, add_expr(&exprs, GExpr{kind = .Const_I32, ty = .I32, ival = i32(gi.imm_i)}))
			case 0x43: append(&st, add_expr(&exprs, GExpr{kind = .Const_F32, ty = .F32, fval = gi.imm_f}))
			case 0x20: append(&st, pre_locals[int(gi.imm_i)])
			case 0x21:
				if len(st) > 0 { pre_locals[int(gi.imm_i)] = pop(&st) }
			case 0x22:
				if len(st) > 0 { pre_locals[int(gi.imm_i)] = st[len(st) - 1] }
			case 0x6A, 0x6C, 0x74:
				if len(st) >= 2 {
					b := pop(&st); a := pop(&st)
					append(&st, add_expr(&exprs, GExpr{kind = .Binary, ty = .I32, op = gi.op, a = a, b = b}))
				}
			case 0x02, 0x04, 0x05, 0x0B, 0x0C, 0x0D, 0x0F, 0x1A:
				clear(&st)
			}
		}
	}

	// Detect IVs inside `[loop_start+1 .. loop_end)`:
	// Look for `local.get k; i32.const step; i32.add; local.tee/set k`!
	iv_step := make([]i32, n_locals)
	is_iv := make([]bool, n_locals)
	defer delete(iv_step)
	defer delete(is_iv)
	primary_iv := -1

	for idx := loop_start + 1; idx + 3 < loop_end; idx += 1 {
		i0, i1, i2, i3 := insts[idx], insts[idx + 1], insts[idx + 2], insts[idx + 3]
		if i0.op == 0x20 && i1.op == 0x41 && i2.op == 0x6A && (i3.op == 0x21 || i3.op == 0x22) && i0.imm_i == i3.imm_i && i1.imm_i > 0 {
			lk := int(i0.imm_i)
			if lk >= 0 && lk < n_locals {
				is_iv[lk] = true
				iv_step[lk] = i32(i1.imm_i)
				if primary_iv < 0 || exprs[pre_locals[lk]].kind == .Const_I32 {
					primary_iv = lk
				}
			}
		}
		// Also handle `i32.const step; local.get k; i32.add; local.tee/set k`
		if i0.op == 0x41 && i1.op == 0x20 && i2.op == 0x6A && (i3.op == 0x21 || i3.op == 0x22) && i1.imm_i == i3.imm_i && i0.imm_i > 0 {
			lk := int(i1.imm_i)
			if lk >= 0 && lk < n_locals {
				is_iv[lk] = true
				iv_step[lk] = i32(i0.imm_i)
				if primary_iv < 0 || exprs[pre_locals[lk]].kind == .Const_I32 {
					primary_iv = lk
				}
			}
		}
	}
	if primary_iv < 0 {
		rep.error_msg = strings.clone("gpu-lift: could not identify linear induction variable in loop")
		return "", "", rep, .Unsupported_Opcode
	}

	// Detect loop bound parameter from `br_if` comparison against `primary_iv` (or derived bound local).
	len_param_idx := -1
	len_bound_scale: u32 = 1
	for idx := loop_start + 1; idx < loop_end; idx += 1 {
		gi := insts[idx]
		if gi.op == 0x0D && idx >= loop_start + 2 {
			cmp_op := insts[idx - 1].op
			if cmp_op >= 0x46 && cmp_op <= 0x4F {
				// Look back up to 5 instructions for the bound parameter (or pre-loop scaled bound local!).
				for back := idx - 2; back >= max(loop_start + 1, idx - 6); back -= 1 {
					bg := insts[back]
					if bg.op == 0x20 {
						lk := int(bg.imm_i)
						if lk != primary_iv && !is_iv[lk] {
							la := eval_lin_addr(exprs[:], pre_locals[lk])
							if la.valid && la.is_param {
								len_param_idx = int(la.param_idx)
								len_bound_scale = 1
								break
							}
							// Check if pre_locals[lk] is `param << k` or `param * k`
							pe := exprs[pre_locals[lk]]
							if pe.kind == .Binary && (pe.op == 0x74 || pe.op == 0x6C) {
								pa := exprs[pe.a]
								pb := exprs[pe.b]
								if pa.kind == .Param && pb.kind == .Const_I32 && pb.ival > 0 {
									len_param_idx = int(pa.ival)
									len_bound_scale = u32(1) << u32(pb.ival) if pe.op == 0x74 else u32(pb.ival)
									break
								}
							}
						}
					}
				}
			}
		}
	}

	// Compute `len_div_factor`: if bound is `len_param * len_bound_scale` and IV steps by `iv_step[primary_iv]`:
	// number of iterations = (len_param * len_bound_scale) / iv_step[primary_iv].
	prim_step := u32(iv_step[primary_iv])
	if prim_step > len_bound_scale && prim_step % len_bound_scale == 0 {
		rep.len_div_factor = prim_step / len_bound_scale
	} else {
		rep.len_div_factor = 1
	}
	rep.len_param_idx = len_param_idx

	// 5. Symbolic Execution of Loop Body with IVs substituted as `init + idx * step`!
	cur_locals := make([]int, n_locals)
	local_written_in_loop := make([]bool, n_locals)
	defer delete(cur_locals)
	defer delete(local_written_in_loop)

	iv_node := add_expr(&exprs, GExpr{kind = .Iv, ty = .I32})
	for k in 0 ..< n_locals {
		if is_iv[k] {
			step_node := add_expr(&exprs, GExpr{kind = .Const_I32, ty = .I32, ival = iv_step[k]})
			scaled := iv_node if iv_step[k] == 1 else add_expr(&exprs, GExpr{kind = .Binary, ty = .I32, op = 0x6C, a = iv_node, b = step_node})
			init_e := pre_locals[k]
			if exprs[init_e].kind == .Const_I32 && exprs[init_e].ival == 0 {
				cur_locals[k] = scaled
			} else {
				cur_locals[k] = add_expr(&exprs, GExpr{kind = .Binary, ty = .I32, op = 0x6A, a = init_e, b = scaled})
			}
		} else {
			cur_locals[k] = pre_locals[k]
		}
	}

	// Track buffers & statements.
	bufs := make([dynamic]Gpu_Buffer_Desc)
	defer {
		for b in bufs { delete(b.name) }
		delete(bufs)
	}
	stmts := make([dynamic]GStmt)
	defer delete(stmts)

	find_or_add_buf :: proc(
		bufs: ^[dynamic]Gpu_Buffer_Desc,
		la: Lin_Addr,
		writable: bool,
		et: Gpu_Elem_Type,
		byte_ops: bool,
	) -> int {
		for &b, i in bufs {
			same := (b.is_param && la.is_param && b.param_idx == la.param_idx) ||
			        (!b.is_param && !la.is_param && b.const_base == u32(la.const_base))
			if same {
				if writable { b.writable = true }
				if byte_ops { b.byte_ops = true; b.elem_type = .U32 }
				return i
			}
		}
		idx := len(bufs^)
		nm := g_prefix_int("buf_", idx)
		append(bufs, Gpu_Buffer_Desc{
			binding    = idx,
			name       = nm,
			is_param   = la.is_param,
			param_idx  = la.param_idx,
			const_base = u32(la.const_base) if !la.is_param else 0,
			writable   = writable,
			elem_type  = .U32 if byte_ops else et,
			byte_ops   = byte_ops,
		})
		return idx
	}

	// Detect if any non-IV local is written in the loop AND read before being written (loop-carried dependency!).
	{
		written := make([]bool, n_locals)
		defer delete(written)
		read_before_write := make([]bool, n_locals)
		defer delete(read_before_write)
		for idx := loop_start + 1; idx < loop_end; idx += 1 {
			gi := insts[idx]
			if gi.op == 0x20 {
				lk := int(gi.imm_i)
				if lk >= 0 && lk < n_locals && !is_iv[lk] && !written[lk] {
					read_before_write[lk] = true
				}
			} else if gi.op == 0x21 || gi.op == 0x22 {
				lk := int(gi.imm_i)
				if lk >= 0 && lk < n_locals && !is_iv[lk] {
					written[lk] = true
				}
			}
		}
		for k in 0 ..< n_locals {
			if written[k] && read_before_write[k] {
				rep.error_msg = g_prefix_int("gpu-lift: loop-carried dependency on local ", k)
				return "", "", rep, .Unsupported_Opcode
			}
		}
	}

	// Walk loop body instructions symbolically (supporting straight-line + `select` + value-producing `if/else`).
	stack := make([dynamic]int, 0, 32)
	defer delete(stack)

	If_State :: struct {
		cond_eid:      int,
		base_sp:       int,
		then_eid:      int,
		in_else:       bool,
		then_stmt:     int, // start index in stmts
		else_stmt:     int,
		saved_locals:  []int,
		then_locals:   []int,
	}
	if_stack := make([dynamic]If_State)
	defer {
		for &st_if in if_stack {
			delete(st_if.saved_locals)
			delete(st_if.then_locals)
		}
		delete(if_stack)
	}

	detected_stride: u32 = 0
	is_simd := false
	simd_is_int := false

	for idx := loop_start + 1; idx < loop_end; idx += 1 {
		gi := insts[idx]
		switch gi.op {
		case 0x01: // nop
		case 0x02: // inner block
		case 0x04: // if
			if len(stack) < 1 {
				rep.error_msg = strings.clone("gpu-lift: stack underflow at if")
				return "", "", rep, .Unsupported_Opcode
			}
			cond := pop(&stack)
			saved := make([]int, n_locals)
			copy(saved, cur_locals)
			append(&if_stack, If_State{cond_eid = cond, base_sp = len(stack), then_eid = -1, then_stmt = len(stmts), else_stmt = -1, saved_locals = saved})
		case 0x05: // else
			if len(if_stack) == 0 { return "", "", rep, .Unsupported_Opcode }
			top := &if_stack[len(if_stack) - 1]
			if len(stack) > top.base_sp {
				top.then_eid = pop(&stack)
			}
			top.then_locals = make([]int, n_locals)
			copy(top.then_locals, cur_locals)
			copy(cur_locals, top.saved_locals)
			top.in_else = true
			top.else_stmt = len(stmts)
		case 0x0B: // end of inner block/if
			if len(if_stack) > 0 {
				top := pop(&if_stack)
				defer { delete(top.saved_locals); delete(top.then_locals) }
				if top.then_eid >= 0 && len(stack) > top.base_sp {
					else_eid := pop(&stack)
					ty := exprs[top.then_eid].ty
					append(&stack, add_expr(&exprs, GExpr{kind = .Select, ty = ty, a = top.then_eid, b = else_eid, c = top.cond_eid}))
				} else if top.in_else && top.else_stmt >= 0 &&
				          top.else_stmt - top.then_stmt == 1 && len(stmts) - top.else_stmt == 1 &&
				          stmts[top.then_stmt].kind == .Store && stmts[top.else_stmt].kind == .Store &&
				          stmts[top.then_stmt].buf_id == stmts[top.else_stmt].buf_id {
					// Fold `if (c) out[i] = a else out[i] = b` into `out[i] = select(b, a, c != 0)`!
					st_else := pop(&stmts)
					st_then := pop(&stmts)
					ty := exprs[st_then.val_expr].ty
					sel := add_expr(&exprs, GExpr{kind = .Select, ty = ty, a = st_then.val_expr, b = st_else.val_expr, c = top.cond_eid})
					append(&stmts, GStmt{kind = .Store, buf_id = st_then.buf_id, val_expr = sel})
				}
				// Merge any local modified inside `then` / `else` via `select`!
				for lk in 0 ..< n_locals {
					if is_iv[lk] { continue }
					if top.in_else {
						if top.then_locals[lk] != cur_locals[lk] {
							ty := exprs[top.then_locals[lk]].ty
							cur_locals[lk] = add_expr(&exprs, GExpr{kind = .Select, ty = ty, a = top.then_locals[lk], b = cur_locals[lk], c = top.cond_eid})
						}
					} else {
						if cur_locals[lk] != top.saved_locals[lk] {
							ty := exprs[cur_locals[lk]].ty
							cur_locals[lk] = add_expr(&exprs, GExpr{kind = .Select, ty = ty, a = cur_locals[lk], b = top.saved_locals[lk], c = top.cond_eid})
						}
					}
				}
			}
		case 0x0C, 0x0D: // br / br_if (loop back-edge or exit guard)
			if gi.op == 0x0D && len(stack) > 0 { _ = pop(&stack) }
		case 0x1A: // drop
			if len(stack) > 0 { _ = pop(&stack) }
		case 0x1B, 0x1C: // select
			if len(stack) < 3 { return "", "", rep, .Unsupported_Opcode }
			c := pop(&stack); b := pop(&stack); a := pop(&stack)
			append(&stack, add_expr(&exprs, GExpr{kind = .Select, ty = exprs[a].ty, a = a, b = b, c = c}))
		case 0x20: // local.get
			lk := int(gi.imm_i)
			append(&stack, cur_locals[lk])
		case 0x21: // local.set
			if len(stack) < 1 { return "", "", rep, .Unsupported_Opcode }
			lk := int(gi.imm_i)
			v := pop(&stack)
			if !is_iv[lk] {
				cur_locals[lk] = v
				local_written_in_loop[lk] = true
			}
		case 0x22: // local.tee
			if len(stack) < 1 { return "", "", rep, .Unsupported_Opcode }
			lk := int(gi.imm_i)
			v := stack[len(stack) - 1]
			if !is_iv[lk] {
				cur_locals[lk] = v
				local_written_in_loop[lk] = true
			}
		case 0x41:
			append(&stack, add_expr(&exprs, GExpr{kind = .Const_I32, ty = .I32, ival = i32(gi.imm_i)}))
		case 0x43:
			append(&stack, add_expr(&exprs, GExpr{kind = .Const_F32, ty = .F32, fval = gi.imm_f}))

		// --- Memory Loads ---
		case 0x28, 0x2A, 0x2D: // i32.load, f32.load, i32.load8_u
			if len(stack) < 1 { return "", "", rep, .Unsupported_Opcode }
			addr_eid := pop(&stack)
			la := eval_lin_addr(exprs[:], addr_eid)
			if !la.valid || la.iv_coeff <= 0 {
				rep.error_msg = strings.clone("gpu-lift: memory load address is not an affine function of loop IV")
				return "", "", rep, .Unsupported_Opcode
			}
			total_off := la.const_base + i64(gi.imm_u)
			is_byte := (gi.op == 0x2D)
			byte_sub: u32 = 0
			if is_byte {
				if la.iv_coeff != 4 || total_off < 0 || total_off > 3 {
					rep.error_msg = strings.clone("gpu-lift: byte load must use 4-byte pixel stride with offset 0..3")
					return "", "", rep, .Unsupported_Opcode
				}
				byte_sub = u32(total_off)
				la.const_base = 0
			} else if !la.is_param {
				la.const_base = total_off
			}
			if detected_stride == 0 { detected_stride = u32(la.iv_coeff) }
			et := Gpu_Elem_Type.F32 if gi.op == 0x2A else (Gpu_Elem_Type.U32 if is_byte else Gpu_Elem_Type.I32)
			bid := find_or_add_buf(&bufs, la, false, et, is_byte)
			rty := GType.F32 if gi.op == 0x2A else GType.I32
			append(&stack, add_expr(&exprs, GExpr{kind = .Load, ty = rty, buf_id = bid, byte_off = byte_sub}))

		// --- Memory Stores ---
		case 0x36, 0x38, 0x3A: // i32.store, f32.store, i32.store8
			if len(stack) < 2 { return "", "", rep, .Unsupported_Opcode }
			val_eid := pop(&stack)
			addr_eid := pop(&stack)
			la := eval_lin_addr(exprs[:], addr_eid)
			if !la.valid || la.iv_coeff <= 0 {
				rep.error_msg = strings.clone("gpu-lift: memory store address is not an affine function of loop IV")
				return "", "", rep, .Unsupported_Opcode
			}
			total_off := la.const_base + i64(gi.imm_u)
			is_byte := (gi.op == 0x3A)
			byte_sub: u32 = 0
			if is_byte {
				if la.iv_coeff != 4 || total_off < 0 || total_off > 3 {
					rep.error_msg = strings.clone("gpu-lift: byte store must use 4-byte pixel stride with offset 0..3")
					return "", "", rep, .Unsupported_Opcode
				}
				byte_sub = u32(total_off)
				la.const_base = 0
			} else if !la.is_param {
				la.const_base = total_off
			}
			if detected_stride == 0 { detected_stride = u32(la.iv_coeff) }
			et := Gpu_Elem_Type.F32 if gi.op == 0x38 else (Gpu_Elem_Type.U32 if is_byte else Gpu_Elem_Type.I32)
			bid := find_or_add_buf(&bufs, la, true, et, is_byte)
			if is_byte {
				append(&stmts, GStmt{kind = .Store_Byte, buf_id = bid, byte_off = byte_sub, val_expr = val_eid})
			} else {
				append(&stmts, GStmt{kind = .Store, buf_id = bid, val_expr = val_eid})
			}

		// --- Scalar Unary Ops ---
		case 0x45, 0x8B ..= 0x91, 0xA8, 0xA9, 0xB2, 0xB3, 0xBC, 0xBE:
			if len(stack) < 1 { return "", "", rep, .Unsupported_Opcode }
			a := pop(&stack)
			ty := GType.I32
			if (gi.op >= 0x8B && gi.op <= 0x91) || gi.op == 0xB2 || gi.op == 0xB3 || gi.op == 0xBE {
				ty = .F32
			}
			append(&stack, add_expr(&exprs, GExpr{kind = .Unary, ty = ty, op = gi.op, a = a}))

		// --- Scalar Binary Ops ---
		case 0x46 ..= 0x4F, 0x5B ..= 0x60, 0x6A ..= 0x76, 0x92 ..= 0x97:
			if len(stack) < 2 { return "", "", rep, .Unsupported_Opcode }
			b := pop(&stack); a := pop(&stack)
			ty := GType.F32 if (gi.op >= 0x92 && gi.op <= 0x97) else GType.I32
			append(&stack, add_expr(&exprs, GExpr{kind = .Binary, ty = ty, op = gi.op, a = a, b = b}))

		// --- 0xFC trunc_sat ---
		case 0xFC:
			if len(stack) < 1 { return "", "", rep, .Unsupported_Opcode }
			a := pop(&stack)
			append(&stack, add_expr(&exprs, GExpr{kind = .Unary, ty = .I32, fc_op = gi.sub + 1, a = a}))

		// --- 0xFD SIMD v128 Ops ---
		case 0xFD:
			is_simd = true
			switch gi.sub {
			case 0x00: // v128.load
				if len(stack) < 1 { return "", "", rep, .Unsupported_Opcode }
				addr_eid := pop(&stack)
				la := eval_lin_addr(exprs[:], addr_eid)
				if !la.valid || la.iv_coeff != 16 {
					rep.error_msg = strings.clone("gpu-lift: v128.load must use 16-byte stride on loop IV")
					return "", "", rep, .Unsupported_Opcode
				}
				if !la.is_param { la.const_base += i64(gi.imm_u) }
				if detected_stride == 0 { detected_stride = 16 }
				bid := find_or_add_buf(&bufs, la, false, .Vec4F32, false)
				append(&stack, add_expr(&exprs, GExpr{kind = .Load, ty = .Vec4F32, buf_id = bid}))
			case 0x0B: // v128.store
				if len(stack) < 2 { return "", "", rep, .Unsupported_Opcode }
				val_eid := pop(&stack)
				addr_eid := pop(&stack)
				la := eval_lin_addr(exprs[:], addr_eid)
				if !la.valid || la.iv_coeff != 16 {
					rep.error_msg = strings.clone("gpu-lift: v128.store must use 16-byte stride on loop IV")
					return "", "", rep, .Unsupported_Opcode
				}
				if !la.is_param { la.const_base += i64(gi.imm_u) }
				if detected_stride == 0 { detected_stride = 16 }
				et := Gpu_Elem_Type.Vec4I32 if exprs[val_eid].ty == .Vec4I32 else Gpu_Elem_Type.Vec4F32
				if et == .Vec4I32 { simd_is_int = true }
				bid := find_or_add_buf(&bufs, la, true, et, false)
				append(&stmts, GStmt{kind = .Store, buf_id = bid, val_expr = val_eid})
			case 0x0C: // v128.const
				e := GExpr{kind = .Const_V128, ty = .Vec4F32}
				e.v128 = gi.v128
				append(&stack, add_expr(&exprs, e))
			case 0x11: // i32x4.splat
				if len(stack) < 1 { return "", "", rep, .Unsupported_Opcode }
				simd_is_int = true
				a := pop(&stack)
				append(&stack, add_expr(&exprs, GExpr{kind = .Unary, ty = .Vec4I32, simd_op = gi.sub, a = a}))
			case 0x13, 0xE0, 0xE1, 0xE3, 0x6A, 0x6B, 0x6C: // f32x4 unary/splat
				if len(stack) < 1 { return "", "", rep, .Unsupported_Opcode }
				a := pop(&stack)
				append(&stack, add_expr(&exprs, GExpr{kind = .Unary, ty = .Vec4F32, simd_op = gi.sub, a = a}))
			case 0xAE, 0xB1, 0xB5, 0xB6, 0xB7, 0xB8, 0xB9: // i32x4 binary
				if len(stack) < 2 { return "", "", rep, .Unsupported_Opcode }
				simd_is_int = true
				b := pop(&stack); a := pop(&stack)
				append(&stack, add_expr(&exprs, GExpr{kind = .Binary, ty = .Vec4I32, simd_op = gi.sub, a = a, b = b}))
			case 0xE4, 0xE5, 0xE6, 0xE7, 0xE8, 0xE9: // f32x4 binary
				if len(stack) < 2 { return "", "", rep, .Unsupported_Opcode }
				b := pop(&stack); a := pop(&stack)
				append(&stack, add_expr(&exprs, GExpr{kind = .Binary, ty = .Vec4F32, simd_op = gi.sub, a = a, b = b}))
			}

		case:
			rep.error_msg = g_prefix_int("gpu-lift: unsupported opcode inside loop body: ", int(gi.op))
			return "", "", rep, .Unsupported_Opcode
		}
	}

	if len(stmts) == 0 || len(bufs) == 0 {
		rep.error_msg = strings.clone("gpu-lift: loop performs no liftable memory stores")
		return "", "", rep, .Unsupported_Opcode
	}

	// If integer SIMD (i32x4) was used, update Vec4F32 buffer/const types to Vec4I32.
	if simd_is_int {
		for &b in bufs {
			if b.elem_type == .Vec4F32 { b.elem_type = .Vec4I32 }
		}
		for &e in exprs {
			if e.kind == .Const_V128 { e.ty = .Vec4I32 }
		}
	}

	// Classify scalar uniform parameters (params that are neither buffers nor len_param_idx).
	uniforms := make([dynamic]Gpu_Uniform_Desc)
	defer {
		for u in uniforms { delete(u.name) }
		delete(uniforms)
	}
	for p in 0 ..< n_params {
		if p == len_param_idx { continue }
		is_buf := false
		for b in bufs {
			if b.is_param && int(b.param_idx) == p { is_buf = true; break }
		}
		if is_buf { continue }
		append(&uniforms, Gpu_Uniform_Desc{
			name      = g_prefix_int("u_", p),
			param_idx = u32(p),
			val_type  = ft.params[p],
		})
	}

	rep.is_simd = is_simd
	rep.elem_stride = detected_stride
	rep.buffer_count = len(bufs)
	rep.uniform_count = len(uniforms)

	// =========================================================================
	// 6. Emit Spec-Valid WebGPU WGSL Compute Shader
	// =========================================================================
	wgsl := make([dynamic]u8, 0, 2048, allocator)
	g_str(&wgsl, "// Auto-generated by WasmShake gpu-lift — WebGPU WGSL Compute Shader\n")
	g_str(&wgsl, "// Lifted from Wasm export: "); g_str(&wgsl, func_name); g_str(&wgsl, "\n\n")

	g_str(&wgsl, "struct Params {\n")
	g_str(&wgsl, "  len: u32,\n")
	for u in uniforms {
		g_str(&wgsl, "  "); g_str(&wgsl, u.name); g_str(&wgsl, ": ")
		g_str(&wgsl, "f32" if u.val_type == 0x7D else "i32")
		g_str(&wgsl, ",\n")
	}
	g_str(&wgsl, "}\n\n")

	for b in bufs {
		g_str(&wgsl, "@group(0) @binding("); g_int(&wgsl, i64(b.binding)); g_str(&wgsl, ") var<storage, ")
		g_str(&wgsl, "read_write" if b.writable else "read")
		g_str(&wgsl, "> "); g_str(&wgsl, b.name); g_str(&wgsl, ": array<"); g_str(&wgsl, wgsl_elem_type_name(b.elem_type)); g_str(&wgsl, ">;\n")
	}
	g_str(&wgsl, "@group(0) @binding("); g_int(&wgsl, i64(len(bufs))); g_str(&wgsl, ") var<uniform> params: Params;\n\n")

	g_str(&wgsl, "@compute @workgroup_size(64)\n")
	g_str(&wgsl, "fn main(@builtin(global_invocation_id) gid: vec3<u32>) {\n")
	g_str(&wgsl, "  if (gid.x >= params.len) {\n    return;\n  }\n")
	g_str(&wgsl, "  let idx: u32 = gid.x;\n")

	// Group byte stores per buffer for race-free packed u32 pixel writes!
	byte_stores := make(map[int][4]int)
	defer delete(byte_stores)
	for st in stmts {
		if st.kind == .Store_Byte {
			arr, ok := byte_stores[st.buf_id]
			if !ok { arr = {-1, -1, -1, -1} }
			if st.byte_off < 4 { arr[st.byte_off] = st.val_expr }
			byte_stores[st.buf_id] = arr
		}
	}

	emitted_byte_buf := make(map[int]bool)
	defer delete(emitted_byte_buf)

	for st in stmts {
		if st.kind == .Store {
			g_str(&wgsl, "  "); g_str(&wgsl, bufs[st.buf_id].name); g_str(&wgsl, "[idx] = ")
			emit_wgsl_expr(&wgsl, exprs[:], st.val_expr, bufs[:], uniforms[:])
			g_str(&wgsl, ";\n")
		} else if st.kind == .Store_Byte {
			if emitted_byte_buf[st.buf_id] { continue }
			emitted_byte_buf[st.buf_id] = true
			lanes := byte_stores[st.buf_id]
			g_str(&wgsl, "  let _b0: u32 = u32(")
			if lanes[0] >= 0 { emit_wgsl_expr(&wgsl, exprs[:], lanes[0], bufs[:], uniforms[:]) } else { g_str(&wgsl, "0") }
			g_str(&wgsl, ") & 0xFFu;\n")
			g_str(&wgsl, "  let _b1: u32 = u32(")
			if lanes[1] >= 0 { emit_wgsl_expr(&wgsl, exprs[:], lanes[1], bufs[:], uniforms[:]) } else { g_str(&wgsl, "0") }
			g_str(&wgsl, ") & 0xFFu;\n")
			g_str(&wgsl, "  let _b2: u32 = u32(")
			if lanes[2] >= 0 { emit_wgsl_expr(&wgsl, exprs[:], lanes[2], bufs[:], uniforms[:]) } else { g_str(&wgsl, "0") }
			g_str(&wgsl, ") & 0xFFu;\n")
			g_str(&wgsl, "  let _b3: u32 = u32(")
			if lanes[3] >= 0 { emit_wgsl_expr(&wgsl, exprs[:], lanes[3], bufs[:], uniforms[:]) } else { g_str(&wgsl, "0") }
			g_str(&wgsl, ") & 0xFFu;\n")
			g_str(&wgsl, "  "); g_str(&wgsl, bufs[st.buf_id].name)
			g_str(&wgsl, "[idx] = _b0 | (_b1 << 8u) | (_b2 << 16u) | (_b3 << 24u);\n")
		}
	}
	g_str(&wgsl, "}\n")

	// =========================================================================
	// 7. Emit Strictly Typed TypeScript WebGPU Compute Launcher + CPU-Wasm Fallback
	// =========================================================================
	ts := make([dynamic]u8, 0, 4096, allocator)
	g_str(&ts, "// Auto-generated by WasmShake gpu-lift — Strict TypeScript WebGPU Launcher\n")
	g_str(&ts, "// Verified for: strict, noUncheckedIndexedAccess, exactOptionalPropertyTypes\n\n")
	g_str(&ts, "export const WGSL_SHADER: string = `")
	// Escape backticks if any (WGSL never has backticks, safe).
	append(&ts, ..wgsl[:])
	g_str(&ts, "`;\n\n")

	g_str(&ts, "export interface KernelInput {\n")
	g_str(&ts, "  readonly length: number;\n")
	for b in bufs {
		ts_arr := "Float32Array"
		if b.elem_type == .I32 || b.elem_type == .Vec4I32 { ts_arr = "Int32Array" }
		else if b.elem_type == .U32 { ts_arr = "Uint32Array" }
		g_str(&ts, "  readonly "); g_str(&ts, b.name); g_str(&ts, ": "); g_str(&ts, ts_arr); g_str(&ts, ";\n")
	}
	for u in uniforms {
		g_str(&ts, "  readonly "); g_str(&ts, u.name); g_str(&ts, ": number;\n")
	}
	g_str(&ts, "}\n\n")

	g_str(&ts, "export interface KernelOutput {\n")
	for b in bufs {
		if !b.writable { continue }
		ts_arr := "Float32Array"
		if b.elem_type == .I32 || b.elem_type == .Vec4I32 { ts_arr = "Int32Array" }
		else if b.elem_type == .U32 { ts_arr = "Uint32Array" }
		g_str(&ts, "  readonly "); g_str(&ts, b.name); g_str(&ts, ": "); g_str(&ts, ts_arr); g_str(&ts, ";\n")
	}
	g_str(&ts, "}\n\n")

	// Minimal structural WebGPU types (compiles cleanly with strict tsc & zero @webgpu/types dep!).
	g_str(&ts, `interface GpuBufferLike {
  readonly size: number;
  mapAsync(mode: number): Promise<void>;
  getMappedRange(): ArrayBuffer;
  unmap(): void;
  destroy(): void;
}
interface GpuPassLike {
  setPipeline(pipeline: unknown): void;
  setBindGroup(index: number, group: unknown): void;
  dispatchWorkgroups(x: number): void;
  end(): void;
}
interface GpuEncoderLike {
  beginComputePass(): GpuPassLike;
  copyBufferToBuffer(src: GpuBufferLike, srcOff: number, dst: GpuBufferLike, dstOff: number, size: number): void;
  finish(): unknown;
}
interface GpuDeviceLike {
  createShaderModule(desc: { readonly code: string }): unknown;
  createComputePipeline(desc: { readonly layout: "auto"; readonly compute: { readonly module: unknown; readonly entryPoint: string } }): { getBindGroupLayout(idx: number): unknown };
  createBuffer(desc: { readonly size: number; readonly usage: number }): GpuBufferLike;
  createBindGroup(desc: { readonly layout: unknown; readonly entries: readonly { readonly binding: number; readonly resource: { readonly buffer: GpuBufferLike } }[] }): unknown;
  createCommandEncoder(): GpuEncoderLike;
  readonly queue: {
    writeBuffer(buf: GpuBufferLike, offset: number, data: ArrayBufferView): void;
    submit(cmds: readonly unknown[]): void;
  };
}
interface GpuNavigatorLike {
  readonly gpu?: {
    requestAdapter(): Promise<{ requestDevice(): Promise<GpuDeviceLike> } | null>;
  } | undefined;
}

const GPU_USAGE_STORAGE = 0x80;
const GPU_USAGE_UNIFORM = 0x40;
const GPU_USAGE_COPY_SRC = 0x04;
const GPU_USAGE_COPY_DST = 0x08;
const GPU_USAGE_MAP_READ = 0x01;
const GPU_MAP_READ = 0x01;

export function hasWebGPU(): boolean {
  const nav = (globalThis as unknown as { readonly navigator?: GpuNavigatorLike | undefined }).navigator;
  return Boolean(nav && nav.gpu);
}

export async function runOnWebGPU(input: KernelInput): Promise<KernelOutput> {
  const nav = (globalThis as unknown as { readonly navigator?: GpuNavigatorLike | undefined }).navigator;
  if (!nav || !nav.gpu) {
    throw new Error("WebGPU is unavailable in this runtime");
  }
  const adapter = await nav.gpu.requestAdapter();
  if (!adapter) {
    throw new Error("No WebGPU adapter found");
  }
  const device = await adapter.requestDevice();
  const shaderModule = device.createShaderModule({ code: WGSL_SHADER });
  const pipeline = device.createComputePipeline({
    layout: "auto",
    compute: { module: shaderModule, entryPoint: "main" },
  });

  const uniformWords = Math.max(4, `); g_int(&ts, i64(((1 + len(uniforms) + 3) / 4) * 4)); g_str(&ts, `);
  const uniformBufRaw = new ArrayBuffer(uniformWords * 4);
  const uniformDv = new DataView(uniformBufRaw);
  const dispatchLen = Math.floor(input.length / `); g_int(&ts, i64(rep.len_div_factor)); g_str(&ts, `);
  uniformDv.setUint32(0, dispatchLen >>> 0, true);
`)
	for u, ui in uniforms {
		byte_off := (1 + ui) * 4
		if u.val_type == 0x7D {
			g_str(&ts, "  uniformDv.setFloat32("); g_int(&ts, i64(byte_off)); g_str(&ts, ", input."); g_str(&ts, u.name); g_str(&ts, ", true);\n")
		} else {
			g_str(&ts, "  uniformDv.setInt32("); g_int(&ts, i64(byte_off)); g_str(&ts, ", input."); g_str(&ts, u.name); g_str(&ts, " | 0, true);\n")
		}
	}
	g_str(&ts, `  const uniformGpu = device.createBuffer({ size: uniformBufRaw.byteLength, usage: GPU_USAGE_UNIFORM | GPU_USAGE_COPY_DST });
  device.queue.writeBuffer(uniformGpu, 0, new Uint8Array(uniformBufRaw));

`)
	for b in bufs {
		g_str(&ts, "  const gpu_"); g_str(&ts, b.name); g_str(&ts, " = device.createBuffer({ size: Math.max(4, input."); g_str(&ts, b.name)
		if b.writable {
			g_str(&ts, ".byteLength), usage: GPU_USAGE_STORAGE | GPU_USAGE_COPY_DST | GPU_USAGE_COPY_SRC });\n")
		} else {
			g_str(&ts, ".byteLength), usage: GPU_USAGE_STORAGE | GPU_USAGE_COPY_DST });\n")
		}
		g_str(&ts, "  device.queue.writeBuffer(gpu_"); g_str(&ts, b.name); g_str(&ts, ", 0, input."); g_str(&ts, b.name); g_str(&ts, ");\n")
	}

	g_str(&ts, `
  const bindGroup = device.createBindGroup({
    layout: pipeline.getBindGroupLayout(0),
    entries: [
`)
	for b in bufs {
		g_str(&ts, "      { binding: "); g_int(&ts, i64(b.binding)); g_str(&ts, ", resource: { buffer: gpu_"); g_str(&ts, b.name); g_str(&ts, " } },\n")
	}
	g_str(&ts, "      { binding: "); g_int(&ts, i64(len(bufs))); g_str(&ts, ", resource: { buffer: uniformGpu } },\n")
	g_str(&ts, `    ],
  });

  const encoder = device.createCommandEncoder();
  const pass = encoder.beginComputePass();
  pass.setPipeline(pipeline);
  pass.setBindGroup(0, bindGroup);
  pass.dispatchWorkgroups(Math.ceil(dispatchLen / 64));
  pass.end();
`)

	for b in bufs {
		if !b.writable { continue }
		g_str(&ts, "  const read_"); g_str(&ts, b.name); g_str(&ts, " = device.createBuffer({ size: gpu_"); g_str(&ts, b.name); g_str(&ts, ".size, usage: GPU_USAGE_COPY_DST | GPU_USAGE_MAP_READ });\n")
		g_str(&ts, "  encoder.copyBufferToBuffer(gpu_"); g_str(&ts, b.name); g_str(&ts, ", 0, read_"); g_str(&ts, b.name); g_str(&ts, ", 0, gpu_"); g_str(&ts, b.name); g_str(&ts, ".size);\n")
	}
	g_str(&ts, "  device.queue.submit([encoder.finish()]);\n\n")

	for b in bufs {
		if !b.writable { continue }
		ts_arr := "Float32Array"
		if b.elem_type == .I32 || b.elem_type == .Vec4I32 { ts_arr = "Int32Array" }
		else if b.elem_type == .U32 { ts_arr = "Uint32Array" }
		g_str(&ts, "  await read_"); g_str(&ts, b.name); g_str(&ts, ".mapAsync(GPU_MAP_READ);\n")
		g_str(&ts, "  const out_"); g_str(&ts, b.name); g_str(&ts, " = new "); g_str(&ts, ts_arr); g_str(&ts, "(read_"); g_str(&ts, b.name); g_str(&ts, ".getMappedRange().slice(0));\n")
		g_str(&ts, "  read_"); g_str(&ts, b.name); g_str(&ts, ".unmap();\n")
		g_str(&ts, "  read_"); g_str(&ts, b.name); g_str(&ts, ".destroy();\n")
	}
	for b in bufs {
		g_str(&ts, "  gpu_"); g_str(&ts, b.name); g_str(&ts, ".destroy();\n")
	}
	g_str(&ts, "  uniformGpu.destroy();\n")
	g_str(&ts, "  return {\n")
	for b in bufs {
		if !b.writable { continue }
		g_str(&ts, "    "); g_str(&ts, b.name); g_str(&ts, ": out_"); g_str(&ts, b.name); g_str(&ts, ",\n")
	}
	g_str(&ts, "  };\n}\n\n")

	g_str(&ts, `export async function runWithFallback(
  input: KernelInput,
  cpuWasmFallback: (input: KernelInput) => KernelOutput | Promise<KernelOutput>,
): Promise<{ readonly backend: "webgpu" | "wasm-cpu"; readonly output: KernelOutput }> {
  if (hasWebGPU()) {
    try {
      return { backend: "webgpu", output: await runOnWebGPU(input) };
    } catch {
      // Transparent fallback to CPU-Wasm when WebGPU adapter/device fails
    }
  }
  return { backend: "wasm-cpu", output: await cpuWasmFallback(input) };
}
`)

	rep.out_wgsl_bytes = len(wgsl)
	rep.out_ts_bytes = len(ts)
	return string(wgsl[:]), string(ts[:]), rep, .None
}
