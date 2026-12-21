package wasm

// Pure-Wasm Math/Import Inliner (`--inline-imports`).
//
// Replaces imported pure `Math` functions (`sin`, `cos`, `exp`, `log`, `sqrt`,
// `abs`, `floor`, `ceil`, `trunc`, `min`, `max` — matching `Math`/`math`/`env`/
// `odin_env`/`js`/`wbg` imports in both f64 and f32 signatures) with compact,
// self-contained pure-Wasm implementations:
//   - Native single-instruction IEEE-754 exact ops (0 ULP) for sqrt/abs/floor/ceil/trunc/min/max
//   - Cody-Waite range reduction + high-precision minimax/Taylor polynomials (<1e-12 f64) for exp/log/sin/cos
//
// Drops the replaced imports completely — unlocking 0-import standalone `.wasm`,
// `wasmshake to-js`, and `wasmshake gpu-lift` on modules that previously depended
// on host JS `Math.*` imports.

import "core:encoding/endian"
import "core:strings"

Inline_Imports_Report :: struct {
	inlined_count: int,
	orig_imports:  int,
	kept_imports:  int,
}

@(private="file")
Math_Op :: enum u8 {
	None,
	Sqrt,
	Abs,
	Floor,
	Ceil,
	Trunc,
	Min,
	Max,
	Exp,
	Log,
	Sin,
	Cos,
}

@(private="file")
Math_Sig :: enum u8 {
	None,
	F64_1, // (f64) -> f64
	F32_1, // (f32) -> f32
	F64_2, // (f64, f64) -> f64
	F32_2, // (f32, f32) -> f32
}

@(private="file")
classify_func_sig :: proc(ft: Func_Type) -> Math_Sig {
	if len(ft.params) == 1 && len(ft.results) == 1 {
		if ft.params[0] == 0x7C && ft.results[0] == 0x7C { return .F64_1 }
		if ft.params[0] == 0x7D && ft.results[0] == 0x7D { return .F32_1 }
	}
	if len(ft.params) == 2 && len(ft.results) == 1 {
		if ft.params[0] == 0x7C && ft.params[1] == 0x7C && ft.results[0] == 0x7C { return .F64_2 }
		if ft.params[0] == 0x7D && ft.params[1] == 0x7D && ft.results[0] == 0x7D { return .F32_2 }
	}
	return .None
}

@(private="file")
match_math_import :: proc(mod_name, field_name: string, sig: Math_Sig) -> Math_Op {
	if sig == .None { return .None }

	// Allow common Wasm host modules or explicit "Math." prefix in field_name.
	mod_ok := mod_name == "Math" || mod_name == "math" || mod_name == "env" ||
		mod_name == "odin_env" || mod_name == "js" || mod_name == "wbg" ||
		mod_name == "imports" || mod_name == "__wbindgen_placeholder__"
	name := field_name
	if strings.has_prefix(name, "Math.") {
		name = name[5:]
		mod_ok = true
	} else if strings.has_prefix(name, "math.") {
		name = name[5:]
		mod_ok = true
	}
	if !mod_ok { return .None }

	for strings.has_prefix(name, "_") { name = name[1:] }
	if strings.has_prefix(name, "math_") { name = name[5:] }
	else if strings.has_prefix(name, "f64_") { name = name[4:] }
	else if strings.has_prefix(name, "f32_") { name = name[4:] }

	is_f32 := sig == .F32_1 || sig == .F32_2
	is_bin := sig == .F64_2 || sig == .F32_2
	if is_f32 && len(name) > 2 && name[len(name) - 1] == 'f' {
		// Handle C/LLVM `sinf`, `cosf`, `expf`, `logf`, `sqrtf`, `fabsf`, `floorf`, `ceilf`, `truncf`, `fminf`, `fmaxf`.
		name = name[:len(name) - 1]
	}

	if !is_bin {
		switch name {
		case "sqrt":         return .Sqrt
		case "abs", "fabs":  return .Abs
		case "floor":        return .Floor
		case "ceil":         return .Ceil
		case "trunc":        return .Trunc
		case "exp":          return .Exp
		case "log", "ln":    return .Log
		case "sin":          return .Sin
		case "cos":          return .Cos
		}
	} else {
		switch name {
		case "min", "fmin":  return .Min
		case "max", "fmax":  return .Max
		}
	}
	return .None
}

