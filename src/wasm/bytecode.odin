package wasm

// Exhaustive immediate-aware WebAssembly bytecode scanner & index rewriter.
// Single source of truth for scanning references and rewriting indices.

Indirect_Call_Ref :: struct {
	type_idx:  u32,
	table_idx: u32,
}

Table_Init_Ref :: struct {
	elem_idx:  u32,
	table_idx: u32,
}

Expr_Refs :: struct {
	calls:             [dynamic]u32,               // call, return_call
	ref_funcs:         [dynamic]u32,               // ref.func
	indirect_calls:    [dynamic]Indirect_Call_Ref, // call_indirect, return_call_indirect
	type_refs:         [dynamic]u32,               // blocktype >= 0, call_ref, ref.null >= 0, 0xFB GC, 0xE0..0xE6, typed ref locals
	globals:           [dynamic]u32,               // global.get, global.set
	tags:              [dynamic]u32,               // catch, throw, try_table catch/catch_ref, stack switching
	data_refs:         [dynamic]u32,               // memory.init, data.drop, array.new_data, array.init_data
	elem_refs:         [dynamic]u32,               // table.init, elem.drop, array.new_elem, array.init_elem
	table_inits:       [dynamic]Table_Init_Ref,    // table.init
	table_escapes:     [dynamic]u32,               // tables touched by table.get/set/grow/fill/copy
	mem_refs:          [dynamic]u32,               // memory indices touched by loads/stores/bulk/SIMD/atomics/FP16
}

expr_refs_destroy :: proc(refs: ^Expr_Refs) {
	delete(refs.calls)
	delete(refs.ref_funcs)
	delete(refs.indirect_calls)
	delete(refs.type_refs)
	delete(refs.globals)
	delete(refs.tags)
	delete(refs.data_refs)
	delete(refs.elem_refs)
	delete(refs.table_inits)
	delete(refs.table_escapes)
	delete(refs.mem_refs)
}

Devirt_Target :: struct {
	enabled:   bool,
	unchecked: bool,
	slot:      u32, // exact table slot index (checked mode)
	func_idx:  u32, // already-remapped destination funcidx
}

Index_Remap :: struct {
	func_map:     []u32,             // old funcidx -> new funcidx
	type_map:     []u32,             // old typeidx -> new typeidx
	global_map:   []u32,             // old globalidx -> new globalidx
	tag_map:      []u32,             // old tagidx -> new tagidx
	data_map:     []u32,             // old dataidx -> new dataidx
	elem_map:     []u32,             // old elemidx -> new elemidx
	mem_map:      []u32,             // old memidx -> new memidx (multi-memory)
	table_map:    []u32,             // old tableidx -> new tableidx (multi-table)
	canon_type:   []u32,             // old typeidx -> canonical type ID (for devirt lookup)
	devirt:       [][]Devirt_Target, // [table_idx][canon_type_id]
	devirt_sites: ^int,              // optional counter of rewritten call_indirect sites
}

@(private="file")
map_idx :: proc(m: []u32, idx: u32) -> u32 {
	if len(m) == 0 || int(idx) >= len(m) { return idx }
	return m[idx]
}

Memarg :: struct {
	align:   u32,
	mem_idx: u32,
	offset:  u64,
}

read_memarg :: proc(r: ^Reader) -> (Memarg, Error) {
	ma: Memarg
	align, err := read_uleb32(r)
	if err != .None { return ma, err }
	ma.align = align
	if (align & 0x40) != 0 {
		// Multi-memory proposal: explicit memidx precedes offset.
		mi, merr := read_uleb32(r)
		if merr != .None { return ma, merr }
		ma.mem_idx = mi
	}
	off, oerr := read_uleb64(r)
	if oerr != .None { return ma, oerr }
	ma.offset = off
	return ma, .None
}

write_memarg :: proc(out: ^[dynamic]u8, ma: Memarg) {
	base_align := ma.align & ~u32(0x40)
	if ma.mem_idx != 0 {
		write_uleb32(out, base_align | 0x40)
		write_uleb32(out, ma.mem_idx)
	} else {
		write_uleb32(out, base_align)
	}
	write_uleb64(out, ma.offset)
}

@(private="file")
skip_memarg :: proc(r: ^Reader) -> Error {
	_, err := read_memarg(r)
	return err
}

skip_valtype :: proc(r: ^Reader) -> Error {
	b, err := read_byte(r)
	if err != .None { return err }
	if b == 0x63 || b == 0x64 {
		// Typed function/GC reference: (ref null? ht)
		_, err = read_sleb33(r)
		return err
	}
	return .None
}

// Extract a concrete typeidx from a single encoded valtype slice if it is a typed reference
// `(ref null $t)` (0x63) or `(ref $t)` (0x64) with a concrete heaptype >= 0.
scan_valtype_heaptype :: proc(vt: []u8) -> (type_idx: u32, ok: bool) {
	if len(vt) < 2 || (vt[0] != 0x63 && vt[0] != 0x64) { return 0, false }
	r := reader_init(vt[1:])
	ht, err := read_sleb33(&r)
	if err != .None || ht < 0 { return 0, false }
	return u32(ht), true
}

// Remap a single encoded valtype slice through `type_map` when it is a concrete typed
// reference `(ref null? $t)` (0x63/0x64 with heaptype >= 0). Appends the resulting bytes to `out`
// and returns true if a concrete type index was remapped.
remap_valtype_heaptype :: proc(vt: []u8, type_map: []u32, out: ^[dynamic]u8) -> bool {
	if len(vt) >= 2 && (vt[0] == 0x63 || vt[0] == 0x64) && len(type_map) > 0 {
		r := reader_init(vt[1:])
		ht, err := read_sleb33(&r)
		if err == .None && ht >= 0 {
			write_byte(out, vt[0])
			write_sleb33(out, i64(map_idx(type_map, u32(ht))))
			return true
		}
	}
	write_bytes(out, vt)
	return false
}

