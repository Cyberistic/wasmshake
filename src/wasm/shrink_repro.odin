package wasm

// Pure-Odin AST/section-level delta-debugging (`ddmin`) test-case minimizer for
// WebAssembly binaries (`wasmshake shrink-repro`).
//
// Given an input `.wasm` binary and an interestingness predicate, iteratively shrinks
// the binary until a fixed point (or iteration budget) by applying structure-preserving
// reduction passes in descending impact order:
//   1. Custom sections (all-at-once, then ddmin)
//   2. Start section & Exports (ddmin + shake GC / direct encode)
//   3. Defined function bodies -> 3-byte `unreachable` stub (ddmin + shake GC / direct encode)
//   4. Data segments (ddmin whole-segment drop + active/passive byte-range shrinking)
//   5. Element segments (ddmin whole-segment drop + active func-index list shrinking)
//   6. Intra-body instruction spans (ddmin instruction deletion + unused local stripping)
//   7. Final shake GC pass (prune unreachable imports/globals/tables/types)
//
// Every accepted step strictly decreases byte size and preserves `predicate(cand) == true`.

import "base:runtime"
import "core:slice"

Shrink_Predicate :: #type proc(candidate: []u8, user_data: rawptr) -> bool

Shrink_Options :: struct {
	max_iters:  int, // maximum predicate evaluations (0 = default 400)
	max_rounds: int, // maximum fixed-point rounds (0 = default 6)
}

Shrink_Report :: struct {
	orig_bytes:      int,
	out_bytes:       int,
	orig_funcs:      int,
	out_funcs:       int,
	orig_exports:    int,
	out_exports:     int,
	orig_data_bytes: int,
	out_data_bytes:  int,
	tests_run:       int,
	accepted_steps:  int,
	rounds:          int,
}

@(private="file")
Shrink_Ctx :: struct {
	best:      []u8,
	allocator: runtime.Allocator,
	predicate: Shrink_Predicate,
	user_data: rawptr,
	max_iters: int,
	report:    Shrink_Report,
}

@(private="file")
STUB_BODY := [3]u8{0x00, 0x00, 0x0B}

@(private="file")
is_stub_body :: proc(body: []u8) -> bool {
	return len(body) == 3 && body[0] == 0x00 && body[1] == 0x00 && body[2] == 0x0B
}

@(private="file")
module_data_bytes :: proc(m: ^Module) -> int {
	total := 0
	for d in m.datas {
		total += len(d.bytes)
	}
	return total
}

@(private="file")
budget_exhausted :: proc(ctx: ^Shrink_Ctx) -> bool {
	return ctx.report.tests_run >= ctx.max_iters
}

// Test a candidate binary. Takes ownership of `cand` on acceptance (replacing ctx.best)
// and frees `cand` on rejection. Always requires strictly smaller byte size.
@(private="file")
try_candidate :: proc(ctx: ^Shrink_Ctx, cand: []u8) -> bool {
	if len(cand) == 0 || len(cand) >= len(ctx.best) || budget_exhausted(ctx) {
		delete(cand, ctx.allocator)
		return false
	}
	ctx.report.tests_run += 1
	if ctx.predicate(cand, ctx.user_data) {
		delete(ctx.best, ctx.allocator)
		ctx.best = cand
		ctx.report.accepted_steps += 1
		return true
	}
	delete(cand, ctx.allocator)
	return false
}

// Build a candidate by running shake_module (GC) first, and if that does not satisfy
// the predicate, fall back to direct encode_module.
@(private="file")
try_module_shake_or_encode :: proc(ctx: ^Shrink_Ctx, m: ^Module, try_shake: bool) -> bool {
	if budget_exhausted(ctx) { return false }
	if try_shake {
		sopts := Shake_Options{
			keep_memory_export = false,
			strip_custom       = len(m.customs) == 0,
		}
		shaken, _, serr := shake_module(m, sopts, ctx.allocator)
		if serr == .None {
			if try_candidate(ctx, shaken) {
				return true
			}
		} else {
			delete(shaken, ctx.allocator)
		}
	}
	if budget_exhausted(ctx) { return false }
	enc := encode_module(m, ctx.allocator)
	return try_candidate(ctx, enc)
}