// --- Tiny Wasm bytecode emitter helpers for pure-Wasm math bodies ---

@(private="file")
emit_f64_const :: proc(b: ^[dynamic]u8, v: f64) {
	write_byte(b, 0x44)
	bits := transmute(u64)v
	tmp: [8]u8
	endian.put_u64(tmp[:], .Little, bits)
	write_bytes(b, tmp[:])
}

@(private="file")
emit_i64_const :: proc(b: ^[dynamic]u8, v: i64) {
	write_byte(b, 0x42)
	write_sleb64(b, v)
}

@(private="file")
emit_i32_const :: proc(b: ^[dynamic]u8, v: i32) {
	write_byte(b, 0x41)
	write_sleb32(b, v)
}

@(private="file")
emit_local_get :: proc(b: ^[dynamic]u8, idx: u32) {
	write_byte(b, 0x20)
	write_uleb32(b, idx)
}

@(private="file")
emit_local_set :: proc(b: ^[dynamic]u8, idx: u32) {
	write_byte(b, 0x21)
	write_uleb32(b, idx)
}

@(private="file")
emit_local_tee :: proc(b: ^[dynamic]u8, idx: u32) {
	write_byte(b, 0x22)
	write_uleb32(b, idx)
}

// Emit Horner polynomial evaluation for variable at local `x_loc`:
// coeffs[0] + x*(coeffs[1] + x*(... + x*coeffs[n-1]))
@(private="file")
emit_horner_f64 :: proc(b: ^[dynamic]u8, x_loc: u32, coeffs: []f64) {
	emit_f64_const(b, coeffs[len(coeffs) - 1])
	for i := len(coeffs) - 2; i >= 0; i -= 1 {
		emit_local_get(b, x_loc)
		write_byte(b, 0xA2) // f64.mul
		emit_f64_const(b, coeffs[i])
		write_byte(b, 0xA0) // f64.add
	}
}

