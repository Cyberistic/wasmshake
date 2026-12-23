package wasm

// Cold-region outlining for `--on-cold=split --prune-cold-blocks`.
//
// Trap mode replaces a cold block arm of a hot function with `unreachable`. A split cannot: the
// arm must still run if reached. Instead the arm moves into a new function F, which the split
// then places in the secondary like any other cold function; the hot function keeps a call.
//
// A region is the rest of a frame from a cold block site to the frame's else/catch/end, entered
// with an empty operand stack (so it type-checks unchanged inside F). F takes every local the
// region touches, runs the region inside one wrapper block per exit, and returns
//   (exit values..., exit code, final values of the locals the region writes).
// Exits are falling off the region's end, a branch to a frame outside it, and return. The call
// site writes the locals back and dispatches on the code with br_table to the same targets.
// Exits that carry no values and exits that carry one value list Vr may be mixed: Vr is parked in
// fresh locals while the value-less exits are dispatched. verify_shake checks every outlined
// region against the original arm (`check_outlined` in verify_shake.odin).

Outline_Report :: struct {
	regions:     int,
	moved_bytes: int,
}

OUTLINE_MIN_GAIN :: 48 // region bytes minus call-site bytes; below this the call is not worth it
// A trace recorded with tiny block sites (--min-block-arm below the default: tests, fuzzing) asks for
// fine-grained pruning, so tiny regions are outlined too: the gain floor drops with the arm size.
outline_min_gain :: proc(min_arm: int) -> int { return min(OUTLINE_MIN_GAIN, min_arm - 64) }

@(private = "file", rodata)
I32_VT := [1]u8{0x7F}

Outline_Output :: struct {
	mod:      Module,   // shallow copy of the input with new codes/types/func_types
	hot_defs: []bool,   // profile hot set extended with `false` for each new function
	owned:    [dynamic][]u8,
	report:   Outline_Report,
}

outline_output_destroy :: proc(o: ^Outline_Output) {
	for b in o.owned { delete(b) }
	delete(o.owned)
	delete(o.mod.codes)
	delete(o.mod.types)
	delete(o.mod.func_types)
	delete(o.hot_defs)
}

// Value types of a result/param byte list, one slice per type.
valtype_list :: proc(b: []u8, allocator := context.temp_allocator) -> (out: [dynamic][]u8, ok: bool) {
	out = make([dynamic][]u8, allocator)
	r := reader_init(b)
	for r.pos < len(b) {
		s := r.pos
		if skip_valtype(&r) != .None { return out, false }
		append(&out, b[s:r.pos])
	}
	return out, true
}

// Block type immediate -> (params, results).
block_type_sig :: proc(m: ^Module, ins: []u8) -> (params, results: []u8, ok: bool) {
	if len(ins) < 2 { return }
	if ins[1] == 0x40 { return nil, nil, true }
	r := reader_init(ins[1:])
	v, e := read_sleb33(&r)
	if e != .None { return }
	if v >= 0 {
		if int(v) >= len(m.types) { return }
		return m.types[v].params, m.types[v].results, true
	}
	r = reader_init(ins[1:])
	if skip_valtype(&r) != .None { return }
	return nil, ins[1:1 + r.pos], true
}

@(private = "file")
n_vals :: proc(b: []u8) -> int {
	l, _ := valtype_list(b)
	return len(l)
}

