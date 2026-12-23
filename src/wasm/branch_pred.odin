package wasm

// Ball-Larus ('93) / Wu-Larus ('94) Static Branch Prediction on WebAssembly's
// Structured Control-Flow Graph, plus Jacobsen-Rotenberg-Smith ('96) confidence
// gating for zero-profile `.Split` outlining (NEVER for destructive trap pruning).

Branch_Site_Kind :: enum u8 {
	If,
	Br_If,
}

Branch_Prediction :: struct {
	func_def_idx:   u32,
	kind:           Branch_Site_Kind,
	inst_off:       int, // byte offset within expr (after locals) of 0x04 (`if`) or 0x0D (`br_if`)
	func_off:       int, // byte offset within m.codes[func_def_idx] (from locals start: expr_off + inst_off)
	taken_p:        f32, // estimated P(condition true / branch taken) in [0.0, 1.0]; 0.5 = unknown
	confidence:     f32, // calibrated confidence in [0.0, 1.0]; 0.0 when no heuristic fires
	cold_arm_start: int, // expr-relative start of predicted-cold arm (-1 if none / br_if / uncertain)
	cold_arm_end:   int, // expr-relative end of predicted-cold arm (-1 if none / br_if / uncertain)
}

Branch_Vote :: struct {
	taken_p: f32, // heuristic probability in (0.0, 1.0)
	weight:  f32, // heuristic confidence weight in (0.0, 1.0]
}

@(private="file")
Pred_Inst :: struct {
	pos:     int,
	end_pos: int,
	op:      u8,
	imm_u32: u32,
	imm_i32: i32,
}

@(private="file")
Ctrl_Frame :: struct {
	op:       u8,  // 0x00 = function root, 0x02 = block, 0x03 = loop, 0x04 = if, 0x06 = try, 0x1F = try_table
	open_idx: int, // index in insts of opening op (-1 for function root)
	end_idx:  int, // index in insts of closing `end`/`delegate`
}

// Wu-Larus ('94) Dempster-Shafer / Bayesian combination of multiple firing heuristics,
// paired with calibrated agreement-based confidence in [0.0, 1.0].
// Returns (0.5, 0.0) when no heuristic fires; reduces confidence when heuristics disagree.
combine_branch_heuristics :: proc(votes: []Branch_Vote) -> (taken_p: f32, confidence: f32) {
	if len(votes) == 0 {
		return 0.5, 0.0
	}

	clamp_p :: proc(p: f32) -> f32 {
		if p < 0.01 { return 0.01 }
		if p > 0.99 { return 0.99 }
		return p
	}

	if len(votes) == 1 {
		v := votes[0]
		p := clamp_p(v.taken_p)
		w := clamp(v.weight, f32(0.0), f32(1.0))
		return p, w
	}

	// Iteratively combine probabilities with the Wu-Larus ('94) rule:
	//   d = p * p_i + (1 - p) * (1 - p_i)
	//   p' = (p * p_i) / d
	p := clamp_p(votes[0].taken_p)
	for i in 1 ..< len(votes) {
		pi := clamp_p(votes[i].taken_p)
		d := p * pi + (1.0 - p) * (1.0 - pi)
		if d > 1e-6 {
			p = clamp_p((p * pi) / d)
		} else {
			p = 0.5
		}
	}

	pos_w: f32 = 0.0
	neg_w: f32 = 0.0
	max_w: f32 = 0.0
	for v in votes {
		w := clamp(v.weight, f32(0.0), f32(1.0))
		if w > max_w { max_w = w }
		if v.taken_p > 0.5 {
			pos_w += w
		} else if v.taken_p < 0.5 {
			neg_w += w
		}
	}

	total_w := pos_w + neg_w
	if total_w <= 1e-6 {
		return 0.5, 0.0
	}

	if pos_w > 0.0 && neg_w > 0.0 {
		// Heuristics disagree: scale confidence down by net directional agreement.
		diff := pos_w - neg_w
		if diff < 0.0 { diff = -diff }
		agreement := diff / total_w
		conf := clamp(max_w * agreement, f32(0.0), f32(0.99))
		return p, conf
	}

	// Unanimous agreement: gently reinforce confidence above strongest individual vote.
	boost := f32(len(votes) - 1) * 0.03
	conf := clamp(max_w + boost, f32(0.0), f32(0.99))
	return p, conf
}