// Pure-Wasm f64 exp(x): Cody-Waite reduction + degree-10 Taylor polynomial + split 2^k scaling.
// Locals: 0=x (param f64), 1=k (f64), 2=r (f64), 3=p (f64), 4=ki (i64), 5=k1 (i64)
@(private="file")
build_exp_f64_body :: proc(is_f32: bool, allocator := context.allocator) -> []u8 {
	b := make([dynamic]u8, 0, 320, allocator)
	if is_f32 {
		// Param 0 is f32; locals: 1..4 f64 (x, k, r, p), 5..6 i64 (ki, k1)
		write_uleb32(&b, 2)
		write_uleb32(&b, 4); write_byte(&b, 0x7C)
		write_uleb32(&b, 2); write_byte(&b, 0x7E)
		emit_local_get(&b, 0)
		write_byte(&b, 0xBB) // f64.promote_f32
		emit_local_set(&b, 1)
	} else {
		// Param 0 is f64 (x); locals: 1..3 f64 (k, r, p), 4..5 i64 (ki, k1)
		write_uleb32(&b, 2)
		write_uleb32(&b, 3); write_byte(&b, 0x7C)
		write_uleb32(&b, 2); write_byte(&b, 0x7E)
	}

	x_loc:  u32 = 1 if is_f32 else 0
	k_loc:  u32 = x_loc + 1
	r_loc:  u32 = x_loc + 2
	p_loc:  u32 = x_loc + 3
	ki_loc: u32 = x_loc + 4
	k1_loc: u32 = x_loc + 5

	// if (x != x) return x (NaN)
	emit_local_get(&b, x_loc)
	emit_local_get(&b, x_loc)
	write_byte(&b, 0x62) // f64.ne
	write_byte(&b, 0x04); write_byte(&b, 0x40) // if void
	emit_local_get(&b, x_loc)
	if is_f32 { write_byte(&b, 0xB6) } // f32.demote_f64
	write_byte(&b, 0x0F) // return
	write_byte(&b, 0x0B) // end

	// if (x >= 709.782712893384) return +Inf
	emit_local_get(&b, x_loc)
	emit_f64_const(&b, 709.782712893384)
	write_byte(&b, 0x66) // f64.ge
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	emit_f64_const(&b, transmute(f64)u64(0x7FF0000000000000))
	if is_f32 { write_byte(&b, 0xB6) }
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)

	// if (x <= -745.1332191019412) return 0.0
	emit_local_get(&b, x_loc)
	emit_f64_const(&b, -745.1332191019412)
	write_byte(&b, 0x65) // f64.le
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	emit_f64_const(&b, 0.0)
	if is_f32 { write_byte(&b, 0xB6) }
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)

	// k = f64.nearest(x * INV_LN2)
	emit_local_get(&b, x_loc)
	emit_f64_const(&b, 1.44269504088896340736)
	write_byte(&b, 0xA2) // f64.mul
	write_byte(&b, 0x9E) // f64.nearest
	emit_local_set(&b, k_loc)

	// r = (x - k * LN2_HI) - k * LN2_LO
	emit_local_get(&b, x_loc)
	emit_local_get(&b, k_loc)
	emit_f64_const(&b, transmute(f64)u64(0x3FE62E42FEE00000)) // LN2_HI
	write_byte(&b, 0xA2)
	write_byte(&b, 0xA1) // f64.sub
	emit_local_get(&b, k_loc)
	emit_f64_const(&b, transmute(f64)u64(0x3DEA39EF35793C76)) // LN2_LO
	write_byte(&b, 0xA2)
	write_byte(&b, 0xA1)
	emit_local_set(&b, r_loc)

	// p = exp_poly(r)
	exp_coeffs := [11]f64{
		1.0,
		1.0,
		0.5,
		1.0 / 6.0,
		1.0 / 24.0,
		1.0 / 120.0,
		1.0 / 720.0,
		1.0 / 5040.0,
		1.0 / 40320.0,
		1.0 / 362880.0,
		1.0 / 3628800.0,
	}
	emit_horner_f64(&b, r_loc, exp_coeffs[:])
	emit_local_set(&b, p_loc)

	// ki = i64.trunc_f64_s(k); k1 = ki >> 1; scale = 2^k1 * 2^(ki - k1)
	emit_local_get(&b, k_loc)
	write_byte(&b, 0xB0) // i64.trunc_f64_s
	emit_local_tee(&b, ki_loc)
	emit_i64_const(&b, 1)
	write_byte(&b, 0x87) // i64.shr_s
	emit_local_set(&b, k1_loc)

	// p * reinterpret((k1 + 1023) << 52) * reinterpret(((ki - k1) + 1023) << 52)
	emit_local_get(&b, p_loc)
	emit_local_get(&b, k1_loc)
	emit_i64_const(&b, 1023)
	write_byte(&b, 0x7C) // i64.add
	emit_i64_const(&b, 52)
	write_byte(&b, 0x86) // i64.shl
	write_byte(&b, 0xBF) // f64.reinterpret_i64
	write_byte(&b, 0xA2) // f64.mul

	emit_local_get(&b, ki_loc)
	emit_local_get(&b, k1_loc)
	write_byte(&b, 0x7D) // i64.sub
	emit_i64_const(&b, 1023)
	write_byte(&b, 0x7C)
	emit_i64_const(&b, 52)
	write_byte(&b, 0x86)
	write_byte(&b, 0xBF)
	write_byte(&b, 0xA2)

	if is_f32 { write_byte(&b, 0xB6) }
	write_byte(&b, 0x0B) // end func
	return b[:]
}

