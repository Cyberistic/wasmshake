package wasm

// Frontier 2 (v0.7.0): Micro-Wasm -> Zero-Page Synchronous Pure-JS Compiler (`wasmshake to-js`).
//
// Compiles valid MVP (+ sign-ext + trunc_sat + bulk-memory + multi-value) Wasm modules into
// self-contained, zero-dependency, synchronous ESM JavaScript (`createInstance(imports)`)
// that executes with ZERO `WebAssembly` API calls (`globalThis.WebAssembly = undefined` safe!)
// and tight zero-page `ArrayBuffer` sizing when `memory.size`/`memory.grow` are unused.
//
// Fails closed cleanly on unmodeled proposals (v128 SIMD, Atomics/Threads, EH, GC/typed-refs,
// multi-memory).

import "core:encoding/endian"
import "core:strings"

To_Js_Options :: struct {
	tight_memory: bool, // default true: avoid forced 64KB page when memory.size/grow unused
}

To_Js_Report :: struct {
	orig_bytes:       int,
	out_js_bytes:     int,
	func_count:       int,
	import_count:     int,
	export_count:     int,
	wasm_min_bytes:   u64,
	js_initial_bytes: u64,
	uses_mem_pages:   bool,
	error_msg:        string, // owned if non-empty; caller should free or destroy
}

to_js_report_destroy :: proc(r: ^To_Js_Report) {
	if len(r.error_msg) > 0 {
		delete(r.error_msg)
		r.error_msg = ""
	}
}

@(private="file")
js_str :: proc(b: ^[dynamic]u8, s: string) {
	append(b, ..transmute([]u8)s)
}