// Exact allow-list of WebAssembly 2.0 Fixed-Width SIMD + Relaxed SIMD 0xFD sub-opcodes
// that take NO immediates (unassigned / future SIMD opcodes fail closed).
@(private="file")
is_simd_no_imm_sub :: proc(sub: u32) -> bool {
	switch sub {
	case 0x0E ..= 0x14, // i8x16.swizzle, splats
	     0x23 ..= 0x53, // comparisons, v128 bitwise/bitselect/any_true
	     0x5E ..= 0x99, // demote/promote, i8x16/i16x8 unary/binary/rounding/extadd
	     0x9B ..= 0xA1, // i16x8.avgr_u, extmul, i32x4.abs/neg
	     0xA3 ..= 0xA4, // i32x4.all_true, bitmask
	     0xA7 ..= 0xAE, // i32x4.extend/shl/shr/add/sub
	     0xB1,          // i32x4.mul
	     0xB5 ..= 0xBA, // i32x4.min/max, dot_i16x8_s, extmul_i16x8
	     0xBC ..= 0xC1, // i32x4.extmul_high, i64x2.abs/neg
	     0xC3 ..= 0xC4, // i64x2.all_true, bitmask
	     0xC7 ..= 0xCE, // i64x2.extend/shl/shr/add/sub
	     0xD1,          // i64x2.mul
	     0xD5 ..= 0xE1, // i64x2.eq..ge_s, extmul, f32x4.abs/neg/sqrt
	     0xE3 ..= 0xED, // f32x4.add..pmax, f64x2.abs/neg/sqrt
	     0xEF ..= 0x113: // f64x2.add..pmax, trunc_sat/convert, Relaxed SIMD (0x100..=0x113)
		return true
	}
	return false
}

// Step a single WebAssembly instruction (opcode + all immediates), returning the opcode.
step_instruction :: proc(r: ^Reader) -> (u8, Error) {
	op, err := read_byte(r)
	if err != .None { return 0, err }
	switch op {
	case 0x00, 0x01, 0x05, 0x0A, 0x0B, 0x0F, 0x19, 0x1A, 0x1B, 0xD1, 0xD3, 0xD4:
	case 0x02, 0x03, 0x04, 0x06, 0xD0:
		_, err = read_sleb33(r)
	case 0x07, 0x08, 0x09, 0x0C, 0x0D, 0x10, 0x12, 0x14, 0x15, 0x18,
	     0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x3F, 0x40, 0xD2, 0xD5, 0xD6:
		_, err = read_uleb32(r)
	case 0x0E:
		cnt, cerr := read_uleb32(r)
		if cerr != .None { return op, cerr }
		for _ in 0 ..= cnt {
			_, err = read_uleb32(r)
			if err != .None { return op, err }
		}
	case 0x11, 0x13:
		_, err = read_uleb32(r)
		if err != .None { return op, err }
		_, err = read_uleb32(r)
	case 0x1C:
		cnt, cerr := read_uleb32(r)
		if cerr != .None { return op, cerr }
		for _ in 0 ..< cnt {
			err = skip_valtype(r)
			if err != .None { return op, err }
		}
	case 0x1F:
		_, err = read_sleb33(r)
		if err != .None { return op, err }
		n_clauses, cerr := read_uleb32(r)
		if cerr != .None { return op, cerr }
		for _ in 0 ..< n_clauses {
			kind, kerr := read_byte(r)
			if kerr != .None { return op, kerr }
			switch kind {
			case 0x00, 0x01:
				_, err = read_uleb32(r)
				if err != .None { return op, err }
				_, err = read_uleb32(r)
				if err != .None { return op, err }
			case 0x02, 0x03:
				_, err = read_uleb32(r)
				if err != .None { return op, err }
			case:
				return op, .Unsupported_Opcode
			}
		}
	case 0x28 ..= 0x3E:
		err = skip_memarg(r)
	case 0x41:
		_, err = read_sleb32(r)
	case 0x42:
		_, err = read_sleb64(r)
	case 0x43:
		_, err = read_bytes(r, 4)
	case 0x44:
		_, err = read_bytes(r, 8)
	case 0x45 ..= 0xC4:
	case 0xE0, 0xE2: // Stack Switching: cont.new <typeidx>, suspend <tagidx>
		_, err = read_uleb32(r)
	case 0xE1, 0xE6: // Stack Switching: cont.bind <tidx1> <tidx2>, switch <tidx> <tagidx>
		_, err = read_uleb32(r)
		if err != .None { return op, err }
		_, err = read_uleb32(r)
	case 0xE3, 0xE5: // Stack Switching: resume <tidx> <vec(handler)>, resume_throw_ref <tidx> <vec(handler)>
		_, err = read_uleb32(r)
		if err != .None { return op, err }
		n_hdl, cerr := read_uleb32(r)
		if cerr != .None { return op, cerr }
		for _ in 0 ..< n_hdl {
			kind, kerr := read_byte(r)
			if kerr != .None { return op, kerr }
			switch kind {
			case 0x00: // on $tag $label
				_, err = read_uleb32(r)
				if err != .None { return op, err }
				_, err = read_uleb32(r)
				if err != .None { return op, err }
			case 0x01: // on $tag switch
				_, err = read_uleb32(r)
				if err != .None { return op, err }
			case:
				return op, .Unsupported_Opcode
			}
		}
	case 0xE4: // Stack Switching: resume_throw <tidx> <tagidx> <vec(handler)>
		_, err = read_uleb32(r)
		if err != .None { return op, err }
		_, err = read_uleb32(r)
		if err != .None { return op, err }
		n_hdl, cerr := read_uleb32(r)
		if cerr != .None { return op, cerr }
		for _ in 0 ..< n_hdl {
			kind, kerr := read_byte(r)
			if kerr != .None { return op, kerr }
			switch kind {
			case 0x00:
				_, err = read_uleb32(r)
				if err != .None { return op, err }
				_, err = read_uleb32(r)
				if err != .None { return op, err }
			case 0x01:
				_, err = read_uleb32(r)
				if err != .None { return op, err }
			case:
				return op, .Unsupported_Opcode
			}
		}
	case 0xFB: // WasmGC (per-subop exact immediates)
		sub, serr := read_uleb32(r)
		if serr != .None { return op, serr }
		switch sub {
		case 0, 1, 6, 7, 11, 12, 13, 14, 16: // struct.new[_default], array.new[_default], array.get[_s/_u]/set/fill: <typeidx>
			_, err = read_uleb32(r)
		case 2, 3, 4, 5, 8, 9, 10, 17, 18, 19: // struct.get[_s/_u]/set, array.new_fixed/new_data/new_elem/copy/init_data/init_elem: <u32> <u32>
			_, err = read_uleb32(r)
			if err != .None { return op, err }
			_, err = read_uleb32(r)
		case 15, 26, 27, 28, 29, 30: // array.len, any.convert_extern, extern.convert_any, ref.i31, i31.get_s/u: no immediates
		case 20, 21, 22, 23: // ref.test[_null], ref.cast[_null]: <heaptype:s33>
			_, err = read_sleb33(r)
		case 24, 25: // br_on_cast[_fail]: <flags:u8> <labelidx:u32> <ht1:s33> <ht2:s33>
			_, err = read_byte(r)
			if err != .None { return op, err }
			_, err = read_uleb32(r)
			if err != .None { return op, err }
			_, err = read_sleb33(r)
			if err != .None { return op, err }
			_, err = read_sleb33(r)
		case:
			return op, .Unsupported_Opcode
		}
	case 0xFC:
		sub, serr := read_uleb32(r)
		if serr != .None { return op, serr }
		switch sub {
		case 0 ..= 7, 19 ..= 22: // trunc_sat + Wide Arithmetic (i64.add128/sub128/mul_wide_s/u)
		case 8, 10, 12, 14:
			_, err = read_uleb32(r)
			if err != .None { return op, err }
			_, err = read_uleb32(r)
		case 9, 11, 13, 15, 16, 17:
			_, err = read_uleb32(r)
		case 48, 49: // FP16: f32.load_f16, f32.store_f16
			err = skip_memarg(r)
		case:
			return op, .Unsupported_Opcode
		}
	case 0xFD:
		sub, serr := read_uleb32(r)
		if serr != .None { return op, serr }
		switch sub {
		case 0x00 ..= 0x0B, 0x5C, 0x5D:
			err = skip_memarg(r)
		case 0x0C, 0x0D:
			_, err = read_bytes(r, 16)
		case 0x15 ..= 0x22:
			_, err = read_byte(r)
		case 0x54 ..= 0x5B:
			err = skip_memarg(r)
			if err != .None { return op, err }
			_, err = read_byte(r)
		case:
			if !is_simd_no_imm_sub(sub) { return op, .Unsupported_Opcode }
		}
	case 0xFE:
		sub, serr := read_uleb32(r)
		if serr != .None { return op, serr }
		switch sub {
		case 0x03:
			_, err = read_byte(r)
		case 0x00 ..= 0x02, 0x10 ..= 0x4E:
			err = skip_memarg(r)
		case:
			return op, .Unsupported_Opcode
		}
	case:
		return op, .Unsupported_Opcode
	}
	return op, err
}