// Operand stack effect of a non-control instruction. ok = false for anything not modelled (SIMD,
// GC, and other prefixed ops): the walker then stops outlining in that frame.
@(private = "file")
inst_effect :: proc(m: ^Module, ins: []u8, op: u8) -> (pops, pushes: int, ok: bool) {
	imm := reader_init(ins[1:])
	switch op {
	case 0x01:                        return 0, 0, true
	case 0x10:
		f, _ := read_uleb32(&imm)
		t, tok := func_type_index(m, f)
		if !tok { return }
		return n_vals(m.types[t].params), n_vals(m.types[t].results), true
	case 0x11, 0x14:
		t, _ := read_uleb32(&imm)
		if int(t) >= len(m.types) { return }
		return n_vals(m.types[t].params) + 1, n_vals(m.types[t].results), true
	case 0x1A:                        return 1, 0, true
	case 0x1B, 0x1C:                  return 3, 1, true
	case 0x20, 0x23:                  return 0, 1, true
	case 0x21, 0x24:                  return 1, 0, true
	case 0x22:                        return 1, 1, true
	case 0x25:                        return 1, 1, true
	case 0x26:                        return 2, 0, true
	case 0x28 ..= 0x35:               return 1, 1, true
	case 0x36 ..= 0x3E:               return 2, 0, true
	case 0x3F:                        return 0, 1, true
	case 0x40:                        return 1, 1, true
	case 0x41 ..= 0x44:               return 0, 1, true
	case 0x45, 0x50:                  return 1, 1, true
	case 0x46 ..= 0x4F, 0x51 ..= 0x66: return 2, 1, true
	case 0x67 ..= 0x69, 0x79 ..= 0x7B: return 1, 1, true
	case 0x6A ..= 0x78, 0x7C ..= 0x8A: return 2, 1, true
	case 0x8B ..= 0x91, 0x99 ..= 0x9F: return 1, 1, true
	case 0x92 ..= 0x98, 0xA0 ..= 0xA6: return 2, 1, true
	case 0xA7 ..= 0xC4:               return 1, 1, true
	case 0xD0, 0xD2:                  return 0, 1, true
	case 0xD1, 0xD4:                  return 1, 1, true
	case 0xD3:                        return 2, 1, true
	case 0xFC:
		sub, _ := read_uleb32(&imm)
		switch sub {
		case 0 ..= 7:                    return 1, 1, true
		case 8, 10, 11, 12, 14, 17:      return 3, 0, true
		case 9, 13:                      return 0, 0, true
		case 15:                         return 2, 1, true
		case 16:                         return 0, 1, true
		}
	case 0xFE:
		sub, _ := read_uleb32(&imm)
		switch sub {
		case 0x00:                       return 2, 1, true
		case 0x01, 0x02:                 return 3, 1, true
		case 0x03:                       return 0, 0, true
		case 0x10 ..= 0x16:              return 1, 1, true
		case 0x17 ..= 0x1D:              return 2, 0, true
		case 0x1E ..= 0x47:              return 2, 1, true
		case 0x48 ..= 0x4E:              return 3, 1, true
		}
	}
	return
}

@(private = "file")
Frame :: struct {
	op:              u8, // 0 = function body
	params, results: []u8,
	height:          int,  // operand height above the frame base
	known:           bool, // height is exact (reachable, every instruction modelled)
}

@(private = "file")
Exit :: struct {
	j:     int,  // frame-relative target (0 = the region's own frame); -1 = falls off the region
	types: []u8, // values the exit carries
}

// Zero value of each type in `vr` (for exits that carry nothing when F must still return Vr).
emit_zeros :: proc(out: ^[dynamic]u8, vr: [][]u8) -> bool {
	for t in vr {
		switch t[0] {
		case 0x7F: write_bytes(out, {0x41, 0x00})
		case 0x7E: write_bytes(out, {0x42, 0x00})
		case 0x7D: write_bytes(out, {0x43, 0, 0, 0, 0})
		case 0x7C: write_bytes(out, {0x44, 0, 0, 0, 0, 0, 0, 0, 0})
		case 0x7B: write_bytes(out, {0xFD, 0x0C}); for _ in 0 ..< 16 { write_byte(out, 0) }
		case 0x70, 0x6F: write_byte(out, 0xD0); write_byte(out, t[0])
		case 0x63: write_byte(out, 0xD0); write_bytes(out, t[1:])
		case: return false // non-nullable reference: no zero value
		}
	}
	return true
}

@(private = "file")
Outliner :: struct {
	m:        ^Module,
	types:    ^[dynamic]Func_Type,
	owned:    ^[dynamic][]u8,
	min_gain: int,
	new_defs: [dynamic][]u8, // bodies of the outlined functions, in index order
	new_ftys: [dynamic]u32,
}

// Index of the function type (params) -> (results), added if absent.
@(private = "file")
intern_type :: proc(o: ^Outliner, params, results: []u8) -> u32 {
	raw := make([dynamic]u8, 0, len(params) + len(results) + 8)
	write_byte(&raw, 0x60)
	write_uleb32(&raw, u32(n_vals(params)))
	write_bytes(&raw, params)
	write_uleb32(&raw, u32(n_vals(results)))
	write_bytes(&raw, results)
	for t, i in o.types { if string(t.raw) == string(raw[:]) { delete(raw); return u32(i) } }
	append(o.owned, raw[:])
	np := 1 + uleb_size(u32(n_vals(params)))
	append(o.types, Func_Type{raw = raw[:], params = raw[np:np + len(params)], results = raw[np + len(params) + uleb_size(u32(n_vals(results))):]})
	return u32(len(o.types) - 1)
}

