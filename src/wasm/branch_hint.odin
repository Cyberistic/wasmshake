package wasm

import "core:slice"

// WebAssembly 3.0 `metadata.code.branch_hint` Custom Section Reader, Validator & Writer
// (WebAssembly/branch-hinting proposal), plus PGO `--trace-blocks` -> Branch_Prediction converter.
//
// Exact Wasm 3.0 binary format:
//   Custom section name: "metadata.code.branch_hint"
//   Placement: strictly BEFORE Section 10 (SECTION_CODE), at most one per module.
//   Payload: vec(codemetadatafunc)
//     codemetadatafunc ::= funcidx:u32 vec(item)
//     item             ::= off:u32 size:u32(=1) hint:u8(0x00=unlikely | 0x01=likely)
//   Offsets `off` are byte offsets from the start of the function body (start of locals).

BRANCH_HINT_SECTION_NAME :: "metadata.code.branch_hint"

Branch_Hint_Value :: enum u8 {
	Unlikely = 0x00,
	Likely   = 0x01,
}

Branch_Hint_Item :: struct {
	off:  u32,               // byte offset from start of function body (locals start)
	hint: Branch_Hint_Value, // 0x00 = unlikely, 0x01 = likely
}

Func_Branch_Hints :: struct {
	func_idx: u32, // module-level function index (imports included)
	items:    [dynamic]Branch_Hint_Item,
}

destroy_branch_hints :: proc(entries: []Func_Branch_Hints) {
	for &e in entries {
		delete(e.items)
	}
	delete(entries)
}

// Collect the sorted list of body-relative byte offsets for every `if` (0x04) and
// `br_if` (0x0D) instruction in `body` (including the locals prefix).
@(private="file")
collect_valid_branch_offsets :: proc(body: []u8, out: ^[dynamic]u32) -> Error {
	clear(out)
	expr_off, err := skip_locals(body)
	if err != .None { return err }
	r := reader_init(body[expr_off:])
	for reader_remaining(&r) > 0 {
		pos := r.pos
		op, serr := step_instruction(&r)
		if serr != .None { return serr }
		if op == 0x04 || op == 0x0D {
			append(out, u32(expr_off + pos))
		}
	}
	return .None
}