// Walk a WebAssembly expression starting at `r.pos` until the matching `end` (0x0B)
// at depth 0. Works for both function bodies (after locals) and const expressions.
walk_expr :: proc(
	r: ^Reader,
	refs: ^Expr_Refs = nil,
	remap: ^Index_Remap = nil,
	out: ^[dynamic]u8 = nil,
) -> Error {
	depth := 1
	for depth > 0 {
		inst_start := r.pos
		op, err := read_byte(r)
		if err != .None { return err }

		rewritten := false

		switch op {
		case 0x00, 0x01, 0x05, 0x0A, 0x0F, 0x19, 0x1A, 0x1B, 0xD1, 0xD3, 0xD4:
			// unreachable, nop, else, throw_ref, return, catch_all, drop, select, ref.is_null, ref.eq, ref.as_non_null

		case 0x0B: // end
			depth -= 1

		case 0x02, 0x03, 0x04, 0x06: // block, loop, if, try (legacy EH)
			depth += 1
			bt, berr := read_sleb33(r)
			if berr != .None { return berr }
			if bt >= 0 {
				tidx := u32(bt)
				if refs != nil { append(&refs.type_refs, tidx) }
				if out != nil && remap != nil && len(remap.type_map) > 0 {
					write_byte(out, op)
					write_sleb33(out, i64(map_idx(remap.type_map, tidx)))
					rewritten = true
				}
			}

		case 0x07, 0x08: // catch <tagidx>, throw <tagidx>
			tgidx, tgerr := read_uleb32(r)
			if tgerr != .None { return tgerr }
			if refs != nil { append(&refs.tags, tgidx) }
			if out != nil && remap != nil && len(remap.tag_map) > 0 {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.tag_map, tgidx))
				rewritten = true
			}

		case 0x18: // delegate <labelidx> (legacy EH: closes innermost `try` block instead of `end`)
			depth -= 1
			_, err = read_uleb32(r)
			if err != .None { return err }

		case 0x1F: // try_table <blocktype> <vec(catch_clause)> (modern EH)
			depth += 1
			bt, berr := read_sleb33(r)
			if berr != .None { return berr }
			if bt >= 0 && refs != nil {
				append(&refs.type_refs, u32(bt))
			}
			n_clauses, cerr := read_uleb32(r)
			if cerr != .None { return cerr }
			need_rewrite := out != nil && remap != nil && (len(remap.type_map) > 0 || len(remap.tag_map) > 0)
			if need_rewrite {
				write_byte(out, 0x1F)
				if bt >= 0 {
					write_sleb33(out, i64(map_idx(remap.type_map, u32(bt))))
				} else {
					write_sleb33(out, bt)
				}
				write_uleb32(out, n_clauses)
				rewritten = true
			}
			for _ in 0 ..< n_clauses {
				kind, kerr := read_byte(r)
				if kerr != .None { return kerr }
				switch kind {
				case 0x00, 0x01: // catch <tagidx> <labelidx>, catch_ref <tagidx> <labelidx>
					tg, tgerr := read_uleb32(r)
					if tgerr != .None { return tgerr }
					lbl, lerr := read_uleb32(r)
					if lerr != .None { return lerr }
					if refs != nil { append(&refs.tags, tg) }
					if need_rewrite {
						write_byte(out, kind)
						write_uleb32(out, map_idx(remap.tag_map, tg))
						write_uleb32(out, lbl)
					}
				case 0x02, 0x03: // catch_all <labelidx>, catch_all_ref <labelidx>
					lbl, lerr := read_uleb32(r)
					if lerr != .None { return lerr }
					if need_rewrite {
						write_byte(out, kind)
						write_uleb32(out, lbl)
					}
				case:
					return .Unsupported_Opcode
				}
			}

		case 0x09, 0x0C, 0x0D, 0xD5, 0xD6: // rethrow, br, br_if, br_on_null, br_on_non_null
			_, err = read_uleb32(r)
			if err != .None { return err }

		case 0x0E: // br_table
			cnt, cerr := read_uleb32(r)
			if cerr != .None { return cerr }
			for _ in 0 ..< cnt {
				_, err = read_uleb32(r)
				if err != .None { return err }
			}
			_, err = read_uleb32(r) // default label
			if err != .None { return err }

		case 0x10, 0x12: // call, return_call
			fidx, ferr := read_uleb32(r)
			if ferr != .None { return ferr }
			if refs != nil { append(&refs.calls, fidx) }
			if out != nil && remap != nil && len(remap.func_map) > 0 {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.func_map, fidx))
				rewritten = true
			}

		case 0x11, 0x13: // call_indirect, return_call_indirect
			tidx, terr := read_uleb32(r)
			if terr != .None { return terr }
			tbl, tberr := read_uleb32(r)
			if tberr != .None { return tberr }
			if refs != nil {
				append(&refs.indirect_calls, Indirect_Call_Ref{type_idx = tidx, table_idx = tbl})
				append(&refs.type_refs, tidx)
			}
			if out != nil && remap != nil {
				did_devirt := false
				if int(tbl) < len(remap.devirt) && int(tidx) < len(remap.canon_type) {
					cs := remap.canon_type[tidx]
					if int(cs) < len(remap.devirt[tbl]) && remap.devirt[tbl][cs].enabled {
						dt := remap.devirt[tbl][cs]
						call_op: u8 = 0x10 if op == 0x11 else 0x12
						if dt.unchecked {
							write_byte(out, 0x1A) // drop index
							write_byte(out, call_op)
							write_uleb32(out, dt.func_idx)
						} else {
							// Guarded 100% trap-preserving devirtualization via multi-value `if (type $t)`:
							// stack before: [args..., idx]
							// i32.const slot; i32.eq; if (type $t) call $f else unreachable end
							write_byte(out, 0x41) // i32.const
							write_sleb32(out, i32(dt.slot))
							write_byte(out, 0x46) // i32.eq
							write_byte(out, 0x04) // if
							write_sleb33(out, i64(map_idx(remap.type_map, tidx)))
							write_byte(out, call_op)
							write_uleb32(out, dt.func_idx)
							write_byte(out, 0x05) // else
							write_byte(out, 0x00) // unreachable
							write_byte(out, 0x0B) // end
							if op == 0x13 {
								// return_call_indirect is stack-polymorphic; preserve polymorphism
								// after `if (type $t) ... end` inside mismatched-result blocks.
								write_byte(out, 0x00) // unreachable
							}
						}
						if remap.devirt_sites != nil {
							remap.devirt_sites^ += 1
						}
						did_devirt = true
						rewritten = true
					}
				}
				if !did_devirt && (len(remap.type_map) > 0 || len(remap.table_map) > 0) {
					write_byte(out, op)
					write_uleb32(out, map_idx(remap.type_map, tidx))
					write_uleb32(out, map_idx(remap.table_map, tbl))
					rewritten = true
				}
			}

		case 0x14, 0x15: // call_ref, return_call_ref
			tidx, terr := read_uleb32(r)
			if terr != .None { return terr }
			if refs != nil { append(&refs.type_refs, tidx) }
			if out != nil && remap != nil && len(remap.type_map) > 0 {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.type_map, tidx))
				rewritten = true
			}

		case 0x1C: // typed select
			cnt, cerr := read_uleb32(r)
			if cerr != .None { return cerr }
			need_rewrite := out != nil && remap != nil && len(remap.type_map) > 0
			if need_rewrite {
				write_byte(out, 0x1C)
				write_uleb32(out, cnt)
				rewritten = true
			}
			for _ in 0 ..< cnt {
				b, berr := read_byte(r)
				if berr != .None { return berr }
				if b == 0x63 || b == 0x64 {
					ht, herr := read_sleb33(r)
					if herr != .None { return herr }
					if ht >= 0 && refs != nil { append(&refs.type_refs, u32(ht)) }
					if need_rewrite {
						write_byte(out, b)
						if ht >= 0 {
							write_sleb33(out, i64(map_idx(remap.type_map, u32(ht))))
						} else {
							write_sleb33(out, ht)
						}
					}
				} else if need_rewrite {
					write_byte(out, b)
				}
			}

		case 0x20, 0x21, 0x22: // local.get, local.set, local.tee
			_, err = read_uleb32(r)
			if err != .None { return err }

		case 0x23, 0x24: // global.get, global.set
			gidx, gerr := read_uleb32(r)
			if gerr != .None { return gerr }
			if refs != nil { append(&refs.globals, gidx) }
			if out != nil && remap != nil && len(remap.global_map) > 0 {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.global_map, gidx))
				rewritten = true
			}

		case 0x25, 0x26: // table.get, table.set
			tbl, tberr := read_uleb32(r)
			if tberr != .None { return tberr }
			if refs != nil { append(&refs.table_escapes, tbl) }
			if out != nil && remap != nil && len(remap.table_map) > 0 {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.table_map, tbl))
				rewritten = true
			}

		case 0x28 ..= 0x3E: // memory loads & stores
			ma, merr := read_memarg(r)
			if merr != .None { return merr }
			if refs != nil { append(&refs.mem_refs, ma.mem_idx) }
			if out != nil && remap != nil && len(remap.mem_map) > 0 {
				ma.mem_idx = map_idx(remap.mem_map, ma.mem_idx)
				write_byte(out, op)
				write_memarg(out, ma)
				rewritten = true
			}

		case 0x3F, 0x40: // memory.size, memory.grow
			mi, merr := read_uleb32(r)
			if merr != .None { return merr }
			if refs != nil { append(&refs.mem_refs, mi) }
			if out != nil && remap != nil && len(remap.mem_map) > 0 {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.mem_map, mi))
				rewritten = true
			}

		case 0x41: // i32.const
			_, err = read_sleb32(r)
			if err != .None { return err }

		case 0x42: // i64.const
			_, err = read_sleb64(r)
			if err != .None { return err }

		case 0x43: // f32.const
			_, err = read_bytes(r, 4)
			if err != .None { return err }

		case 0x44: // f64.const
			_, err = read_bytes(r, 8)
			if err != .None { return err }

		case 0x45 ..= 0xC4:
			// Numeric ops, comparisons, conversions, sign-extension ops (0xC0..0xC4): no immediates.

		case 0xD0: // ref.null
			ht, herr := read_sleb33(r)
			if herr != .None { return herr }
			if ht >= 0 {
				tidx := u32(ht)
				if refs != nil { append(&refs.type_refs, tidx) }
				if out != nil && remap != nil && len(remap.type_map) > 0 {
					write_byte(out, op)
					write_sleb33(out, i64(map_idx(remap.type_map, tidx)))
					rewritten = true
				}
			}

		case 0xD2: // ref.func
			fidx, ferr := read_uleb32(r)
			if ferr != .None { return ferr }
			if refs != nil { append(&refs.ref_funcs, fidx) }
			if out != nil && remap != nil && len(remap.func_map) > 0 {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.func_map, fidx))
				rewritten = true
			}

		case 0xE0: // Stack Switching: cont.new <typeidx>
			ct, cerr := read_uleb32(r)
			if cerr != .None { return cerr }
			if refs != nil { append(&refs.type_refs, ct) }
			if out != nil && remap != nil && len(remap.type_map) > 0 {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.type_map, ct))
				rewritten = true
			}

		case 0xE1: // Stack Switching: cont.bind <src_typeidx> <dst_typeidx>
			ct1, c1err := read_uleb32(r)
			if c1err != .None { return c1err }
			ct2, c2err := read_uleb32(r)
			if c2err != .None { return c2err }
			if refs != nil { append(&refs.type_refs, ct1, ct2) }
			if out != nil && remap != nil && len(remap.type_map) > 0 {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.type_map, ct1))
				write_uleb32(out, map_idx(remap.type_map, ct2))
				rewritten = true
			}

		case 0xE2: // Stack Switching: suspend <tagidx>
			tg, tgerr := read_uleb32(r)
			if tgerr != .None { return tgerr }
			if refs != nil { append(&refs.tags, tg) }
			if out != nil && remap != nil && len(remap.tag_map) > 0 {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.tag_map, tg))
				rewritten = true
			}

		case 0xE3, 0xE5: // Stack Switching: resume / resume_throw_ref <typeidx> <vec(handler)>
			ct, cerr := read_uleb32(r)
			if cerr != .None { return cerr }
			n_hdl, herr := read_uleb32(r)
			if herr != .None { return herr }
			if refs != nil { append(&refs.type_refs, ct) }
			need_rewrite := out != nil && remap != nil && (len(remap.type_map) > 0 || len(remap.tag_map) > 0)
			if need_rewrite {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.type_map, ct))
				write_uleb32(out, n_hdl)
				rewritten = true
			}
			for _ in 0 ..< n_hdl {
				kind, kerr := read_byte(r)
				if kerr != .None { return kerr }
				switch kind {
				case 0x00: // on $tag $label
					tg, tgerr := read_uleb32(r)
					if tgerr != .None { return tgerr }
					lbl, lerr := read_uleb32(r)
					if lerr != .None { return lerr }
					if refs != nil { append(&refs.tags, tg) }
					if need_rewrite {
						write_byte(out, kind)
						write_uleb32(out, map_idx(remap.tag_map, tg))
						write_uleb32(out, lbl)
					}
				case 0x01: // on $tag switch
					tg, tgerr := read_uleb32(r)
					if tgerr != .None { return tgerr }
					if refs != nil { append(&refs.tags, tg) }
					if need_rewrite {
						write_byte(out, kind)
						write_uleb32(out, map_idx(remap.tag_map, tg))
					}
				case:
					return .Unsupported_Opcode
				}
			}

		case 0xE4: // Stack Switching: resume_throw <typeidx> <exn_tagidx> <vec(handler)>
			ct, cerr := read_uleb32(r)
			if cerr != .None { return cerr }
			exn_tg, xerr := read_uleb32(r)
			if xerr != .None { return xerr }
			n_hdl, herr := read_uleb32(r)
			if herr != .None { return herr }
			if refs != nil {
				append(&refs.type_refs, ct)
				append(&refs.tags, exn_tg)
			}
			need_rewrite := out != nil && remap != nil && (len(remap.type_map) > 0 || len(remap.tag_map) > 0)
			if need_rewrite {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.type_map, ct))
				write_uleb32(out, map_idx(remap.tag_map, exn_tg))
				write_uleb32(out, n_hdl)
				rewritten = true
			}
			for _ in 0 ..< n_hdl {
				kind, kerr := read_byte(r)
				if kerr != .None { return kerr }
				switch kind {
				case 0x00:
					tg, tgerr := read_uleb32(r)
					if tgerr != .None { return tgerr }
					lbl, lerr := read_uleb32(r)
					if lerr != .None { return lerr }
					if refs != nil { append(&refs.tags, tg) }
					if need_rewrite {
						write_byte(out, kind)
						write_uleb32(out, map_idx(remap.tag_map, tg))
						write_uleb32(out, lbl)
					}
				case 0x01:
					tg, tgerr := read_uleb32(r)
					if tgerr != .None { return tgerr }
					if refs != nil { append(&refs.tags, tg) }
					if need_rewrite {
						write_byte(out, kind)
						write_uleb32(out, map_idx(remap.tag_map, tg))
					}
				case:
					return .Unsupported_Opcode
				}
			}

		case 0xE6: // Stack Switching: switch <typeidx> <tagidx>
			ct, cerr := read_uleb32(r)
			if cerr != .None { return cerr }
			tg, tgerr := read_uleb32(r)
			if tgerr != .None { return tgerr }
			if refs != nil {
				append(&refs.type_refs, ct)
				append(&refs.tags, tg)
			}
			if out != nil && remap != nil && (len(remap.type_map) > 0 || len(remap.tag_map) > 0) {
				write_byte(out, op)
				write_uleb32(out, map_idx(remap.type_map, ct))
				write_uleb32(out, map_idx(remap.tag_map, tg))
				rewritten = true
			}

		case 0xFB: // WasmGC (explicit per-subop immediates & index remapping)
			sub, serr := read_uleb32(r)
			if serr != .None { return serr }
			switch sub {
			case 0, 1, 6, 7, 11, 12, 13, 14, 16:
				// struct.new (0), struct.new_default (1), array.new (6), array.new_default (7),
				// array.get (11), array.get_s (12), array.get_u (13), array.set (14), array.fill (16): <typeidx>
				tidx, terr := read_uleb32(r)
				if terr != .None { return terr }
				if refs != nil { append(&refs.type_refs, tidx) }
				if out != nil && remap != nil && len(remap.type_map) > 0 {
					write_byte(out, 0xFB)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.type_map, tidx))
					rewritten = true
				}
			case 2, 3, 4, 5, 8:
				// struct.get/get_s/get_u/set (2..5): <typeidx> <fieldidx>
				// array.new_fixed (8): <typeidx> <count>
				tidx, terr := read_uleb32(r)
				if terr != .None { return terr }
				imm2, i2err := read_uleb32(r)
				if i2err != .None { return i2err }
				if refs != nil { append(&refs.type_refs, tidx) }
				if out != nil && remap != nil && len(remap.type_map) > 0 {
					write_byte(out, 0xFB)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.type_map, tidx))
					write_uleb32(out, imm2)
					rewritten = true
				}
			case 9, 18:
				// array.new_data (9), array.init_data (18): <typeidx> <dataidx>
				tidx, terr := read_uleb32(r)
				if terr != .None { return terr }
				didx, derr := read_uleb32(r)
				if derr != .None { return derr }
				if refs != nil {
					append(&refs.type_refs, tidx)
					append(&refs.data_refs, didx)
				}
				if out != nil && remap != nil && (len(remap.type_map) > 0 || len(remap.data_map) > 0) {
					write_byte(out, 0xFB)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.type_map, tidx))
					write_uleb32(out, map_idx(remap.data_map, didx))
					rewritten = true
				}
			case 10, 19:
				// array.new_elem (10), array.init_elem (19): <typeidx> <elemidx>
				tidx, terr := read_uleb32(r)
				if terr != .None { return terr }
				eidx, eerr := read_uleb32(r)
				if eerr != .None { return eerr }
				if refs != nil {
					append(&refs.type_refs, tidx)
					append(&refs.elem_refs, eidx)
				}
				if out != nil && remap != nil && (len(remap.type_map) > 0 || len(remap.elem_map) > 0) {
					write_byte(out, 0xFB)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.type_map, tidx))
					write_uleb32(out, map_idx(remap.elem_map, eidx))
					rewritten = true
				}
			case 15, 26, 27, 28, 29, 30:
				// array.len (15), any.convert_extern (26), extern.convert_any (27),
				// ref.i31 (28), i31.get_s (29), i31.get_u (30): no immediates
			case 17:
				// array.copy (17): <dst_typeidx> <src_typeidx>
				dst_t, dterr := read_uleb32(r)
				if dterr != .None { return dterr }
				src_t, sterr := read_uleb32(r)
				if sterr != .None { return sterr }
				if refs != nil {
					append(&refs.type_refs, dst_t, src_t)
				}
				if out != nil && remap != nil && len(remap.type_map) > 0 {
					write_byte(out, 0xFB)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.type_map, dst_t))
					write_uleb32(out, map_idx(remap.type_map, src_t))
					rewritten = true
				}
			case 20, 21, 22, 23:
				// ref.test (20), ref.test null (21), ref.cast (22), ref.cast null (23): <heaptype:s33>
				ht, herr := read_sleb33(r)
				if herr != .None { return herr }
				if ht >= 0 {
					tidx := u32(ht)
					if refs != nil { append(&refs.type_refs, tidx) }
					if out != nil && remap != nil && len(remap.type_map) > 0 {
						write_byte(out, 0xFB)
						write_uleb32(out, sub)
						write_sleb33(out, i64(map_idx(remap.type_map, tidx)))
						rewritten = true
					}
				}
			case 24, 25:
				// br_on_cast (24), br_on_cast_fail (25): <flags:u8> <labelidx:u32> <ht1:s33> <ht2:s33>
				flags, ferr := read_byte(r)
				if ferr != .None { return ferr }
				lbl, lerr := read_uleb32(r)
				if lerr != .None { return lerr }
				ht1, h1err := read_sleb33(r)
				if h1err != .None { return h1err }
				ht2, h2err := read_sleb33(r)
				if h2err != .None { return h2err }
				if refs != nil {
					if ht1 >= 0 { append(&refs.type_refs, u32(ht1)) }
					if ht2 >= 0 { append(&refs.type_refs, u32(ht2)) }
				}
				if out != nil && remap != nil && len(remap.type_map) > 0 && (ht1 >= 0 || ht2 >= 0) {
					write_byte(out, 0xFB)
					write_uleb32(out, sub)
					write_byte(out, flags)
					write_uleb32(out, lbl)
					write_sleb33(out, i64(map_idx(remap.type_map, u32(ht1))) if ht1 >= 0 else ht1)
					write_sleb33(out, i64(map_idx(remap.type_map, u32(ht2))) if ht2 >= 0 else ht2)
					rewritten = true
				}
			case:
				return .Unsupported_Opcode
			}

		case 0xFC: // saturating truncations + bulk memory + table ops + wide arithmetic + FP16
			sub, serr := read_uleb32(r)
			if serr != .None { return serr }
			switch sub {
			case 0 ..= 7, 19 ..= 22: // i32/i64.trunc_sat_f32/f64_s/u + i64.add128/sub128/mul_wide_s/u: no immediates
			case 8: // memory.init dataidx memidx
				didx, derr := read_uleb32(r)
				if derr != .None { return derr }
				midx, merr := read_uleb32(r)
				if merr != .None { return merr }
				if refs != nil {
					append(&refs.data_refs, didx)
					append(&refs.mem_refs, midx)
				}
				if out != nil && remap != nil && (len(remap.data_map) > 0 || len(remap.mem_map) > 0) {
					write_byte(out, 0xFC)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.data_map, didx))
					write_uleb32(out, map_idx(remap.mem_map, midx))
					rewritten = true
				}
			case 9: // data.drop dataidx
				didx, derr := read_uleb32(r)
				if derr != .None { return derr }
				if refs != nil { append(&refs.data_refs, didx) }
				if out != nil && remap != nil && len(remap.data_map) > 0 {
					write_byte(out, 0xFC)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.data_map, didx))
					rewritten = true
				}
			case 10: // memory.copy dst src
				dst, derr := read_uleb32(r)
				if derr != .None { return derr }
				src, serr2 := read_uleb32(r)
				if serr2 != .None { return serr2 }
				if refs != nil { append(&refs.mem_refs, dst, src) }
				if out != nil && remap != nil && len(remap.mem_map) > 0 {
					write_byte(out, 0xFC)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.mem_map, dst))
					write_uleb32(out, map_idx(remap.mem_map, src))
					rewritten = true
				}
			case 11: // memory.fill memidx
				mi, merr := read_uleb32(r)
				if merr != .None { return merr }
				if refs != nil { append(&refs.mem_refs, mi) }
				if out != nil && remap != nil && len(remap.mem_map) > 0 {
					write_byte(out, 0xFC)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.mem_map, mi))
					rewritten = true
				}
			case 12: // table.init elemidx tableidx
				eidx, eerr := read_uleb32(r)
				if eerr != .None { return eerr }
				tidx, terr := read_uleb32(r)
				if terr != .None { return terr }
				if refs != nil {
					append(&refs.elem_refs, eidx)
					append(&refs.table_inits, Table_Init_Ref{elem_idx = eidx, table_idx = tidx})
				}
				if out != nil && remap != nil && (len(remap.elem_map) > 0 || len(remap.table_map) > 0) {
					write_byte(out, 0xFC)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.elem_map, eidx))
					write_uleb32(out, map_idx(remap.table_map, tidx))
					rewritten = true
				}
			case 13: // elem.drop elemidx
				eidx, eerr := read_uleb32(r)
				if eerr != .None { return eerr }
				if refs != nil { append(&refs.elem_refs, eidx) }
				if out != nil && remap != nil && len(remap.elem_map) > 0 {
					write_byte(out, 0xFC)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.elem_map, eidx))
					rewritten = true
				}
			case 14: // table.copy dst src
				dst, derr := read_uleb32(r)
				if derr != .None { return derr }
				src, serr2 := read_uleb32(r)
				if serr2 != .None { return serr2 }
				if refs != nil {
					append(&refs.table_escapes, dst)
					append(&refs.table_escapes, src)
				}
				if out != nil && remap != nil && len(remap.table_map) > 0 {
					write_byte(out, 0xFC)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.table_map, dst))
					write_uleb32(out, map_idx(remap.table_map, src))
					rewritten = true
				}
			case 15, 16, 17: // table.grow, table.size, table.fill
				tbl, terr := read_uleb32(r)
				if terr != .None { return terr }
				if refs != nil && (sub == 15 || sub == 17) {
					append(&refs.table_escapes, tbl)
				}
				if out != nil && remap != nil && len(remap.table_map) > 0 {
					write_byte(out, 0xFC)
					write_uleb32(out, sub)
					write_uleb32(out, map_idx(remap.table_map, tbl))
					rewritten = true
				}
			case 48, 49: // FP16: f32.load_f16, f32.store_f16
				ma, merr := read_memarg(r)
				if merr != .None { return merr }
				if refs != nil { append(&refs.mem_refs, ma.mem_idx) }
				if out != nil && remap != nil && len(remap.mem_map) > 0 {
					ma.mem_idx = map_idx(remap.mem_map, ma.mem_idx)
					write_byte(out, 0xFC)
					write_uleb32(out, sub)
					write_memarg(out, ma)
					rewritten = true
				}
			case:
				return .Unsupported_Opcode
			}

		case 0xFD: // SIMD v128
			sub, serr := read_uleb32(r)
			if serr != .None { return serr }
			switch sub {
			case 0x00 ..= 0x0B, 0x5C, 0x5D:
				ma, merr := read_memarg(r)
				if merr != .None { return merr }
				if refs != nil { append(&refs.mem_refs, ma.mem_idx) }
				if out != nil && remap != nil && len(remap.mem_map) > 0 {
					ma.mem_idx = map_idx(remap.mem_map, ma.mem_idx)
					write_byte(out, 0xFD)
					write_uleb32(out, sub)
					write_memarg(out, ma)
					rewritten = true
				}
			case 0x0C, 0x0D: // v128.const, i8x16.shuffle
				_, err = read_bytes(r, 16)
				if err != .None { return err }
			case 0x15 ..= 0x22: // extract_lane / replace_lane
				_, err = read_byte(r)
				if err != .None { return err }
			case 0x54 ..= 0x5B: // v128.load/store_lane
				ma, merr := read_memarg(r)
				if merr != .None { return merr }
				lane, lerr := read_byte(r)
				if lerr != .None { return lerr }
				if refs != nil { append(&refs.mem_refs, ma.mem_idx) }
				if out != nil && remap != nil && len(remap.mem_map) > 0 {
					ma.mem_idx = map_idx(remap.mem_map, ma.mem_idx)
					write_byte(out, 0xFD)
					write_uleb32(out, sub)
					write_memarg(out, ma)
					write_byte(out, lane)
					rewritten = true
				}
			case:
				if !is_simd_no_imm_sub(sub) { return .Unsupported_Opcode }
			}

		case 0xFE: // Atomics / Threads
			sub, serr := read_uleb32(r)
			if serr != .None { return serr }
			switch sub {
			case 0x03: // atomic.fence
				_, err = read_byte(r)
				if err != .None { return err }
			case 0x00 ..= 0x02, 0x10 ..= 0x4E:
				ma, merr := read_memarg(r)
				if merr != .None { return merr }
				if refs != nil { append(&refs.mem_refs, ma.mem_idx) }
				if out != nil && remap != nil && len(remap.mem_map) > 0 {
					ma.mem_idx = map_idx(remap.mem_map, ma.mem_idx)
					write_byte(out, 0xFE)
					write_uleb32(out, sub)
					write_memarg(out, ma)
					rewritten = true
				}
			case:
				return .Unsupported_Opcode
			}

		case:
			return .Unsupported_Opcode
		}

		if out != nil && !rewritten {
			write_bytes(out, r.data[inst_start : r.pos])
		}
	}
	return .None
}

