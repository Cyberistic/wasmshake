package wasm

import "core:bytes"

// Pure-Odin post-shake bytecode optimizer (`--opt`):
//   1. Peephole & CFG cleanup:
//      - Strip `nop` (0x01)
//      - Fold `local.tee $x; drop` -> `local.set $x`
//      - Fold pure 0-input value producer (`const`/`local.get`/`global.get`/`ref.null`/`ref.func`/`v128.const`) + `drop` -> delete!
//      - Strip trailing empty `else` (`0x05 0x0B` -> `0x0B`) on void `if`
//      - Fold empty `if (0x40) end` -> `drop`
//      - Collapse untargeted `if (0x40) unreachable else <B> end` -> `if (0x40) unreachable end; <B>`
//      - Collapse untargeted `block (0x40) ... end` wrappers (adjusting outer branch depths cleanly!)
//      - Truncate unreachable dead tails after unconditional control transfers
//   2. Dead-Argument Elimination (DAE) on internal non-address-taken functions (strictly size-guarded!)
//   3. Tiny leaf function inlining (<= 16 B, 0 locals, no control flow, strictly size-guarded!)

Opt_Report :: struct {
	peephole_nops:       int,
	peephole_drops:      int,
	peephole_elses:      int,
	peephole_blocks:     int,
	peephole_ifs:        int,
	dae_funcs:           int,
	dae_params_removed:  int,
	inlined_funcs:       int,
	inlined_sites:       int,
	bytes_saved:         int,
}

@(private="file")
Inst_Span :: struct {
	start: int,
	end:   int,
	op:    u8,
	dead:  bool,
}

@(private="file")
is_pure_zero_in_producer :: proc(expr: []u8, sp: Inst_Span) -> bool {
	switch sp.op {
	case 0x41, 0x42, 0x43, 0x44, 0x20, 0x23, 0xD0, 0xD2:
		return true
	case 0xFD:
		if sp.end - sp.start > 1 {
			r := reader_init(expr[sp.start + 1 : sp.end])
			sub, err := read_uleb32(&r)
			if err == .None && sub == 0x0C { // v128.const
				return true
			}
		}
	}
	return false
}

@(private="file")
parse_inst_spans :: proc(expr: []u8, allocator := context.allocator) -> ([dynamic]Inst_Span, Error) {
	spans := make([dynamic]Inst_Span, 0, max(len(expr) / 3, 8), allocator)
	r := reader_init(expr)
	for reader_remaining(&r) > 0 {
		s := r.pos
		op, err := step_instruction(&r)
		if err != .None {
			delete(spans)
			return nil, err
		}
		append(&spans, Inst_Span{start = s, end = r.pos, op = op})
	}
	return spans, .None
}

// Re-encode a single branch instruction whose target label depths must be adjusted for removed
// enclosing void blocks.
@(private="file")
adjust_depth :: proc(frame_removed: []bool, depth: u32) -> u32 {
	n := len(frame_removed)
	d := int(depth)
	removed_below := 0
	for k in 0 ..< d {
		idx := n - 1 - k
		if idx >= 0 && frame_removed[idx] {
			removed_below += 1
		}
	}
	return u32(d - removed_below)
}

@(private="file")
emit_adjusted_branch :: proc(out: ^[dynamic]u8, expr: []u8, sp: Inst_Span, frame_removed: []bool) {
	r := reader_init(expr[sp.start + 1 : sp.end])
	switch sp.op {
	case 0x0C, 0x0D, 0xD5, 0xD6: // br, br_if, br_on_null, br_on_non_null
		d, err := read_uleb32(&r)
		if err != .None { write_bytes(out, expr[sp.start:sp.end]); return }
		write_byte(out, sp.op)
		write_uleb32(out, adjust_depth(frame_removed, d))
	case 0x0E: // br_table
		cnt, cerr := read_uleb32(&r)
		if cerr != .None { write_bytes(out, expr[sp.start:sp.end]); return }
		write_byte(out, 0x0E)
		write_uleb32(out, cnt)
		for _ in 0 ..= cnt {
			d, derr := read_uleb32(&r)
			if derr != .None { return }
			write_uleb32(out, adjust_depth(frame_removed, d))
		}
	case 0x1F: // try_table
		bt, berr := read_sleb33(&r)
		if berr != .None { write_bytes(out, expr[sp.start:sp.end]); return }
		nc, nerr := read_uleb32(&r)
		if nerr != .None { write_bytes(out, expr[sp.start:sp.end]); return }
		write_byte(out, 0x1F)
		write_sleb33(out, bt)
		write_uleb32(out, nc)
		for _ in 0 ..< nc {
			kind, kerr := read_byte(&r)
			if kerr != .None { return }
			write_byte(out, kind)
			if kind == 0x00 || kind == 0x01 {
				tg, _ := read_uleb32(&r)
				lbl, _ := read_uleb32(&r)
				write_uleb32(out, tg)
				write_uleb32(out, adjust_depth(frame_removed, lbl))
			} else {
				lbl, _ := read_uleb32(&r)
				write_uleb32(out, adjust_depth(frame_removed, lbl))
			}
		}
	case:
		write_bytes(out, expr[sp.start:sp.end])
	}
}