// Generic Zeller ddmin over a 0..<count item range.
// `test_drop(user, drop_mask)` tries removing every item where `drop_mask[i] == true`
// and returns true if `ctx.best` strictly shrank and passed the predicate.
@(private="file")
ddmin_drop_indices :: proc(
	ctx: ^Shrink_Ctx,
	count: int,
	user: rawptr,
	test_drop: proc(ctx: ^Shrink_Ctx, user: rawptr, drop_mask: []bool) -> bool,
) -> bool {
	if count <= 0 || budget_exhausted(ctx) { return false }
	mask := make([]bool, count)
	defer delete(mask)

	// Fast path: try dropping all items at once.
	for i in 0 ..< count { mask[i] = true }
	if test_drop(ctx, user, mask) {
		return true
	}
	if count == 1 { return false }

	n := 2
	for n <= count && !budget_exhausted(ctx) {
		// 1. Subset tests: keep ONLY chunk c (i.e. drop everything outside chunk c).
		for c in 0 ..< n {
			if budget_exhausted(ctx) { return false }
			lo := (c * count) / n
			hi := ((c + 1) * count) / n
			if lo >= hi { continue }
			for i in 0 ..< count { mask[i] = (i < lo || i >= hi) }
			if test_drop(ctx, user, mask) {
				return true
			}
		}

		// 2. Complement tests: drop ONLY chunk c (skip when n == 2 since identical to subset).
		if n > 2 {
			for c in 0 ..< n {
				if budget_exhausted(ctx) { return false }
				lo := (c * count) / n
				hi := ((c + 1) * count) / n
				if lo >= hi { continue }
				for i in 0 ..< count { mask[i] = (i >= lo && i < hi) }
				if test_drop(ctx, user, mask) {
					return true
				}
			}
		}

		if n >= count { break }
		n = min(count, n * 2)
	}
	return false
}

// Pass 1: Drop custom sections.
@(private="file")
pass_drop_customs :: proc(ctx: ^Shrink_Ctx) -> bool {
	changed := false
	for !budget_exhausted(ctx) {
		m, perr := parse_module(ctx.best)
		if perr != .None { break }
		n_customs := len(m.customs)
		if n_customs == 0 {
			module_destroy(&m)
			break
		}
		step_ok := ddmin_drop_indices(ctx, n_customs, &m, proc(ctx: ^Shrink_Ctx, u: rawptr, drop: []bool) -> bool {
			m := (^Module)(u)
			orig := m.customs
			kept := make([dynamic]Custom_Section, 0, len(orig))
			defer delete(kept)
			for c, i in orig {
				if !drop[i] { append(&kept, c) }
			}
			m.customs = kept
			enc := encode_module(m, ctx.allocator)
			m.customs = orig
			return try_candidate(ctx, enc)
		})
		module_destroy(&m)
		if !step_ok { break }
		changed = true
	}
	return changed
}

// Pass 2: Drop start section and unneeded exports (with shake GC).
@(private="file")
pass_drop_exports_and_start :: proc(ctx: ^Shrink_Ctx) -> bool {
	changed := false

	// Try dropping start section first.
	if !budget_exhausted(ctx) {
		m, perr := parse_module(ctx.best)
		if perr == .None {
			if m.has_start {
				m.has_start = false
				if try_module_shake_or_encode(ctx, &m, true) {
					changed = true
				}
			}
			module_destroy(&m)
		}
	}

	for !budget_exhausted(ctx) {
		m, perr := parse_module(ctx.best)
		if perr != .None { break }
		n_exp := len(m.exports)
		if n_exp == 0 {
			module_destroy(&m)
			break
		}
		step_ok := ddmin_drop_indices(ctx, n_exp, &m, proc(ctx: ^Shrink_Ctx, u: rawptr, drop: []bool) -> bool {
			m := (^Module)(u)
			orig := m.exports
			kept := make([dynamic]Export, 0, len(orig))
			defer delete(kept)
			for ex, i in orig {
				if !drop[i] { append(&kept, ex) }
			}
			m.exports = kept
			ok := try_module_shake_or_encode(ctx, m, true)
			m.exports = orig
			return ok
		})
		module_destroy(&m)
		if !step_ok { break }
		changed = true
	}
	return changed
}