// Parse local declarations prefix of a function body, returning the byte offset
// immediately after the locals vector (where instructions begin).
skip_locals :: proc(body: []u8) -> (expr_offset: int, err: Error) {
	r := reader_init(body)
	n_groups, e := read_uleb32(&r)
	if e != .None { return 0, e }
	for _ in 0 ..< n_groups {
		_, e = read_uleb32(&r) // count
		if e != .None { return 0, e }
		e = skip_valtype(&r)
		if e != .None { return 0, e }
	}
	return r.pos, .None
}

// Scan an entire function body (locals + expression), returning all references
// including concrete typed-reference heaptypes `(ref null? $t)` in local declarations.
scan_code_body :: proc(body: []u8, refs: ^Expr_Refs) -> Error {
	lr := reader_init(body)
	n_groups, e := read_uleb32(&lr)
	if e != .None { return e }
	for _ in 0 ..< n_groups {
		_, e = read_uleb32(&lr) // count
		if e != .None { return e }
		vstart := lr.pos
		e = skip_valtype(&lr)
		if e != .None { return e }
		if refs != nil {
			if tidx, ok := scan_valtype_heaptype(body[vstart:lr.pos]); ok {
				append(&refs.type_refs, tidx)
			}
		}
	}
	expr_off := lr.pos
	r := reader_init(body[expr_off:])
	err := walk_expr(&r, refs, nil, nil)
	if err != .None { return err }
	if r.pos != len(body) - expr_off {
		return .Unexpected_End
	}
	return .None
}