// Single pass of peephole & CFG cleanup on `expr` (instructions after locals).
@(private="file")
peephole_expr_once :: proc(expr: []u8, stats: ^Opt_Report, allocator := context.allocator) -> ([]u8, bool, Error) {
	spans, err := parse_inst_spans(expr)
	if err != .None { return nil, false, err }
	defer delete(spans)

	if len(spans) <= 1 { return nil, false, .None }

	// Check for legacy EH (`try`/`delegate`/`rethrow`): if present, skip block/if structural collapses
	// (still safe to run nop/drop/empty-else peepholes!).
	has_legacy_eh := false
	for sp in spans {
		if sp.op == 0x06 || sp.op == 0x18 || sp.op == 0x09 {
			has_legacy_eh = true
			break
		}
	}

	// Build control-flow frame map to find:
	//   - matching `else` / `end` for every `block`/`loop`/`if`
	//   - which frames are targeted by ANY branch (`br`/`br_if`/`br_table`/`br_on_null`/`br_on_non_null`/`try_table`)
	Frame_Info :: struct {
		op:          u8,
		is_void:     bool,
		start_i:     int,
		else_i:      int,
		end_i:       int,
		targeted:    bool,
		contains_unr: bool,
	}

	frames_all := make([dynamic]Frame_Info, 0, 16)
	defer delete(frames_all)
	stack := make([dynamic]int, 0, 16) // indices into frames_all; index 0 = function frame
	defer delete(stack)

	append(&frames_all, Frame_Info{op = 0x00, is_void = false, start_i = -1, else_i = -1, end_i = -1})
	append(&stack, 0)

	mark_target :: proc(frames_all: ^[dynamic]Frame_Info, stack: []int, rel_depth: u32) {
		idx := len(stack) - 1 - int(rel_depth)
		if idx >= 0 && idx < len(stack) {
			frames_all[stack[idx]].targeted = true
		}
	}

	for sp, i in spans {
		switch sp.op {
		case 0x02, 0x03, 0x04, 0x06, 0x1F:
			r := reader_init(expr[sp.start + 1 : sp.end])
			bt, berr := read_sleb33(&r)
			is_void := (berr == .None && bt == -64)
			if sp.op == 0x1F && berr == .None {
				// try_table catch labels target enclosing frames (BEFORE pushing try_table's own frame!)
				nc, nerr := read_uleb32(&r)
				if nerr == .None {
					for _ in 0 ..< nc {
						kind, kerr := read_byte(&r)
						if kerr != .None { break }
						if kind == 0x00 || kind == 0x01 {
							_, _ = read_uleb32(&r)
							lbl, _ := read_uleb32(&r)
							mark_target(&frames_all, stack[:], lbl)
						} else {
							lbl, _ := read_uleb32(&r)
							mark_target(&frames_all, stack[:], lbl)
						}
					}
				}
			}
			fi := len(frames_all)
			append(&frames_all, Frame_Info{op = sp.op, is_void = is_void, start_i = i, else_i = -1, end_i = -1})
			append(&stack, fi)
		case 0x05:
			if len(stack) > 0 {
				frames_all[stack[len(stack) - 1]].else_i = i
			}
		case 0x0B, 0x18:
			if len(stack) > 0 {
				top := pop(&stack)
				frames_all[top].end_i = i
			}
		case 0x0C, 0x0D, 0xD5, 0xD6:
			r := reader_init(expr[sp.start + 1 : sp.end])
			if d, derr := read_uleb32(&r); derr == .None {
				mark_target(&frames_all, stack[:], d)
			}
		case 0x0E:
			r := reader_init(expr[sp.start + 1 : sp.end])
			if cnt, cerr := read_uleb32(&r); cerr == .None {
				for _ in 0 ..= cnt {
					if d, derr := read_uleb32(&r); derr == .None {
						mark_target(&frames_all, stack[:], d)
					}
				}
			}
		case 0x00:
			if len(stack) > 0 {
				frames_all[stack[len(stack) - 1]].contains_unr = true
			}
		}
	}

	// Build action tags per instruction index.
	Action :: enum u8 {
		Keep = 0,
		Delete,
		Tee_To_Set,
		Empty_If_To_Drop,
		Remove_Block_Start,
		Remove_Block_End,
		Flatten_If_Unr_Else_Start, // `if (void) unreachable else <B> end` -> emit `if (void) unreachable end` at else_i!
		Flatten_If_Unr_Else_Mid,   // at `else`: emit `0x0B` (end if), then <B> runs at outer depth!
		Flatten_If_Unr_Else_End,   // at `end`: delete (already closed!)
	}
	actions := make([]Action, len(spans))
	defer delete(actions)
	changed := false

	// Rule 1: Strip `nop` (0x01).
	for sp, i in spans {
		if sp.op == 0x01 {
			actions[i] = .Delete
			changed = true
			if stats != nil { stats.peephole_nops += 1 }
		}
	}

	// Rule 2 & 3: Peepholes over non-deleted instructions:
	//   - `local.tee $x; drop` -> `local.set $x`
	//   - `<pure 0-in producer>; drop` -> delete both!
	prev_idx := -1
	for sp, i in spans {
		if actions[i] != .Keep { continue }
		if sp.op == 0x1A && prev_idx >= 0 { // drop
			psp := spans[prev_idx]
			if psp.op == 0x22 { // local.tee -> local.set
				actions[prev_idx] = .Tee_To_Set
				actions[i] = .Delete
				changed = true
				if stats != nil { stats.peephole_drops += 1 }
				prev_idx = -1
				continue
			} else if is_pure_zero_in_producer(expr, psp) {
				actions[prev_idx] = .Delete
				actions[i] = .Delete
				changed = true
				if stats != nil { stats.peephole_drops += 1 }
				prev_idx = -1
				continue
			}
		}
		prev_idx = i
	}

	// Rule 4, 5, 6, 7: Structural CFG simplifications on void `if` and `block`.
	any_depth_change := false
	for fi in 1 ..< len(frames_all) {
		f := frames_all[fi]
		if !f.is_void || f.start_i < 0 || f.end_i < 0 { continue }
		if actions[f.start_i] != .Keep || actions[f.end_i] != .Keep { continue }

		if f.op == 0x04 { // void `if`
			if f.else_i >= 0 {
				// Empty trailing `else`: no non-deleted inst between else_i and end_i.
				else_empty := true
				for k in f.else_i + 1 ..< f.end_i {
					if actions[k] != .Delete { else_empty = false; break }
				}
				if else_empty {
					actions[f.else_i] = .Delete
					changed = true
					if stats != nil { stats.peephole_elses += 1 }
					continue
				}

				// `if (void) unreachable else <B> end` (untargeted, no legacy EH):
				// Verify then-arm is literally just `[unreachable]` (ignoring deleted nops).
				if !has_legacy_eh && !f.targeted {
					then_count := 0
					then_only_unr := true
					for k in f.start_i + 1 ..< f.else_i {
						if actions[k] == .Delete { continue }
						then_count += 1
						if spans[k].op != 0x00 || then_count > 1 {
							then_only_unr = false
							break
						}
					}
					if then_only_unr && then_count == 1 {
						actions[f.start_i] = .Flatten_If_Unr_Else_Start
						actions[f.else_i] = .Flatten_If_Unr_Else_Mid
						actions[f.end_i] = .Flatten_If_Unr_Else_End
						changed = true
						any_depth_change = true
						if stats != nil { stats.peephole_ifs += 1 }
						continue
					}
				}
			} else {
				// Empty `if (void) end` -> `drop`!
				body_empty := true
				for k in f.start_i + 1 ..< f.end_i {
					if actions[k] != .Delete { body_empty = false; break }
				}
				if body_empty {
					actions[f.start_i] = .Empty_If_To_Drop
					actions[f.end_i] = .Delete
					changed = true
					if stats != nil { stats.peephole_ifs += 1 }
					continue
				}
			}
		} else if f.op == 0x02 && !has_legacy_eh && !f.targeted && !f.contains_unr {
			// Untargeted void `block ... end` with no `unreachable` (100% stack-invariant!).
			actions[f.start_i] = .Remove_Block_Start
			actions[f.end_i] = .Remove_Block_End
			changed = true
			any_depth_change = true
			if stats != nil { stats.peephole_blocks += 1 }
		}
	}

	if !changed {
		return nil, false, .None
	}

	// Emit transformed instruction stream, tracking removed frames for branch-depth adjustment.
	out := make([dynamic]u8, 0, len(expr), allocator)
	frame_removed := make([dynamic]bool, 0, 16)
	defer delete(frame_removed)
	append(&frame_removed, false) // function frame

	for sp, i in spans {
		act := actions[i]
		switch act {
		case .Delete:
			continue
		case .Tee_To_Set:
			write_byte(&out, 0x21) // local.set
			write_bytes(&out, expr[sp.start + 1 : sp.end])
		case .Empty_If_To_Drop:
			write_byte(&out, 0x1A) // drop
		case .Remove_Block_Start:
			append(&frame_removed, true)
		case .Remove_Block_End:
			if len(frame_removed) > 1 { pop(&frame_removed) }
		case .Flatten_If_Unr_Else_Start:
			// Emit `if (void)` normally; inside `then` arm it's just `unreachable`, then at `else` we emit `end`!
			write_bytes(&out, expr[sp.start : sp.end])
			append(&frame_removed, false)
		case .Flatten_If_Unr_Else_Mid:
			// Close the `if (void) unreachable` right here, and mark frame as removed for the `<B>` body!
			write_byte(&out, 0x0B) // end if
			if len(frame_removed) > 1 {
				frame_removed[len(frame_removed) - 1] = true
			}
		case .Flatten_If_Unr_Else_End:
			if len(frame_removed) > 1 { pop(&frame_removed) }
		case .Keep:
			if any_depth_change {
				switch sp.op {
				case 0x02, 0x03, 0x04, 0x06:
					write_bytes(&out, expr[sp.start : sp.end])
					append(&frame_removed, false)
				case 0x1F:
					emit_adjusted_branch(&out, expr, sp, frame_removed[:])
					append(&frame_removed, false)
				case 0x0B, 0x18:
					write_bytes(&out, expr[sp.start : sp.end])
					if len(frame_removed) > 1 { pop(&frame_removed) }
				case 0x0C, 0x0D, 0x0E, 0xD5, 0xD6:
					emit_adjusted_branch(&out, expr, sp, frame_removed[:])
				case:
					write_bytes(&out, expr[sp.start : sp.end])
				}
			} else {
				write_bytes(&out, expr[sp.start : sp.end])
			}
		}
	}

	return out[:], true, .None
}