@(private="file")
scan_const_expr_refs :: proc(expr: []u8, refs: ^Expr_Refs) -> Error {
	r := reader_init(expr)
	return walk_expr(&r, refs, nil, nil)
}

// Pass 3a: Delete defined functions cleanly via ddmin (re-indexing calls/exports/elems).
@(private="file")
build_without_defined_funcs :: proc(
	m: ^Module,
	drop: []bool,
	allocator: runtime.Allocator,
) -> ([]u8, bool) {
	total_funcs := int(m.n_func_imports) + len(m.codes)
	func_map := make([]u32, total_funcs)
	defer delete(func_map)
	dropped_fn := make([]bool, total_funcs)
	defer delete(dropped_fn)

	for i in 0 ..< int(m.n_func_imports) {
		func_map[i] = u32(i)
	}
	next_idx := m.n_func_imports
	dropped_any := false
	for di in 0 ..< len(m.codes) {
		old_idx := int(m.n_func_imports) + di
		if drop[di] {
			dropped_fn[old_idx] = true
			dropped_any = true
		} else {
			func_map[old_idx] = next_idx
			next_idx += 1
		}
	}
	if !dropped_any { return nil, false }

	// Reject early if any surviving elem segment references a dropped function.
	for el in m.elems {
		if el.flags <= 3 {
			for fi in el.func_indices {
				if int(fi) < len(dropped_fn) && dropped_fn[fi] { return nil, false }
			}
		} else {
			for ex in el.exprs {
				refs: Expr_Refs
				defer expr_refs_destroy(&refs)
				if scan_const_expr_refs(ex, &refs) != .None { return nil, false }
				for rf in refs.ref_funcs {
					if int(rf) < len(dropped_fn) && dropped_fn[rf] { return nil, false }
				}
			}
		}
	}

	// Reject early if any global init expression references a dropped function.
	for g in m.globals {
		refs: Expr_Refs
		defer expr_refs_destroy(&refs)
		if scan_const_expr_refs(g.init_expr, &refs) != .None { return nil, false }
		for rf in refs.ref_funcs {
			if int(rf) < len(dropped_fn) && dropped_fn[rf] { return nil, false }
		}
	}

	remap := Index_Remap{func_map = func_map}

	new_ftypes := make([dynamic]u32, 0, len(m.func_types))
	defer delete(new_ftypes)
	new_codes := make([dynamic][]u8, 0, len(m.codes))
	defer {
		for b in new_codes { delete(b) }
		delete(new_codes)
	}

	for di in 0 ..< len(m.codes) {
		if drop[di] { continue }
		refs: Expr_Refs
		defer expr_refs_destroy(&refs)
		if scan_code_body(m.codes[di], &refs) != .None { return nil, false }
		for c in refs.calls {
			if int(c) < len(dropped_fn) && dropped_fn[c] { return nil, false }
		}
		for rf in refs.ref_funcs {
			if int(rf) < len(dropped_fn) && dropped_fn[rf] { return nil, false }
		}
		rw, rerr := rewrite_code_body(m.codes[di], &remap)
		if rerr != .None {
			delete(rw)
			return nil, false
		}
		append(&new_ftypes, m.func_types[di])
		append(&new_codes, rw)
	}

	new_exports := make([dynamic]Export, 0, len(m.exports))
	defer delete(new_exports)
	for ex in m.exports {
		if ex.kind == .Func {
			if int(ex.index) < len(dropped_fn) && dropped_fn[ex.index] { continue }
			ex2 := ex
			if int(ex.index) < len(func_map) { ex2.index = func_map[ex.index] }
			append(&new_exports, ex2)
		} else {
			append(&new_exports, ex)
		}
	}

	new_globals := make([dynamic]Global_Def, 0, len(m.globals))
	owned_g_inits := make([dynamic][]u8)
	defer {
		for gi in owned_g_inits { delete(gi) }
		delete(owned_g_inits)
		delete(new_globals)
	}
	for g in m.globals {
		g2 := g
		gi, gerr := rewrite_const_expr(g.init_expr, &remap)
		if gerr != .None {
			delete(gi)
			return nil, false
		}
		append(&owned_g_inits, gi)
		g2.init_expr = gi
		append(&new_globals, g2)
	}

	new_elems := make([dynamic]Elem_Segment, 0, len(m.elems))
	owned_e_exprs := make([dynamic][]u8)
	defer {
		for ee in owned_e_exprs { delete(ee) }
		delete(owned_e_exprs)
		for &ne in new_elems {
			delete(ne.func_indices)
			delete(ne.exprs)
		}
		delete(new_elems)
	}
	for el in m.elems {
		el2 := Elem_Segment{
			flags       = el.flags,
			table_idx   = el.table_idx,
			offset_expr = el.offset_expr,
			elem_kind   = el.elem_kind,
			ref_type    = el.ref_type,
		}
		if el.flags <= 3 {
			reserve(&el2.func_indices, len(el.func_indices))
			for fi in el.func_indices {
				append(&el2.func_indices, func_map[fi] if int(fi) < len(func_map) else fi)
			}
		} else {
			reserve(&el2.exprs, len(el.exprs))
			for ex in el.exprs {
				ex2, eerr := rewrite_const_expr(ex, &remap)
				if eerr != .None {
					delete(ex2)
					delete(el2.func_indices)
					delete(el2.exprs)
					return nil, false
				}
				append(&owned_e_exprs, ex2)
				append(&el2.exprs, ex2)
			}
		}
		append(&new_elems, el2)
	}

	m2 := m^
	m2.func_types = new_ftypes
	m2.codes = new_codes
	m2.exports = new_exports
	m2.globals = new_globals
	m2.elems = new_elems
	if m2.has_start {
		if int(m2.start_func) < len(dropped_fn) && dropped_fn[m2.start_func] {
			m2.has_start = false
		} else if int(m2.start_func) < len(func_map) {
			m2.start_func = func_map[m2.start_func]
		}
	}

	return encode_module(&m2, allocator), true
}