// Rewrite a function body (remapping concrete typed-ref heaptypes in local declarations
// and all remapped indices in the expression).
rewrite_code_body :: proc(body: []u8, remap: ^Index_Remap, allocator := context.allocator) -> ([]u8, Error) {
	out := make([dynamic]u8, 0, len(body), allocator)
	expr_off: int
	if remap != nil && len(remap.type_map) > 0 {
		lr := reader_init(body)
		n_groups, e := read_uleb32(&lr)
		if e != .None { delete(out); return nil, e }
		write_uleb32(&out, n_groups)
		for _ in 0 ..< n_groups {
			cnt, ce := read_uleb32(&lr)
			if ce != .None { delete(out); return nil, ce }
			vstart := lr.pos
			ve := skip_valtype(&lr)
			if ve != .None { delete(out); return nil, ve }
			write_uleb32(&out, cnt)
			remap_valtype_heaptype(body[vstart:lr.pos], remap.type_map, &out)
		}
		expr_off = lr.pos
	} else {
		off, err := skip_locals(body)
		if err != .None { delete(out); return nil, err }
		expr_off = off
		write_bytes(&out, body[:expr_off])
	}
	r := reader_init(body[expr_off:])
	err := walk_expr(&r, nil, remap, &out)
	if err != .None {
		delete(out)
		return nil, err
	}
	if r.pos != len(body) - expr_off {
		delete(out)
		return nil, .Unexpected_End
	}
	return out[:], .None
}