// Strictly parse and validate the `metadata.code.branch_hint` custom section from `m`.
// Enforces all Wasm 3.0 spec invariants:
//   - At most one `metadata.code.branch_hint` custom section
//   - Placed strictly BEFORE Section 10 (SECTION_CODE)
//   - `funcidx` strictly increasing, >= m.n_func_imports, and < total_func_count(m)
//   - `off` strictly increasing within each function
//   - `size == 1` and `hint in {0x00, 0x01}`
//   - Every `off` points to an actual `if` (0x04) or `br_if` (0x0D) instruction boundary
read_branch_hints :: proc(
	m: ^Module,
	allocator := context.allocator,
) -> (entries: []Func_Branch_Hints, found: bool, err: Error) {
	sec_idx := -1
	for c, i in m.customs {
		if c.name == BRANCH_HINT_SECTION_NAME {
			if sec_idx >= 0 {
				return nil, false, .Duplicate_Section
			}
			sec_idx = i
		}
	}
	if sec_idx < 0 {
		return nil, false, .None
	}

	cs := m.customs[sec_idx]
	// Must appear strictly before SECTION_CODE (rank 12).
	if cs.after_sec != 0 && section_order_rank(cs.after_sec) >= section_order_rank(SECTION_CODE) {
		return nil, true, .Invalid_Section_Order
	}

	r := reader_init(cs.payload)
	n_funcs, e1 := read_uleb32(&r)
	if e1 != .None { return nil, true, e1 }

	total_funcs := total_func_count(m)
	res := make([dynamic]Func_Branch_Hints, 0, bounded_cap(n_funcs, reader_remaining(&r), 2), allocator)
	cleanup_res :: proc(arr: ^[dynamic]Func_Branch_Hints) {
		for &fe in arr {
			delete(fe.items)
		}
		delete(arr^)
	}

	valid_offs := make([dynamic]u32, 0, 16)
	defer delete(valid_offs)

	prev_fidx: u32 = 0
	for fi in 0 ..< n_funcs {
		fidx, ef := read_uleb32(&r)
		if ef != .None { cleanup_res(&res); return nil, true, ef }
		if fi > 0 && fidx <= prev_fidx {
			cleanup_res(&res)
			return nil, true, .Verify_Failed
		}
		if fidx < m.n_func_imports || fidx >= total_funcs {
			cleanup_res(&res)
			return nil, true, .Verify_Failed
		}
		prev_fidx = fidx

		def_idx := int(fidx - m.n_func_imports)
		if def_idx >= len(m.codes) {
			cleanup_res(&res)
			return nil, true, .Verify_Failed
		}

		berr := collect_valid_branch_offsets(m.codes[def_idx], &valid_offs)
		if berr != .None { cleanup_res(&res); return nil, true, berr }

		n_items, ei := read_uleb32(&r)
		if ei != .None { cleanup_res(&res); return nil, true, ei }

		items := make([dynamic]Branch_Hint_Item, 0, bounded_cap(n_items, reader_remaining(&r), 3), allocator)
		prev_off: u32 = 0
		valid_cursor := 0
		for ji in 0 ..< n_items {
			off, eo := read_uleb32(&r)
			if eo != .None { delete(items); cleanup_res(&res); return nil, true, eo }
			if ji > 0 && off <= prev_off {
				delete(items)
				cleanup_res(&res)
				return nil, true, .Verify_Failed
			}
			prev_off = off

			sz, es := read_uleb32(&r)
			if es != .None { delete(items); cleanup_res(&res); return nil, true, es }
			if sz != 1 {
				delete(items)
				cleanup_res(&res)
				return nil, true, .Verify_Failed
			}

			hb, eh := read_byte(&r)
			if eh != .None { delete(items); cleanup_res(&res); return nil, true, eh }
			if hb != 0x00 && hb != 0x01 {
				delete(items)
				cleanup_res(&res)
				return nil, true, .Verify_Failed
			}

			// Advance cursor through sorted valid `if`/`br_if` instruction offsets.
			for valid_cursor < len(valid_offs) && valid_offs[valid_cursor] < off {
				valid_cursor += 1
			}
			if valid_cursor >= len(valid_offs) || valid_offs[valid_cursor] != off {
				delete(items)
				cleanup_res(&res)
				return nil, true, .Verify_Failed
			}

			append(&items, Branch_Hint_Item{off = off, hint = Branch_Hint_Value(hb)})
		}

		append(&res, Func_Branch_Hints{func_idx = fidx, items = items})
	}

	if reader_remaining(&r) != 0 {
		cleanup_res(&res)
		return nil, true, .Section_Size_Mismatch
	}

	return res[:], true, .None
}

// Encode `vec(codemetadatafunc)` payload (bytes AFTER the custom section name)
// in canonical ascending `func_idx` and ascending `off` order.
encode_branch_hint_payload :: proc(
	entries: []Func_Branch_Hints,
	allocator := context.allocator,
) -> []u8 {
	// Sort indices of non-empty entries by func_idx ascending without mutating caller's slice.
	order := make([dynamic]int, 0, len(entries))
	defer delete(order)
	for e, idx in entries {
		if len(e.items) > 0 {
			append(&order, idx)
		}
	}
	// Insertion sort (small/already-mostly-sorted) by func_idx.
	for i in 1 ..< len(order) {
		key := order[i]
		j := i - 1
		for j >= 0 && entries[order[j]].func_idx > entries[key].func_idx {
			order[j + 1] = order[j]
			j -= 1
		}
		order[j + 1] = key
	}

	buf := make([dynamic]u8, 0, max(len(order) * 16, 16), allocator)
	write_uleb32(&buf, u32(len(order)))

	sorted_items := make([dynamic]Branch_Hint_Item, 0, 16)
	defer delete(sorted_items)

	for idx in order {
		e := entries[idx]
		clear(&sorted_items)
		append(&sorted_items, ..e.items[:])
		slice.sort_by(sorted_items[:], proc(a, b: Branch_Hint_Item) -> bool {
			return a.off < b.off
		})

		// Deduplicate any identical offsets (keep last).
		dedup_n := 0
		for it in sorted_items {
			if dedup_n > 0 && sorted_items[dedup_n - 1].off == it.off {
				sorted_items[dedup_n - 1] = it
			} else {
				sorted_items[dedup_n] = it
				dedup_n += 1
			}
		}

		write_uleb32(&buf, e.func_idx)
		write_uleb32(&buf, u32(dedup_n))
		for it in sorted_items[:dedup_n] {
			write_uleb32(&buf, it.off)
			write_uleb32(&buf, 1) // size == 1
			write_byte(&buf, u8(it.hint))
		}
	}

	return buf[:]
}