@(private="file")
ascii_lower :: proc(c: u8) -> u8 {
	if c >= 'A' && c <= 'Z' {
		return c + ('a' - 'A')
	}
	return c
}

@(private="file")
contains_ascii_ci :: proc(haystack: string, needle: string) -> bool {
	if len(needle) == 0 || len(needle) > len(haystack) {
		return false
	}
	limit := len(haystack) - len(needle)
	for i in 0 ..= limit {
		matched := true
		for j in 0 ..< len(needle) {
			if ascii_lower(haystack[i + j]) != ascii_lower(needle[j]) {
				matched = false
				break
			}
		}
		if matched {
			return true
		}
	}
	return false
}

@(private="file")
is_panic_name :: proc(name: string) -> bool {
	if len(name) == 0 { return false }
	keywords := [?]string{
		"panic",
		"abort",
		"trap",
		"unreachable",
		"oom",
		"throw",
		"bounds_check",
		"out_of_bounds",
		"assert",
		"fatal",
	}
	for kw in keywords {
		if contains_ascii_ci(name, kw) {
			return true
		}
	}
	return false
}

@(private="file")
is_panic_callee :: proc(m: ^Module, fidx: u32) -> bool {
	if nm, ok := m.func_names[fidx]; ok {
		if is_panic_name(nm) { return true }
	}
	if fidx < m.n_func_imports {
		cur: u32 = 0
		for imp in m.imports {
			if imp.kind != .Func { continue }
			if cur == fidx {
				if is_panic_name(imp.field_name) || is_panic_name(imp.module_name) {
					return true
				}
				break
			}
			cur += 1
		}
	}
	for ex in m.exports {
		if ex.kind == .Func && ex.index == fidx {
			if is_panic_name(ex.name) { return true }
		}
	}
	return false
}

// Check whether a top-level instruction range [start_idx, end_idx) unconditionally
// executes a trap/panic/throw (`unreachable`, `throw`, `throw_ref`, or a panic-named call).
// Ignores instructions nested inside inner control blocks so a nested error check inside
// a normal arm does not misclassify the outer arm as panic.
@(private="file")
arm_is_panic_or_abort :: proc(m: ^Module, insts: []Pred_Inst, start_idx: int, end_idx: int) -> bool {
	if start_idx >= end_idx || start_idx < 0 || end_idx > len(insts) {
		return false
	}
	nest := 0
	for k in start_idx ..< end_idx {
		inst := insts[k]
		if nest == 0 {
			switch inst.op {
			case 0x00, 0x08, 0x0A: // unreachable, throw, throw_ref
				return true
			case 0x10, 0x12: // call, return_call
				if is_panic_callee(m, inst.imm_u32) {
					return true
				}
			case 0x0C, 0x0E, 0x0F: // br, br_table, return: normal exit before any trap
				return false
			}
		}
		switch inst.op {
		case 0x02, 0x03, 0x04, 0x06, 0x1F:
			nest += 1
		case 0x0B, 0x18:
			if nest > 0 { nest -= 1 }
		}
	}
	return false
}

// Returns true if [start_idx, end_idx) has a top-level early `return` (0x0F).
@(private="file")
arm_has_top_return :: proc(insts: []Pred_Inst, start_idx: int, end_idx: int) -> bool {
	if start_idx >= end_idx || start_idx < 0 || end_idx > len(insts) {
		return false
	}
	nest := 0
	for k in start_idx ..< end_idx {
		inst := insts[k]
		if nest == 0 && inst.op == 0x0F {
			return true
		}
		switch inst.op {
		case 0x02, 0x03, 0x04, 0x06, 0x1F:
			nest += 1
		case 0x0B, 0x18:
			if nest > 0 { nest -= 1 }
		}
	}
	return false
}