// Optimize a single function body with iterative peephole & CFG cleanup (up to 4 passes).
opt_peephole_body :: proc(body: []u8, stats: ^Opt_Report, allocator := context.allocator) -> ([]u8, bool, Error) {
	expr_off, err := skip_locals(body)
	if err != .None { return nil, false, err }

	cur := body[expr_off:]
	owned_cur: []u8 = nil
	any_changed := false

	for _ in 0 ..< 4 {
		next, did, perr := peephole_expr_once(cur, stats)
		if perr != .None {
			if owned_cur != nil { delete(owned_cur) }
			return nil, false, perr
		}
		if !did { break }
		if owned_cur != nil { delete(owned_cur) }
		owned_cur = next
		cur = next
		any_changed = true
	}

	if !any_changed {
		return nil, false, .None
	}

	out := make([dynamic]u8, 0, expr_off + len(cur), allocator)
	write_bytes(&out, body[:expr_off])
	write_bytes(&out, cur)
	delete(owned_cur)
	if stats != nil && len(body) > len(out) {
		stats.bytes_saved += len(body) - len(out)
	}
	return out[:], true, .None
}

// ============================================================================
// Helper: compute non-address-taken internal function eligibility
// ============================================================================

@(private="file")
compute_external_or_addr_taken :: proc(m: ^Module, allocator := context.allocator) -> ([]bool, Error) {
	n_funcs := int(total_func_count(m))
	pinned := make([]bool, n_funcs, allocator)
	for i in 0 ..< int(m.n_func_imports) {
		pinned[i] = true
	}
	for ex in m.exports {
		if ex.kind == .Func && int(ex.index) < n_funcs {
			pinned[ex.index] = true
		}
	}
	if m.has_start && int(m.start_func) < n_funcs {
		pinned[m.start_func] = true
	}
	for seg in m.elems {
		if seg.flags <= 3 {
			for fi in seg.func_indices {
				if int(fi) < n_funcs { pinned[fi] = true }
			}
		} else {
			for ex in seg.exprs {
				r := reader_init(ex)
				er: Expr_Refs
				defer expr_refs_destroy(&er)
				if walk_expr(&r, &er, nil, nil) == .None {
					for fi in er.ref_funcs {
						if int(fi) < n_funcs { pinned[fi] = true }
					}
				}
			}
		}
	}
	for g in m.globals {
		r := reader_init(g.init_expr)
		er: Expr_Refs
		defer expr_refs_destroy(&er)
		if walk_expr(&r, &er, nil, nil) == .None {
			for fi in er.ref_funcs {
				if int(fi) < n_funcs { pinned[fi] = true }
			}
		}
	}
	for body in m.codes {
		refs: Expr_Refs
		defer expr_refs_destroy(&refs)
		err := scan_code_body(body, &refs)
		if err != .None {
			delete(pinned)
			return nil, err
		}
		for fi in refs.ref_funcs {
			if int(fi) < n_funcs { pinned[fi] = true }
		}
	}
	return pinned, .None
}