// Encode the full custom section payload (`name="metadata.code.branch_hint"` + payload).
encode_branch_hint_section_raw :: proc(
	entries: []Func_Branch_Hints,
	allocator := context.allocator,
) -> []u8 {
	payload := encode_branch_hint_payload(entries)
	defer delete(payload)
	out := make([dynamic]u8, 0, len(BRANCH_HINT_SECTION_NAME) + 4 + len(payload), allocator)
	write_name(&out, BRANCH_HINT_SECTION_NAME)
	write_bytes(&out, payload)
	return out[:]
}

// Attach branch hints from `preds` to a WebAssembly binary:
//   - Filters out uncertain predictions (`0.35 <= taken_p <= 0.65` or `confidence < min_conf`)
//   - Strips any stale existing `metadata.code.branch_hint` custom section
//   - Inserts the fresh `metadata.code.branch_hint` custom section strictly BEFORE Section 10 (Code)
//   - Leaves all other sections byte-for-byte identical (zero semantic change)
attach_branch_hints_to_module :: proc(
	wasm_bytes: []u8,
	preds: []Branch_Prediction,
	min_conf: f32 = 0.75,
	allocator := context.allocator,
) -> ([]u8, Error) {
	m, err := parse_module(wasm_bytes)
	if err != .None {
		return nil, err
	}
	defer module_destroy(&m)

	// Group qualifying predictions by module-level func_idx.
	Pred_Item :: struct {
		func_idx: u32,
		off:      u32,
		hint:     Branch_Hint_Value,
		conf:     f32,
	}
	filtered := make([dynamic]Pred_Item, 0, len(preds))
	defer delete(filtered)

	for p in preds {
		if p.confidence < min_conf { continue }
		if p.taken_p >= 0.35 && p.taken_p <= 0.65 { continue }
		if int(p.func_def_idx) >= len(m.codes) { continue }
		body := m.codes[p.func_def_idx]
		if p.func_off < 0 || p.func_off >= len(body) { continue }
		op := body[p.func_off]
		if op != 0x04 && op != 0x0D { continue }

		hv := Branch_Hint_Value.Likely if p.taken_p > 0.65 else Branch_Hint_Value.Unlikely
		append(&filtered, Pred_Item{
			func_idx = m.n_func_imports + p.func_def_idx,
			off      = u32(p.func_off),
			hint     = hv,
			conf     = p.confidence,
		})
	}

	slice.sort_by(filtered[:], proc(a, b: Pred_Item) -> bool {
		if a.func_idx != b.func_idx { return a.func_idx < b.func_idx }
		if a.off != b.off { return a.off < b.off }
		return a.conf < b.conf
	})

	entries := make([dynamic]Func_Branch_Hints, 0, 16)
	defer {
		for &fe in entries { delete(fe.items) }
		delete(entries)
	}

	for item in filtered {
		if len(entries) == 0 || entries[len(entries) - 1].func_idx != item.func_idx {
			append(&entries, Func_Branch_Hints{func_idx = item.func_idx})
		}
		cur := &entries[len(entries) - 1]
		if len(cur.items) > 0 && cur.items[len(cur.items) - 1].off == item.off {
			// Deduplicate identical offset (last/higher wins).
			cur.items[len(cur.items) - 1].hint = item.hint
		} else {
			append(&cur.items, Branch_Hint_Item{off = item.off, hint = item.hint})
		}
	}

	raw_hint_sec: []u8 = nil
	if len(entries) > 0 {
		raw_hint_sec = encode_branch_hint_section_raw(entries[:])
	}
	defer delete(raw_hint_sec)

	// Stream-copy sections from wasm_bytes, stripping any stale branch_hint section
	// and inserting the fresh one strictly before SECTION_CODE.
	out := make([dynamic]u8, 0, len(wasm_bytes) + len(raw_hint_sec) + 16, allocator)
	write_bytes(&out, wasm_bytes[:8])

	r := reader_init(wasm_bytes[8:])
	inserted := false
	for reader_remaining(&r) > 0 {
		sec_start := r.pos
		sec_id, e1 := read_byte(&r)
		if e1 != .None { delete(out); return nil, e1 }
		sec_len, e2 := read_uleb32(&r)
		if e2 != .None { delete(out); return nil, e2 }
		payload, e3 := read_bytes(&r, int(sec_len))
		if e3 != .None { delete(out); return nil, e3 }
		sec_end := r.pos

		if sec_id == SECTION_CUSTOM {
			sr := reader_init(payload)
			cname, cerr := read_name(&sr)
			if cerr != .None { delete(out); return nil, cerr }
			if cname == BRANCH_HINT_SECTION_NAME {
				// Strip stale branch hint section.
				continue
			}
		}

		if sec_id == SECTION_CODE && !inserted && len(raw_hint_sec) > 0 {
			write_section(&out, SECTION_CUSTOM, raw_hint_sec)
			inserted = true
		}

		write_bytes(&out, wasm_bytes[8 + sec_start : 8 + sec_end])
	}

	return out[:], .None
}