@(private="file")
pass_delete_funcs :: proc(ctx: ^Shrink_Ctx) -> bool {
	changed := false
	for !budget_exhausted(ctx) {
		m, perr := parse_module(ctx.best)
		if perr != .None { break }
		n_codes := len(m.codes)
		if n_codes == 0 {
			module_destroy(&m)
			break
		}
		step_ok := ddmin_drop_indices(ctx, n_codes, &m, proc(ctx: ^Shrink_Ctx, u: rawptr, drop: []bool) -> bool {
			m := (^Module)(u)
			cand, ok := build_without_defined_funcs(m, drop, ctx.allocator)
			if !ok { return false }
			return try_candidate(ctx, cand)
		})
		module_destroy(&m)
		if !step_ok { break }
		changed = true
	}
	return changed
}

// Pass 3b: Stub defined function bodies to `0x00 0x00 0x0B` (`unreachable`) via ddmin,
// then GC newly-dead callees/globals/types via shake_module (with direct-encode fallback).
@(private="file")
pass_stub_funcs :: proc(ctx: ^Shrink_Ctx) -> bool {
	changed := false
	for !budget_exhausted(ctx) {
		m, perr := parse_module(ctx.best)
		if perr != .None { break }

		non_stubs := make([dynamic]int, 0, len(m.codes))
		for body, di in m.codes {
			if !is_stub_body(body) {
				append(&non_stubs, di)
			}
		}
		if len(non_stubs) == 0 {
			delete(non_stubs)
			module_destroy(&m)
			break
		}

		Stub_State :: struct {
			m:         ^Module,
			non_stubs: []int,
		}
		st := Stub_State{m = &m, non_stubs = non_stubs[:]}
		step_ok := ddmin_drop_indices(ctx, len(non_stubs), &st, proc(ctx: ^Shrink_Ctx, u: rawptr, drop: []bool) -> bool {
			st := (^Stub_State)(u)
			m := st.m
			orig_codes := m.codes
			patched := make([dynamic][]u8, len(orig_codes))
			defer delete(patched)
			copy(patched[:], orig_codes[:])
			for d, i in drop {
				if d {
					patched[st.non_stubs[i]] = STUB_BODY[:]
				}
			}
			m.codes = patched
			ok := try_module_shake_or_encode(ctx, m, true)
			m.codes = orig_codes
			return ok
		})

		delete(non_stubs)
		module_destroy(&m)
		if !step_ok { break }
		changed = true
	}
	return changed
}