@(private = "file")
uleb_size :: proc(v: u32) -> int { n := 1; for x := v >> 7; x != 0; x >>= 7 { n += 1 }; return n }

// Block type for a block with no params and `results`.
@(private = "file")
emit_block_type :: proc(o: ^Outliner, out: ^[dynamic]u8, results: []u8) {
	if len(results) == 0 { write_byte(out, 0x40); return }
	if n_vals(results) == 1 { write_bytes(out, results); return }
	write_sleb33(out, i64(intern_type(o, nil, results)))
}

// Outline the cold regions of every hot function. Returns ok = false (and nothing changed) when the
// block profile does not match the module. Functions marked in `pinned_defs` (`--keep-funcs` /
// `--keep-pattern` / `--keep-runtime`) are never outlined so their internal branches stay in primary.
outline_cold_regions :: proc(m: ^Module, hot_defs, hot_blocks: []bool, min_func, min_arm: int, pinned_defs: []bool = nil, allocator := context.allocator) -> (out: Outline_Output, ok: bool) {
	context.allocator = allocator
	sites, sok := block_site_table(m, min_func, min_arm)
	defer block_site_table_destroy(&sites)
	total := 0
	for s in sites.sites { total += len(s) }
	if !sok || total != len(hot_blocks) { return out, false }

	out.mod = m^
	out.mod.codes = make([dynamic][]u8, len(m.codes))
	copy(out.mod.codes[:], m.codes[:])
	out.mod.types = make([dynamic]Func_Type, len(m.types))
	copy(out.mod.types[:], m.types[:])
	out.mod.func_types = make([dynamic]u32, len(m.func_types))
	copy(out.mod.func_types[:], m.func_types[:])
	o := Outliner{m = m, types = &out.mod.types, owned = &out.owned, min_gain = outline_min_gain(min_arm)}
	defer { delete(o.new_defs); delete(o.new_ftys) }

	for di in 0 ..< len(m.codes) {
		if !(di < len(hot_defs) && hot_defs[di]) || len(sites.sites[di]) == 0 { continue }
		if di < len(pinned_defs) && pinned_defs[di] { continue }
		body, n := outline_function(&o, di, sites.sites[di][:], hot_blocks[sites.base[di]:], &out.report)
		if n > 0 {
			out.mod.codes[di] = body
			append(&out.owned, body)
		}
		free_all(context.temp_allocator)
	}
	for b, i in o.new_defs {
		append(&out.mod.codes, b)
		append(&out.mod.func_types, o.new_ftys[i])
	}
	out.hot_defs = make([]bool, len(out.mod.codes))
	copy(out.hot_defs, hot_defs)
	return out, true
}