// Rewrite a constant expression (global init, elem offset/expr, data offset).
rewrite_const_expr :: proc(expr: []u8, remap: ^Index_Remap, allocator := context.allocator) -> ([]u8, Error) {
	out := make([dynamic]u8, 0, len(expr), allocator)
	r := reader_init(expr)
	err := walk_expr(&r, nil, remap, &out)
	if err != .None {
		delete(out)
		return nil, err
	}
	if r.pos != len(expr) {
		delete(out)
		return nil, .Unexpected_End
	}
	return out[:], .None
}

// Evaluate a pure constant i32 expression (including Extended Const Expressions:
// i32.const, i32.add, i32.sub, i32.mul). Returns (val, true) if purely constant.
eval_const_i32_expr :: proc(expr: []u8) -> (i32, bool) {
	r := reader_init(expr)
	stack: [32]i32
	sp := 0
	for {
		op, err := read_byte(&r)
		if err != .None { return 0, false }
		switch op {
		case 0x0B: // end
			if r.pos != len(expr) || sp != 1 { return 0, false }
			return stack[0], true
		case 0x41: // i32.const
			v, e := read_sleb32(&r)
			if e != .None || sp >= len(stack) { return 0, false }
			stack[sp] = v
			sp += 1
		case 0x6A: // i32.add
			if sp < 2 { return 0, false }
			stack[sp - 2] = i32(u32(stack[sp - 2]) + u32(stack[sp - 1]))
			sp -= 1
		case 0x6B: // i32.sub
			if sp < 2 { return 0, false }
			stack[sp - 2] = i32(u32(stack[sp - 2]) - u32(stack[sp - 1]))
			sp -= 1
		case 0x6C: // i32.mul
			if sp < 2 { return 0, false }
			stack[sp - 2] = i32(u32(stack[sp - 2]) * u32(stack[sp - 1]))
			sp -= 1
		case:
			return 0, false
		}
	}
}