@(private="file")
parse_i32_const_expr :: proc(expr: []u8) -> (i32, bool) {
	r := reader_init(expr)
	op, e1 := read_byte(&r)
	if e1 != .None || op != 0x41 { return 0, false }
	val, e2 := read_sleb32(&r)
	if e2 != .None { return 0, false }
	end_op, e3 := read_byte(&r)
	if e3 != .None || end_op != 0x0B || r.pos != len(expr) { return 0, false }
	return val, true
}

@(private="file")
encode_i32_const_expr :: proc(val: i32, buf: ^[dynamic]u8) -> []u8 {
	clear(buf)
	write_byte(buf, 0x41)
	write_sleb32(buf, val)
	write_byte(buf, 0x0B)
	return buf[:]
}

// Pass 4: Drop whole data segments via ddmin, then shrink bytes inside surviving segments.
@(private="file")
pass_shrink_data :: proc(ctx: ^Shrink_Ctx) -> bool {
	changed := false

	// 4a: Drop whole data segments.
	for !budget_exhausted(ctx) {
		m, perr := parse_module(ctx.best)
		if perr != .None { break }
		n_datas := len(m.datas)
		if n_datas == 0 {
			module_destroy(&m)
			break
		}
		step_ok := ddmin_drop_indices(ctx, n_datas, &m, proc(ctx: ^Shrink_Ctx, u: rawptr, drop: []bool) -> bool {
			m := (^Module)(u)
			orig := m.datas
			kept := make([dynamic]Data_Segment, 0, len(orig))
			defer delete(kept)
			for d, i in orig {
				if !drop[i] { append(&kept, d) }
			}
			m.datas = kept
			enc := encode_module(m, ctx.allocator)
			m.datas = orig
			return try_candidate(ctx, enc)
		})
		module_destroy(&m)
		if !step_ok { break }
		changed = true
	}

	// 4b: Trim leading/trailing byte ranges and split interior ranges of surviving segments.
	seg_idx := 0
	for !budget_exhausted(ctx) {
		m, perr := parse_module(ctx.best)
		if perr != .None { break }
		if seg_idx >= len(m.datas) {
			module_destroy(&m)
			break
		}
		seg := m.datas[seg_idx]
		dlen := len(seg.bytes)
		if dlen <= 1 {
			module_destroy(&m)
			seg_idx += 1
			continue
		}

		is_active := (seg.flags == 0 || seg.flags == 2)
		base_off := i32(0)
		has_i32_off := false
		if is_active {
			base_off, has_i32_off = parse_i32_const_expr(seg.offset_expr)
		}
		shrunk_seg := false
		off_buf := make([dynamic]u8, 0, 8)
		defer delete(off_buf)

		// Try halving/trimming suffix bytes (valid for both active and passive segments).
		chunk := dlen / 2
		for chunk >= 1 && !budget_exhausted(ctx) {
			orig_seg := m.datas[seg_idx]
			m.datas[seg_idx].bytes = orig_seg.bytes[:dlen - chunk]
			enc := encode_module(&m, ctx.allocator)
			m.datas[seg_idx] = orig_seg
			if try_candidate(ctx, enc) {
				shrunk_seg = true
				break
			}
			chunk /= 2
		}

		// Try halving/trimming prefix bytes for active segments with i32.const offset.
		if !shrunk_seg && has_i32_off && !budget_exhausted(ctx) {
			chunk = dlen / 2
			for chunk >= 1 && !budget_exhausted(ctx) {
				if i64(base_off) + i64(chunk) <= i64(max(i32)) {
					orig_seg := m.datas[seg_idx]
					m.datas[seg_idx].offset_expr = encode_i32_const_expr(base_off + i32(chunk), &off_buf)
					m.datas[seg_idx].bytes = orig_seg.bytes[chunk:]
					enc := encode_module(&m, ctx.allocator)
					m.datas[seg_idx] = orig_seg
					if try_candidate(ctx, enc) {
						shrunk_seg = true
						break
					}
				}
				chunk /= 2
			}
		}

		// Try splitting around an interior slice (> 12 bytes) for active segments.
		if !shrunk_seg && has_i32_off && dlen >= 32 && !budget_exhausted(ctx) {
			n_parts := 4
			for n_parts <= 16 && !shrunk_seg && !budget_exhausted(ctx) {
				for p in 1 ..< n_parts - 1 {
					lo := (p * dlen) / n_parts
					hi := ((p + 1) * dlen) / n_parts
					if hi - lo <= 12 { continue }
					if i64(base_off) + i64(hi) > i64(max(i32)) { continue }
					orig_datas := m.datas
					new_datas := make([dynamic]Data_Segment, 0, len(orig_datas) + 1)
					for d, idx in orig_datas {
						if idx != seg_idx {
							append(&new_datas, d)
						} else {
							left := d
							left.bytes = d.bytes[:lo]
							right := d
							right.offset_expr = encode_i32_const_expr(base_off + i32(hi), &off_buf)
							right.bytes = d.bytes[hi:]
							append(&new_datas, left)
							append(&new_datas, right)
						}
					}
					m.datas = new_datas
					enc := encode_module(&m, ctx.allocator)
					m.datas = orig_datas
					delete(new_datas)
					if try_candidate(ctx, enc) {
						shrunk_seg = true
						break
					}
				}
				n_parts *= 2
			}
		}

		module_destroy(&m)
		if shrunk_seg {
			changed = true
			// Re-try the same segment index on the newly reduced module.
		} else {
			seg_idx += 1
		}
	}

	return changed
}