// Returns true if [start_idx, end_idx) is a short bailout arm (return, br, trap, or
// small constant error-value arm of <= 6 instructions and <= 24 bytes).
@(private="file")
arm_is_short_bailout :: proc(m: ^Module, insts: []Pred_Inst, start_idx: int, end_idx: int) -> bool {
	if start_idx >= end_idx || start_idx < 0 || end_idx > len(insts) {
		return false
	}
	if arm_is_panic_or_abort(m, insts, start_idx, end_idx) {
		return true
	}
	n_insts := end_idx - start_idx
	byte_len := insts[end_idx - 1].end_pos - insts[start_idx].pos
	if n_insts > 6 || byte_len > 24 {
		return false
	}
	nest := 0
	for k in start_idx ..< end_idx {
		inst := insts[k]
		if nest == 0 {
			switch inst.op {
			case 0x00, 0x08, 0x0A, 0x0C, 0x0F: // unreachable, throw, throw_ref, br, return
				return true
			}
		}
		switch inst.op {
		case 0x02, 0x03, 0x04, 0x06, 0x1F:
			nest += 1
		case 0x0B, 0x18:
			if nest > 0 { nest -= 1 }
		}
	}
	// Single small error constant (e.g. `i32.const -1` or `i32.const 0`) as a short arm.
	if n_insts == 1 && insts[start_idx].op == 0x41 && insts[start_idx].imm_i32 <= 0 {
		return true
	}
	return false
}

// Returns true if [start_idx, end_idx) begins with (within first 4 top-level ops) a memory load/store.
@(private="file")
arm_starts_with_mem_op :: proc(insts: []Pred_Inst, start_idx: int, end_idx: int) -> bool {
	if start_idx >= end_idx || start_idx < 0 || end_idx > len(insts) {
		return false
	}
	limit := min(end_idx, start_idx + 4)
	for k in start_idx ..< limit {
		op := insts[k].op
		if op >= 0x28 && op <= 0x3E {
			return true
		}
		if op == 0x02 || op == 0x03 || op == 0x04 || op == 0x06 || op == 0x1F || op == 0x0B {
			break
		}
	}
	return false
}

// Detects error-code comparison patterns immediately preceding instruction index `i`:
//   - `i32.const K (K <= 0 && K >= -64); i32.lt_s / i32.le_s / i32.eq / i32.ne`
//   - `i32.const K (K <= 0 && K >= -64); local.get/global.get; i32.gt_s / i32.ge_s / i32.eq / i32.ne`
//   - `i32.const K (1 <= K <= 16); i32.eq`
@(private="file")
is_error_code_compare :: proc(insts: []Pred_Inst, i: int) -> bool {
	if i < 2 { return false }
	cmp_op := insts[i - 1].op
	prev := insts[i - 2]
	if prev.op == 0x41 {
		k := prev.imm_i32
		switch cmp_op {
		case 0x48, 0x4C: // i32.lt_s, i32.le_s (e.g. `x < 0` or `x <= -1`)
			return k <= 0 && k >= -64
		case 0x46: // i32.eq (e.g. `err == -1` or small error code `err == 1`)
			return (k < 0 && k >= -64) || (k >= 1 && k <= 16)
		case 0x47: // i32.ne (e.g. `err != 0`)
			return k == 0
		}
	}
	if i >= 3 && (prev.op == 0x20 || prev.op == 0x22 || prev.op == 0x23) {
		cinst := insts[i - 3]
		if cinst.op == 0x41 {
			k := cinst.imm_i32
			switch cmp_op {
			case 0x4A, 0x4E: // `0 > x` / `0 >= x`
				return k <= 0 && k >= -64
			case 0x46: // `-1 == err`
				return (k < 0 && k >= -64) || (k >= 1 && k <= 16)
			case 0x47: // `0 != err`
				return k == 0
			}
		}
	}
	return false
}