@(private="file")
js_int :: proc(b: ^[dynamic]u8, v: i64) {
	if v == 0 { append(b, '0'); return }
	n := v
	if n < 0 {
		append(b, '-')
		if n == min(i64) {
			js_str(b, "9223372036854775808")
			return
		}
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
js_u64 :: proc(b: ^[dynamic]u8, v: u64) {
	if v == 0 { append(b, '0'); return }
	n := v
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
js_hex32 :: proc(b: ^[dynamic]u8, v: u32) {
	hex := "0123456789abcdef"
	js_str(b, "0x")
	for shift := u32(28); ; shift -= 4 {
		append(b, hex[(v >> shift) & 0xf])
		if shift == 0 { break }
	}
}

@(private="file")
js_quoted :: proc(b: ^[dynamic]u8, s: string) {
	append(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':  js_str(b, `\"`)
		case '\\': js_str(b, `\\`)
		case '\n': js_str(b, `\n`)
		case '\r': js_str(b, `\r`)
		case '\t': js_str(b, `\t`)
		case:
			if ch < 0x20 {
				hex := "0123456789abcdef"
				js_str(b, `\x`)
				append(b, hex[ch >> 4])
				append(b, hex[ch & 0x0f])
			} else {
				append(b, ch)
			}
		}
	}
	append(b, '"')
}

@(private="file")
js_base64 :: proc(b: ^[dynamic]u8, data: []u8) {
	tbl := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	i := 0
	for i + 2 < len(data) {
		v := (u32(data[i]) << 16) | (u32(data[i + 1]) << 8) | u32(data[i + 2])
		append(b, tbl[(v >> 18) & 63], tbl[(v >> 12) & 63], tbl[(v >> 6) & 63], tbl[v & 63])
		i += 3
	}
	rem := len(data) - i
	if rem == 1 {
		v := u32(data[i]) << 16
		append(b, tbl[(v >> 18) & 63], tbl[(v >> 12) & 63], '=', '=')
	} else if rem == 2 {
		v := (u32(data[i]) << 16) | (u32(data[i + 1]) << 8)
		append(b, tbl[(v >> 18) & 63], tbl[(v >> 12) & 63], tbl[(v >> 6) & 63], '=')
	}
}

@(private="file")
js_slot :: proc(b: ^[dynamic]u8, sp: int) {
	append(b, 's')
	js_int(b, i64(sp))
}

@(private="file")
js_local :: proc(b: ^[dynamic]u8, idx: u32) {
	append(b, 'l')
	js_u64(b, u64(idx))
}

@(private="file")
js_block_arity :: proc(m: ^Module, bt: i64) -> (n_params: int, n_results: int, ok: bool) {
	if bt == -64 { return 0, 0, true } // 0x40 empty block
	if bt < 0 {
		// Single value type (-1=i32, -2=i64, -3=f32, -4=f64, -16=funcref, -17=externref)
		if bt == -5 { return 0, 0, false } // v128 unsupported
		return 0, 1, true
	}
	tidx := int(bt)
	if tidx < 0 || tidx >= len(m.types) { return 0, 0, false }
	return len(m.types[tidx].params), len(m.types[tidx].results), true
}

@(private="file")
Frame_Kind :: enum u8 {
	Func,
	Block,
	Loop,
	If,
}

@(private="file")
Ctrl_Frame :: struct {
	kind:               Frame_Kind,
	label_id:           int,
	base_sp:            int,
	n_params:           int,
	n_results:          int,
	unreachable:        bool,
	parent_unreachable: bool,
	has_else:           bool,
}

@(private="file")
js_emit_branch :: proc(
	b: ^[dynamic]u8,
	frames: []Ctrl_Frame,
	depth: u32,
	cur_sp: int,
) -> bool {
	if int(depth) >= len(frames) { return false }
	target := frames[len(frames) - 1 - int(depth)]
	arity := target.n_params if target.kind == .Loop else target.n_results
	dst_sp := target.base_sp
	src_sp := cur_sp - arity
	if src_sp < 0 { return false }
	if arity > 0 && src_sp != dst_sp {
		for j in 0 ..< arity {
			js_slot(b, dst_sp + j); js_str(b, "="); js_slot(b, src_sp + j); js_str(b, ";")
		}
	}
	if target.kind == .Func {
		if arity == 0 {
			js_str(b, "return;")
		} else if arity == 1 {
			js_str(b, "return "); js_slot(b, dst_sp); js_str(b, ";")
		} else {
			js_str(b, "return [")
			for j in 0 ..< arity {
				if j > 0 { js_str(b, ",") }
				js_slot(b, dst_sp + j)
			}
			js_str(b, "];")
		}
	} else if target.kind == .Loop {
		js_str(b, "continue L"); js_int(b, i64(target.label_id)); js_str(b, ";")
	} else {
		js_str(b, "break L"); js_int(b, i64(target.label_id)); js_str(b, ";")
	}
	return true
}

@(private="file")
js_mk_str :: proc(parts: ..string) -> string {
	b := make([dynamic]u8)
	for p in parts { js_str(&b, p) }
	return string(b[:])
}

@(private="file")
js_i64_str :: proc(v: i64, suffix := "") -> string {
	b := make([dynamic]u8, 0, 24)
	js_int(&b, v)
	if len(suffix) > 0 { js_str(&b, suffix) }
	return string(b[:])
}

@(private="file")
js_hex_byte_str :: proc(prefix: string, v: u8, suffix := "") -> string {
	hex := "0123456789abcdef"
	b := make([dynamic]u8, 0, len(prefix) + len(suffix) + 4)
	js_str(&b, prefix)
	append(&b, '0', 'x', hex[v >> 4], hex[v & 0xf])
	if len(suffix) > 0 { js_str(&b, suffix) }
	return string(b[:])
}

@(private="file")
js_emit_const_expr :: proc(b: ^[dynamic]u8, expr: []u8, m: ^Module) -> bool {
	r := reader_init(expr)
	stack := make([dynamic]string)
	defer {
		for s in stack { delete(s) }
		delete(stack)
	}
	for {
		op, err := read_byte(&r)
		if err != .None { return false }
		switch op {
		case 0x0B:
			if r.pos != len(expr) || len(stack) != 1 { return false }
			js_str(b, stack[0])
			return true
		case 0x41:
			v, e := read_sleb32(&r)
			if e != .None { return false }
			append(&stack, js_i64_str(i64(v)))
		case 0x42:
			v, e := read_sleb64(&r)
			if e != .None { return false }
			append(&stack, js_i64_str(v, "n"))
		case 0x43:
			bs, e := read_bytes(&r, 4)
			if e != .None { return false }
			bits, _ := endian.get_u32(bs, .Little)
			tb := make([dynamic]u8, 0, 20)
			js_str(&tb, "_f32b("); js_hex32(&tb, bits); js_str(&tb, ")")
			append(&stack, string(tb[:]))
		case 0x44:
			bs, e := read_bytes(&r, 8)
			if e != .None { return false }
			lo, _ := endian.get_u32(bs[0:4], .Little)
			hi, _ := endian.get_u32(bs[4:8], .Little)
			tb := make([dynamic]u8, 0, 32)
			js_str(&tb, "_f64b("); js_hex32(&tb, lo); js_str(&tb, ","); js_hex32(&tb, hi); js_str(&tb, ")")
			append(&stack, string(tb[:]))
		case 0x23: // global.get
			gi, e := read_uleb32(&r)
			if e != .None { return false }
			tb := make([dynamic]u8, 0, 16)
			js_str(&tb, "_g"); js_u64(&tb, u64(gi))
			append(&stack, string(tb[:]))
		case 0xD0: // ref.null
			_, e := read_sleb33(&r)
			if e != .None { return false }
			append(&stack, strings.clone("null"))
		case 0xD2: // ref.func
			fi, e := read_uleb32(&r)
			if e != .None { return false }
			tb := make([dynamic]u8, 0, 16)
			js_str(&tb, "_f"); js_u64(&tb, u64(fi))
			append(&stack, string(tb[:]))
		case 0x6A: // i32.add
			if len(stack) < 2 { return false }
			rhs := pop(&stack); lhs := pop(&stack)
			append(&stack, js_mk_str("((", lhs, "+", rhs, ")|0)"))
			delete(lhs); delete(rhs)
		case 0x6B: // i32.sub
			if len(stack) < 2 { return false }
			rhs := pop(&stack); lhs := pop(&stack)
			append(&stack, js_mk_str("((", lhs, "-", rhs, ")|0)"))
			delete(lhs); delete(rhs)
		case 0x6C: // i32.mul
			if len(stack) < 2 { return false }
			rhs := pop(&stack); lhs := pop(&stack)
			append(&stack, js_mk_str("Math.imul(", lhs, ",", rhs, ")"))
			delete(lhs); delete(rhs)
		case 0x7C: // i64.add
			if len(stack) < 2 { return false }
			rhs := pop(&stack); lhs := pop(&stack)
			append(&stack, js_mk_str("BigInt.asIntN(64,", lhs, "+", rhs, ")"))
			delete(lhs); delete(rhs)
		case 0x7D: // i64.sub
			if len(stack) < 2 { return false }
			rhs := pop(&stack); lhs := pop(&stack)
			append(&stack, js_mk_str("BigInt.asIntN(64,", lhs, "-", rhs, ")"))
			delete(lhs); delete(rhs)
		case 0x7E: // i64.mul
			if len(stack) < 2 { return false }
			rhs := pop(&stack); lhs := pop(&stack)
			append(&stack, js_mk_str("BigInt.asIntN(64,", lhs, "*", rhs, ")"))
			delete(lhs); delete(rhs)
		case:
			_ = m
			return false
		}
	}
}

@(private="file")
compile_func_to_js :: proc(
	m: ^Module,
	def_idx: int,
	canon_type: []u32,
	out: ^[dynamic]u8,
	err_msg: ^string,
) -> Error {
	fidx := m.n_func_imports + u32(def_idx)
	ti := m.func_types[def_idx]
	if int(ti) >= len(m.types) {
		err_msg^ = strings.clone("invalid function type index")
		return .Invalid_Type
	}
	ft := m.types[ti]
	n_params := len(ft.params)
	n_results := len(ft.results)
	body := m.codes[def_idx]

	// Parse local declarations.
	lr := reader_init(body)
	n_groups, gerr := read_uleb32(&lr)
	if gerr != .None { return gerr }
	local_types := make([dynamic]u8)
	defer delete(local_types)
	for _ in 0 ..< n_groups {
		cnt, cerr := read_uleb32(&lr)
		if cerr != .None { return cerr }
		vt, verr := read_byte(&lr)
		if verr != .None { return verr }
		if vt == 0x7B {
			err_msg^ = strings.clone("v128 SIMD local is not supported by synchronous pure-JS compiler")
			return .Unsupported_Opcode
		}
		if vt == 0x63 || vt == 0x64 {
			err_msg^ = strings.clone("typed function references / GC local is not supported by to-js")
			return .Unsupported_Opcode
		}
		for _ in 0 ..< cnt { append(&local_types, vt) }
	}
	expr := body[lr.pos:]

	// Compile expression into temporary buffer to know exact `max_sp`.
	code := make([dynamic]u8, 0, max(len(expr) * 6, 128))
	defer delete(code)

	frames := make([dynamic]Ctrl_Frame, 0, 16)
	defer delete(frames)
	append(&frames, Ctrl_Frame{
		kind      = .Func,
		label_id  = 0,
		base_sp   = 0,
		n_params  = n_params,
		n_results = n_results,
	})

	sp := 0
	max_sp := 0
	next_lbl := 1

	bump_sp :: proc(sp: ^int, max_sp: ^int, delta: int) {
		sp^ += delta
		if sp^ > max_sp^ { max_sp^ = sp^ }
	}

	r := reader_init(expr)
	for len(frames) > 0 {
		op, err := read_byte(&r)
		if err != .None { return err }
		cur := &frames[len(frames) - 1]

		// Handle unreachable (polymorphic) region: track nesting only until matching else/end.
		if cur.unreachable {
			switch op {
			case 0x02, 0x03, 0x04: // block, loop, if
				bt, berr := read_sleb33(&r)
				if berr != .None { return berr }
				np, nr, ok := js_block_arity(m, bt)
				if !ok {
					err_msg^ = strings.clone("unsupported blocktype in to-js")
					return .Unsupported_Opcode
				}
				k := Frame_Kind.Block
				if op == 0x03 { k = .Loop }
				else if op == 0x04 { k = .If }
				append(&frames, Ctrl_Frame{
					kind               = k,
					label_id           = next_lbl,
					base_sp            = sp,
					n_params           = np,
					n_results          = nr,
					unreachable        = true,
					parent_unreachable = true,
				})
				next_lbl += 1
			case 0x05: // else
				if cur.kind != .If { return .Unsupported_Opcode }
				cur.has_else = true
				if !cur.parent_unreachable {
					js_str(&code, "}else{\n")
					cur.unreachable = false
					sp = cur.base_sp + cur.n_params
				}
			case 0x0B: // end
				if len(frames) == 1 {
					pop(&frames)
				} else {
					if !cur.parent_unreachable {
						js_str(&code, "}\n")
					}
					sp = cur.base_sp + cur.n_results
					if sp > max_sp { max_sp = sp }
					pop(&frames)
				}
			case:
				// Step back 1 byte and skip instruction immediates cleanly.
				r.pos -= 1
				sop, serr := step_instruction(&r)
				if serr != .None { return serr }
				if sop == 0xFD || sop == 0xFE || sop == 0x06 || sop == 0x07 || sop == 0x08 || sop == 0x1F || sop == 0x14 || sop == 0x15 {
					err_msg^ = js_hex_byte_str("unsupported proposal opcode ", sop, " in to-js")
					return .Unsupported_Opcode
				}
			}
			continue
		}

		// Reachable instruction emission.
		switch op {
		case 0x00: // unreachable
			js_str(&code, `_trap("unreachable");` + "\n")
			cur.unreachable = true

		case 0x01: // nop

		case 0x02: // block
			bt, berr := read_sleb33(&r)
			if berr != .None { return berr }
			np, nr, ok := js_block_arity(m, bt)
			if !ok { err_msg^ = strings.clone("unsupported blocktype in to-js"); return .Unsupported_Opcode }
			lid := next_lbl; next_lbl += 1
			js_str(&code, "L"); js_int(&code, i64(lid)); js_str(&code, ":{\n")
			append(&frames, Ctrl_Frame{kind = .Block, label_id = lid, base_sp = sp - np, n_params = np, n_results = nr})

		case 0x03: // loop
			bt, berr := read_sleb33(&r)
			if berr != .None { return berr }
			np, nr, ok := js_block_arity(m, bt)
			if !ok { err_msg^ = strings.clone("unsupported blocktype in to-js"); return .Unsupported_Opcode }
			lid := next_lbl; next_lbl += 1
			js_str(&code, "L"); js_int(&code, i64(lid)); js_str(&code, ":for(;;){\n")
			append(&frames, Ctrl_Frame{kind = .Loop, label_id = lid, base_sp = sp - np, n_params = np, n_results = nr})

		case 0x04: // if
			bt, berr := read_sleb33(&r)
			if berr != .None { return berr }
			np, nr, ok := js_block_arity(m, bt)
			if !ok { err_msg^ = strings.clone("unsupported blocktype in to-js"); return .Unsupported_Opcode }
			sp -= 1
			lid := next_lbl; next_lbl += 1
			js_str(&code, "L"); js_int(&code, i64(lid)); js_str(&code, ":if("); js_slot(&code, sp); js_str(&code, "){\n")
			append(&frames, Ctrl_Frame{kind = .If, label_id = lid, base_sp = sp - np, n_params = np, n_results = nr})

		case 0x05: // else
			if cur.kind != .If { return .Unsupported_Opcode }
			cur.has_else = true
			js_str(&code, "}else{\n")
			sp = cur.base_sp + cur.n_params

		case 0x0B: // end
			if len(frames) == 1 {
				if n_results == 1 {
					js_str(&code, "return "); js_slot(&code, 0); js_str(&code, ";\n")
				} else if n_results > 1 {
					js_str(&code, "return [")
					for j in 0 ..< n_results {
						if j > 0 { js_str(&code, ",") }
						js_slot(&code, j)
					}
					js_str(&code, "];\n")
				}
				pop(&frames)
			} else {
				if cur.kind == .Loop {
					js_str(&code, "break L"); js_int(&code, i64(cur.label_id)); js_str(&code, ";}\n")
				} else {
					js_str(&code, "}\n")
				}
				sp = cur.base_sp + cur.n_results
				if sp > max_sp { max_sp = sp }
				pop(&frames)
			}

		case 0x0C: // br
			depth, derr := read_uleb32(&r)
			if derr != .None { return derr }
			if !js_emit_branch(&code, frames[:], depth, sp) { return .Unexpected_End }
			js_str(&code, "\n")
			cur.unreachable = true

		case 0x0D: // br_if
			depth, derr := read_uleb32(&r)
			if derr != .None { return derr }
			sp -= 1
			js_str(&code, "if("); js_slot(&code, sp); js_str(&code, "){")
			if !js_emit_branch(&code, frames[:], depth, sp) { return .Unexpected_End }
			js_str(&code, "}\n")

		case 0x0E: // br_table
			cnt, cerr := read_uleb32(&r)
			if cerr != .None { return cerr }
			targets := make([]u32, cnt + 1)
			defer delete(targets)
			for i in 0 ..= cnt {
				t, terr := read_uleb32(&r)
				if terr != .None { return terr }
				targets[i] = t
			}
			sp -= 1
			js_str(&code, "switch("); js_slot(&code, sp); js_str(&code, ">>>0){\n")
			for i in 0 ..< cnt {
				js_str(&code, "case "); js_u64(&code, u64(i)); js_str(&code, ":")
				if !js_emit_branch(&code, frames[:], targets[i], sp) { return .Unexpected_End }
				js_str(&code, "\n")
			}
			js_str(&code, "default:")
			if !js_emit_branch(&code, frames[:], targets[cnt], sp) { return .Unexpected_End }
			js_str(&code, "\n}\n")
			cur.unreachable = true

		case 0x0F: // return
			if !js_emit_branch(&code, frames[:], u32(len(frames) - 1), sp) { return .Unexpected_End }
			js_str(&code, "\n")
			cur.unreachable = true

		case 0x10, 0x12: // call, return_call
			callee, cerr := read_uleb32(&r)
			if cerr != .None { return cerr }
			cti, ok := func_type_index(m, callee)
			if !ok || int(cti) >= len(m.types) { return .Invalid_Type }
			cft := m.types[cti]
			cnp := len(cft.params)
			cnr := len(cft.results)
			base := sp - cnp
			if base < 0 { return .Unexpected_End }
			if op == 0x12 {
				js_str(&code, "return _f"); js_u64(&code, u64(callee)); js_str(&code, "(")
				for j in 0 ..< cnp {
					if j > 0 { js_str(&code, ",") }
					js_slot(&code, base + j)
				}
				js_str(&code, ");\n")
				cur.unreachable = true
			} else {
				if cnr == 0 {
					js_str(&code, "_f"); js_u64(&code, u64(callee)); js_str(&code, "(")
				} else if cnr == 1 {
					js_slot(&code, base); js_str(&code, "=_f"); js_u64(&code, u64(callee)); js_str(&code, "(")
				} else {
					js_str(&code, "const _mv=_f"); js_u64(&code, u64(callee)); js_str(&code, "(")
				}
				for j in 0 ..< cnp {
					if j > 0 { js_str(&code, ",") }
					js_slot(&code, base + j)
				}
				js_str(&code, ");\n")
				if cnr > 1 {
					for j in 0 ..< cnr {
						js_slot(&code, base + j); js_str(&code, "=_mv["); js_int(&code, i64(j)); js_str(&code, "];")
					}
					js_str(&code, "\n")
				}
				sp = base + cnr
				if sp > max_sp { max_sp = sp }
			}

		case 0x11, 0x13: // call_indirect, return_call_indirect
			tidx, terr := read_uleb32(&r)
			if terr != .None { return terr }
			tbl, tberr := read_uleb32(&r)
			if tberr != .None { return tberr }
			if int(tidx) >= len(m.types) { return .Invalid_Type }
			cft := m.types[tidx]
			cnp := len(cft.params)
			cnr := len(cft.results)
			sp -= 1
			idx_sp := sp
			base := sp - cnp
			if base < 0 { return .Unexpected_End }
			js_str(&code, "{const _fn=_tbl"); js_u64(&code, u64(tbl)); js_str(&code, "["); js_slot(&code, idx_sp); js_str(&code, ">>>0];")
			js_str(&code, "if(!_fn||_fn._sig!=="); js_u64(&code, u64(canon_type[tidx])); js_str(&code, `) _trap("indirect call");`)
			if op == 0x13 {
				js_str(&code, "return _fn(")
				for j in 0 ..< cnp {
					if j > 0 { js_str(&code, ",") }
					js_slot(&code, base + j)
				}
				js_str(&code, ");}\n")
				cur.unreachable = true
			} else {
				if cnr == 0 {
					js_str(&code, "_fn(")
				} else if cnr == 1 {
					js_slot(&code, base); js_str(&code, "=_fn(")
				} else {
					js_str(&code, "const _mv=_fn(")
				}
				for j in 0 ..< cnp {
					if j > 0 { js_str(&code, ",") }
					js_slot(&code, base + j)
				}
				js_str(&code, ");")
				if cnr > 1 {
					for j in 0 ..< cnr {
						js_slot(&code, base + j); js_str(&code, "=_mv["); js_int(&code, i64(j)); js_str(&code, "];")
					}
				}
				js_str(&code, "}\n")
				sp = base + cnr
				if sp > max_sp { max_sp = sp }
			}

		case 0x1A: // drop
			sp -= 1

		case 0x1B, 0x1C: // select / typed select
			if op == 0x1C {
				cnt, cerr := read_uleb32(&r)
				if cerr != .None { return cerr }
				for _ in 0 ..< cnt {
					if serr := skip_valtype(&r); serr != .None { return serr }
				}
			}
			js_slot(&code, sp - 3); js_str(&code, "="); js_slot(&code, sp - 1); js_str(&code, "?"); js_slot(&code, sp - 3); js_str(&code, ":"); js_slot(&code, sp - 2); js_str(&code, ";\n")
			sp -= 2

		case 0x20: // local.get
			idx, ierr := read_uleb32(&r)
			if ierr != .None { return ierr }
			js_slot(&code, sp); js_str(&code, "="); js_local(&code, idx); js_str(&code, ";\n")
			bump_sp(&sp, &max_sp, 1)

		case 0x21: // local.set
			idx, ierr := read_uleb32(&r)
			if ierr != .None { return ierr }
			sp -= 1
			js_local(&code, idx); js_str(&code, "="); js_slot(&code, sp); js_str(&code, ";\n")

		case 0x22: // local.tee
			idx, ierr := read_uleb32(&r)
			if ierr != .None { return ierr }
			js_local(&code, idx); js_str(&code, "="); js_slot(&code, sp - 1); js_str(&code, ";\n")

		case 0x23: // global.get
			idx, ierr := read_uleb32(&r)
			if ierr != .None { return ierr }
			js_slot(&code, sp); js_str(&code, "=_g"); js_u64(&code, u64(idx)); js_str(&code, ";\n")
			bump_sp(&sp, &max_sp, 1)

		case 0x24: // global.set
			idx, ierr := read_uleb32(&r)
			if ierr != .None { return ierr }
			sp -= 1
			js_str(&code, "_g"); js_u64(&code, u64(idx)); js_str(&code, "="); js_slot(&code, sp); js_str(&code, ";\n")

		case 0x25: // table.get
			tbl, terr := read_uleb32(&r)
			if terr != .None { return terr }
			js_slot(&code, sp - 1); js_str(&code, "=_tbl"); js_u64(&code, u64(tbl)); js_str(&code, "["); js_slot(&code, sp - 1); js_str(&code, ">>>0]??null;\n")

		case 0x26: // table.set
			tbl, terr := read_uleb32(&r)
			if terr != .None { return terr }
			js_str(&code, "_tbl"); js_u64(&code, u64(tbl)); js_str(&code, "["); js_slot(&code, sp - 2); js_str(&code, ">>>0]="); js_slot(&code, sp - 1); js_str(&code, ";\n")
			sp -= 2

		case 0x28 ..= 0x35: // memory loads
			ma, merr := read_memarg(&r)
			if merr != .None { return merr }
			if ma.mem_idx != 0 {
				err_msg^ = strings.clone("multi-memory is not supported by to-js")
				return .Unsupported_Opcode
			}
			a := sp - 1
			js_slot(&code, a); js_str(&code, "=")
			switch op {
			case 0x28: js_str(&code, "_dv.getInt32((");     js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",true);\n")
			case 0x29: js_str(&code, "_dv.getBigInt64((");  js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",true);\n")
			case 0x2A: js_str(&code, "_dv.getFloat32((");   js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",true);\n")
			case 0x2B: js_str(&code, "_dv.getFloat64((");   js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",true);\n")
			case 0x2C: js_str(&code, "_dv.getInt8((");      js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ");\n")
			case 0x2D: js_str(&code, "_dv.getUint8((");     js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ");\n")
			case 0x2E: js_str(&code, "_dv.getInt16((");     js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",true);\n")
			case 0x2F: js_str(&code, "_dv.getUint16((");    js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",true);\n")
			case 0x30: js_str(&code, "BigInt(_dv.getInt8((");  js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, "));\n")
			case 0x31: js_str(&code, "BigInt(_dv.getUint8(("); js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, "));\n")
			case 0x32: js_str(&code, "BigInt(_dv.getInt16(("); js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",true));\n")
			case 0x33: js_str(&code, "BigInt(_dv.getUint16((");js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",true));\n")
			case 0x34: js_str(&code, "BigInt(_dv.getInt32(("); js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",true));\n")
			case 0x35: js_str(&code, "BigInt(_dv.getUint32((");js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",true));\n")
			}

		case 0x36 ..= 0x3E: // memory stores
			ma, merr := read_memarg(&r)
			if merr != .None { return merr }
			if ma.mem_idx != 0 {
				err_msg^ = strings.clone("multi-memory is not supported by to-js")
				return .Unsupported_Opcode
			}
			a := sp - 2
			v := sp - 1
			sp -= 2
			switch op {
			case 0x36: js_str(&code, "_dv.setInt32((");    js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ","); js_slot(&code, v); js_str(&code, ",true);\n")
			case 0x37: js_str(&code, "_dv.setBigInt64(("); js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ","); js_slot(&code, v); js_str(&code, ",true);\n")
			case 0x38: js_str(&code, "_dv.setFloat32((");  js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ","); js_slot(&code, v); js_str(&code, ",true);\n")
			case 0x39: js_str(&code, "_dv.setFloat64((");  js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ","); js_slot(&code, v); js_str(&code, ",true);\n")
			case 0x3A: js_str(&code, "_dv.setUint8((");    js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ","); js_slot(&code, v); js_str(&code, "&255);\n")
			case 0x3B: js_str(&code, "_dv.setUint16((");   js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ","); js_slot(&code, v); js_str(&code, "&65535,true);\n")
			case 0x3C: js_str(&code, "_dv.setUint8((");    js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",Number("); js_slot(&code, v); js_str(&code, "&255n));\n")
			case 0x3D: js_str(&code, "_dv.setUint16((");   js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",Number("); js_slot(&code, v); js_str(&code, "&65535n),true);\n")
			case 0x3E: js_str(&code, "_dv.setInt32((");    js_slot(&code, a); js_str(&code, ">>>0)+"); js_u64(&code, ma.offset); js_str(&code, ",Number(BigInt.asIntN(32,"); js_slot(&code, v); js_str(&code, ")),true);\n")
			}

		case 0x3F: // memory.size
			mi, merr := read_uleb32(&r)
			if merr != .None { return merr }
			if mi != 0 { err_msg^ = strings.clone("multi-memory is not supported by to-js"); return .Unsupported_Opcode }
			js_slot(&code, sp); js_str(&code, "=_buf.byteLength>>>16;\n")
			bump_sp(&sp, &max_sp, 1)

		case 0x40: // memory.grow
			mi, merr := read_uleb32(&r)
			if merr != .None { return merr }
			if mi != 0 { err_msg^ = strings.clone("multi-memory is not supported by to-js"); return .Unsupported_Opcode }
			js_slot(&code, sp - 1); js_str(&code, "=_memGrow("); js_slot(&code, sp - 1); js_str(&code, ");\n")

		case 0x41: // i32.const
			v, verr := read_sleb32(&r)
			if verr != .None { return verr }
			js_slot(&code, sp); js_str(&code, "="); js_int(&code, i64(v)); js_str(&code, ";\n")
			bump_sp(&sp, &max_sp, 1)

		case 0x42: // i64.const
			v, verr := read_sleb64(&r)
			if verr != .None { return verr }
			js_slot(&code, sp); js_str(&code, "="); js_int(&code, v); js_str(&code, "n;\n")
			bump_sp(&sp, &max_sp, 1)

		case 0x43: // f32.const
			bs, berr := read_bytes(&r, 4)
			if berr != .None { return berr }
			bits, _ := endian.get_u32(bs, .Little)
			js_slot(&code, sp); js_str(&code, "=")
			if bits == 0 {
				js_str(&code, "0;\n")
			} else if bits == 0x80000000 {
				js_str(&code, "-0;\n")
			} else if bits == 0x3F800000 {
				js_str(&code, "1;\n")
			} else {
				js_str(&code, "_f32b("); js_hex32(&code, bits); js_str(&code, ");\n")
			}
			bump_sp(&sp, &max_sp, 1)

		case 0x44: // f64.const
			bs, berr := read_bytes(&r, 8)
			if berr != .None { return berr }
			lo, _ := endian.get_u32(bs[0:4], .Little)
			hi, _ := endian.get_u32(bs[4:8], .Little)
			js_slot(&code, sp); js_str(&code, "=")
			if lo == 0 && hi == 0 {
				js_str(&code, "0;\n")
			} else if lo == 0 && hi == 0x80000000 {
				js_str(&code, "-0;\n")
			} else {
				js_str(&code, "_f64b("); js_hex32(&code, lo); js_str(&code, ","); js_hex32(&code, hi); js_str(&code, ");\n")
			}
			bump_sp(&sp, &max_sp, 1)

		// --- Comparisons ---
		case 0x45: js_slot(&code, sp - 1); js_str(&code, "="); js_slot(&code, sp - 1); js_str(&code, "===0?1:0;\n")
		case 0x46: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "==="); js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x47: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "!=="); js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x48: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "<");   js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x49: js_slot(&code, sp - 2); js_str(&code, "=("); js_slot(&code, sp - 2); js_str(&code, ">>>0)<(");  js_slot(&code, sp - 1); js_str(&code, ">>>0)?1:0;\n"); sp -= 1
		case 0x4A: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, ">");   js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x4B: js_slot(&code, sp - 2); js_str(&code, "=("); js_slot(&code, sp - 2); js_str(&code, ">>>0)>(");  js_slot(&code, sp - 1); js_str(&code, ">>>0)?1:0;\n"); sp -= 1
		case 0x4C: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "<=");  js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x4D: js_slot(&code, sp - 2); js_str(&code, "=("); js_slot(&code, sp - 2); js_str(&code, ">>>0)<=("); js_slot(&code, sp - 1); js_str(&code, ">>>0)?1:0;\n"); sp -= 1
		case 0x4E: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, ">=");  js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x4F: js_slot(&code, sp - 2); js_str(&code, "=("); js_slot(&code, sp - 2); js_str(&code, ">>>0)>=("); js_slot(&code, sp - 1); js_str(&code, ">>>0)?1:0;\n"); sp -= 1

		case 0x50: js_slot(&code, sp - 1); js_str(&code, "="); js_slot(&code, sp - 1); js_str(&code, "===0n?1:0;\n")
		case 0x51: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "==="); js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x52: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "!=="); js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x53: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "<");   js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x54: js_slot(&code, sp - 2); js_str(&code, "=BigInt.asUintN(64,"); js_slot(&code, sp - 2); js_str(&code, ")<BigInt.asUintN(64,");  js_slot(&code, sp - 1); js_str(&code, ")?1:0;\n"); sp -= 1
		case 0x55: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, ">");   js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x56: js_slot(&code, sp - 2); js_str(&code, "=BigInt.asUintN(64,"); js_slot(&code, sp - 2); js_str(&code, ")>BigInt.asUintN(64,");  js_slot(&code, sp - 1); js_str(&code, ")?1:0;\n"); sp -= 1
		case 0x57: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "<=");  js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x58: js_slot(&code, sp - 2); js_str(&code, "=BigInt.asUintN(64,"); js_slot(&code, sp - 2); js_str(&code, ")<=BigInt.asUintN(64,"); js_slot(&code, sp - 1); js_str(&code, ")?1:0;\n"); sp -= 1
		case 0x59: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, ">=");  js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x5A: js_slot(&code, sp - 2); js_str(&code, "=BigInt.asUintN(64,"); js_slot(&code, sp - 2); js_str(&code, ")>=BigInt.asUintN(64,"); js_slot(&code, sp - 1); js_str(&code, ")?1:0;\n"); sp -= 1

		case 0x5B, 0x61: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "==="); js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x5C, 0x62: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "!=="); js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x5D, 0x63: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "<");   js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x5E, 0x64: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, ">");   js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x5F, 0x65: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "<=");  js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1
		case 0x60, 0x66: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, ">=");  js_slot(&code, sp - 1); js_str(&code, "?1:0;\n"); sp -= 1

		// --- i32 numeric ---
		case 0x67: js_slot(&code, sp - 1); js_str(&code, "=Math.clz32("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0x68: js_slot(&code, sp - 1); js_str(&code, "=_ctz32(");     js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0x69: js_slot(&code, sp - 1); js_str(&code, "=_pop32(");     js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0x6A: js_slot(&code, sp - 2); js_str(&code, "=("); js_slot(&code, sp - 2); js_str(&code, "+"); js_slot(&code, sp - 1); js_str(&code, ")|0;\n"); sp -= 1
		case 0x6B: js_slot(&code, sp - 2); js_str(&code, "=("); js_slot(&code, sp - 2); js_str(&code, "-"); js_slot(&code, sp - 1); js_str(&code, ")|0;\n"); sp -= 1
		case 0x6C: js_slot(&code, sp - 2); js_str(&code, "=Math.imul("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x6D: js_slot(&code, sp - 2); js_str(&code, "=_div32s("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x6E: js_slot(&code, sp - 2); js_str(&code, "=_div32u("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x6F: js_slot(&code, sp - 2); js_str(&code, "=_rem32s("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x70: js_slot(&code, sp - 2); js_str(&code, "=_rem32u("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x71: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "&");   js_slot(&code, sp - 1); js_str(&code, ";\n"); sp -= 1
		case 0x72: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "|");   js_slot(&code, sp - 1); js_str(&code, ";\n"); sp -= 1
		case 0x73: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "^");   js_slot(&code, sp - 1); js_str(&code, ";\n"); sp -= 1
		case 0x74: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "<<");  js_slot(&code, sp - 1); js_str(&code, ";\n"); sp -= 1
		case 0x75: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, ">>");  js_slot(&code, sp - 1); js_str(&code, ";\n"); sp -= 1
		case 0x76: js_slot(&code, sp - 2); js_str(&code, "=("); js_slot(&code, sp - 2); js_str(&code, ">>>"); js_slot(&code, sp - 1); js_str(&code, ")|0;\n"); sp -= 1
		case 0x77: js_slot(&code, sp - 2); js_str(&code, "=_rotl32("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x78: js_slot(&code, sp - 2); js_str(&code, "=_rotr32("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1

		// --- i64 numeric ---
		case 0x79: js_slot(&code, sp - 1); js_str(&code, "=_clz64("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0x7A: js_slot(&code, sp - 1); js_str(&code, "=_ctz64("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0x7B: js_slot(&code, sp - 1); js_str(&code, "=_pop64("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0x7C: js_slot(&code, sp - 2); js_str(&code, "=BigInt.asIntN(64,"); js_slot(&code, sp - 2); js_str(&code, "+"); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x7D: js_slot(&code, sp - 2); js_str(&code, "=BigInt.asIntN(64,"); js_slot(&code, sp - 2); js_str(&code, "-"); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x7E: js_slot(&code, sp - 2); js_str(&code, "=BigInt.asIntN(64,"); js_slot(&code, sp - 2); js_str(&code, "*"); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x7F: js_slot(&code, sp - 2); js_str(&code, "=_div64s("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x80: js_slot(&code, sp - 2); js_str(&code, "=_div64u("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x81: js_slot(&code, sp - 2); js_str(&code, "=_rem64s("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x82: js_slot(&code, sp - 2); js_str(&code, "=_rem64u("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x83: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "&"); js_slot(&code, sp - 1); js_str(&code, ";\n"); sp -= 1
		case 0x84: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "|"); js_slot(&code, sp - 1); js_str(&code, ";\n"); sp -= 1
		case 0x85: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "^"); js_slot(&code, sp - 1); js_str(&code, ";\n"); sp -= 1
		case 0x86: js_slot(&code, sp - 2); js_str(&code, "=BigInt.asIntN(64,"); js_slot(&code, sp - 2); js_str(&code, "<<("); js_slot(&code, sp - 1); js_str(&code, "&63n));\n"); sp -= 1
		case 0x87: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, ">>("); js_slot(&code, sp - 1); js_str(&code, "&63n);\n"); sp -= 1
		case 0x88: js_slot(&code, sp - 2); js_str(&code, "=BigInt.asIntN(64,BigInt.asUintN(64,"); js_slot(&code, sp - 2); js_str(&code, ")>>("); js_slot(&code, sp - 1); js_str(&code, "&63n));\n"); sp -= 1
		case 0x89: js_slot(&code, sp - 2); js_str(&code, "=_rotl64("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x8A: js_slot(&code, sp - 2); js_str(&code, "=_rotr64("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1

		// --- f32 numeric ---
		case 0x8B: js_slot(&code, sp - 1); js_str(&code, "=Math.fround(Math.abs(");   js_slot(&code, sp - 1); js_str(&code, "));\n")
		case 0x8C: js_slot(&code, sp - 1); js_str(&code, "=Math.fround(-");           js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0x8D: js_slot(&code, sp - 1); js_str(&code, "=Math.fround(Math.ceil(");  js_slot(&code, sp - 1); js_str(&code, "));\n")
		case 0x8E: js_slot(&code, sp - 1); js_str(&code, "=Math.fround(Math.floor("); js_slot(&code, sp - 1); js_str(&code, "));\n")
		case 0x8F: js_slot(&code, sp - 1); js_str(&code, "=Math.fround(Math.trunc("); js_slot(&code, sp - 1); js_str(&code, "));\n")
		case 0x90: js_slot(&code, sp - 1); js_str(&code, "=Math.fround(_nearest(");   js_slot(&code, sp - 1); js_str(&code, "));\n")
		case 0x91: js_slot(&code, sp - 1); js_str(&code, "=Math.fround(Math.sqrt(");  js_slot(&code, sp - 1); js_str(&code, "));\n")
		case 0x92: js_slot(&code, sp - 2); js_str(&code, "=Math.fround("); js_slot(&code, sp - 2); js_str(&code, "+"); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x93: js_slot(&code, sp - 2); js_str(&code, "=Math.fround("); js_slot(&code, sp - 2); js_str(&code, "-"); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x94: js_slot(&code, sp - 2); js_str(&code, "=Math.fround("); js_slot(&code, sp - 2); js_str(&code, "*"); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x95: js_slot(&code, sp - 2); js_str(&code, "=Math.fround("); js_slot(&code, sp - 2); js_str(&code, "/"); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0x96: js_slot(&code, sp - 2); js_str(&code, "=Math.fround(_fmin("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, "));\n"); sp -= 1
		case 0x97: js_slot(&code, sp - 2); js_str(&code, "=Math.fround(_fmax("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, "));\n"); sp -= 1
		case 0x98: js_slot(&code, sp - 2); js_str(&code, "=_copysign32("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1

		// --- f64 numeric ---
		case 0x99: js_slot(&code, sp - 1); js_str(&code, "=Math.abs(");   js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0x9A: js_slot(&code, sp - 1); js_str(&code, "=-");           js_slot(&code, sp - 1); js_str(&code, ";\n")
		case 0x9B: js_slot(&code, sp - 1); js_str(&code, "=Math.ceil(");  js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0x9C: js_slot(&code, sp - 1); js_str(&code, "=Math.floor("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0x9D: js_slot(&code, sp - 1); js_str(&code, "=Math.trunc("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0x9E: js_slot(&code, sp - 1); js_str(&code, "=_nearest(");   js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0x9F: js_slot(&code, sp - 1); js_str(&code, "=Math.sqrt(");  js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xA0: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "+"); js_slot(&code, sp - 1); js_str(&code, ";\n"); sp -= 1
		case 0xA1: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "-"); js_slot(&code, sp - 1); js_str(&code, ";\n"); sp -= 1
		case 0xA2: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "*"); js_slot(&code, sp - 1); js_str(&code, ";\n"); sp -= 1
		case 0xA3: js_slot(&code, sp - 2); js_str(&code, "="); js_slot(&code, sp - 2); js_str(&code, "/"); js_slot(&code, sp - 1); js_str(&code, ";\n"); sp -= 1
		case 0xA4: js_slot(&code, sp - 2); js_str(&code, "=_fmin("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0xA5: js_slot(&code, sp - 2); js_str(&code, "=_fmax("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1
		case 0xA6: js_slot(&code, sp - 2); js_str(&code, "=_copysign64("); js_slot(&code, sp - 2); js_str(&code, ","); js_slot(&code, sp - 1); js_str(&code, ");\n"); sp -= 1

		// --- Conversions & Reinterprets ---
		case 0xA7: js_slot(&code, sp - 1); js_str(&code, "=Number(BigInt.asIntN(32,"); js_slot(&code, sp - 1); js_str(&code, "));\n")
		case 0xA8: js_slot(&code, sp - 1); js_str(&code, "=_truncI32S("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xA9: js_slot(&code, sp - 1); js_str(&code, "=_truncI32U("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xAA: js_slot(&code, sp - 1); js_str(&code, "=_truncI32S("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xAB: js_slot(&code, sp - 1); js_str(&code, "=_truncI32U("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xAC: js_slot(&code, sp - 1); js_str(&code, "=BigInt("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xAD: js_slot(&code, sp - 1); js_str(&code, "=BigInt("); js_slot(&code, sp - 1); js_str(&code, ">>>0);\n")
		case 0xAE: js_slot(&code, sp - 1); js_str(&code, "=_truncI64S("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xAF: js_slot(&code, sp - 1); js_str(&code, "=_truncI64U("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xB0: js_slot(&code, sp - 1); js_str(&code, "=_truncI64S("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xB1: js_slot(&code, sp - 1); js_str(&code, "=_truncI64U("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xB2: js_slot(&code, sp - 1); js_str(&code, "=Math.fround("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xB3: js_slot(&code, sp - 1); js_str(&code, "=Math.fround("); js_slot(&code, sp - 1); js_str(&code, ">>>0);\n")
		case 0xB4: js_slot(&code, sp - 1); js_str(&code, "=_f32FromS64("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xB5: js_slot(&code, sp - 1); js_str(&code, "=_f32FromU64("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xB6: js_slot(&code, sp - 1); js_str(&code, "=Math.fround("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xB7: // f64.convert_i32_s (already exact JS number)
		case 0xB8: js_slot(&code, sp - 1); js_str(&code, "="); js_slot(&code, sp - 1); js_str(&code, ">>>0;\n")
		case 0xB9: js_slot(&code, sp - 1); js_str(&code, "=Number("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xBA: js_slot(&code, sp - 1); js_str(&code, "=Number(BigInt.asUintN(64,"); js_slot(&code, sp - 1); js_str(&code, "));\n")
		case 0xBB: // f64.promote_f32 (JS number is already f64!)
		case 0xBC: js_slot(&code, sp - 1); js_str(&code, "=_i32ReF32("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xBD: js_slot(&code, sp - 1); js_str(&code, "=_i64ReF64("); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xBE: js_slot(&code, sp - 1); js_str(&code, "=_f32b(");     js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xBF: js_slot(&code, sp - 1); js_str(&code, "=_f64ReI64("); js_slot(&code, sp - 1); js_str(&code, ");\n")

		// --- Sign-extension ops (0xC0..0xC4) ---
		case 0xC0: js_slot(&code, sp - 1); js_str(&code, "=("); js_slot(&code, sp - 1); js_str(&code, "<<24)>>24;\n")
		case 0xC1: js_slot(&code, sp - 1); js_str(&code, "=("); js_slot(&code, sp - 1); js_str(&code, "<<16)>>16;\n")
		case 0xC2: js_slot(&code, sp - 1); js_str(&code, "=BigInt.asIntN(8,");  js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xC3: js_slot(&code, sp - 1); js_str(&code, "=BigInt.asIntN(16,"); js_slot(&code, sp - 1); js_str(&code, ");\n")
		case 0xC4: js_slot(&code, sp - 1); js_str(&code, "=BigInt.asIntN(32,"); js_slot(&code, sp - 1); js_str(&code, ");\n")

		// --- Reference ops (MVP + ref.null/ref.is_null/ref.func) ---
		case 0xD0:
			_, herr := read_sleb33(&r)
			if herr != .None { return herr }
			js_slot(&code, sp); js_str(&code, "=null;\n")
			bump_sp(&sp, &max_sp, 1)
		case 0xD1:
			js_slot(&code, sp - 1); js_str(&code, "="); js_slot(&code, sp - 1); js_str(&code, "===null?1:0;\n")
		case 0xD2:
			fi, ferr := read_uleb32(&r)
			if ferr != .None { return ferr }
			js_slot(&code, sp); js_str(&code, "=_f"); js_u64(&code, u64(fi)); js_str(&code, ";\n")
			bump_sp(&sp, &max_sp, 1)

		// --- 0xFC prefix: saturating trunc + bulk memory ---
		case 0xFC:
			sub, serr := read_uleb32(&r)
			if serr != .None { return serr }
			switch sub {
			case 0, 2: js_slot(&code, sp - 1); js_str(&code, "=_truncSatI32S("); js_slot(&code, sp - 1); js_str(&code, ");\n")
			case 1, 3: js_slot(&code, sp - 1); js_str(&code, "=_truncSatI32U("); js_slot(&code, sp - 1); js_str(&code, ");\n")
			case 4, 6: js_slot(&code, sp - 1); js_str(&code, "=_truncSatI64S("); js_slot(&code, sp - 1); js_str(&code, ");\n")
			case 5, 7: js_slot(&code, sp - 1); js_str(&code, "=_truncSatI64U("); js_slot(&code, sp - 1); js_str(&code, ");\n")
			case 8: // memory.init dataidx memidx
				didx, e1 := read_uleb32(&r)
				midx, e2 := read_uleb32(&r)
				if e1 != .None || e2 != .None { return .Unexpected_EOF }
				if midx != 0 { err_msg^ = strings.clone("multi-memory is not supported by to-js"); return .Unsupported_Opcode }
				js_str(&code, "_memInit("); js_u64(&code, u64(didx)); js_str(&code, ","); js_slot(&code, sp - 3); js_str(&code, ">>>0,"); js_slot(&code, sp - 2); js_str(&code, ">>>0,"); js_slot(&code, sp - 1); js_str(&code, ">>>0);\n")
				sp -= 3
			case 9: // data.drop dataidx
				didx, e1 := read_uleb32(&r)
				if e1 != .None { return e1 }
				js_str(&code, "_pData["); js_u64(&code, u64(didx)); js_str(&code, "]=null;\n")
			case 10: // memory.copy dst src
				dm, e1 := read_uleb32(&r)
				sm, e2 := read_uleb32(&r)
				if e1 != .None || e2 != .None { return .Unexpected_EOF }
				if dm != 0 || sm != 0 { err_msg^ = strings.clone("multi-memory is not supported by to-js"); return .Unsupported_Opcode }
				js_str(&code, "_memCopy("); js_slot(&code, sp - 3); js_str(&code, ">>>0,"); js_slot(&code, sp - 2); js_str(&code, ">>>0,"); js_slot(&code, sp - 1); js_str(&code, ">>>0);\n")
				sp -= 3
			case 11: // memory.fill memidx
				mi, e1 := read_uleb32(&r)
				if e1 != .None { return e1 }
				if mi != 0 { err_msg^ = strings.clone("multi-memory is not supported by to-js"); return .Unsupported_Opcode }
				js_str(&code, "_memFill("); js_slot(&code, sp - 3); js_str(&code, ">>>0,"); js_slot(&code, sp - 2); js_str(&code, "&255,"); js_slot(&code, sp - 1); js_str(&code, ">>>0);\n")
				sp -= 3
			case 14: // table.copy dst src
				dt, e1 := read_uleb32(&r)
				st, e2 := read_uleb32(&r)
				if e1 != .None || e2 != .None { return .Unexpected_EOF }
				js_str(&code, "{const _n="); js_slot(&code, sp - 1); js_str(&code, ">>>0,_s="); js_slot(&code, sp - 2); js_str(&code, ">>>0,_d="); js_slot(&code, sp - 3); js_str(&code, ">>>0;")
				js_str(&code, "const _cp=_tbl"); js_u64(&code, u64(st)); js_str(&code, ".slice(_s,_s+_n);")
				js_str(&code, "for(let _i=0;_i<_n;_i++)_tbl"); js_u64(&code, u64(dt)); js_str(&code, "[_d+_i]=_cp[_i];}\n")
				sp -= 3
			case 15: // table.grow tableidx: [init_val, delta] -> [old_size]
				ti2, e1 := read_uleb32(&r)
				if e1 != .None { return e1 }
				js_str(&code, "{const _d="); js_slot(&code, sp - 1); js_str(&code, ">>>0,_v="); js_slot(&code, sp - 2); js_str(&code, ",_o=_tbl"); js_u64(&code, u64(ti2)); js_str(&code, ".length;")
				js_str(&code, "for(let _i=0;_i<_d;_i++)_tbl"); js_u64(&code, u64(ti2)); js_str(&code, ".push(_v);")
				js_slot(&code, sp - 2); js_str(&code, "=_o|0;}\n")
				sp -= 1
			case 16: // table.size tableidx: [] -> [size]
				ti2, e1 := read_uleb32(&r)
				if e1 != .None { return e1 }
				js_slot(&code, sp); js_str(&code, "=_tbl"); js_u64(&code, u64(ti2)); js_str(&code, ".length|0;\n")
				bump_sp(&sp, &max_sp, 1)
			case 17: // table.fill tableidx: [i, val, n] -> []
				ti2, e1 := read_uleb32(&r)
				if e1 != .None { return e1 }
				js_str(&code, "{const _n="); js_slot(&code, sp - 1); js_str(&code, ">>>0,_v="); js_slot(&code, sp - 2); js_str(&code, ",_d="); js_slot(&code, sp - 3); js_str(&code, ">>>0;")
				js_str(&code, "for(let _i=0;_i<_n;_i++)_tbl"); js_u64(&code, u64(ti2)); js_str(&code, "[_d+_i]=_v;}\n")
				sp -= 3
			case:
				err_msg^ = js_hex_byte_str("unsupported 0xFC sub-opcode ", u8(sub), " in to-js")
				return .Unsupported_Opcode
			}

		case 0xFD:
			err_msg^ = strings.clone("v128 SIMD proposal (0xFD) is not supported by synchronous pure-JS compiler")
			return .Unsupported_Opcode
		case 0xFE:
			err_msg^ = strings.clone("threads/atomics proposal (0xFE) is not supported by synchronous pure-JS compiler")
			return .Unsupported_Opcode
		case 0x06, 0x07, 0x08, 0x09, 0x0A, 0x18, 0x19, 0x1F:
			err_msg^ = strings.clone("exception-handling proposal is not supported by synchronous pure-JS compiler")
			return .Unsupported_Opcode
		case:
			err_msg^ = js_hex_byte_str("unsupported opcode ", op, " in to-js")
			return .Unsupported_Opcode
		}
	}

	// Emit function header + locals + stack slots + compiled body.
	js_str(out, "function _f"); js_u64(out, u64(fidx)); js_str(out, "(")
	for p in 0 ..< n_params {
		if p > 0 { js_str(out, ",") }
		js_local(out, u32(p))
	}
	js_str(out, "){\n")
	if len(local_types) > 0 {
		js_str(out, "let ")
		for vt, li in local_types {
			if li > 0 { js_str(out, ",") }
			js_local(out, u32(n_params + li))
			if vt == 0x7E { js_str(out, "=0n") }
			else if vt == 0x70 || vt == 0x6F { js_str(out, "=null") }
			else { js_str(out, "=0") }
		}
		js_str(out, ";\n")
	}
	if max_sp > 0 {
		js_str(out, "let ")
		for si in 0 ..< max_sp {
			if si > 0 { js_str(out, ",") }
			js_slot(out, si)
		}
		js_str(out, ";\n")
	}
	append(out, ..code[:])
	js_str(out, "}\n")
	js_str(out, "_f"); js_u64(out, u64(fidx)); js_str(out, "._sig="); js_u64(out, u64(canon_type[ti])); js_str(out, ";\n")
	return .None
}

// Compile a Wasm module into a zero-dependency, synchronous ESM JS module.
compile_module_to_js :: proc(
	m: ^Module,
	opts := To_Js_Options{tight_memory = true},
	allocator := context.allocator,
) -> (js_out: string, rep: To_Js_Report, err: Error) {
	context.allocator = allocator
	rep = To_Js_Report{
		orig_bytes   = m.total_bytes,
		func_count   = len(m.codes),
		import_count = len(m.imports),
		export_count = len(m.exports),
	}

	// Fail closed on tags / EH / unsupported types.
	if len(m.tags) > 0 || m.n_tag_imports > 0 {
		rep.error_msg = strings.clone("exception-handling tags are not supported by to-js")
		return "", rep, .Unsupported_Opcode
	}
	for t in m.types {
		for vt in t.params {
			if vt == 0x7B {
				rep.error_msg = strings.clone("v128 SIMD signature is not supported by to-js")
				return "", rep, .Unsupported_Opcode
			}
		}
		for vt in t.results {
			if vt == 0x7B {
				rep.error_msg = strings.clone("v128 SIMD signature is not supported by to-js")
				return "", rep, .Unsupported_Opcode
			}
		}
	}

	// Canonicalize function types for indirect call signature checks.
	canon_type := make([]u32, len(m.types))
	defer delete(canon_type)
	cmap := make(map[string]u32)
	defer delete(cmap)
	n_canon: u32 = 0
	for t, ti in m.types {
		k := string(t.raw)
		if cid, ok := cmap[k]; ok {
			canon_type[ti] = cid
		} else {
			cmap[k] = n_canon
			canon_type[ti] = n_canon
			n_canon += 1
		}
	}

	// Quick scan for memory.size / memory.grow usage.
	uses_mem_pages := false
	for body in m.codes {
		eo, serr := skip_locals(body)
		if serr != .None { return "", rep, serr }
		sr := reader_init(body[eo:])
		for reader_remaining(&sr) > 0 {
			op, oerr := step_instruction(&sr)
			if oerr != .None { return "", rep, oerr }
			if op == 0x3F || op == 0x40 { uses_mem_pages = true }
		}
	}
	rep.uses_mem_pages = uses_mem_pages

	// Determine memory configuration.
	has_mem := m.has_memory || m.n_memory_imports > 0
	mem_is_import, _, mem_min_pages, mem_max_pages, mem_has_max, _ := read_memory0_limits(m)
	if has_mem {
		rep.wasm_min_bytes = mem_min_pages * 65536
	}
	_, active_data_max, _ := compute_active_data_bounds(m)

	// Tight zero-page ArrayBuffer sizing when memory.size / memory.grow are unused!
	// For single-page micro-Wasm modules (min_pages == 1), avoid forced 64 KB allocation
	// whenever active data, stack globals, and code memory-address constants fit well below 64 KB.
	// Multi-page modules preserve `min_pages * 65536` so zero-trimmed `.bss` buffers always fit
	// (run `wasmshake defrag` beforehand to compact multi-page RAM!).
	js_init_bytes: u64 = 0
	if has_mem && !mem_is_import {
		if uses_mem_pages || !opts.tight_memory || mem_min_pages > 1 {
			js_init_bytes = mem_min_pages * 65536
		} else if mem_min_pages == 1 {
			needed := active_data_max
			for g in m.globals {
				if len(g.valtype) == 1 && g.valtype[0] == 0x7F {
					if v, ok := eval_const_i32_expr(g.init_expr); ok && v > 0 {
						vu := u64(u32(v))
						if vu <= 65536 && vu > needed { needed = vu }
					}
				}
			}
			// Also check i32.const / memarg.offset constants in code that could point into .bss.
			for body in m.codes {
				eo, serr := skip_locals(body)
				if serr != .None { continue }
				sr := reader_init(body[eo:])
				for reader_remaining(&sr) > 0 {
					ip := sr.pos
					op, oerr := step_instruction(&sr)
					if oerr != .None { break }
					if op == 0x41 {
						cr := reader_init(body[eo + ip + 1 : eo + sr.pos])
						if v, ve := read_sleb32(&cr); ve == .None && v >= 256 && v < 65536 {
							if u64(v) + 1024 > needed { needed = u64(v) + 1024 }
						}
					} else if op >= 0x28 && op <= 0x3E {
						mr := reader_init(body[eo + ip + 1 : eo + sr.pos])
						if ma, me := read_memarg(&mr); me == .None && ma.offset < 65536 {
							if ma.offset + 16 > needed { needed = ma.offset + 16 }
						}
					}
				}
			}
			if needed < 4096 { needed = 4096 }
			needed = (needed + 63) & ~u64(63)
			if needed > 65536 { needed = 65536 }
			js_init_bytes = needed
		}
	}
	rep.js_initial_bytes = js_init_bytes

	// Compile all defined functions first (so fail-closed happens cleanly before emitting output).
	funcs_buf := make([dynamic]u8, 0, max(m.total_bytes * 4, 1024))
	defer delete(funcs_buf)
	for di in 0 ..< len(m.codes) {
		ferr := compile_func_to_js(m, di, canon_type, &funcs_buf, &rep.error_msg)
		if ferr != .None {
			return "", rep, ferr
		}
	}

	out := make([dynamic]u8, 0, len(funcs_buf) + 4096, allocator)
	js_str(&out, "// Auto-generated by WasmShake to-js — Zero-Wasm Synchronous Pure-JS Module\n")
	js_str(&out, "// CSP-safe: executes with zero WebAssembly API usage (globalThis.WebAssembly = undefined)\n\n")

	// Compact runtime helper block (bit-exact IEEE-754 + trapping div/trunc + pure-JS base64).
	js_str(&out, `const _sb = new ArrayBuffer(8);
const _sdv = new DataView(_sb);
function _trap(m) { throw new Error("wasm trap: " + m); }
function _f32b(u) { _sdv.setUint32(0, u >>> 0, true); return _sdv.getFloat32(0, true); }
function _i32ReF32(f) { _sdv.setFloat32(0, f, true); return _sdv.getInt32(0, true); }
function _f64b(lo, hi) { _sdv.setUint32(0, lo >>> 0, true); _sdv.setUint32(4, hi >>> 0, true); return _sdv.getFloat64(0, true); }
function _i64ReF64(f) { _sdv.setFloat64(0, f, true); return _sdv.getBigInt64(0, true); }
function _f64ReI64(x) { _sdv.setBigInt64(0, x, true); return _sdv.getFloat64(0, true); }
function _ctz32(x) { x |= 0; return x === 0 ? 32 : 31 - Math.clz32(x & -x); }
function _pop32(x) { x = x - ((x >>> 1) & 0x55555555); x = (x & 0x33333333) + ((x >>> 2) & 0x33333333); return (Math.imul((x + (x >>> 4)) & 0x0f0f0f0f, 0x01010101)) >>> 24; }
function _rotl32(a, b) { const k = b & 31; return ((a << k) | (a >>> (32 - k))) | 0; }
function _rotr32(a, b) { const k = b & 31; return ((a >>> k) | (a << (32 - k))) | 0; }
function _div32s(a, b) { if (b === 0) _trap("integer divide by zero"); if (a === -2147483648 && b === -1) _trap("integer overflow"); return (a / b) | 0; }
function _div32u(a, b) { if (b === 0) _trap("integer divide by zero"); return ((a >>> 0) / (b >>> 0)) | 0; }
function _rem32s(a, b) { if (b === 0) _trap("integer divide by zero"); return (a % b) | 0; }
function _rem32u(a, b) { if (b === 0) _trap("integer divide by zero"); return ((a >>> 0) % (b >>> 0)) | 0; }
function _clz64(x) { let u = BigInt.asUintN(64, x); if (u === 0n) return 64n; const hi = Number(u >> 32n); return BigInt(hi !== 0 ? Math.clz32(hi) : 32 + Math.clz32(Number(u & 0xffffffffn))); }
function _ctz64(x) { let u = BigInt.asUintN(64, x); if (u === 0n) return 64n; const lo = Number(u & 0xffffffffn); return BigInt(lo !== 0 ? _ctz32(lo) : 32 + _ctz32(Number(u >> 32n))); }
function _pop64(x) { let u = BigInt.asUintN(64, x); return BigInt(_pop32(Number(u & 0xffffffffn)) + _pop32(Number(u >> 32n))); }
function _rotl64(a, b) { const k = b & 63n; const u = BigInt.asUintN(64, a); return BigInt.asIntN(64, (u << k) | (u >> (64n - k))); }
function _rotr64(a, b) { const k = b & 63n; const u = BigInt.asUintN(64, a); return BigInt.asIntN(64, (u >> k) | (u << (64n - k))); }
function _div64s(a, b) { if (b === 0n) _trap("integer divide by zero"); if (a === -9223372036854775808n && b === -1n) _trap("integer overflow"); return BigInt.asIntN(64, a / b); }
function _div64u(a, b) { if (b === 0n) _trap("integer divide by zero"); return BigInt.asIntN(64, BigInt.asUintN(64, a) / BigInt.asUintN(64, b)); }
function _rem64s(a, b) { if (b === 0n) _trap("integer divide by zero"); return BigInt.asIntN(64, a % b); }
function _rem64u(a, b) { if (b === 0n) _trap("integer divide by zero"); return BigInt.asIntN(64, BigInt.asUintN(64, a) % BigInt.asUintN(64, b)); }
function _nearest(x) { if (!Number.isFinite(x) || x === 0) return x; const r = Math.round(x); return Math.abs(x - r) === 0.5 ? (r % 2 === 0 ? r : r - 1) : r; }
function _fmin(a, b) { if (Number.isNaN(a) || Number.isNaN(b)) return NaN; if (a === 0 && b === 0) return Object.is(a, -0) || Object.is(b, -0) ? -0 : 0; return a < b ? a : b; }
function _fmax(a, b) { if (Number.isNaN(a) || Number.isNaN(b)) return NaN; if (a === 0 && b === 0) return Object.is(a, 0) || Object.is(b, 0) ? 0 : -0; return a > b ? a : b; }
function _copysign32(a, b) { return _f32b((_i32ReF32(a) & 0x7fffffff) | (_i32ReF32(b) & 0x80000000)); }
function _copysign64(a, b) { _sdv.setFloat64(0, a, true); const ah = _sdv.getUint32(4, true); _sdv.setFloat64(0, b, true); const bh = _sdv.getUint32(4, true); _sdv.setFloat64(0, a, true); _sdv.setUint32(4, (ah & 0x7fffffff) | (bh & 0x80000000), true); return _sdv.getFloat64(0, true); }
function _truncI32S(x) { if (Number.isNaN(x)) _trap("invalid conversion to integer"); const t = Math.trunc(x); if (t < -2147483648 || t > 2147483647) _trap("integer overflow"); return t | 0; }
function _truncI32U(x) { if (Number.isNaN(x)) _trap("invalid conversion to integer"); const t = Math.trunc(x); if (t < 0 || t > 4294967295) _trap("integer overflow"); return t | 0; }
function _truncI64S(x) { if (Number.isNaN(x)) _trap("invalid conversion to integer"); const t = Math.trunc(x); if (t < -9223372036854775808 || t >= 9223372036854775808) _trap("integer overflow"); return BigInt(t); }
function _truncI64U(x) { if (Number.isNaN(x)) _trap("invalid conversion to integer"); const t = Math.trunc(x); if (t < 0 || t >= 18446744073709551616) _trap("integer overflow"); return BigInt.asIntN(64, BigInt(t)); }
function _truncSatI32S(x) { if (Number.isNaN(x)) return 0; if (x >= 2147483647) return 2147483647; if (x <= -2147483648) return -2147483648; return Math.trunc(x) | 0; }
function _truncSatI32U(x) { if (Number.isNaN(x) || x <= 0) return 0; if (x >= 4294967295) return -1; return Math.trunc(x) | 0; }
function _truncSatI64S(x) { if (Number.isNaN(x)) return 0n; if (x >= 9223372036854775808) return 9223372036854775807n; if (x <= -9223372036854775808) return -9223372036854775808n; return BigInt(Math.trunc(x)); }
function _truncSatI64U(x) { if (Number.isNaN(x) || x <= 0) return 0n; if (x >= 18446744073709551616) return -1n; return BigInt.asIntN(64, BigInt(Math.trunc(x))); }
function _f32FromU64(x) { const u = BigInt.asUintN(64, x); if (u < 0x20000000000000n) return Math.fround(Number(u)); return Math.fround(Number((u >> 11n) | ((u & 0x7ffn) !== 0n ? 1n : 0n)) * 2048); }
function _f32FromS64(x) { return x < 0n ? -_f32FromU64(-x) : _f32FromU64(x); }
`)

	// Pure-JS synchronous Base64 decoder (only emitted if data segments exist).
	if len(m.datas) > 0 {
		js_str(&out, `const _B64 = new Uint8Array(128);
for (let i = 0; i < 64; i++) _B64["ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".charCodeAt(i)] = i;
function _b64(s) {
  let n = s.length;
  let pad = n > 0 && s[n - 1] === "=" ? (s[n - 2] === "=" ? 2 : 1) : 0;
  const out = new Uint8Array(((n * 3) >> 2) - pad);
  let p = 0;
  for (let i = 0; i < n; i += 4) {
    const a = _B64[s.charCodeAt(i)], b = _B64[s.charCodeAt(i + 1)], c = _B64[s.charCodeAt(i + 2)], d = _B64[s.charCodeAt(i + 3)];
    out[p++] = (a << 2) | (b >> 4);
    if (p < out.length) out[p++] = ((b & 15) << 4) | (c >> 2);
    if (p < out.length) out[p++] = ((c & 3) << 6) | d;
  }
  return out;
}
`)
	}

	js_str(&out, "\nexport function createInstance(imports = {}, options = {}) {\n")

	// 1. Bind imported functions, globals, memory, tables.
	imp_fn_idx: u32 = 0
	imp_gl_idx: u32 = 0
	imp_tb_idx: u32 = 0
	for imp in m.imports {
		switch imp.kind {
		case .Func:
			js_str(&out, "const _imp"); js_u64(&out, u64(imp_fn_idx)); js_str(&out, "=imports["); js_quoted(&out, imp.module_name); js_str(&out, "]?.["); js_quoted(&out, imp.field_name); js_str(&out, `]??(()=>_trap("missing import"));` + "\n")
			js_str(&out, "function _f"); js_u64(&out, u64(imp_fn_idx)); js_str(&out, "(..._a){")
			ift := m.types[imp.type_idx]
			if len(ift.results) == 0 {
				js_str(&out, "_imp"); js_u64(&out, u64(imp_fn_idx)); js_str(&out, "(..._a);}\n")
			} else if len(ift.results) == 1 {
				js_str(&out, "const _r=_imp"); js_u64(&out, u64(imp_fn_idx)); js_str(&out, "(..._a);return ")
				switch ift.results[0] {
				case 0x7F: js_str(&out, "_r|0;}\n")
				case 0x7E: js_str(&out, "BigInt.asIntN(64,BigInt(_r??0n));}\n")
				case 0x7D: js_str(&out, "Math.fround(_r);}\n")
				case 0x7C: js_str(&out, "+_r;}\n")
				case:      js_str(&out, "_r;}\n")
				}
			} else {
				js_str(&out, "return _imp"); js_u64(&out, u64(imp_fn_idx)); js_str(&out, "(..._a);}\n")
			}
			js_str(&out, "_f"); js_u64(&out, u64(imp_fn_idx)); js_str(&out, "._sig="); js_u64(&out, u64(canon_type[imp.type_idx])); js_str(&out, ";\n")
			imp_fn_idx += 1
		case .Global:
			js_str(&out, "let _g"); js_u64(&out, u64(imp_gl_idx)); js_str(&out, "=imports["); js_quoted(&out, imp.module_name); js_str(&out, "]?.["); js_quoted(&out, imp.field_name); js_str(&out, "];\n")
			js_str(&out, "if(_g"); js_u64(&out, u64(imp_gl_idx)); js_str(&out, "&&typeof _g"); js_u64(&out, u64(imp_gl_idx)); js_str(&out, "===\"object\"&&\"value\" in _g"); js_u64(&out, u64(imp_gl_idx)); js_str(&out, ") _g"); js_u64(&out, u64(imp_gl_idx)); js_str(&out, "=_g"); js_u64(&out, u64(imp_gl_idx)); js_str(&out, ".value;\n")
			imp_gl_idx += 1
		case .Memory:
			js_str(&out, "const _impMem=imports["); js_quoted(&out, imp.module_name); js_str(&out, "]?.["); js_quoted(&out, imp.field_name); js_str(&out, "];\n")
			js_str(&out, "let _buf=_impMem?_impMem.buffer:new ArrayBuffer("); js_u64(&out, mem_min_pages * 65536); js_str(&out, ");\n")
			js_str(&out, "let _u8=new Uint8Array(_buf),_dv=new DataView(_buf);\n")
		case .Table:
			js_str(&out, "const _tbl"); js_u64(&out, u64(imp_tb_idx)); js_str(&out, "=imports["); js_quoted(&out, imp.module_name); js_str(&out, "]?.["); js_quoted(&out, imp.field_name); js_str(&out, "]??[];\n")
			imp_tb_idx += 1
		case .Tag:
		}
	}

	// 2. Defined memory (tightly sized ArrayBuffer when zero-page applies!).
	if has_mem && !mem_is_import {
		js_str(&out, "const _initBytes=Math.max("); js_u64(&out, js_init_bytes); js_str(&out, ",options.memoryBytes|0);\n")
		js_str(&out, "let _buf=new ArrayBuffer(_initBytes);\n")
		js_str(&out, "let _u8=new Uint8Array(_buf),_dv=new DataView(_buf);\n")
	}
	if has_mem {
		js_str(&out, "const _memMax=");
		if mem_has_max { js_u64(&out, mem_max_pages) } else { js_str(&out, "65536") }
		js_str(&out, ";\n")
		js_str(&out, `function _memGrow(delta) {
  const d = delta >>> 0;
  const oldPages = _buf.byteLength >>> 16;
  if (oldPages + d > _memMax) return -1;
  const nb = new ArrayBuffer((oldPages + d) * 65536);
  new Uint8Array(nb).set(_u8);
  _buf = nb; _u8 = new Uint8Array(_buf); _dv = new DataView(_buf);
  return oldPages | 0;
}
function _memCopy(dst, src, len) {
  if (dst + len > _buf.byteLength || src + len > _buf.byteLength) _trap("out of bounds memory access");
  _u8.copyWithin(dst, src, src + len);
}
function _memFill(dst, val, len) {
  if (dst + len > _buf.byteLength) _trap("out of bounds memory access");
  _u8.fill(val, dst, dst + len);
}
const _memory = { get buffer() { return _buf; }, grow: _memGrow };
`)
	}

	// 3. Defined tables.
	for tbl, ti in m.tables {
		tidx := m.n_table_imports + u32(ti)
		js_str(&out, "const _tbl"); js_u64(&out, u64(tidx)); js_str(&out, "=new Array("); js_u64(&out, tbl.min); js_str(&out, ").fill(null);\n")
	}

	// 4. Defined globals.
	for g, gi in m.globals {
		gidx := m.n_global_imports + u32(gi)
		js_str(&out, "let _g"); js_u64(&out, u64(gidx)); js_str(&out, "=")
		if !js_emit_const_expr(&out, g.init_expr, m) {
			delete(out)
			rep.error_msg = strings.clone("unsupported global init expression in to-js")
			return "", rep, .Unsupported_Opcode
		}
		js_str(&out, ";\n")
	}

	// 5. Passive + Active Data Segments.
	if len(m.datas) > 0 {
		js_str(&out, "const _pData=new Array("); js_int(&out, i64(len(m.datas))); js_str(&out, ").fill(null);\n")
		js_str(&out, `function _memInit(di, dst, src, len) {
  const seg = _pData[di];
  if (!seg || src + len > seg.length || dst + len > _buf.byteLength) _trap("out of bounds memory.init");
  _u8.set(seg.subarray(src, src + len), dst);
}
`)
		for d, di in m.datas {
			if d.flags == 1 {
				js_str(&out, "_pData["); js_int(&out, i64(di)); js_str(&out, `]=_b64("`)
				js_base64(&out, d.bytes)
				js_str(&out, `");` + "\n")
			} else if d.flags == 0 || (d.flags == 2 && d.mem_idx == 0) {
				if len(d.bytes) > 0 {
					js_str(&out, "_u8.set(_b64(\"")
					js_base64(&out, d.bytes)
					js_str(&out, "\"),(")
					if !js_emit_const_expr(&out, d.offset_expr, m) {
						delete(out)
						rep.error_msg = strings.clone("unsupported data segment offset expression in to-js")
						return "", rep, .Unsupported_Opcode
					}
					js_str(&out, ")>>>0);\n")
				}
			}
		}
	}

	// 6. Emit compiled functions.
	append(&out, ..funcs_buf[:])

	// 7. Populate active element segments.
	for e in m.elems {
		if e.flags == 0 || e.flags == 2 {
			js_str(&out, "{const _o=(")
			if !js_emit_const_expr(&out, e.offset_expr, m) {
				delete(out)
				rep.error_msg = strings.clone("unsupported elem offset expression in to-js")
				return "", rep, .Unsupported_Opcode
			}
			js_str(&out, ")>>>0;")
			for fi, j in e.func_indices {
				js_str(&out, "_tbl"); js_u64(&out, u64(e.table_idx)); js_str(&out, "[_o+"); js_int(&out, i64(j)); js_str(&out, "]=_f"); js_u64(&out, u64(fi)); js_str(&out, ";")
			}
			js_str(&out, "}\n")
		} else if e.flags == 4 || e.flags == 6 {
			js_str(&out, "{const _o=(")
			if !js_emit_const_expr(&out, e.offset_expr, m) {
				delete(out)
				rep.error_msg = strings.clone("unsupported elem offset expression in to-js")
				return "", rep, .Unsupported_Opcode
			}
			js_str(&out, ")>>>0;")
			for ex, j in e.exprs {
				js_str(&out, "_tbl"); js_u64(&out, u64(e.table_idx)); js_str(&out, "[_o+"); js_int(&out, i64(j)); js_str(&out, "]=")
				if !js_emit_const_expr(&out, ex, m) {
					delete(out)
					rep.error_msg = strings.clone("unsupported elem expr in to-js")
					return "", rep, .Unsupported_Opcode
				}
				js_str(&out, ";")
			}
			js_str(&out, "}\n")
		}
	}

	// 8. Run start function if present.
	if m.has_start {
		js_str(&out, "_f"); js_u64(&out, u64(m.start_func)); js_str(&out, "();\n")
	}

	// 9. Build exports object with boundary type coercion matching Wasm JS API.
	js_str(&out, "const exports={\n")
	for ex in m.exports {
		js_str(&out, "  "); js_quoted(&out, ex.name); js_str(&out, ": ")
		switch ex.kind {
		case .Func:
			fti, ok := func_type_index(m, ex.index)
			if !ok || int(fti) >= len(m.types) { delete(out); return "", rep, .Invalid_Type }
			ft := m.types[fti]
			js_str(&out, "(")
			for p in 0 ..< len(ft.params) {
				if p > 0 { js_str(&out, ",") }
				js_str(&out, "a"); js_int(&out, i64(p))
			}
			js_str(&out, ")=>_f"); js_u64(&out, u64(ex.index)); js_str(&out, "(")
			for vt, p in ft.params {
				if p > 0 { js_str(&out, ",") }
				switch vt {
				case 0x7F: js_str(&out, "a"); js_int(&out, i64(p)); js_str(&out, "|0")
				case 0x7E: js_str(&out, "BigInt.asIntN(64,BigInt(a"); js_int(&out, i64(p)); js_str(&out, "))")
				case 0x7D: js_str(&out, "Math.fround(a"); js_int(&out, i64(p)); js_str(&out, ")")
				case 0x7C: js_str(&out, "+a"); js_int(&out, i64(p))
				case:      js_str(&out, "a"); js_int(&out, i64(p))
				}
			}
			js_str(&out, "),\n")
		case .Memory:
			js_str(&out, "_memory,\n")
		case .Table:
			js_str(&out, "_tbl"); js_u64(&out, u64(ex.index)); js_str(&out, ",\n")
		case .Global:
			// Expose WebAssembly.Global-compatible `{ value }` accessor!
			mut_g := false
			if ex.index >= m.n_global_imports {
				di := int(ex.index - m.n_global_imports)
				if di >= 0 && di < len(m.globals) { mut_g = m.globals[di].mutable != 0 }
			}
			js_str(&out, "{get value(){return _g"); js_u64(&out, u64(ex.index)); js_str(&out, ";}")
			if mut_g {
				js_str(&out, ",set value(v){_g"); js_u64(&out, u64(ex.index)); js_str(&out, "=v;}")
			}
			js_str(&out, "},\n")
		case .Tag:
			js_str(&out, "null,\n")
		}
	}
	js_str(&out, "};\nreturn { exports };\n}\n")

	rep.out_js_bytes = len(out)
	return string(out[:]), rep, .None
}

// Generate matching strict `.d.ts` for a `to-js` compiled synchronous JS module.
generate_to_js_dts :: proc(m: ^Module, allocator := context.allocator) -> (string, Error) {
	base_dts, err := generate_dts(m, Dts_Options{}, allocator)
	if err != .None { return "", err }
	defer delete(base_dts)

	// Replace WebAssembly.Memory with SyncMemory and add createInstance(...) signature.
	out := make([dynamic]u8, 0, len(base_dts) + 512, allocator)
	js_str(&out, "// Auto-generated by WasmShake to-js — strict TypeScript declarations\n")
	js_str(&out, "// Verified for: strict, noUncheckedIndexedAccess, exactOptionalPropertyTypes\n\n")
	js_str(&out, "export interface SyncMemory {\n")
	js_str(&out, "  readonly buffer: ArrayBuffer;\n")
	js_str(&out, "  grow(delta: number): number;\n")
	js_str(&out, "}\n\n")
	js_str(&out, "export interface CreateInstanceOptions {\n")
	js_str(&out, "  readonly memoryBytes?: number;\n")
	js_str(&out, "}\n\n")

	// Strip the `export function instantiate(...)` tail and replace WebAssembly.Memory with SyncMemory.
	cut := strings.index(base_dts, "export function instantiate(")
	body := base_dts[:cut] if cut >= 0 else base_dts
	// Strip leading comment header lines from base_dts to avoid duplication.
	if idx := strings.index(body, "export "); idx >= 0 {
		body = body[idx:]
	}
	replaced, was_alloc := strings.replace_all(body, "WebAssembly.Memory", "SyncMemory")
	defer if was_alloc { delete(replaced) }
	js_str(&out, replaced)

	js_str(&out, "export function createInstance(\n")
	if len(m.imports) == 0 {
		js_str(&out, "  imports?: WasmImports | undefined,\n")
	} else {
		js_str(&out, "  imports: WasmImports,\n")
	}
	js_str(&out, "  options?: CreateInstanceOptions | undefined,\n")
	js_str(&out, "): {\n")
	js_str(&out, "  readonly exports: WasmExports;\n")
	js_str(&out, "};\n")

	return string(out[:]), .None
}