// Pure-Wasm f64 log(x): IEEE-754 exponent/mantissa split + atanh series on [sqrt(0.5), sqrt(2)].
@(private="file")
build_log_f64_body :: proc(is_f32: bool, allocator := context.allocator) -> []u8 {
	b := make([dynamic]u8, 0, 380, allocator)
	if is_f32 {
		// Param 0 is f32; locals: 1..5 f64 (x, m, s, s2, kf), 6..7 i64 (bits, k)
		write_uleb32(&b, 2)
		write_uleb32(&b, 5); write_byte(&b, 0x7C)
		write_uleb32(&b, 2); write_byte(&b, 0x7E)
		emit_local_get(&b, 0)
		write_byte(&b, 0xBB)
		emit_local_set(&b, 1)
	} else {
		// Param 0 is f64 (x); locals: 1..4 f64 (m, s, s2, kf), 5..6 i64 (bits, k)
		write_uleb32(&b, 2)
		write_uleb32(&b, 4); write_byte(&b, 0x7C)
		write_uleb32(&b, 2); write_byte(&b, 0x7E)
	}

	x_loc:    u32 = 1 if is_f32 else 0
	m_loc:    u32 = x_loc + 1
	s_loc:    u32 = x_loc + 2
	s2_loc:   u32 = x_loc + 3
	kf_loc:   u32 = x_loc + 4
	bits_loc: u32 = x_loc + 5
	k_loc:    u32 = x_loc + 6

	// if (x != x || x < 0.0) return NaN
	emit_local_get(&b, x_loc)
	emit_local_get(&b, x_loc)
	write_byte(&b, 0x62) // f64.ne
	emit_local_get(&b, x_loc)
	emit_f64_const(&b, 0.0)
	write_byte(&b, 0x63) // f64.lt
	write_byte(&b, 0x72) // i32.or
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	emit_f64_const(&b, transmute(f64)u64(0x7FF8000000000000)) // NaN
	if is_f32 { write_byte(&b, 0xB6) }
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)

	// if (x == 0.0) return -Inf
	emit_local_get(&b, x_loc)
	emit_f64_const(&b, 0.0)
	write_byte(&b, 0x61) // f64.eq
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	emit_f64_const(&b, transmute(f64)u64(0xFFF0000000000000)) // -Inf
	if is_f32 { write_byte(&b, 0xB6) }
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)

	// if (x == +Inf) return +Inf
	emit_local_get(&b, x_loc)
	emit_f64_const(&b, transmute(f64)u64(0x7FF0000000000000))
	write_byte(&b, 0x61)
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	emit_local_get(&b, x_loc)
	if is_f32 { write_byte(&b, 0xB6) }
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)

	// Subnormal normalization: if (x < 2.2250738585072014e-308) { x *= 2^54; k = -54 }
	emit_local_get(&b, x_loc)
	emit_f64_const(&b, transmute(f64)u64(0x0010000000000000))
	write_byte(&b, 0x63)
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	emit_local_get(&b, x_loc)
	emit_f64_const(&b, 18014398509481984.0) // 2^54
	write_byte(&b, 0xA2)
	emit_local_set(&b, x_loc)
	emit_i64_const(&b, -54)
	emit_local_set(&b, k_loc)
	write_byte(&b, 0x0B)

	// bits = i64.reinterpret_f64(x)
	emit_local_get(&b, x_loc)
	write_byte(&b, 0xBD) // i64.reinterpret_f64
	emit_local_tee(&b, bits_loc)

	// k += ((bits >> 52) & 0x7FF) - 1023
	emit_i64_const(&b, 52)
	write_byte(&b, 0x88) // i64.shr_u
	emit_i64_const(&b, 0x7FF)
	write_byte(&b, 0x83) // i64.and
	emit_i64_const(&b, 1023)
	write_byte(&b, 0x7D) // i64.sub
	emit_local_get(&b, k_loc)
	write_byte(&b, 0x7C) // i64.add
	emit_local_set(&b, k_loc)

	// m = f64.reinterpret_i64((bits & 0x000FFFFFFFFFFFFF) | 0x3FF0000000000000)
	emit_local_get(&b, bits_loc)
	emit_i64_const(&b, 0x000FFFFFFFFFFFFF)
	write_byte(&b, 0x83)
	emit_i64_const(&b, 0x3FF0000000000000)
	write_byte(&b, 0x84) // i64.or
	write_byte(&b, 0xBF) // f64.reinterpret_i64
	emit_local_set(&b, m_loc)

	// if (m >= sqrt(2)) { m *= 0.5; k += 1 }
	emit_local_get(&b, m_loc)
	emit_f64_const(&b, 1.4142135623730951)
	write_byte(&b, 0x66) // f64.ge
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	emit_local_get(&b, m_loc)
	emit_f64_const(&b, 0.5)
	write_byte(&b, 0xA2)
	emit_local_set(&b, m_loc)
	emit_local_get(&b, k_loc)
	emit_i64_const(&b, 1)
	write_byte(&b, 0x7C)
	emit_local_set(&b, k_loc)
	write_byte(&b, 0x0B)

	// s = (m - 1.0) / (m + 1.0); s2 = s * s
	emit_local_get(&b, m_loc)
	emit_f64_const(&b, 1.0)
	write_byte(&b, 0xA1)
	emit_local_get(&b, m_loc)
	emit_f64_const(&b, 1.0)
	write_byte(&b, 0xA0)
	write_byte(&b, 0xA3) // f64.div
	emit_local_tee(&b, s_loc)
	emit_local_get(&b, s_loc)
	write_byte(&b, 0xA2)
	emit_local_set(&b, s2_loc)

	// kf = f64.convert_i64_s(k)
	emit_local_get(&b, k_loc)
	write_byte(&b, 0xB9) // f64.convert_i64_s
	emit_local_set(&b, kf_loc)

	// result = kf * LN2_HI + (kf * LN2_LO + 2.0 * s * poly(s2))
	emit_local_get(&b, kf_loc)
	emit_f64_const(&b, transmute(f64)u64(0x3FE62E42FEE00000))
	write_byte(&b, 0xA2)

	emit_local_get(&b, kf_loc)
	emit_f64_const(&b, transmute(f64)u64(0x3DEA39EF35793C76))
	write_byte(&b, 0xA2)

	emit_local_get(&b, s_loc)
	emit_f64_const(&b, 2.0)
	write_byte(&b, 0xA2)
	log_coeffs := [8]f64{
		1.0,
		1.0 / 3.0,
		1.0 / 5.0,
		1.0 / 7.0,
		1.0 / 9.0,
		1.0 / 11.0,
		1.0 / 13.0,
		1.0 / 15.0,
	}
	emit_horner_f64(&b, s2_loc, log_coeffs[:])
	write_byte(&b, 0xA2)
	write_byte(&b, 0xA0)
	write_byte(&b, 0xA0)

	if is_f32 { write_byte(&b, 0xB6) }
	write_byte(&b, 0x0B)
	return b[:]
}