// Rewrite one hot function, outlining its cold regions. Returns the new body and the region count.
@(private = "file")
outline_function :: proc(o: ^Outliner, di: int, sites: []Block_Site, hot: []bool, rep: ^Outline_Report) -> ([]u8, int) {
	m := o.m
	body := m.codes[di]
	ft := m.types[m.func_types[di]]
	eoff, e := skip_locals(body)
	if e != .None { return nil, 0 }
	expr := body[eoff:]
	ltypes, np, le := expand_locals(ft.params, body)
	defer delete(ltypes)
	if le != .None { return nil, 0 }
	n_orig_locals := len(ltypes)

	new_expr := make([dynamic]u8, 0, len(expr), context.temp_allocator)
	temps := make([dynamic][]u8, context.temp_allocator) // types of added locals, in index order
	frames := make([dynamic]Frame, context.temp_allocator)
	append(&frames, Frame{op = 0, results = ft.results, known = true})
	regions := 0
	k := 0
	covered := -1
	r := reader_init(expr)
	for r.pos < len(expr) && len(frames) > 0 {
		for k < len(sites) && sites[k].arm_start < r.pos { k += 1 }
		top := &frames[len(frames) - 1]
		if k < len(sites) && sites[k].arm_start == r.pos && !hot[k] && r.pos >= covered && top.known && top.height == 0 {
			s := sites[k]
			covered = s.arm_end
			if outline_region(o, di, expr, s, frames[:], ltypes[:], np, n_orig_locals, &temps, &new_expr) {
				regions += 1
				rep.regions += 1
				rep.moved_bytes += s.arm_end - s.arm_start
				r.pos = s.arm_end
				top.known = false // the call site ends in br_table; the delimiter comes next
				continue
			}
		}
		p := r.pos
		op, se := step_instruction(&r)
		if se != .None { return nil, 0 }
		ins := expr[p:r.pos]
		write_bytes(&new_expr, ins)
		top = &frames[len(frames) - 1]
		switch op {
		case 0x02, 0x03, 0x04, 0x06, 0x1F:
			pa, re, bok := block_type_sig(m, ins) // try_table's catch clauses follow the block type
			npa := n_vals(pa)
			pops := npa + (1 if op == 0x04 else 0)
			if top.known && bok && top.height >= pops { top.height -= pops } else { top.known = false }
			append(&frames, Frame{op = op, params = pa, results = re, height = npa, known = bok})
		case 0x05: // else: the then-arm's end state is irrelevant, the else-arm starts fresh
			top.height, top.known = n_vals(top.params), true
		case 0x07: // catch tag: the tag's params
			rr := reader_init(ins[1:])
			tag, _ := read_uleb32(&rr)
			top.known = false
			if tag >= m.n_tag_imports && int(tag - m.n_tag_imports) < len(m.tags) {
				tt := m.tags[tag - m.n_tag_imports].type_idx
				if int(tt) < len(m.types) { top.height, top.known = n_vals(m.types[tt].params), true }
			}
		case 0x19: top.height, top.known = 0, true
		case 0x0B, 0x18:
			f := pop(&frames)
			if len(frames) > 0 {
				up := &frames[len(frames) - 1]
				if up.known { up.height += n_vals(f.results) }
			}
		case 0x00, 0x08, 0x09, 0x0A, 0x0C, 0x0E, 0x0F, 0x12, 0x13, 0x15:
			top.known = false // polymorphic until the frame ends
		case 0x0D: if top.known { top.height -= 1 }
		case 0xD5, 0xD6: top.known = false
		case:
			pops, pushes, eok := inst_effect(m, ins, op)
			if top.known && eok && top.height >= pops { top.height += pushes - pops } else { top.known = false }
		}
	}
	if regions == 0 { return nil, 0 }

	// Locals vector: the original groups plus one group per added temp.
	lr := reader_init(body)
	ng, _ := read_uleb32(&lr)
	nb := make([dynamic]u8, 0, len(body) + 16)
	write_uleb32(&nb, ng + u32(len(temps)))
	write_bytes(&nb, body[lr.pos:eoff])
	for t in temps { write_byte(&nb, 0x01); write_bytes(&nb, t) }
	write_bytes(&nb, new_expr[:])
	return nb[:], regions
}