// Convert `--trace-blocks` PGO hot-block flags directly into high-confidence `Branch_Prediction`
// entries, using the exact same `find_block_sites` enumeration as `instrument` and `shake`:
//   - `if` with hot `then` + cold `else` -> `Likely` (taken_p = 0.99, confidence = 0.98)
//   - `if` with cold `then` + hot `else` -> `Unlikely` (taken_p = 0.01, confidence = 0.98)
//   - `if` without `else` (or small uninstrumented sibling): cold tracked arm in an active
//     function (one with at least one hot block site) -> `Unlikely` / `Likely` (confidence = 0.95)
predictions_from_block_trace :: proc(
	m: ^Module,
	hot_blocks: []bool,
	min_func: int = DEFAULT_MIN_BLOCK_FUNC,
	min_arm: int = DEFAULT_MIN_BLOCK_ARM,
	allocator := context.allocator,
) -> ([]Branch_Prediction, Error) {
	if len(hot_blocks) == 0 {
		return nil, .None
	}

	min_bf := min_func if min_func > 0 else DEFAULT_MIN_BLOCK_FUNC
	min_ba := min_arm if min_arm > 0 else DEFAULT_MIN_BLOCK_ARM
	start_def_idx := int(m.start_func - m.n_func_imports) if (m.has_start && m.start_func >= m.n_func_imports) else -1

	n_defs := len(m.codes)
	all_sites := make([][dynamic]Block_Site, n_defs)
	base_sites := make([]int, n_defs)
	defer {
		for &s in all_sites { delete(s) }
		delete(all_sites)
		delete(base_sites)
	}

	total_sites := 0
	for di in 0 ..< n_defs {
		if di == start_def_idx { continue }
		body := m.codes[di]
		if len(body) < min_bf { continue }
		expr_off, err := skip_locals(body)
		if err != .None { return nil, err }
		sites, serr := find_block_sites(body[expr_off:], min_ba)
		if serr != .None { return nil, serr }
		base_sites[di] = total_sites
		all_sites[di] = sites
		total_sites += len(sites)
	}

	if len(hot_blocks) < total_sites {
		return nil, .Invalid_Profile
	}

	preds := make([dynamic]Branch_Prediction, 0, 16, allocator)

	If_Frame :: struct {
		op:         u8,
		if_off:     int,
		then_start: int,
		then_end:   int,
		else_start: int,
		else_end:   int,
		has_else:   bool,
	}

	find_site_hot :: proc(sites: []Block_Site, base_id: int, hot: []bool, arm_start: int) -> (found: bool, is_hot: bool) {
		for s, idx in sites {
			if s.arm_start == arm_start {
				gid := base_id + idx
				return true, gid < len(hot) && hot[gid]
			}
			if s.arm_start > arm_start { break }
		}
		return false, false
	}

	frames := make([dynamic]If_Frame, 0, 16)
	defer delete(frames)

	for di in 0 ..< n_defs {
		sites := all_sites[di][:]
		if len(sites) == 0 { continue }
		bsid := base_sites[di]

		func_has_hot := false
		for idx in 0 ..< len(sites) {
			if bsid + idx < len(hot_blocks) && hot_blocks[bsid + idx] {
				func_has_hot = true
				break
			}
		}
		if !func_has_hot { continue }

		body := m.codes[di]
		expr_off, err := skip_locals(body)
		if err != .None { delete(preds); return nil, err }
		expr := body[expr_off:]

		clear(&frames)
		append(&frames, If_Frame{op = 0x00})

		r := reader_init(expr)
		for len(frames) > 0 && reader_remaining(&r) > 0 {
			pos := r.pos
			op, serr := step_instruction(&r)
			if serr != .None { delete(preds); return nil, serr }

			switch op {
			case 0x02, 0x03, 0x06, 0x1F:
				append(&frames, If_Frame{op = op})
			case 0x04: // if
				append(&frames, If_Frame{
					op         = 0x04,
					if_off     = pos,
					then_start = r.pos,
					then_end   = r.pos,
					else_start = -1,
					else_end   = -1,
				})
			case 0x05: // else
				top := &frames[len(frames) - 1]
				if top.op == 0x04 {
					top.then_end = pos
					top.has_else = true
					top.else_start = r.pos
					top.else_end = r.pos
				}
			case 0x0B, 0x18: // end, delegate
				f := pop(&frames)
				if f.op == 0x04 {
					if f.has_else {
						f.else_end = pos
					} else {
						f.then_end = pos
					}

					has_then, then_hot := find_site_hot(sites, bsid, hot_blocks, f.then_start)
					has_else_site := false
					else_hot := false
					if f.has_else {
						has_else_site, else_hot = find_site_hot(sites, bsid, hot_blocks, f.else_start)
					}

					if has_then && has_else_site {
						if then_hot && !else_hot {
							append(&preds, Branch_Prediction{
								func_def_idx   = u32(di),
								kind           = .If,
								inst_off       = f.if_off,
								func_off       = expr_off + f.if_off,
								taken_p        = 0.99,
								confidence     = 0.98,
								cold_arm_start = f.else_start,
								cold_arm_end   = f.else_end,
							})
						} else if !then_hot && else_hot {
							append(&preds, Branch_Prediction{
								func_def_idx   = u32(di),
								kind           = .If,
								inst_off       = f.if_off,
								func_off       = expr_off + f.if_off,
								taken_p        = 0.01,
								confidence     = 0.98,
								cold_arm_start = f.then_start,
								cold_arm_end   = f.then_end,
							})
						}
					} else if has_then && !then_hot {
						append(&preds, Branch_Prediction{
							func_def_idx   = u32(di),
							kind           = .If,
							inst_off       = f.if_off,
							func_off       = expr_off + f.if_off,
							taken_p        = 0.02,
							confidence     = 0.95,
							cold_arm_start = f.then_start,
							cold_arm_end   = f.then_end,
						})
					} else if has_else_site && !else_hot {
						append(&preds, Branch_Prediction{
							func_def_idx   = u32(di),
							kind           = .If,
							inst_off       = f.if_off,
							func_off       = expr_off + f.if_off,
							taken_p        = 0.98,
							confidence     = 0.95,
							cold_arm_start = f.else_start,
							cold_arm_end   = f.else_end,
						})
					}
				}
			}
		}
	}

	slice.sort_by(preds[:], proc(a, b: Branch_Prediction) -> bool {
		if a.func_def_idx != b.func_def_idx { return a.func_def_idx < b.func_def_idx }
		return a.func_off < b.func_off
	})

	return preds[:], .None
}