// Pass 5: Drop whole element segments and trim active elem func_indices lists.
@(private="file")
pass_shrink_elems :: proc(ctx: ^Shrink_Ctx) -> bool {
	changed := false

	// 5a: Drop whole element segments via ddmin.
	for !budget_exhausted(ctx) {
		m, perr := parse_module(ctx.best)
		if perr != .None { break }
		n_elems := len(m.elems)
		if n_elems == 0 {
			module_destroy(&m)
			break
		}
		step_ok := ddmin_drop_indices(ctx, n_elems, &m, proc(ctx: ^Shrink_Ctx, u: rawptr, drop: []bool) -> bool {
			m := (^Module)(u)
			orig := m.elems
			kept := make([dynamic]Elem_Segment, 0, len(orig))
			defer delete(kept)
			for e, i in orig {
				if !drop[i] { append(&kept, e) }
			}
			m.elems = kept
			ok := try_module_shake_or_encode(ctx, m, true)
			m.elems = orig
			return ok
		})
		module_destroy(&m)
		if !step_ok { break }
		changed = true
	}

	// 5b: Trim trailing function indices in flags<=3 elem segments.
	elem_idx := 0
	for !budget_exhausted(ctx) {
		m, perr := parse_module(ctx.best)
		if perr != .None { break }
		if elem_idx >= len(m.elems) {
			module_destroy(&m)
			break
		}
		el := &m.elems[elem_idx]
		if el.flags > 3 || len(el.func_indices) <= 1 {
			module_destroy(&m)
			elem_idx += 1
			continue
		}
		n_funcs := len(el.func_indices)
		shrunk := false
		chunk := n_funcs / 2
		for chunk >= 1 && !budget_exhausted(ctx) {
			orig_list := el.func_indices
			trimmed := make([dynamic]u32, n_funcs - chunk)
			copy(trimmed[:], orig_list[:n_funcs - chunk])
			el.func_indices = trimmed
			ok := try_module_shake_or_encode(ctx, &m, true)
			el.func_indices = orig_list
			delete(trimmed)
			if ok {
				shrunk = true
				break
			}
			chunk /= 2
		}
		module_destroy(&m)
		if shrunk {
			changed = true
		} else {
			elem_idx += 1
		}
	}

	return changed
}