// Try to outline [s.arm_start, s.arm_end) of defined function `di`. On success appends the call
// site to `out`, records F, and returns true; otherwise leaves everything untouched.
@(private = "file")
outline_region :: proc(o: ^Outliner, di: int, expr: []u8, s: Block_Site, frames: []Frame, ltypes: []string, np, n_orig: int, temps: ^[dynamic][]u8, out: ^[dynamic]u8) -> bool {
	m := o.m
	top := len(frames) - 1
	arity :: proc(frames: []Frame, j: int) -> []u8 {
		f := frames[len(frames) - 1 - j]
		return f.params if f.op == 0x03 else f.results
	}
	exits := make([dynamic]Exit, context.temp_allocator)
	exit_of := proc(exits: ^[dynamic]Exit, frames: []Frame, j: int) -> int {
		for x, i in exits { if x.j == j { return i } }
		append(exits, Exit{j = j, types = arity(frames, j) if j >= 0 else frames[len(frames) - 1].results})
		return len(exits) - 1
	}
	touched := make(map[u32]bool, 16, context.temp_allocator)
	written := make(map[u32]bool, 16, context.temp_allocator)

	// Pass 1: scan the region.
	r := reader_init(expr[:s.arm_end])
	r.pos = s.arm_start
	d := 0
	last_op := u8(0x01)
	for r.pos < s.arm_end {
		p := r.pos
		op, e := step_instruction(&r)
		if e != .None { return false }
		if d == 0 { last_op = op }
		imm := reader_init(expr[p + 1:r.pos])
		switch op {
		case 0x02, 0x03, 0x04, 0x06: d += 1
		case 0x0B: d -= 1; if d == 0 { last_op = 0x0B }
		case 0x18:
			d -= 1
			l, _ := read_uleb32(&imm)
			if int(l) >= d { return false }
		case 0x09:
			l, _ := read_uleb32(&imm)
			if int(l) >= d { return false }
		case 0x1F, 0x12, 0x13, 0x15, 0xD5, 0xD6: return false
		case 0x0C, 0x0D:
			l, _ := read_uleb32(&imm)
			if int(l) >= d { if int(l) - d > top { return false }; exit_of(&exits, frames, int(l) - d) }
		case 0x0E:
			n, _ := read_uleb32(&imm)
			for _ in 0 ..= n {
				l, _ := read_uleb32(&imm)
				if int(l) >= d { if int(l) - d > top { return false }; exit_of(&exits, frames, int(l) - d) }
			}
		case 0x0F: exit_of(&exits, frames, top)
		case 0x20, 0x21, 0x22:
			l, _ := read_uleb32(&imm)
			if int(l) >= n_orig { return false }
			touched[l] = true
			if op != 0x20 { written[l] = true }
		}
	}
	has_ft := !is_terminator(last_op)
	if has_ft {
		// The fall-through exit is exit 0 (the innermost wrapper).
		inject_at(&exits, 0, Exit{j = -1, types = frames[top].results})
	}
	if len(exits) == 0 { return false }

	// Exit classes: no values, or one shared value list Vr.
	vr: []u8 = nil
	for x in exits {
		if len(x.types) == 0 { continue }
		if vr == nil { vr = x.types } else if string(vr) != string(x.types) { return false }
	}
	vr_list, vok := valtype_list(vr)
	if !vok { return false }
	if len(vr) > 0 {
		zb := make([dynamic]u8, context.temp_allocator)
		if !emit_zeros(&zb, vr_list[:]) { return false }
	}

	params := make([dynamic]u32, context.temp_allocator)
	for l in touched { append(&params, l) }
	sort_u32(params[:])
	wl := make([dynamic]u32, context.temp_allocator) // indices into params of written locals
	for l, i in params { if written[l] { append(&wl, u32(i)) } }
	if len(params) > 200 || len(wl) + len(vr_list) + 1 > 200 { return false }
	param_of := make(map[u32]u32, len(params), context.temp_allocator)
	for l, i in params { param_of[l] = u32(i) }

	// Temps for Vr exits (the code and the values are parked while value-less exits dispatch).
	t_code := u32(0)
	t_vals := make([dynamic]u32, context.temp_allocator)
	if len(vr) > 0 {
		find_temp :: proc(temps: ^[dynamic][]u8, used: ^[dynamic]bool, base: int, t: []u8) -> u32 {
			for x, i in temps { if !used[i] && string(x) == string(t) { used[i] = true; return u32(base + i) } }
			append(temps, t); append(used, true)
			return u32(base + len(temps) - 1)
		}
		used := make([dynamic]bool, len(temps), context.temp_allocator)
		t_code = find_temp(temps, &used, n_orig, I32_VT[:])
		for t in vr_list { append(&t_vals, find_temp(temps, &used, n_orig, t)) }
	}

	// Call site size estimate (exact enough to decide): gets, call, sets, dispatch.
	site := 8 + 2 * len(exits) + 3 * (len(params) + len(wl) + 2 * len(vr_list) + 3)
	if (s.arm_end - s.arm_start) - site < o.min_gain { return false }

	// --- F ---
	fparams := make([dynamic]u8, context.temp_allocator)
	for l in params { write_bytes(&fparams, transmute([]u8)ltypes[l]) }
	fresults := make([dynamic]u8, context.temp_allocator)
	write_bytes(&fresults, vr)
	write_byte(&fresults, 0x7F)
	for i in wl { write_bytes(&fresults, transmute([]u8)ltypes[params[i]]) }
	f_type := intern_type(o, fparams[:], fresults[:])
	out_results := make([dynamic]u8, context.temp_allocator)
	write_bytes(&out_results, vr)
	write_byte(&out_results, 0x7F)

	n := len(exits)
	fb := make([dynamic]u8, 0, s.arm_end - s.arm_start + 64)
	write_byte(&fb, 0x00) // no locals: every local F uses is a parameter
	write_byte(&fb, 0x02); emit_block_type(o, &fb, out_results[:])
	for i := n - 1; i >= 0; i -= 1 { write_byte(&fb, 0x02); emit_block_type(o, &fb, exits[i].types) }
	exit_label :: proc(exits: []Exit, j: int) -> int { for x, i in exits { if x.j == j { return i } }; return -1 }
	r = reader_init(expr[:s.arm_end])
	r.pos = s.arm_start
	d = 0
	for r.pos < s.arm_end {
		p := r.pos
		op, _ := step_instruction(&r)
		imm := reader_init(expr[p + 1:r.pos])
		switch op {
		case 0x02, 0x03, 0x04, 0x06: d += 1; write_bytes(&fb, expr[p:r.pos])
		case 0x0B: d -= 1; write_byte(&fb, 0x0B)
		case 0x18: d -= 1; write_bytes(&fb, expr[p:r.pos])
		case 0x0C, 0x0D:
			l, _ := read_uleb32(&imm)
			write_byte(&fb, op)
			write_uleb32(&fb, l if int(l) < d else u32(d + exit_label(exits[:], int(l) - d)))
		case 0x0E:
			cnt, _ := read_uleb32(&imm)
			write_byte(&fb, op); write_uleb32(&fb, cnt)
			for _ in 0 ..= cnt {
				l, _ := read_uleb32(&imm)
				write_uleb32(&fb, l if int(l) < d else u32(d + exit_label(exits[:], int(l) - d)))
			}
		case 0x0F: write_byte(&fb, 0x0C); write_uleb32(&fb, u32(d + exit_label(exits[:], top)))
		case 0x20, 0x21, 0x22:
			l, _ := read_uleb32(&imm)
			write_byte(&fb, op); write_uleb32(&fb, param_of[l])
		case: write_bytes(&fb, expr[p:r.pos])
		}
	}
	for i in 0 ..< n {
		write_byte(&fb, 0x0B) // end of wrapper i
		if len(exits[i].types) == 0 && len(vr) > 0 { emit_zeros(&fb, vr_list[:]) }
		write_byte(&fb, 0x41); write_sleb32(&fb, i32(i))
		write_byte(&fb, 0x0C); write_uleb32(&fb, u32(n - 1 - i))
	}
	write_byte(&fb, 0x0B) // end of $out
	for i in wl { write_byte(&fb, 0x20); write_uleb32(&fb, i) }
	write_byte(&fb, 0x0B)
	f_idx := m.n_func_imports + u32(len(m.codes) + len(o.new_defs))
	append(o.owned, fb[:])
	append(&o.new_defs, fb[:])
	append(&o.new_ftys, f_type)

	// --- call site ---
	ftw := 1 if has_ft else 0
	vland := 1 if len(vr) > 0 else 0
	if has_ft { write_byte(out, 0x02); emit_block_type(o, out, exits[0].types) }
	for l in params { write_byte(out, 0x20); write_uleb32(out, l) }
	write_byte(out, 0x10); write_uleb32(out, f_idx)
	for i := len(wl) - 1; i >= 0; i -= 1 { write_byte(out, 0x21); write_uleb32(out, params[wl[i]]) }
	// label of exit i from inside `extra` wrappers above $ftw
	label :: proc(x: Exit, ftw, extra: int) -> u32 { return u32(extra) if x.j < 0 else u32(x.j + ftw + extra) }
	first_v := -1
	for x, i in exits { if len(x.types) > 0 { first_v = i; break } }
	if len(vr) > 0 {
		write_byte(out, 0x21); write_uleb32(out, t_code)
		for i := len(t_vals) - 1; i >= 0; i -= 1 { write_byte(out, 0x21); write_uleb32(out, t_vals[i]) }
		write_bytes(out, {0x02, 0x40})
		write_byte(out, 0x20); write_uleb32(out, t_code)
		write_byte(out, 0x0E); write_uleb32(out, u32(n))
		for x in exits { write_uleb32(out, 0 if len(x.types) > 0 else label(x, ftw, vland)) }
		write_uleb32(out, 0 if len(exits[0].types) > 0 else label(exits[0], ftw, vland)) // default = entry 0
		write_byte(out, 0x0B)
		for t in t_vals { write_byte(out, 0x20); write_uleb32(out, t) }
		write_byte(out, 0x20); write_uleb32(out, t_code)
		write_byte(out, 0x0E); write_uleb32(out, u32(n))
		for x in exits { write_uleb32(out, label(x if len(x.types) > 0 else exits[first_v], ftw, 0)) }
		write_uleb32(out, label(exits[first_v], ftw, 0))
	} else {
		write_byte(out, 0x0E); write_uleb32(out, u32(n))
		for x in exits { write_uleb32(out, label(x, ftw, 0)) }
		write_uleb32(out, label(exits[0], ftw, 0))
	}
	if has_ft { write_byte(out, 0x0B) }
	return true
}

@(private = "file")
sort_u32 :: proc(a: []u32) {
	for i in 1 ..< len(a) {
		x := a[i]
		j := i
		for j > 0 && a[j - 1] > x { a[j] = a[j - 1]; j -= 1 }
		a[j] = x
	}
}