// Pure-Wasm f64 sin(x) (quad_offset=0) / cos(x) (quad_offset=1):
// Cody-Waite 3-part pi/2 reduction + degree-13/12 Taylor polynomials.
@(private="file")
build_trig_f64_body :: proc(is_f32: bool, quad_offset: i32, allocator := context.allocator) -> []u8 {
	b := make([dynamic]u8, 0, 380, allocator)
	if is_f32 {
		// Param 0 is f32; locals: 1..5 f64 (x, kd, r, r2, val), 6 i32 (q)
		write_uleb32(&b, 2)
		write_uleb32(&b, 5); write_byte(&b, 0x7C)
		write_uleb32(&b, 1); write_byte(&b, 0x7F)
		emit_local_get(&b, 0)
		write_byte(&b, 0xBB)
		emit_local_set(&b, 1)
	} else {
		// Param 0 is f64 (x); locals: 1..4 f64 (kd, r, r2, val), 5 i32 (q)
		write_uleb32(&b, 2)
		write_uleb32(&b, 4); write_byte(&b, 0x7C)
		write_uleb32(&b, 1); write_byte(&b, 0x7F)
	}

	x_loc:   u32 = 1 if is_f32 else 0
	kd_loc:  u32 = x_loc + 1
	r_loc:   u32 = x_loc + 2
	r2_loc:  u32 = x_loc + 3
	val_loc: u32 = x_loc + 4
	q_loc:   u32 = x_loc + 5

	// if ((x - x) != 0.0) return NaN (handles NaN, +Inf, -Inf)
	emit_local_get(&b, x_loc)
	emit_local_get(&b, x_loc)
	write_byte(&b, 0xA1) // f64.sub
	emit_f64_const(&b, 0.0)
	write_byte(&b, 0x62) // f64.ne
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	emit_f64_const(&b, transmute(f64)u64(0x7FF8000000000000))
	if is_f32 { write_byte(&b, 0xB6) }
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)

	// Guard extreme magnitude so i64.trunc_f64_s never traps
	emit_local_get(&b, x_loc)
	write_byte(&b, 0x99) // f64.abs
	emit_f64_const(&b, 1.0e15)
	write_byte(&b, 0x66)
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	emit_f64_const(&b, 0.0)
	if is_f32 { write_byte(&b, 0xB6) }
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)

	// kd = f64.nearest(x * (2/pi))
	emit_local_get(&b, x_loc)
	emit_f64_const(&b, 0.636619772367581343076)
	write_byte(&b, 0xA2)
	write_byte(&b, 0x9E) // f64.nearest
	emit_local_set(&b, kd_loc)

	// r = ((x - kd * PI_2_HI) - kd * PI_2_MID) - kd * PI_2_LO
	emit_local_get(&b, x_loc)
	emit_local_get(&b, kd_loc)
	emit_f64_const(&b, transmute(f64)u64(0x3FF921FB54400000)) // PI_2_HI
	write_byte(&b, 0xA2)
	write_byte(&b, 0xA1)
	emit_local_get(&b, kd_loc)
	emit_f64_const(&b, transmute(f64)u64(0x3DD0B4611A600000)) // PI_2_MID
	write_byte(&b, 0xA2)
	write_byte(&b, 0xA1)
	emit_local_get(&b, kd_loc)
	emit_f64_const(&b, transmute(f64)u64(0x3BA3198A2E037073)) // PI_2_LO
	write_byte(&b, 0xA2)
	write_byte(&b, 0xA1)
	emit_local_tee(&b, r_loc)
	emit_local_get(&b, r_loc)
	write_byte(&b, 0xA2)
	emit_local_set(&b, r2_loc)

	// q = (i32.wrap_i64(i64.trunc_f64_s(kd)) + quad_offset) & 3
	emit_local_get(&b, kd_loc)
	write_byte(&b, 0xB0) // i64.trunc_f64_s
	write_byte(&b, 0xA7) // i32.wrap_i64
	if quad_offset != 0 {
		emit_i32_const(&b, quad_offset)
		write_byte(&b, 0x6A) // i32.add
	}
	emit_i32_const(&b, 3)
	write_byte(&b, 0x71) // i32.and
	emit_local_tee(&b, q_loc)

	// if ((q & 1) == 0) -> sin_poly(r) else -> cos_poly(r)
	emit_i32_const(&b, 1)
	write_byte(&b, 0x71)
	write_byte(&b, 0x45) // i32.eqz
	write_byte(&b, 0x04); write_byte(&b, 0x7C) // if (result f64)
	emit_local_get(&b, r_loc)
	sin_coeffs := [7]f64{
		1.0,
		-1.0 / 6.0,
		1.0 / 120.0,
		-1.0 / 5040.0,
		1.0 / 362880.0,
		-1.0 / 39916800.0,
		1.0 / 6227020800.0,
	}
	emit_horner_f64(&b, r2_loc, sin_coeffs[:])
	write_byte(&b, 0xA2)
	write_byte(&b, 0x05) // else
	cos_coeffs := [7]f64{
		1.0,
		-0.5,
		1.0 / 24.0,
		-1.0 / 720.0,
		1.0 / 40320.0,
		-1.0 / 3628800.0,
		1.0 / 479001600.0,
	}
	emit_horner_f64(&b, r2_loc, cos_coeffs[:])
	write_byte(&b, 0x0B) // end if
	emit_local_set(&b, val_loc)

	// if ((q & 2) != 0) val = -val
	emit_local_get(&b, q_loc)
	emit_i32_const(&b, 2)
	write_byte(&b, 0x71)
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	emit_local_get(&b, val_loc)
	write_byte(&b, 0x9A) // f64.neg
	emit_local_set(&b, val_loc)
	write_byte(&b, 0x0B)

	emit_local_get(&b, val_loc)
	if is_f32 { write_byte(&b, 0xB6) }
	write_byte(&b, 0x0B)
	return b[:]
}