// Evaluate a pure constant i64 expression (including Extended Const Expressions:
// i64.const, i64.add, i64.sub, i64.mul) for Memory64 active data/elem offsets.
eval_const_i64_expr :: proc(expr: []u8) -> (i64, bool) {
	r := reader_init(expr)
	stack: [32]i64
	sp := 0
	for {
		op, err := read_byte(&r)
		if err != .None { return 0, false }
		switch op {
		case 0x0B: // end
			if r.pos != len(expr) || sp != 1 { return 0, false }
			return stack[0], true
		case 0x42: // i64.const
			v, e := read_sleb64(&r)
			if e != .None || sp >= len(stack) { return 0, false }
			stack[sp] = v
			sp += 1
		case 0x7C: // i64.add
			if sp < 2 { return 0, false }
			stack[sp - 2] = i64(u64(stack[sp - 2]) + u64(stack[sp - 1]))
			sp -= 1
		case 0x7D: // i64.sub
			if sp < 2 { return 0, false }
			stack[sp - 2] = i64(u64(stack[sp - 2]) - u64(stack[sp - 1]))
			sp -= 1
		case 0x7E: // i64.mul
			if sp < 2 { return 0, false }
			stack[sp - 2] = i64(u64(stack[sp - 2]) * u64(stack[sp - 1]))
			sp -= 1
		case:
			return 0, false
		}
	}
}