// Parse individual param valtype byte slices from `ft`.
@(private="file")
parse_param_valtypes :: proc(ft: Func_Type, allocator := context.allocator) -> ([dynamic][]u8, Error) {
	if len(ft.raw) < 3 || ft.raw[0] != 0x60 { return nil, .Invalid_Type }
	r := reader_init(ft.raw[1:])
	np, err := read_uleb32(&r)
	if err != .None { return nil, err }
	res := make([dynamic][]u8, 0, int(np), allocator)
	for _ in 0 ..< np {
		s := r.pos
		if verr := skip_valtype(&r); verr != .None { delete(res); return nil, verr }
		append(&res, ft.raw[1 + s : 1 + r.pos])
	}
	return res, .None
}

@(private="file")
build_func_type_raw :: proc(param_slices: [][]u8, results_raw_after_count: []u8, orig_ft: Func_Type, allocator := context.allocator) -> []u8 {
	// Extract result count + result bytes cleanly from orig_ft.raw.
	r := reader_init(orig_ft.raw[1:])
	np, _ := read_uleb32(&r)
	for _ in 0 ..< np { _ = skip_valtype(&r) }
	res_section := orig_ft.raw[1 + r.pos:]
	_ = results_raw_after_count

	buf := make([dynamic]u8, 0, 4 + len(res_section) + len(param_slices), allocator)
	write_byte(&buf, 0x60)
	write_uleb32(&buf, u32(len(param_slices)))
	for p in param_slices {
		write_bytes(&buf, p)
	}
	write_bytes(&buf, res_section)
	return buf[:]
}