@(private="file")
build_math_body :: proc(op: Math_Op, sig: Math_Sig, allocator := context.allocator) -> []u8 {
	is_f32 := sig == .F32_1 || sig == .F32_2

	// Native 1-instruction IEEE-754 exact ops:
	native_op: u8 = 0
	#partial switch op {
	case .Sqrt:  native_op = 0x91 if is_f32 else 0x9F
	case .Abs:   native_op = 0x8B if is_f32 else 0x99
	case .Floor: native_op = 0x8E if is_f32 else 0x9C
	case .Ceil:  native_op = 0x8D if is_f32 else 0x9B
	case .Trunc: native_op = 0x8F if is_f32 else 0x9D
	case .Min:   native_op = 0x96 if is_f32 else 0xA4
	case .Max:   native_op = 0x97 if is_f32 else 0xA5
	}
	if native_op != 0 {
		b := make([dynamic]u8, 0, 8, allocator)
		write_uleb32(&b, 0) // 0 locals
		emit_local_get(&b, 0)
		if op == .Min || op == .Max {
			emit_local_get(&b, 1)
		}
		write_byte(&b, native_op)
		write_byte(&b, 0x0B)
		return b[:]
	}

	#partial switch op {
	case .Exp: return build_exp_f64_body(is_f32, allocator)
	case .Log: return build_log_f64_body(is_f32, allocator)
	case .Sin: return build_trig_f64_body(is_f32, 0, allocator)
	case .Cos: return build_trig_f64_body(is_f32, 1, allocator)
	}
	return nil
}