@(private="file")
Instr_Span :: struct {
	start: int,
	end:   int,
}

@(private="file")
is_control_delimiter :: proc(op: u8) -> bool {
	switch op {
	case 0x02, 0x03, 0x04, 0x05, 0x0B, 0x06, 0x07, 0x18, 0x19, 0x1F:
		return true
	}
	return false
}

// Pass 6: Intra-body instruction ddmin + unused local declaration stripping.
@(private="file")
pass_shrink_bodies :: proc(ctx: ^Shrink_Ctx) -> bool {
	changed := false
	def_idx := 0

	for !budget_exhausted(ctx) {
		m, perr := parse_module(ctx.best)
		if perr != .None { break }
		if def_idx >= len(m.codes) {
			module_destroy(&m)
			break
		}
		body := m.codes[def_idx]
		if is_stub_body(body) || len(body) <= 4 {
			module_destroy(&m)
			def_idx += 1
			continue
		}

		expr_off, lerr := skip_locals(body)
		if lerr != .None || expr_off >= len(body) {
			module_destroy(&m)
			def_idx += 1
			continue
		}

		// Collect removable non-control instruction spans inside body[expr_off:len(body)-1].
		spans := make([dynamic]Instr_Span)
		r := reader_init(body[expr_off:])
		for r.pos < len(r.data) - 1 {
			ist := expr_off + r.pos
			op, serr := step_instruction(&r)
			if serr != .None { break }
			iend := expr_off + r.pos
			if iend <= len(body) - 1 && !is_control_delimiter(op) {
				append(&spans, Instr_Span{start = ist, end = iend})
			}
		}

		Body_State :: struct {
			m:       ^Module,
			def_idx: int,
			body:    []u8,
			spans:   []Instr_Span,
		}
		bst := Body_State{m = &m, def_idx = def_idx, body = body, spans = spans[:]}

		shrunk := false
		if len(spans) > 0 {
			shrunk = ddmin_drop_indices(ctx, len(spans), &bst, proc(ctx: ^Shrink_Ctx, u: rawptr, drop: []bool) -> bool {
				bst := (^Body_State)(u)
				new_body := make([dynamic]u8, 0, len(bst.body))
				defer delete(new_body)

				cursor := 0
				for sp, i in bst.spans {
					if drop[i] {
						if sp.start > cursor {
							append(&new_body, ..bst.body[cursor:sp.start])
						}
						cursor = sp.end
					}
				}
				if cursor < len(bst.body) {
					append(&new_body, ..bst.body[cursor:])
				}
				if len(new_body) >= len(bst.body) { return false }

				orig_body := bst.m.codes[bst.def_idx]
				bst.m.codes[bst.def_idx] = new_body[:]
				enc := encode_module(bst.m, ctx.allocator)
				bst.m.codes[bst.def_idx] = orig_body
				return try_candidate(ctx, enc)
			})
		}

		// Try stripping all local declarations if any exist and instructions still work without them.
		if !shrunk && expr_off > 1 && !budget_exhausted(ctx) {
			stripped := make([dynamic]u8, 0, 1 + len(body) - expr_off)
			append(&stripped, 0x00)
			append(&stripped, ..body[expr_off:])
			orig_body := m.codes[def_idx]
			m.codes[def_idx] = stripped[:]
			enc := encode_module(&m, ctx.allocator)
			m.codes[def_idx] = orig_body
			delete(stripped)
			if try_candidate(ctx, enc) {
				shrunk = true
			}
		}

		delete(spans)
		module_destroy(&m)
		if shrunk {
			changed = true
		} else {
			def_idx += 1
		}
	}

	return changed
}