// ============================================================================
// Sub-pass 2: Dead-Argument Elimination (DAE) on internal functions
// ============================================================================

@(private="file")
opt_dead_args :: proc(
	m: ^Module,
	owned_bufs: ^[dynamic][]u8,
	stats: ^Opt_Report,
) -> (changed: bool, err: Error) {
	n_defs := len(m.codes)
	if n_defs == 0 { return false, .None }

	pinned, perr := compute_external_or_addr_taken(m)
	if perr != .None { return false, perr }
	defer delete(pinned)

	// Step 1: Identify trailing unused parameters in non-pinned defined functions.
	drop_trail := make([]u32, n_defs)
	defer delete(drop_trail)
	orig_nparams := make([]u32, n_defs)
	defer delete(orig_nparams)
	any_candidate := false

	for di in 0 ..< n_defs {
		fidx := m.n_func_imports + u32(di)
		if pinned[fidx] { continue }
		ft := m.types[m.func_types[di]]
		np, nerr := func_param_count(ft)
		if nerr != .None || np == 0 { continue }
		orig_nparams[di] = np

		used_param := make([]bool, int(np))
		defer delete(used_param)
		body := m.codes[di]
		eoff, eerr := skip_locals(body)
		if eerr != .None { return false, eerr }
		r := reader_init(body[eoff:])
		for reader_remaining(&r) > 0 {
			ip := r.pos
			op, serr := step_instruction(&r)
			if serr != .None { return false, serr }
			if op == 0x20 || op == 0x21 || op == 0x22 {
				lr := reader_init(r.data[ip + 1 : r.pos])
				if lidx, lerr := read_uleb32(&lr); lerr == .None && lidx < np {
					used_param[lidx] = true
				}
			}
		}

		k: u32 = 0
		for p := int(np) - 1; p >= 0; p -= 1 {
			if used_param[p] { break }
			k += 1
		}
		if k > 0 {
			drop_trail[di] = k
			any_candidate = true
		}
	}
	if !any_candidate { return false, .None }

	// Step 2: Estimate net byte delta per candidate across all call sites so DAE NEVER increases size!
	// For each call site to candidate `di` dropping `k` trailing args:
	//   - If the `j` immediately preceding instructions are pure 0-in producers, each saves ~2B (instead of +1B drop)!
	//   - Otherwise each non-foldable arg costs +1B (`drop`).
	est_delta := make([]int, n_defs)
	defer delete(est_delta)
	for di in 0 ..< n_defs {
		if drop_trail[di] > 0 {
			// Shrinking callee type saves ~drop_trail bytes (if unique) + callee local index shrinks slightly.
			est_delta[di] = -int(drop_trail[di])
		}
	}

	for body in m.codes {
		eoff, eerr := skip_locals(body)
		if eerr != .None { return false, eerr }
		expr := body[eoff:]
		spans, serr := parse_inst_spans(expr)
		if serr != .None { return false, serr }
		defer delete(spans)

		for sp, i in spans {
			if sp.op != 0x10 && sp.op != 0x12 { continue }
			cr := reader_init(expr[sp.start + 1 : sp.end])
			callee, cerr := read_uleb32(&cr)
			if cerr != .None || callee < m.n_func_imports { continue }
			cdi := int(callee - m.n_func_imports)
			if cdi >= n_defs || drop_trail[cdi] == 0 { continue }

			k := int(drop_trail[cdi])
			folded := 0
			for j := 1; j <= k && i - j >= 0; j += 1 {
				psp := spans[i - j]
				if is_pure_zero_in_producer(expr, psp) {
					est_delta[cdi] -= (psp.end - psp.start)
					folded += 1
				} else {
					break
				}
			}
			est_delta[cdi] += (k - folded)
		}
	}

	accepted := 0
	for di in 0 ..< n_defs {
		if drop_trail[di] > 0 {
			if est_delta[di] > 0 {
				drop_trail[di] = 0
			} else {
				accepted += 1
			}
		}
	}
	if accepted == 0 { return false, .None }

	// Step 3: Rewrite caller sites (emit `k` drops before `call $f`/`return_call $f`)
	// AND shift declared local indices in DAE callees down by `k`!
	for di in 0 ..< n_defs {
		body := m.codes[di]
		eoff, eerr := skip_locals(body)
		if eerr != .None { return false, eerr }
		expr := body[eoff:]

		shift_k := drop_trail[di]
		np := orig_nparams[di]

		// Quick check whether this body calls any DAE callee or needs local shift.
		needs_rewrite := shift_k > 0
		if !needs_rewrite {
			sr := reader_init(expr)
			for reader_remaining(&sr) > 0 {
				ip := sr.pos
				op, serr := step_instruction(&sr)
				if serr != .None { return false, serr }
				if op == 0x10 || op == 0x12 {
					cr := reader_init(expr[ip + 1 : sr.pos])
					callee, cerr := read_uleb32(&cr)
					if cerr == .None && callee >= m.n_func_imports {
						cdi := int(callee - m.n_func_imports)
						if cdi < n_defs && drop_trail[cdi] > 0 {
							needs_rewrite = true
							break
						}
					}
				}
			}
		}
		if !needs_rewrite { continue }

		out := make([dynamic]u8, 0, len(body) + 16)
		write_bytes(&out, body[:eoff])
		r := reader_init(expr)
		for reader_remaining(&r) > 0 {
			ip := r.pos
			op, serr := step_instruction(&r)
			if serr != .None { delete(out); return false, serr }

			if op == 0x10 || op == 0x12 {
				cr := reader_init(expr[ip + 1 : r.pos])
				callee, cerr := read_uleb32(&cr)
				if cerr == .None && callee >= m.n_func_imports {
					cdi := int(callee - m.n_func_imports)
					if cdi < n_defs && drop_trail[cdi] > 0 {
						for _ in 0 ..< drop_trail[cdi] {
							write_byte(&out, 0x1A) // drop
						}
					}
				}
				write_bytes(&out, expr[ip:r.pos])
			} else if shift_k > 0 && (op == 0x20 || op == 0x21 || op == 0x22) {
				lr := reader_init(expr[ip + 1 : r.pos])
				lidx, _ := read_uleb32(&lr)
				write_byte(&out, op)
				if lidx >= np {
					write_uleb32(&out, lidx - shift_k)
				} else {
					write_uleb32(&out, lidx)
				}
			} else {
				write_bytes(&out, expr[ip:r.pos])
			}
		}
		append(owned_bufs, out[:])
		m.codes[di] = out[:]
	}

	// Step 4: Shrink callee Func_Types.
	for di in 0 ..< n_defs {
		k := drop_trail[di]
		if k == 0 { continue }
		orig_ft := m.types[m.func_types[di]]
		pslices, pserr := parse_param_valtypes(orig_ft)
		if pserr != .None { return false, pserr }
		defer delete(pslices)
		kept_n := len(pslices) - int(k)
		new_raw := build_func_type_raw(pslices[:kept_n], orig_ft.results, orig_ft)

		found := -1
		for t, idx in m.types {
			if bytes.equal(t.raw, new_raw) {
				found = idx
				break
			}
		}
		if found >= 0 {
			delete(new_raw)
			m.func_types[di] = u32(found)
		} else {
			append(owned_bufs, new_raw)
			// Re-parse params/results slices cleanly from new_raw.
			tr := reader_init(new_raw[1:])
			n_p, _ := read_uleb32(&tr)
			pstart := 1 + tr.pos
			for _ in 0 ..< n_p { _ = skip_valtype(&tr) }
			pend := 1 + tr.pos
			n_r, _ := read_uleb32(&tr)
			rstart := 1 + tr.pos
			for _ in 0 ..< n_r { _ = skip_valtype(&tr) }
			rend := 1 + tr.pos
			new_ti := u32(len(m.types))
			append(&m.types, Func_Type{raw = new_raw, params = new_raw[pstart:pend], results = new_raw[rstart:rend]})
			m.func_types[di] = new_ti
		}
		if stats != nil {
			stats.dae_funcs += 1
			stats.dae_params_removed += int(k)
		}
	}

	return true, .None
}