// Predict all `if` and `br_if` branch sites inside a single defined function body.
predict_func_branches :: proc(
	m: ^Module,
	func_def_idx: u32,
	allocator := context.allocator,
) -> ([]Branch_Prediction, Error) {
	if int(func_def_idx) >= len(m.codes) {
		return nil, .Unexpected_EOF
	}
	body := m.codes[func_def_idx]
	expr_off, err := skip_locals(body)
	if err != .None {
		return nil, err
	}
	expr := body[expr_off:]

	// Pass 1: decode instructions into a compact flat slice.
	insts := make([dynamic]Pred_Inst, 0, max(len(expr) / 2, 16))
	defer delete(insts)

	r := reader_init(expr)
	for reader_remaining(&r) > 0 {
		pos := r.pos
		op, serr := step_instruction(&r)
		if serr != .None {
			return nil, serr
		}
		pi := Pred_Inst{
			pos     = pos,
			end_pos = r.pos,
			op      = op,
		}
		switch op {
		case 0x0C, 0x0D, 0x10, 0x12: // br, br_if, call, return_call
			ir := reader_init(expr[pos + 1 : r.pos])
			v, ierr := read_uleb32(&ir)
			if ierr == .None { pi.imm_u32 = v }
		case 0x41: // i32.const
			ir := reader_init(expr[pos + 1 : r.pos])
			v, ierr := read_sleb32(&ir)
			if ierr == .None { pi.imm_i32 = v }
		}
		append(&insts, pi)
	}

	if len(insts) == 0 {
		return nil, .None
	}

	// Pass 2: precompute matching `else` and `end`/`delegate` indices for structured blocks.
	if_else := make([]int, len(insts))
	block_end := make([]int, len(insts))
	defer delete(if_else)
	defer delete(block_end)
	for i in 0 ..< len(insts) {
		if_else[i] = -1
		block_end[i] = -1
	}

	match_stack := make([dynamic]int, 0, 16)
	defer delete(match_stack)
	append(&match_stack, -1) // function root

	for inst, i in insts {
		switch inst.op {
		case 0x02, 0x03, 0x04, 0x06, 0x1F:
			append(&match_stack, i)
		case 0x05: // else
			if len(match_stack) > 0 {
				top_idx := match_stack[len(match_stack) - 1]
				if top_idx >= 0 && insts[top_idx].op == 0x04 {
					if_else[top_idx] = i
				}
			}
		case 0x0B, 0x18: // end, delegate
			if len(match_stack) > 0 {
				top_idx := pop(&match_stack)
				if top_idx >= 0 {
					block_end[top_idx] = i
				}
			}
		}
	}

	// Pass 3: walk structured CFG with live control-frame stack and score each `if` / `br_if`.
	preds := make([dynamic]Branch_Prediction, 0, 8, allocator)
	ctrl_stack := make([dynamic]Ctrl_Frame, 0, 16)
	defer delete(ctrl_stack)
	append(&ctrl_stack, Ctrl_Frame{op = 0x00, open_idx = -1, end_idx = len(insts) - 1})

	votes_buf: [8]Branch_Vote

	for inst, i in insts {
		switch inst.op {
		case 0x02, 0x03, 0x06, 0x1F:
			append(&ctrl_stack, Ctrl_Frame{
				op       = inst.op,
				open_idx = i,
				end_idx  = block_end[i] if block_end[i] >= 0 else len(insts) - 1,
			})

		case 0x0B, 0x18:
			if len(ctrl_stack) > 0 {
				pop(&ctrl_stack)
			}

		case 0x0D: // br_if
			n_votes := 0
			add_vote :: proc(buf: ^[8]Branch_Vote, n: ^int, p: f32, w: f32) {
				if n^ < len(buf) {
					buf[n^] = Branch_Vote{taken_p = p, weight = w}
					n^ += 1
				}
			}

			lbl := int(inst.imm_u32)
			target_stack_idx := len(ctrl_stack) - 1 - lbl
			if target_stack_idx >= 0 && target_stack_idx < len(ctrl_stack) {
				target := ctrl_stack[target_stack_idx]

				// 1. Loop branch heuristic (Ball-Larus / Wu-Larus)
				if target.op == 0x03 {
					// Back-edge to enclosing `loop`
					add_vote(&votes_buf, &n_votes, 0.88, 0.85)
				} else {
					// Check if branching exits an enclosing `loop`
					exits_loop := false
					for j in target_stack_idx + 1 ..< len(ctrl_stack) {
						if ctrl_stack[j].op == 0x03 {
							exits_loop = true
							break
						}
					}
					if exits_loop {
						add_vote(&votes_buf, &n_votes, 0.20, 0.80)
					}
				}

				// 2. Guard / panic target or fallthrough heuristic for br_if
				// Fallthrough immediately traps (e.g. `br_if $ok; unreachable`): branch must be taken!
				cur_end := ctrl_stack[len(ctrl_stack) - 1].end_idx
				if i + 1 < cur_end && arm_is_panic_or_abort(m, insts[:], i + 1, min(i + 4, cur_end)) {
					add_vote(&votes_buf, &n_votes, 0.95, 0.92)
				}
				// Target is a `block` whose immediate post-`end` continuation is a panic/trap handler
				if target.op == 0x02 && target.end_idx >= 0 && target_stack_idx > 0 {
					parent_end := ctrl_stack[target_stack_idx - 1].end_idx
					if target.end_idx + 1 < parent_end &&
					   arm_is_panic_or_abort(m, insts[:], target.end_idx + 1, min(target.end_idx + 5, parent_end)) {
						add_vote(&votes_buf, &n_votes, 0.05, 0.92)
					}
				}

				// 3. Early-return bailout check (target is function root)
				if target_stack_idx == 0 && target.op == 0x00 {
					if i > 0 && (insts[i - 1].op == 0x45 || insts[i - 1].op == 0x50 || insts[i - 1].op == 0xD1) {
						add_vote(&votes_buf, &n_votes, 0.15, 0.72)
					} else if is_error_code_compare(insts[:], i) {
						add_vote(&votes_buf, &n_votes, 0.12, 0.74)
					}
				}
			}

			tp, conf := combine_branch_heuristics(votes_buf[:n_votes])
			append(&preds, Branch_Prediction{
				func_def_idx   = func_def_idx,
				kind           = .Br_If,
				inst_off       = inst.pos,
				func_off       = expr_off + inst.pos,
				taken_p        = tp,
				confidence     = conf,
				cold_arm_start = -1,
				cold_arm_end   = -1,
			})

		case 0x04: // if
			eidx := block_end[i]
			elidx := if_else[i]
			has_else := elidx >= 0 && elidx < eidx

			then_start_idx := i + 1
			then_end_idx := elidx if has_else else (eidx if eidx >= 0 else len(insts))
			else_start_idx := (elidx + 1) if has_else else -1
			else_end_idx := eidx if has_else else -1

			then_byte_start := inst.end_pos
			then_byte_end := insts[then_end_idx].pos if then_end_idx < len(insts) else len(expr)
			else_byte_start := insts[elidx].end_pos if has_else else -1
			else_byte_end := insts[eidx].pos if (has_else && eidx >= 0 && eidx < len(insts)) else -1

			then_bytes := max(0, then_byte_end - then_byte_start)
			else_bytes := max(0, else_byte_end - else_byte_start) if has_else else 0

			// Continuation bytes after this `if ... end` inside enclosing frame.
			cont_bytes := 0
			if eidx >= 0 && len(ctrl_stack) > 0 {
				parent_end := ctrl_stack[len(ctrl_stack) - 1].end_idx
				if eidx < parent_end && parent_end < len(insts) {
					cont_bytes = max(0, insts[parent_end].pos - insts[eidx].end_pos)
				}
			}
			other_bytes := else_bytes if has_else else cont_bytes

			n_votes := 0
			add_if_vote :: proc(buf: ^[8]Branch_Vote, n: ^int, p: f32, w: f32) {
				if n^ < len(buf) {
					buf[n^] = Branch_Vote{taken_p = p, weight = w}
					n^ += 1
				}
			}

			// 1. Guard / Panic / Abort heuristic
			then_panic := arm_is_panic_or_abort(m, insts[:], then_start_idx, then_end_idx)
			else_panic := has_else && arm_is_panic_or_abort(m, insts[:], else_start_idx, else_end_idx)
			if then_panic && !else_panic {
				add_if_vote(&votes_buf, &n_votes, 0.05, 0.94)
			} else if else_panic && !then_panic {
				add_if_vote(&votes_buf, &n_votes, 0.95, 0.94)
			}

			then_bailout := arm_is_short_bailout(m, insts[:], then_start_idx, then_end_idx)
			else_bailout := has_else && arm_is_short_bailout(m, insts[:], else_start_idx, else_end_idx)

			// 2. Null / Zero-check pointer heuristic
			if i > 0 {
				prev_op := insts[i - 1].op
				if prev_op == 0x45 || prev_op == 0x50 || prev_op == 0xD1 {
					// i32.eqz / i64.eqz / ref.is_null
					if then_bailout && !else_bailout && (other_bytes > then_bytes || other_bytes >= 8) {
						add_if_vote(&votes_buf, &n_votes, 0.15, 0.72)
					} else if else_bailout && !then_bailout && (then_bytes > else_bytes || arm_starts_with_mem_op(insts[:], then_start_idx, then_end_idx)) {
						add_if_vote(&votes_buf, &n_votes, 0.85, 0.72)
					}
				} else if prev_op == 0x20 || prev_op == 0x22 || prev_op == 0x23 {
					// Non-negated pointer check: `if (ptr) { load/store ... }`
					if arm_starts_with_mem_op(insts[:], then_start_idx, then_end_idx) && (!has_else || else_bailout) {
						add_if_vote(&votes_buf, &n_votes, 0.80, 0.65)
					}
				}
			}

			// 3. Error-code comparison heuristic
			if is_error_code_compare(insts[:], i) {
				if then_bailout && (!else_bailout || (!then_panic && else_panic)) {
					add_if_vote(&votes_buf, &n_votes, 0.12, 0.74)
				} else if else_bailout && (!then_bailout || (!else_panic && then_panic)) {
					add_if_vote(&votes_buf, &n_votes, 0.88, 0.74)
				}
			}

			// 4. Return heuristic (Ball-Larus): one arm returns early, other continues
			then_ret := !then_panic && arm_has_top_return(insts[:], then_start_idx, then_end_idx)
			else_ret := has_else && !else_panic && arm_has_top_return(insts[:], else_start_idx, else_end_idx)
			if then_ret && !else_ret && (other_bytes > then_bytes || other_bytes >= 4) {
				add_if_vote(&votes_buf, &n_votes, 0.28, 0.55)
			} else if else_ret && !then_ret && then_bytes > else_bytes {
				add_if_vote(&votes_buf, &n_votes, 0.72, 0.55)
			}

			tp, conf := combine_branch_heuristics(votes_buf[:n_votes])

			cold_start := -1
			cold_end := -1
			if tp < 0.5 && then_byte_end > then_byte_start {
				cold_start = then_byte_start
				cold_end = then_byte_end
			} else if tp > 0.5 && has_else && else_byte_end > else_byte_start {
				cold_start = else_byte_start
				cold_end = else_byte_end
			}

			append(&preds, Branch_Prediction{
				func_def_idx   = func_def_idx,
				kind           = .If,
				inst_off       = inst.pos,
				func_off       = expr_off + inst.pos,
				taken_p        = tp,
				confidence     = conf,
				cold_arm_start = cold_start,
				cold_arm_end   = cold_end,
			})

			append(&ctrl_stack, Ctrl_Frame{
				op       = 0x04,
				open_idx = i,
				end_idx  = eidx if eidx >= 0 else len(insts) - 1,
			})
		}
	}

	return preds[:], .None
}