// Parse a global-relative i32 active offset expression:
//   - `global.get $g; end`                          -> (g, 0, true)
//   - `global.get $g; i32.const $c; i32.add; end`   -> (g, c, true)
//   - `i32.const $c; global.get $g; i32.add; end`   -> (g, c, true)
eval_global_rel_i32_expr :: proc(expr: []u8) -> (gidx: u32, off: i32, ok: bool) {
	r := reader_init(expr)
	op0, e0 := read_byte(&r)
	if e0 != .None { return 0, 0, false }

	if op0 == 0x23 { // global.get $g ...
		g, eg := read_uleb32(&r)
		if eg != .None { return 0, 0, false }
		op1, e1 := read_byte(&r)
		if e1 != .None { return 0, 0, false }
		if op1 == 0x0B && r.pos == len(expr) {
			return g, 0, true
		}
		if op1 == 0x41 { // i32.const $c; i32.add; end
			c, ec := read_sleb32(&r)
			if ec != .None { return 0, 0, false }
			op2, e2 := read_byte(&r)
			op3, e3 := read_byte(&r)
			if e2 == .None && e3 == .None && op2 == 0x6A && op3 == 0x0B && r.pos == len(expr) {
				return g, c, true
			}
		}
		return 0, 0, false
	}

	if op0 == 0x41 { // i32.const $c; global.get $g; i32.add; end
		c, ec := read_sleb32(&r)
		if ec != .None { return 0, 0, false }
		op1, e1 := read_byte(&r)
		if e1 != .None || op1 != 0x23 { return 0, 0, false }
		g, eg := read_uleb32(&r)
		if eg != .None { return 0, 0, false }
		op2, e2 := read_byte(&r)
		op3, e3 := read_byte(&r)
		if e2 == .None && e3 == .None && op2 == 0x6A && op3 == 0x0B && r.pos == len(expr) {
			return g, c, true
		}
	}
	return 0, 0, false
}