// Pass 7: Final cleanup shake (trim data zeros, drop dead imports/types/globals/tables).
@(private="file")
pass_final_shake :: proc(ctx: ^Shrink_Ctx) -> bool {
	if budget_exhausted(ctx) { return false }
	m, perr := parse_module(ctx.best)
	if perr != .None { return false }
	defer module_destroy(&m)

	sopts := Shake_Options{
		keep_memory_export    = false,
		prune_indirect_by_sig = true,
		trim_data_zeros       = true,
		strip_custom          = len(m.customs) == 0,
	}
	shaken, _, serr := shake_module(&m, sopts, ctx.allocator)
	if serr != .None {
		delete(shaken, ctx.allocator)
		return false
	}
	return try_candidate(ctx, shaken)
}

// Minimize `orig_bytes` to the smallest Wasm binary that satisfies `predicate`.
shrink_repro :: proc(
	orig_bytes: []u8,
	predicate: Shrink_Predicate,
	user_data: rawptr = nil,
	opts := Shrink_Options{},
	allocator := context.allocator,
) -> (best: []u8, report: Shrink_Report, err: Error) {
	if predicate == nil {
		return nil, report, .Verify_Failed
	}

	m0, perr := parse_module(orig_bytes)
	if perr != .None {
		return nil, report, perr
	}
	report.orig_bytes = len(orig_bytes)
	report.orig_funcs = len(m0.codes)
	report.orig_exports = len(m0.exports)
	report.orig_data_bytes = module_data_bytes(&m0)
	module_destroy(&m0)

	initial := slice.clone(orig_bytes, allocator)
	report.tests_run = 1
	if !predicate(initial, user_data) {
		delete(initial, allocator)
		return nil, report, .Verify_Failed
	}

	max_iters := opts.max_iters if opts.max_iters > 0 else 400
	max_rounds := opts.max_rounds if opts.max_rounds > 0 else 6

	ctx := Shrink_Ctx{
		best      = initial,
		allocator = allocator,
		predicate = predicate,
		user_data = user_data,
		max_iters = max_iters,
		report    = report,
	}

	for round in 0 ..< max_rounds {
		if budget_exhausted(&ctx) { break }
		ctx.report.rounds = round + 1
		made_progress := false
		if pass_drop_customs(&ctx)           { made_progress = true }
		if pass_drop_exports_and_start(&ctx) { made_progress = true }
		if pass_delete_funcs(&ctx)           { made_progress = true }
		if pass_stub_funcs(&ctx)             { made_progress = true }
		if pass_shrink_data(&ctx)            { made_progress = true }
		if pass_shrink_elems(&ctx)           { made_progress = true }
		if pass_shrink_bodies(&ctx)          { made_progress = true }
		if pass_final_shake(&ctx)            { made_progress = true }
		if !made_progress { break }
	}

	ctx.report.out_bytes = len(ctx.best)
	if mf, ferr := parse_module(ctx.best); ferr == .None {
		ctx.report.out_funcs = len(mf.codes)
		ctx.report.out_exports = len(mf.exports)
		ctx.report.out_data_bytes = module_data_bytes(&mf)
		module_destroy(&mf)
	}

	return ctx.best, ctx.report, .None
}