// Predict all `if` and `br_if` branches across every defined function in `m`.
predict_module_branches :: proc(
	m: ^Module,
	allocator := context.allocator,
) -> ([]Branch_Prediction, Error) {
	all := make([dynamic]Branch_Prediction, 0, len(m.codes) * 2, allocator)
	for di in 0 ..< len(m.codes) {
		fpreds, err := predict_func_branches(m, u32(di), allocator)
		if err != .None {
			delete(all)
			return nil, err
		}
		if len(fpreds) > 0 {
			append(&all, ..fpreds)
		}
		delete(fpreds)
	}
	return all[:], .None
}

// Jacobsen-Rotenberg-Smith ('96) confidence gating for zero-profile `.Split` outlining.
// Selects only high-confidence, strongly-biased branches that have a concrete cold arm
// byte range. NEVER use this output for destructive trap pruning without a PGO trace!
filter_high_confidence_cold_sites :: proc(
	preds: []Branch_Prediction,
	min_confidence: f32 = 0.85,
	allocator := context.allocator,
) -> []Branch_Prediction {
	out := make([dynamic]Branch_Prediction, 0, len(preds), allocator)
	for p in preds {
		if p.confidence < min_confidence { continue }
		if p.cold_arm_start < 0 || p.cold_arm_end <= p.cold_arm_start { continue }
		if p.taken_p > 0.15 && p.taken_p < 0.85 { continue }
		append(&out, p)
	}
	return out[:]
}