// ============================================================================
// Sub-pass 3: Tiny Leaf Function Inlining (strictly size-guarded!)
// ============================================================================

@(private="file")
uleb32_len :: proc(v: u32) -> int {
	n := 1
	x := v
	for x >= 0x80 {
		x >>= 7
		n += 1
	}
	return n
}

@(private="file")
opt_inline_leaves :: proc(
	m: ^Module,
	owned_bufs: ^[dynamic][]u8,
	stats: ^Opt_Report,
) -> (changed: bool, err: Error) {
	n_defs := len(m.codes)
	if n_defs == 0 { return false, .None }

	pinned, perr := compute_external_or_addr_taken(m)
	if perr != .None { return false, perr }
	defer delete(pinned)

	MAX_LEAF_EXPR_BYTES :: 16

	Inline_Cand :: struct {
		eligible:     bool,
		splice_bytes: []u8, // exact bytes to substitute for `call $f`
	}
	cands := make([]Inline_Cand, n_defs)
	defer delete(cands)

	any_cand := false
	for di in 0 ..< n_defs {
		body := m.codes[di]
		if len(body) < 2 || body[0] != 0x00 || body[len(body) - 1] != 0x0B { continue }
		expr_inner := body[1 : len(body) - 1]
		if len(expr_inner) > MAX_LEAF_EXPR_BYTES { continue }

		np, nerr := func_param_count(m.types[m.func_types[di]])
		if nerr != .None { continue }

		spans, serr := parse_inst_spans(expr_inner)
		if serr != .None { continue }
		defer delete(spans)

		// Verify: starts with exact `local.get 0, local.get 1, ..., local.get (np-1)` (if np > 0),
		// and NO other local ops, NO control flow, and NO calls anywhere in the remainder!
		if len(spans) < int(np) { continue }
		ok := true
		for p in 0 ..< int(np) {
			if spans[p].op != 0x20 { ok = false; break }
			lr := reader_init(expr_inner[spans[p].start + 1 : spans[p].end])
			lidx, lerr := read_uleb32(&lr)
			if lerr != .None || lidx != u32(p) { ok = false; break }
		}
		if !ok { continue }

		splice_start := spans[np].start if int(np) < len(spans) else len(expr_inner)
		for k in int(np) ..< len(spans) {
			op := spans[k].op
			switch op {
			case 0x00, // unreachable (could change caller validation if inlined? safe inside block, skip to be conservative!)
			     0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B,
			     0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15,
			     0x18, 0x19, 0x1F, 0x20, 0x21, 0x22, 0xD5, 0xD6:
				ok = false
			}
			if !ok { break }
		}
		if !ok { continue }

		cands[di] = Inline_Cand{
			eligible     = true,
			splice_bytes = expr_inner[splice_start:],
		}
		any_cand = true
	}
	if !any_cand { return false, .None }

	// Count direct `call` and `return_call` sites to each candidate.
	call_counts := make([]int, n_defs)
	defer delete(call_counts)
	has_ret_call := make([]bool, n_defs)
	defer delete(has_ret_call)

	for body in m.codes {
		eoff, eerr := skip_locals(body)
		if eerr != .None { return false, eerr }
		expr := body[eoff:]
		r := reader_init(expr)
		for reader_remaining(&r) > 0 {
			ip := r.pos
			op, serr := step_instruction(&r)
			if serr != .None { return false, serr }
			if op == 0x10 || op == 0x12 {
				cr := reader_init(expr[ip + 1 : r.pos])
				callee, cerr := read_uleb32(&cr)
				if cerr == .None && callee >= m.n_func_imports {
					cdi := int(callee - m.n_func_imports)
					if cdi < n_defs && cands[cdi].eligible {
						if op == 0x10 { call_counts[cdi] += 1 }
						else { has_ret_call[cdi] = true }
					}
				}
			}
		}
	}

	// Strictly size-guarded decision: inline iff net byte delta <= 0!
	do_inline := make([]bool, n_defs)
	defer delete(do_inline)
	any_do := false
	for di in 0 ..< n_defs {
		if !cands[di].eligible || call_counts[di] == 0 { continue }
		fidx := m.n_func_imports + u32(di)
		call_len := 1 + uleb32_len(fidx)
		inline_len := len(cands[di].splice_bytes)
		callee_removed := !pinned[fidx] && !has_ret_call[di]
		delta := call_counts[di] * (inline_len - call_len)
		if callee_removed {
			delta -= (len(m.codes[di]) + 2)
		}
		if delta <= 0 {
			do_inline[di] = true
			any_do = true
			if stats != nil { stats.inlined_funcs += 1 }
		}
	}
	if !any_do { return false, .None }

	// Rewrite callers, splicing `cands[cdi].splice_bytes` in place of `call $callee`.
	for di in 0 ..< n_defs {
		body := m.codes[di]
		eoff, eerr := skip_locals(body)
		if eerr != .None { return false, eerr }
		expr := body[eoff:]

		hits := 0
		{
			sr := reader_init(expr)
			for reader_remaining(&sr) > 0 {
				ip := sr.pos
				op, serr := step_instruction(&sr)
				if serr != .None { return false, serr }
				if op == 0x10 {
					cr := reader_init(expr[ip + 1 : sr.pos])
					callee, cerr := read_uleb32(&cr)
					if cerr == .None && callee >= m.n_func_imports {
						cdi := int(callee - m.n_func_imports)
						if cdi < n_defs && do_inline[cdi] { hits += 1 }
					}
				}
			}
		}
		if hits == 0 { continue }

		out := make([dynamic]u8, 0, len(body) + hits * 8)
		write_bytes(&out, body[:eoff])
		r := reader_init(expr)
		for reader_remaining(&r) > 0 {
			ip := r.pos
			op, serr := step_instruction(&r)
			if serr != .None { delete(out); return false, serr }
			if op == 0x10 {
				cr := reader_init(expr[ip + 1 : r.pos])
				callee, cerr := read_uleb32(&cr)
				if cerr == .None && callee >= m.n_func_imports {
					cdi := int(callee - m.n_func_imports)
					if cdi < n_defs && do_inline[cdi] {
						write_bytes(&out, cands[cdi].splice_bytes)
						if stats != nil { stats.inlined_sites += 1 }
						continue
					}
				}
			}
			write_bytes(&out, expr[ip:r.pos])
		}
		append(owned_bufs, out[:])
		m.codes[di] = out[:]
	}

	return true, .None
}