// Replace matched pure Math function imports in `m` with pure-Wasm defined functions,
// returning newly encoded `.wasm` bytes with those imports completely eliminated.
inline_math_imports_module :: proc(
	m: ^Module,
	allocator := context.allocator,
) -> ([]u8, Inline_Imports_Report, Error) {
	context.allocator = allocator
	rep: Inline_Imports_Report
	rep.orig_imports = int(m.n_func_imports)

	Match_Info :: struct {
		matched: bool,
		op:      Math_Op,
		sig:     Math_Sig,
		type_id: u32,
	}

	func_imp_matches := make([]Match_Info, int(m.n_func_imports))
	defer delete(func_imp_matches)

	fi: u32 = 0
	for imp in m.imports {
		if imp.kind != .Func { continue }
		if int(imp.type_idx) < len(m.types) {
			sig := classify_func_sig(m.types[imp.type_idx])
			op := match_math_import(imp.module_name, imp.field_name, sig)
			if op != .None {
				func_imp_matches[fi] = Match_Info{matched = true, op = op, sig = sig, type_id = imp.type_idx}
				rep.inlined_count += 1
			}
		}
		fi += 1
	}

	if rep.inlined_count == 0 {
		rep.kept_imports = rep.orig_imports
		return encode_module(m, allocator), rep, .None
	}

	// Build exact old_funcidx -> new_funcidx map:
	//   - Kept func imports: 0 ..< new_n_func_imports
	//   - Existing defined funcs: new_n_func_imports ..< new_n_func_imports + len(m.codes)
	//   - Newly synthesized math funcs: appended at the end of defined funcs!
	total_orig_funcs := int(total_func_count(m))
	func_map := make([]u32, total_orig_funcs)
	defer delete(func_map)

	new_n_func_imports := m.n_func_imports - u32(rep.inlined_count)
	rep.kept_imports = int(new_n_func_imports)

	next_kept_imp: u32 = 0
	next_synth_def := new_n_func_imports + u32(len(m.codes))
	for i in 0 ..< int(m.n_func_imports) {
		if func_imp_matches[i].matched {
			func_map[i] = next_synth_def
			next_synth_def += 1
		} else {
			func_map[i] = next_kept_imp
			next_kept_imp += 1
		}
	}
	for di in 0 ..< len(m.codes) {
		func_map[int(m.n_func_imports) + di] = new_n_func_imports + u32(di)
	}

	remap := Index_Remap{func_map = func_map}

	out_mod := m^
	out_mod.n_func_imports = new_n_func_imports

	// Filter imports.
	new_imports := make([dynamic]Import, 0, len(m.imports))
	defer delete(new_imports)
	fi = 0
	for imp in m.imports {
		if imp.kind == .Func {
			is_m := func_imp_matches[fi].matched
			fi += 1
			if is_m { continue }
		}
		append(&new_imports, imp)
	}
	out_mod.imports = new_imports

	// Function types + bodies (existing rewritten + synthesized math bodies).
	new_ftypes := make([dynamic]u32, 0, len(m.func_types) + rep.inlined_count)
	defer delete(new_ftypes)
	new_codes := make([dynamic][]u8, 0, len(m.codes) + rep.inlined_count)
	defer {
		for c in new_codes { delete(c) }
		delete(new_codes)
	}

	for di in 0 ..< len(m.codes) {
		append(&new_ftypes, m.func_types[di])
		nb, cerr := rewrite_code_body(m.codes[di], &remap)
		if cerr != .None { return nil, rep, cerr }
		append(&new_codes, nb)
	}
	for i in 0 ..< int(m.n_func_imports) {
		mi := func_imp_matches[i]
		if !mi.matched { continue }
		append(&new_ftypes, mi.type_id)
		append(&new_codes, build_math_body(mi.op, mi.sig))
	}
	out_mod.func_types = new_ftypes
	out_mod.codes = new_codes

	// Globals (rewrite const exprs in case of ref.func).
	alloc_exprs := make([dynamic][]u8)
	defer {
		for b in alloc_exprs { delete(b) }
		delete(alloc_exprs)
	}
	new_globals := make([dynamic]Global_Def, 0, len(m.globals))
	defer delete(new_globals)
	for g in m.globals {
		ne, gerr := rewrite_const_expr(g.init_expr, &remap)
		if gerr != .None { return nil, rep, gerr }
		append(&alloc_exprs, ne)
		ng := g
		ng.init_expr = ne
		append(&new_globals, ng)
	}
	out_mod.globals = new_globals

	// Exports.
	new_exports := make([dynamic]Export, 0, len(m.exports))
	defer delete(new_exports)
	for ex in m.exports {
		nex := ex
		if nex.kind == .Func {
			nex.index = func_map[nex.index]
		}
		append(&new_exports, nex)
	}
	out_mod.exports = new_exports

	// Start.
	if m.has_start {
		out_mod.start_func = func_map[m.start_func]
	}

	// Elems.
	new_elems := make([dynamic]Elem_Segment, 0, len(m.elems))
	defer {
		for &e in new_elems {
			delete(e.func_indices)
			delete(e.exprs)
		}
		delete(new_elems)
	}
	for seg in m.elems {
		nseg := Elem_Segment{
			flags     = seg.flags,
			table_idx = seg.table_idx,
			elem_kind = seg.elem_kind,
			ref_type  = seg.ref_type,
		}
		if len(seg.offset_expr) > 0 {
			ne, oerr := rewrite_const_expr(seg.offset_expr, &remap)
			if oerr != .None { return nil, rep, oerr }
			append(&alloc_exprs, ne)
			nseg.offset_expr = ne
		}
		if len(seg.func_indices) > 0 {
			nseg.func_indices = make([dynamic]u32, len(seg.func_indices))
			for fidx, k in seg.func_indices {
				nseg.func_indices[k] = func_map[fidx]
			}
		}
		if len(seg.exprs) > 0 {
			nseg.exprs = make([dynamic][]u8, 0, len(seg.exprs))
			for ex in seg.exprs {
				rex, re_err := rewrite_const_expr(ex, &remap)
				if re_err != .None { return nil, rep, re_err }
				append(&alloc_exprs, rex)
				append(&nseg.exprs, rex)
			}
		}
		append(&new_elems, nseg)
	}
	out_mod.elems = new_elems

	// Drop stale linking/reloc custom sections; remap name section cleanly if present.
	new_customs := make([dynamic]Custom_Section, 0, len(m.customs))
	defer delete(new_customs)
	for c in m.customs {
		if c.name == "linking" || strings.has_prefix(c.name, "reloc.") { continue }
		if c.name == "name" {
			// Skip name rewrite here or drop stale name indices (shake_module handles name cleanly if kept).
			continue
		}
		append(&new_customs, c)
	}
	out_mod.customs = new_customs

	return encode_module(&out_mod, allocator), rep, .None
}