// Run full post-shake pure-Odin bytecode optimizer (`--opt`) on `m`, returning optimized `.wasm` bytes.
opt_module :: proc(m: ^Module, icf_mode: Icf_Mode, strip_custom: bool, allocator := context.allocator) -> ([]u8, Opt_Report, Error) {
	context.allocator = allocator
	rep: Opt_Report

	work := m^
	work_types := make([dynamic]Func_Type, len(m.types))
	defer delete(work_types)
	copy(work_types[:], m.types[:])
	work.types = work_types

	work_ftypes := make([dynamic]u32, len(m.func_types))
	defer delete(work_ftypes)
	copy(work_ftypes[:], m.func_types[:])
	work.func_types = work_ftypes

	work_codes := make([dynamic][]u8, len(m.codes))
	defer delete(work_codes)
	copy(work_codes[:], m.codes[:])
	work.codes = work_codes

	owned_bufs := make([dynamic][]u8)
	defer {
		for b in owned_bufs { delete(b) }
		delete(owned_bufs)
	}

	// Pass 1: Peephole & CFG cleanup on all function bodies.
	for di in 0 ..< len(work.codes) {
		nb, did, perr := opt_peephole_body(work.codes[di], &rep)
		if perr != .None { return nil, rep, perr }
		if did {
			append(&owned_bufs, nb)
			work.codes[di] = nb
		}
	}

	// Pass 2: Dead-Argument Elimination (DAE) on internal non-address-taken functions.
	dae_changed, derr := opt_dead_args(&work, &owned_bufs, &rep)
	if derr != .None { return nil, rep, derr }

	// Pass 3: Tiny leaf inlining (size-guarded).
	inl_changed, ierr := opt_inline_leaves(&work, &owned_bufs, &rep)
	if ierr != .None { return nil, rep, ierr }

	// Pass 4: Second peephole + dead-local compaction if DAE or inlining modified bodies!
	if dae_changed || inl_changed {
		cstats: Compact_Stats
		for di in 0 ..< len(work.codes) {
			nb, did, perr := opt_peephole_body(work.codes[di], &rep)
			if perr != .None { return nil, rep, perr }
			if did {
				append(&owned_bufs, nb)
				work.codes[di] = nb
			}
			if np, nerr := func_param_count(work.types[work.func_types[di]]); nerr == .None {
				cb, did_c, cerr := compact_code_body(work.codes[di], np, &cstats)
				if cerr == .None && did_c {
					append(&owned_bufs, cb)
					work.codes[di] = cb
				}
			}
		}
	}

	// Pass 5: If DAE or inlining created dead callees or duplicate types/functions,
	// run a lightweight cleanup shake (retaining ALL current exports & imports, deduping types, optional ICF)!
	if dae_changed || inl_changed {
		clean_opts := Shake_Options{
			keep_imports       = true,
			keep_memory_export = true,
			icf_mode           = icf_mode,
			strip_custom       = strip_custom,
		}
		out_bytes, _, serr := shake_module(&work, clean_opts, allocator)
		if serr != .None { return nil, rep, serr }
		if m.total_bytes > len(out_bytes) {
			rep.bytes_saved = m.total_bytes - len(out_bytes)
		}
		return out_bytes, rep, .None
	}

	out_bytes := encode_module(&work, allocator)
	if m.total_bytes > len(out_bytes) {
		rep.bytes_saved = m.total_bytes - len(out_bytes)
	}
	return out_bytes, rep, .None
}
