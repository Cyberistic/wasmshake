package wasm

import "core:bytes"

// True On-Demand Lazy WebAssembly Module Splitting (`--profile` + `--on-cold=split`).
//
// Splits a single Wasm module into two valid, linked modules:
//   1. `primary.wasm`: contains ONLY hot functions + tiny ~12-byte lazy trampoline stubs
//      for cold entrypoints, ONE JS import (`__ws_split.load`), ONE mutable i32 global
//      (`__ws_loaded`), and ONE dedicated funcref dispatch table (`__ws_cold_tbl`).
//      When only hot code runs, `secondary.wasm` is NEVER fetched, compiled, or instantiated.
//   2. `secondary.wasm`: contains ONLY cold functions, imports primary's live memory,
//      globals, tables, tags, and referenced hot functions from `__ws_prim`, populates
//      `__ws_cold_tbl` via its active elem segment on first cold fault, and sets
//      `__ws_loaded = 1` via its `start` function — 100% synchronously, zero async viral viralness!

Split_Report :: struct {
	orig_bytes:            int,
	primary_bytes:         int,
	secondary_bytes:       int,
	orig_funcs:            int,
	hot_funcs:             int,
	entry_cold_funcs:      int,
	sec_cold_funcs:        int,
	dead_funcs:            int,
	hot_exports_sec:       int,
	cold_data_moved_bytes: int,
}

Split_Output :: struct {
	primary_bytes:   []u8,
	secondary_bytes: []u8,
	report:          Split_Report,
}

split_output_destroy :: proc(out: ^Split_Output) {
	delete(out.primary_bytes)
	delete(out.secondary_bytes)
}

@(private="file")
func_type_param_count :: proc(ft: Func_Type) -> (u32, Error) {
	if len(ft.raw) < 3 || ft.raw[0] != 0x60 {
		return 0, .Invalid_Type
	}
	r := reader_init(ft.raw[1:])
	return read_uleb32(&r)
}

@(private="file")
encode_limits_desc :: proc(flags: u8, min_v: u64, max_v: u64, has_max: bool, allocator := context.allocator) -> []u8 {
	buf := make([dynamic]u8, 0, 16, allocator)
	write_byte(&buf, flags)
	if (flags & 0x04) != 0 {
		// memory64 uleb64
		write_uleb64(&buf, min_v)
		if has_max { write_uleb64(&buf, max_v) }
	} else {
		write_uleb32(&buf, u32(min_v))
		if has_max { write_uleb32(&buf, u32(max_v)) }
	}
	return buf[:]
}

@(private="file")
write_uleb64 :: proc(buf: ^[dynamic]u8, val: u64) {
	v := val
	for {
		b := u8(v & 0x7f)
		v >>= 7
		if v != 0 { b |= 0x80 }
		append(buf, b)
		if v == 0 { break }
	}
}

@(private="file")
parse_defined_memory_descs :: proc(m: ^Module, alloc_bufs: ^[dynamic][]u8) -> ([][]u8, Error) {
	if !m.has_memory || len(m.memory_raw) == 0 {
		return nil, .None
	}
	r := reader_init(m.memory_raw)
	cnt, err := read_uleb32(&r)
	if err != .None { return nil, err }
	descs := make([][]u8, int(cnt))
	for i in 0 ..< int(cnt) {
		start := r.pos
		_, _, _, _, lerr := read_limits(&r)
		if lerr != .None {
			delete(descs)
			return nil, lerr
		}
		descs[i] = m.memory_raw[start:r.pos]
	}
	_ = alloc_bufs
	return descs, .None
}

@(private="file")
make_table_import_desc :: proc(tbl: Table_Def, allocator := context.allocator) -> []u8 {
	if !tbl.has_init {
		out := make([]u8, len(tbl.raw), allocator)
		copy(out, tbl.raw)
		return out
	}
	lim := encode_limits_desc(tbl.flags, tbl.min, tbl.max, tbl.has_max)
	defer delete(lim)
	out := make([dynamic]u8, 0, len(tbl.reftype) + len(lim), allocator)
	write_bytes(&out, tbl.reftype)
	write_bytes(&out, lim)
	return out[:]
}

@(private="file")
make_funcref_table_raw :: proc(size: u32, allocator := context.allocator) -> []u8 {
	buf := make([dynamic]u8, 0, 12, allocator)
	write_byte(&buf, 0x70) // funcref
	write_byte(&buf, 0x01) // has_max
	write_uleb32(&buf, size)
	write_uleb32(&buf, size)
	return buf[:]
}

@(private="file")
make_prefixed_idx :: proc(prefix: string, idx: int, allocator := context.allocator) -> string {
	buf := make([dynamic]u8, 0, len(prefix) + 12, allocator)
	append(&buf, ..transmute([]u8)prefix)
	if idx == 0 {
		append(&buf, '0')
	} else {
		tmp: [20]u8
		n := idx
		k := 0
		for n > 0 {
			tmp[k] = u8('0' + (n % 10))
			n /= 10
			k += 1
		}
		for j := k - 1; j >= 0; j -= 1 {
			append(&buf, tmp[j])
		}
	}
	return string(buf[:])
}

@(private="file")
make_i32_const_expr_split :: proc(val: i32, allocator := context.allocator) -> []u8 {
	buf := make([dynamic]u8, 0, 7, allocator)
	write_byte(&buf, 0x41)
	write_sleb32(&buf, val)
	write_byte(&buf, 0x0B)
	return buf[:]
}

@(private="file")
append_active_nonzero_chunks :: proc(
	dst_list: ^[dynamic]Data_Segment,
	alloc_bufs: ^[dynamic][]u8,
	flags: u32,
	mem_idx: u32,
	base_off: i32,
	raw: []u8,
) -> (bytes_emitted: int) {
	ZERO_SPLIT_THRESHOLD :: 16
	n := len(raw)
	p := 0
	for p < n {
		for p < n && raw[p] == 0 { p += 1 }
		if p >= n { break }
		run_start := p
		for p < n {
			if raw[p] == 0 {
				zstart := p
				for p < n && raw[p] == 0 { p += 1 }
				if p >= n || (p - zstart) >= ZERO_SPLIT_THRESHOLD {
					chunk := raw[run_start:zstart]
					off_expr := make_i32_const_expr_split(base_off + i32(run_start))
					append(alloc_bufs, off_expr)
					append(dst_list, Data_Segment{
						flags       = flags,
						mem_idx     = mem_idx,
						offset_expr = off_expr,
						bytes       = chunk,
					})
					bytes_emitted += len(chunk)
					run_start = -1
					break
				}
			} else {
				p += 1
			}
		}
		if run_start >= 0 && run_start < n {
			chunk := raw[run_start:n]
			off_expr := make_i32_const_expr_split(base_off + i32(run_start))
			append(alloc_bufs, off_expr)
			append(dst_list, Data_Segment{
				flags       = flags,
				mem_idx     = mem_idx,
				offset_expr = off_expr,
				bytes       = chunk,
			})
			bytes_emitted += len(chunk)
		}
	}
	return bytes_emitted
}

split_module :: proc(
	m: ^Module,
	opts: Shake_Options,
	allocator := context.allocator,
) -> (Split_Output, Error) {
	context.allocator = allocator
	out := Split_Output{
		report = Split_Report{
			orig_bytes = m.total_bytes,
			orig_funcs = len(m.codes),
		},
	}

	// Step 1: Full static reachability (to prune truly dead functions from BOTH primary and secondary).
	static_opts := opts
	static_opts.has_profile = false
	static_opts.profile_hot_defs = nil
	static_opts.cold_policy = .Trap

	rc_full, ferr := analyze_reachability(m, static_opts)
	if ferr != .None { return out, ferr }
	defer reachability_destroy(&rc_full)

	n_funcs := int(total_func_count(m))
	n_defs := len(m.codes)

	// Partition defined functions into:
	//   - is_hot[fidx]: statically reachable AND executed in profile (or start_func if present)
	//   - is_cold_live[fidx]: statically reachable AND NOT executed in profile
	is_hot := make([]bool, n_funcs)
	defer delete(is_hot)
	for di in 0 ..< n_defs {
		fidx := m.n_func_imports + u32(di)
		if !rc_full.live_func[fidx] { continue }
		hot := di < len(opts.profile_hot_defs) && opts.profile_hot_defs[di]
		if m.has_start && m.start_func == fidx {
			hot = true
		}
		if hot {
			is_hot[fidx] = true
			out.report.hot_funcs += 1
		}
	}

	// Identify `entry_cold`: cold defined functions referenced directly from primary.wasm
	// (via kept exports, hot function calls/ref.func, global init exprs, or live elem segments).
	is_entry_cold := make([]bool, n_funcs)
	defer delete(is_entry_cold)
	imp_needed_by_prim := make([]bool, int(m.n_func_imports))
	defer delete(imp_needed_by_prim)
	prim_live_data := make([]bool, len(m.datas))
	defer delete(prim_live_data)
	prim_any_data_idx_ref := false

	mark_prim_ref :: proc(m: ^Module, rc_full: ^Reachability, is_hot: []bool, is_entry_cold: []bool, imp_needed: []bool, fidx: u32) {
		if int(fidx) >= len(is_hot) { return }
		if fidx < m.n_func_imports {
			imp_needed[fidx] = true
			return
		}
		if !rc_full.live_func[fidx] || is_hot[fidx] { return }
		is_entry_cold[fidx] = true
	}

	// 1a. Kept exports.
	for ex, i in m.exports {
		if !rc_full.kept_export[i] { continue }
		if ex.kind == .Func {
			mark_prim_ref(m, &rc_full, is_hot, is_entry_cold, imp_needed_by_prim, ex.index)
		}
	}
	if m.has_start {
		mark_prim_ref(m, &rc_full, is_hot, is_entry_cold, imp_needed_by_prim, m.start_func)
	}
	// 1b. All defined global init exprs (primary keeps all globals).
	for g in m.globals {
		r := reader_init(g.init_expr)
		gr: Expr_Refs
		defer expr_refs_destroy(&gr)
		if walk_expr(&r, &gr, nil, nil) == .None {
			for rf in gr.ref_funcs {
				mark_prim_ref(m, &rc_full, is_hot, is_entry_cold, imp_needed_by_prim, rf)
			}
		}
	}
	// 1c. All hot function bodies.
	for di in 0 ..< n_defs {
		fidx := m.n_func_imports + u32(di)
		if !is_hot[fidx] { continue }
		refs := &rc_full.body_refs[di]
		for c in refs.calls {
			mark_prim_ref(m, &rc_full, is_hot, is_entry_cold, imp_needed_by_prim, c)
		}
		for rf in refs.ref_funcs {
			mark_prim_ref(m, &rc_full, is_hot, is_entry_cold, imp_needed_by_prim, rf)
		}
		for d in refs.data_refs {
			if int(d) < len(prim_live_data) { prim_live_data[d] = true }
			prim_any_data_idx_ref = true
		}
	}
	// Active data segments always live in primary.
	for seg, di in m.datas {
		if seg.flags == 0 || seg.flags == 2 {
			prim_live_data[di] = true
		}
	}
	// 1d. Live elem segments in primary (any statically reachable cold func in an active or live elem becomes entry_cold).
	for seg, ei in m.elems {
		is_active := (seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6)
		if !is_active && !rc_full.live_elem[ei] { continue }
		if seg.flags <= 3 {
			for fi in seg.func_indices {
				mark_prim_ref(m, &rc_full, is_hot, is_entry_cold, imp_needed_by_prim, fi)
			}
		} else {
			for ex in seg.exprs {
				r := reader_init(ex)
				er: Expr_Refs
				defer expr_refs_destroy(&er)
				if walk_expr(&r, &er, nil, nil) == .None {
					for rf in er.ref_funcs {
						mark_prim_ref(m, &rc_full, is_hot, is_entry_cold, imp_needed_by_prim, rf)
					}
				}
			}
		}
	}

	// Collect ordered list of entry_cold functions (slot k in cold_tbl -> orig_fidx).
	entry_cold_list := make([dynamic]u32)
	defer delete(entry_cold_list)
	for di in 0 ..< n_defs {
		fidx := m.n_func_imports + u32(di)
		if is_entry_cold[fidx] {
			append(&entry_cold_list, fidx)
		}
	}
	out.report.entry_cold_funcs = len(entry_cold_list)

	// Fast path: if zero cold entrypoints exist, primary is just normal shake and secondary is empty.
	if len(entry_cold_list) == 0 {
		p_bytes, _, serr := shake_module(m, static_opts, allocator)
		if serr != .None { return out, serr }
		empty_sec := make([]u8, 8, allocator)
		copy(empty_sec, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
		out.primary_bytes = p_bytes
		out.secondary_bytes = empty_sec
		out.report.primary_bytes = len(p_bytes)
		out.report.secondary_bytes = len(empty_sec)
		out.report.dead_funcs = n_defs - out.report.hot_funcs
		return out, .None
	}

	// Step 2: Compute transitive closure of secondary.wasm starting from `entry_cold_list`.
	is_sec_cold := make([]bool, n_funcs)
	defer delete(is_sec_cold)
	hot_needed_by_sec := make([]bool, n_funcs)
	defer delete(hot_needed_by_sec)
	imp_needed_by_sec := make([]bool, int(m.n_func_imports))
	defer delete(imp_needed_by_sec)
	sec_live_data := make([]bool, len(m.datas))
	defer delete(sec_live_data)
	sec_live_elem := make([]bool, len(m.elems))
	defer delete(sec_live_elem)
	sec_ref_func_used := make([]bool, n_funcs)
	defer delete(sec_ref_func_used)
	sec_any_data_idx_ref := false

	sec_work := make([dynamic]u32, 0, len(entry_cold_list))
	defer delete(sec_work)
	for fidx in entry_cold_list {
		is_sec_cold[fidx] = true
		append(&sec_work, fidx)
	}

	mark_sec_ref :: proc(
		m: ^Module,
		is_hot: []bool,
		is_sec_cold: []bool,
		hot_needed_by_sec: []bool,
		imp_needed_by_sec: []bool,
		sec_work: ^[dynamic]u32,
		fidx: u32,
	) {
		if int(fidx) >= len(is_hot) { return }
		if fidx < m.n_func_imports {
			imp_needed_by_sec[fidx] = true
		} else if is_hot[fidx] {
			hot_needed_by_sec[fidx] = true
		} else if !is_sec_cold[fidx] {
			is_sec_cold[fidx] = true
			append(sec_work, fidx)
		}
	}

	for len(sec_work) > 0 {
		fidx := pop(&sec_work)
		if fidx < m.n_func_imports { continue }
		di := int(fidx - m.n_func_imports)
		refs := &rc_full.body_refs[di]
		for c in refs.calls {
			mark_sec_ref(m, is_hot, is_sec_cold, hot_needed_by_sec, imp_needed_by_sec, &sec_work, c)
		}
		for rf in refs.ref_funcs {
			if int(rf) < len(sec_ref_func_used) { sec_ref_func_used[rf] = true }
			mark_sec_ref(m, is_hot, is_sec_cold, hot_needed_by_sec, imp_needed_by_sec, &sec_work, rf)
		}
		for d in refs.data_refs {
			if int(d) < len(sec_live_data) { sec_live_data[d] = true }
			sec_any_data_idx_ref = true
		}
		for e in refs.elem_refs {
			if int(e) < len(sec_live_elem) && !sec_live_elem[e] {
				sec_live_elem[e] = true
				seg := m.elems[e]
				if seg.flags <= 3 {
					for fi in seg.func_indices {
						mark_sec_ref(m, is_hot, is_sec_cold, hot_needed_by_sec, imp_needed_by_sec, &sec_work, fi)
					}
				} else {
					for ex in seg.exprs {
						r := reader_init(ex)
						er: Expr_Refs
						defer expr_refs_destroy(&er)
						if walk_expr(&r, &er, nil, nil) == .None {
							for rf in er.ref_funcs {
								mark_sec_ref(m, is_hot, is_sec_cold, hot_needed_by_sec, imp_needed_by_sec, &sec_work, rf)
							}
						}
					}
				}
			}
		}
	}

	for di in 0 ..< n_defs {
		fidx := m.n_func_imports + u32(di)
		if is_sec_cold[fidx] { out.report.sec_cold_funcs += 1 }
		if hot_needed_by_sec[fidx] { out.report.hot_exports_sec += 1 }
	}
	out.report.dead_funcs = n_defs - out.report.hot_funcs - out.report.sec_cold_funcs

	// Collect scratch allocations for both modules.
	alloc_bufs := make([dynamic][]u8)
	defer {
		for b in alloc_bufs { delete(b) }
		delete(alloc_bufs)
	}
	alloc_strs := make([dynamic]string)
	defer {
		for s in alloc_strs { delete(s) }
		delete(alloc_strs)
	}

	// Optional Pass A (`--gc-data-profile`) for split mode:
	// Move untouched `.data` blocks out of primary.wasm into active data segments of secondary.wasm,
	// so secondary.wasm restores cold `.data` into primary's live memory automatically on lazy load!
	dl := Data_Layout{start_def_idx = -1}
	defer data_layout_destroy(&dl)
	do_profile_data_gc := opts.gc_data_profile && len(opts.profile_hot_data) > 0 && opts.profile_data_block > 0
	if do_profile_data_gc {
		dl = analyze_data_layout(m)
		if !dl.has_data { do_profile_data_gc = false }
	}
	sec_cold_active_datas := make([dynamic]Data_Segment)
	defer delete(sec_cold_active_datas)

	def_mem_descs, mderr := parse_defined_memory_descs(m, &alloc_bufs)
	if mderr != .None { return out, mderr }
	defer delete(def_mem_descs)

	n_total_mems := int(m.n_memory_imports) + len(def_mem_descs)
	n_total_tables := int(m.n_table_imports) + len(m.tables)
	n_total_globals := int(m.n_global_imports) + len(m.globals)
	n_total_tags := int(m.n_tag_imports) + len(m.tags)

	T_cold := u32(n_total_tables)
	G_loaded := u32(n_total_globals)
	R := u32(len(entry_cold_list))

	void_void_raw := []u8{0x60, 0x00, 0x00}

	// =========================================================================
	// Step 3: Build primary.wasm
	// =========================================================================
	{
		// Check if primary elem segments have any dead (non-hot, non-entry_cold) slots.
		need_dead_trap := false
		for seg, ei in m.elems {
			is_active := (seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6)
			if !is_active && !rc_full.live_elem[ei] { continue }
			if seg.flags <= 3 {
				for fi in seg.func_indices {
					if int(fi) < n_funcs && !is_hot[fi] && !is_entry_cold[fi] && !(fi < m.n_func_imports && imp_needed_by_prim[fi]) {
						need_dead_trap = true
						break
					}
				}
			}
			if need_dead_trap { break }
		}

		// Imports for primary: keep non-func imports (memory/table/global/tag), keep needed func imports,
		// plus ONE new import: `__ws_split.load () -> ()`.
		prim_func_map := make([]u32, n_funcs)
		defer delete(prim_func_map)
		prim_imports := make([dynamic]Import)
		defer delete(prim_imports)

		prim_fidx: u32 = 0
		old_imp_f: u32 = 0
		for imp in m.imports {
			if imp.kind == .Func {
				if opts.keep_imports || imp_needed_by_prim[old_imp_f] {
					prim_func_map[old_imp_f] = prim_fidx
					append(&prim_imports, imp)
					prim_fidx += 1
				}
				old_imp_f += 1
			} else {
				append(&prim_imports, imp)
			}
		}

		// Build primary compacted type table.
		prim_live_canon := make([]bool, rc_full.n_canon_types)
		defer delete(prim_live_canon)
		for imp in prim_imports {
			if (imp.kind == .Func || imp.kind == .Tag) && int(imp.type_idx) < len(rc_full.canon_type) {
				prim_live_canon[rc_full.canon_type[imp.type_idx]] = true
			}
		}
		for tg in m.tags {
			if int(tg.type_idx) < len(rc_full.canon_type) {
				prim_live_canon[rc_full.canon_type[tg.type_idx]] = true
			}
		}
		for di in 0 ..< n_defs {
			fidx := m.n_func_imports + u32(di)
			if is_hot[fidx] {
				prim_live_canon[rc_full.canon_type[m.func_types[di]]] = true
				for tr in rc_full.body_refs[di].type_refs {
					if int(tr) < len(rc_full.canon_type) {
						prim_live_canon[rc_full.canon_type[tr]] = true
					}
				}
			} else if is_entry_cold[fidx] {
				prim_live_canon[rc_full.canon_type[m.func_types[di]]] = true
			}
		}

		prim_types := make([dynamic]Func_Type)
		defer delete(prim_types)
		prim_type_map := make([]u32, len(m.types))
		defer delete(prim_type_map)
		canon_rep := make([]int, rc_full.n_canon_types)
		defer delete(canon_rep)
		for i in 0 ..< rc_full.n_canon_types { canon_rep[i] = -1 }
		for i in 0 ..< len(m.types) {
			c := rc_full.canon_type[i]
			if canon_rep[c] == -1 { canon_rep[c] = i }
		}
		canon_to_prim := make([]u32, rc_full.n_canon_types)
		defer delete(canon_to_prim)
		for c in 0 ..< rc_full.n_canon_types {
			if prim_live_canon[c] && canon_rep[c] >= 0 {
				canon_to_prim[c] = u32(len(prim_types))
				append(&prim_types, m.types[canon_rep[c]])
			}
		}
		for i in 0 ..< len(m.types) {
			c := rc_full.canon_type[i]
			if prim_live_canon[c] { prim_type_map[i] = canon_to_prim[c] }
		}

		// Ensure () -> () type exists for `__ws_split.load`, `$__ws_ensure_loaded`, and optional dead trap stub.
		prim_vv_type: u32 = 0
		found_vv := false
		for t, idx in prim_types {
			if bytes.equal(t.raw, void_void_raw) {
				prim_vv_type = u32(idx)
				found_vv = true
				break
			}
		}
		if !found_vv {
			prim_vv_type = u32(len(prim_types))
			append(&prim_types, Func_Type{raw = void_void_raw})
		}

		// Remap original imports' type indices, then append `__ws_split.load`.
		for &imp in prim_imports {
			if imp.kind == .Func || imp.kind == .Tag {
				imp.type_idx = prim_type_map[imp.type_idx]
			}
		}
		ws_load_fidx := prim_fidx
		append(&prim_imports, Import{
			module_name = "__ws_split",
			field_name  = "load",
			kind        = .Func,
			type_idx    = prim_vv_type,
		})
		prim_fidx += 1
		prim_n_func_imports := prim_fidx

		// Assign primary defined function indices:
		//   1) hot defined funcs
		//   2) $__ws_ensure_loaded
		//   3) entry_cold lazy trampoline stubs (in entry_cold_list order!)
		//   4) optional dead_trap_stub
		hot_def_list := make([dynamic]int)
		defer delete(hot_def_list)
		for di in 0 ..< n_defs {
			fidx := m.n_func_imports + u32(di)
			if is_hot[fidx] {
				prim_func_map[fidx] = prim_fidx
				append(&hot_def_list, di)
				prim_fidx += 1
			}
		}
		ensure_fidx := prim_fidx
		prim_fidx += 1

		for orig_fidx in entry_cold_list {
			prim_func_map[orig_fidx] = prim_fidx
			prim_fidx += 1
		}

		dead_trap_fidx: u32 = 0
		if need_dead_trap {
			dead_trap_fidx = prim_fidx
			prim_fidx += 1
		}

		// Data map for primary.
		prim_data_map := make([]u32, len(m.datas))
		defer delete(prim_data_map)
		prim_kept_datas := make([dynamic]int)
		defer delete(prim_kept_datas)
		for di in 0 ..< len(m.datas) {
			if prim_live_data[di] {
				prim_data_map[di] = u32(len(prim_kept_datas))
				append(&prim_kept_datas, di)
			}
		}

		// Elem map for primary (preserves elemidx if hot code uses table.init/elem.drop).
		prim_elem_map := make([]u32, len(m.elems))
		defer delete(prim_elem_map)
		prim_elem_count: u32 = 0
		for seg, ei in m.elems {
			is_active := (seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6)
			if is_active || rc_full.live_elem[ei] {
				prim_elem_map[ei] = prim_elem_count
				prim_elem_count += 1
			}
		}

		prim_remap := Index_Remap{
			func_map = prim_func_map,
			type_map = prim_type_map,
			data_map = prim_data_map,
			elem_map = prim_elem_map,
		}

		// Assemble primary tables: original defined tables + cold_tbl (T_cold).
		prim_tables := make([dynamic]Table_Def, 0, len(m.tables) + 1)
		defer delete(prim_tables)
		for tbl in m.tables { append(&prim_tables, tbl) }
		cold_tbl_raw := make_funcref_table_raw(R)
		append(&alloc_bufs, cold_tbl_raw)
		append(&prim_tables, Table_Def{
			reftype = []u8{0x70},
			flags   = 0x01,
			min     = u64(R),
			max     = u64(R),
			has_max = true,
			raw     = cold_tbl_raw,
		})

		// Assemble primary tags (remapped type_idx).
		prim_tags := make([dynamic]Tag_Def, 0, len(m.tags))
		defer delete(prim_tags)
		for tg in m.tags {
			append(&prim_tags, Tag_Def{
				attribute = tg.attribute,
				type_idx  = prim_type_map[tg.type_idx],
			})
		}

		// Assemble primary globals: all original defined globals (remapped init_expr) + G_loaded (mut i32 = 0).
		prim_globals := make([dynamic]Global_Def, 0, len(m.globals) + 1)
		defer delete(prim_globals)
		for g in m.globals {
			ni, gerr := rewrite_const_expr(g.init_expr, &prim_remap)
			if gerr != .None { return out, gerr }
			append(&alloc_bufs, ni)
			append(&prim_globals, Global_Def{
				valtype   = g.valtype,
				mutable   = g.mutable,
				init_expr = ni,
			})
		}
		append(&prim_globals, Global_Def{
			valtype   = []u8{0x7F},
			mutable   = 1,
			init_expr = []u8{0x41, 0x00, 0x0B},
		})

		// Assemble primary data segments BEFORE primary code bodies so `prim_data_map` and
		// passive start-init splits are exact before rewriting hot bodies & start_func!
		prim_datas := make([dynamic]Data_Segment, 0, len(prim_kept_datas))
		defer delete(prim_datas)
		prim_passive_plans := make(map[int]Passive_Chunk_Plan)
		defer {
			for _, &pl in prim_passive_plans {
				delete(pl.new_seg_ids)
				delete(pl.chunk_offs)
				delete(pl.chunk_lens)
			}
			delete(prim_passive_plans)
		}
		do_trim := opts.trim_data_zeros || do_profile_data_gc
		_ = prim_any_data_idx_ref

		for di in prim_kept_datas {
			d := m.datas[di]
			if d.flags == 0 || (d.flags == 2 && d.mem_idx == 0) {
				base_off, ok := eval_const_i32_expr(d.offset_expr)
				if ok && base_off >= 0 && u64(base_off) + u64(len(d.bytes)) <= 0x7fffffff {
					if do_profile_data_gc {
						hot_slice, _ := zero_untouched_segment(
							d.bytes, u32(base_off), opts.profile_data_min, opts.profile_data_block, opts.profile_hot_data,
						)
						append(&alloc_bufs, hot_slice)
						cold_slice, has_cold := extract_cold_segment_bytes(
							d.bytes, u32(base_off), opts.profile_data_min, opts.profile_data_block, opts.profile_hot_data,
						)
						if has_cold {
							append(&alloc_bufs, cold_slice)
							moved := append_active_nonzero_chunks(&sec_cold_active_datas, &alloc_bufs, 0, 0, base_off, cold_slice)
							out.report.cold_data_moved_bytes += moved
						} else {
							delete(cold_slice)
						}
						d.bytes = hot_slice
					}
					if do_trim {
						prim_data_map[di] = u32(len(prim_datas))
						append_active_nonzero_chunks(&prim_datas, &alloc_bufs, d.flags, d.mem_idx, base_off, d.bytes)
						continue
					}
				}
			} else if do_profile_data_gc && d.flags == 1 && di < len(dl.passive_dst) && dl.passive_dst[di] >= 0 {
				dst := u32(dl.passive_dst[di])
				hot_slice, _ := zero_untouched_segment(
					d.bytes, dst, opts.profile_data_min, opts.profile_data_block, opts.profile_hot_data,
				)
				append(&alloc_bufs, hot_slice)
				cold_slice, has_cold := extract_cold_segment_bytes(
					d.bytes, dst, opts.profile_data_min, opts.profile_data_block, opts.profile_hot_data,
				)
				if has_cold {
					append(&alloc_bufs, cold_slice)
					moved := append_active_nonzero_chunks(&sec_cold_active_datas, &alloc_bufs, 0, 0, i32(dst), cold_slice)
					out.report.cold_data_moved_bytes += moved
				} else {
					delete(cold_slice)
				}

				ZERO_SPLIT_THRESHOLD :: 16
				plan := Passive_Chunk_Plan{orig_seg = di, dst = dst}
				n := len(hot_slice)
				p := 0
				for p < n {
					for p < n && hot_slice[p] == 0 { p += 1 }
					if p >= n { break }
					run_start := p
					for p < n {
						if hot_slice[p] == 0 {
							zstart := p
							for p < n && hot_slice[p] == 0 { p += 1 }
							if p >= n || (p - zstart) >= ZERO_SPLIT_THRESHOLD {
								chunk := hot_slice[run_start:zstart]
								nid := u32(len(prim_datas))
								append(&prim_datas, Data_Segment{flags = 1, bytes = chunk})
								append(&plan.new_seg_ids, nid)
								append(&plan.chunk_offs, u32(run_start))
								append(&plan.chunk_lens, u32(len(chunk)))
								run_start = -1
								break
							}
						} else {
							p += 1
						}
					}
					if run_start >= 0 && run_start < n {
						chunk := hot_slice[run_start:n]
						nid := u32(len(prim_datas))
						append(&prim_datas, Data_Segment{flags = 1, bytes = chunk})
						append(&plan.new_seg_ids, nid)
						append(&plan.chunk_offs, u32(run_start))
						append(&plan.chunk_lens, u32(len(chunk)))
					}
				}
				prim_passive_plans[di] = plan
				continue
			}

			prim_data_map[di] = u32(len(prim_datas))
			nd := d
			if d.flags == 0 || d.flags == 2 {
				ne, derr := rewrite_const_expr(d.offset_expr, &prim_remap)
				if derr != .None { return out, derr }
				append(&alloc_bufs, ne)
				nd.offset_expr = ne
			}
			append(&prim_datas, nd)
		}

		// Assemble primary function types & code bodies.
		n_prim_defs := len(hot_def_list) + 1 + len(entry_cold_list) + (1 if need_dead_trap else 0)
		prim_func_types := make([dynamic]u32, 0, n_prim_defs)
		defer delete(prim_func_types)
		prim_codes := make([dynamic][]u8, 0, n_prim_defs)
		defer delete(prim_codes)

		// 1) Hot function bodies.
		for di in hot_def_list {
			append(&prim_func_types, prim_type_map[m.func_types[di]])
			rw: []u8
			rerr: Error
			if len(prim_passive_plans) > 0 && di == dl.start_def_idx {
				split_body, sperr := rewrite_start_passive_splits(m.codes[di], dl.start_init_sites[:], prim_passive_plans, prim_data_map)
				if sperr != .None { return out, sperr }
				defer delete(split_body)
				remap_no_data := prim_remap
				remap_no_data.data_map = nil
				rw, rerr = rewrite_code_body(split_body, &remap_no_data)
			} else {
				rw, rerr = rewrite_code_body(m.codes[di], &prim_remap)
			}
			if rerr != .None { return out, rerr }
			append(&alloc_bufs, rw)
			append(&prim_codes, rw)
		}
		// 2) $__ws_ensure_loaded() -> ()
		append(&prim_func_types, prim_vv_type)
		{
			b := make([dynamic]u8, 0, 16)
			write_byte(&b, 0x00) // 0 locals
			write_byte(&b, 0x23) // global.get G_loaded
			write_uleb32(&b, G_loaded)
			write_byte(&b, 0x45) // i32.eqz
			write_byte(&b, 0x04) // if void
			write_byte(&b, 0x40)
			write_byte(&b, 0x10) // call ws_load_fidx
			write_uleb32(&b, ws_load_fidx)
			write_byte(&b, 0x0B) // end if
			write_byte(&b, 0x0B) // end func
			append(&alloc_bufs, b[:])
			append(&prim_codes, b[:])
		}
		// 3) Entry-cold lazy trampoline stubs.
		for orig_fidx, slot_k in entry_cold_list {
			di := int(orig_fidx - m.n_func_imports)
			orig_ti := m.func_types[di]
			new_ti := prim_type_map[orig_ti]
			n_params, perr := func_type_param_count(m.types[orig_ti])
			if perr != .None { return out, perr }

			append(&prim_func_types, new_ti)
			b := make([dynamic]u8, 0, 16 + int(n_params) * 2)
			write_byte(&b, 0x00) // 0 locals
			write_byte(&b, 0x10) // call $__ws_ensure_loaded
			write_uleb32(&b, ensure_fidx)
			for p in 0 ..< n_params {
				write_byte(&b, 0x20) // local.get p
				write_uleb32(&b, p)
			}
			write_byte(&b, 0x41) // i32.const slot_k
			write_sleb32(&b, i32(slot_k))
			write_byte(&b, 0x11) // call_indirect (type new_ti) (table T_cold)
			write_uleb32(&b, new_ti)
			write_uleb32(&b, T_cold)
			write_byte(&b, 0x0B) // end
			append(&alloc_bufs, b[:])
			append(&prim_codes, b[:])
		}
		// 4) Optional dead trap stub.
		if need_dead_trap {
			append(&prim_func_types, prim_vv_type)
			stub := make([]u8, 3)
			stub[0] = 0x00; stub[1] = 0x00; stub[2] = 0x0B
			append(&alloc_bufs, stub)
			append(&prim_codes, stub)
		}

		// Assemble primary exports: retained original exports + __ws_* bridge exports.
		prim_exports := make([dynamic]Export)
		defer delete(prim_exports)
		for ex, i in m.exports {
			if !rc_full.kept_export[i] { continue }
			nex := ex
			if ex.kind == .Func { nex.index = prim_func_map[ex.index] }
			append(&prim_exports, nex)
		}
		for mi in 0 ..< n_total_mems {
			nm := make_prefixed_idx("__ws_mem_", mi)
			append(&alloc_strs, nm)
			append(&prim_exports, Export{name = nm, kind = .Memory, index = u32(mi)})
		}
		for ti in 0 ..< n_total_tables {
			nm := make_prefixed_idx("__ws_tbl_", ti)
			append(&alloc_strs, nm)
			append(&prim_exports, Export{name = nm, kind = .Table, index = u32(ti)})
		}
		append(&prim_exports, Export{name = "__ws_cold_tbl", kind = .Table, index = T_cold})
		for gi in 0 ..< n_total_globals {
			nm := make_prefixed_idx("__ws_g_", gi)
			append(&alloc_strs, nm)
			append(&prim_exports, Export{name = nm, kind = .Global, index = u32(gi)})
		}
		append(&prim_exports, Export{name = "__ws_loaded", kind = .Global, index = G_loaded})
		for tgi in 0 ..< n_total_tags {
			nm := make_prefixed_idx("__ws_tag_", tgi)
			append(&alloc_strs, nm)
			append(&prim_exports, Export{name = nm, kind = .Tag, index = u32(tgi)})
		}
		for di in 0 ..< n_defs {
			fidx := m.n_func_imports + u32(di)
			if hot_needed_by_sec[fidx] {
				nm := make_prefixed_idx("__ws_h_", int(fidx))
				append(&alloc_strs, nm)
				append(&prim_exports, Export{name = nm, kind = .Func, index = prim_func_map[fidx]})
			}
		}

		// Assemble primary elem segments (preserving exact table slot indices!).
		prim_elems := make([dynamic]Elem_Segment)
		defer {
			for &e in prim_elems {
				delete(e.func_indices)
				delete(e.exprs)
			}
			delete(prim_elems)
		}
		for seg, ei in m.elems {
			is_active := (seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6)
			if !is_active && !rc_full.live_elem[ei] { continue }
			nseg := Elem_Segment{
				flags     = seg.flags,
				table_idx = seg.table_idx,
				elem_kind = seg.elem_kind,
				ref_type  = seg.ref_type,
			}
			if len(seg.offset_expr) > 0 {
				ne, oerr := rewrite_const_expr(seg.offset_expr, &prim_remap)
				if oerr != .None { return out, oerr }
				append(&alloc_bufs, ne)
				nseg.offset_expr = ne
			}
			if seg.flags <= 3 {
				nseg.func_indices = make([dynamic]u32, 0, len(seg.func_indices))
				for fi in seg.func_indices {
					if int(fi) < n_funcs && (is_hot[fi] || is_entry_cold[fi] || (fi < m.n_func_imports && (opts.keep_imports || imp_needed_by_prim[fi]))) {
						append(&nseg.func_indices, prim_func_map[fi])
					} else {
						append(&nseg.func_indices, dead_trap_fidx)
					}
				}
			} else {
				nseg.exprs = make([dynamic][]u8, 0, len(seg.exprs))
				for ex in seg.exprs {
					r_ex := reader_init(ex)
					op0, _ := read_byte(&r_ex)
					if op0 == 0xD2 {
						fi, e_fi := read_uleb32(&r_ex)
						end_b, e_end := read_byte(&r_ex)
						if e_fi == .None && e_end == .None && end_b == 0x0B && r_ex.pos == len(ex) {
							if int(fi) < n_funcs && !is_hot[fi] && !is_entry_cold[fi] && !(fi < m.n_func_imports && imp_needed_by_prim[fi]) {
								null_ex := make([]u8, 3)
								null_ex[0] = 0xD0; null_ex[1] = 0x70; null_ex[2] = 0x0B
								append(&alloc_bufs, null_ex)
								append(&nseg.exprs, null_ex)
								continue
							}
						}
					}
					rex, re_err := rewrite_const_expr(ex, &prim_remap)
					if re_err != .None { return out, re_err }
					append(&alloc_bufs, rex)
					append(&nseg.exprs, rex)
				}
			}
			append(&prim_elems, nseg)
		}

		prim_mod: Module
		prim_mod.types = prim_types
		prim_mod.imports = prim_imports
		prim_mod.n_func_imports = prim_n_func_imports
		prim_mod.n_table_imports = m.n_table_imports
		prim_mod.n_memory_imports = m.n_memory_imports
		prim_mod.n_global_imports = m.n_global_imports
		prim_mod.n_tag_imports = m.n_tag_imports
		prim_mod.func_types = prim_func_types
		prim_mod.tables = prim_tables
		prim_mod.has_memory = m.has_memory
		prim_mod.memory_raw = m.memory_raw
		prim_mod.tags = prim_tags
		prim_mod.globals = prim_globals
		prim_mod.exports = prim_exports
		if m.has_start {
			prim_mod.has_start = true
			prim_mod.start_func = prim_func_map[m.start_func]
		}
		prim_mod.elems = prim_elems
		prim_mod.has_data_count = m.has_data_count || len(prim_passive_plans) > 0
		prim_mod.data_count = u32(len(prim_datas))
		prim_mod.codes = prim_codes
		prim_mod.datas = prim_datas
		prim_mod.total_bytes = m.total_bytes / 2 + 4096

		out.primary_bytes = encode_module(&prim_mod, allocator)
		out.report.primary_bytes = len(out.primary_bytes)
	}

	// =========================================================================
	// Step 4: Build secondary.wasm
	// =========================================================================
	{
		sec_live_canon := make([]bool, rc_full.n_canon_types)
		defer delete(sec_live_canon)

		// Types needed by host func imports & tag imports/defs.
		old_imp_f: u32 = 0
		for imp in m.imports {
			if imp.kind == .Func {
				if imp_needed_by_sec[old_imp_f] {
					sec_live_canon[rc_full.canon_type[imp.type_idx]] = true
				}
				old_imp_f += 1
			} else if imp.kind == .Tag {
				sec_live_canon[rc_full.canon_type[imp.type_idx]] = true
			}
		}
		for tg in m.tags {
			sec_live_canon[rc_full.canon_type[tg.type_idx]] = true
		}
		// Types needed by imported hot functions & defined cold functions.
		for di in 0 ..< n_defs {
			fidx := m.n_func_imports + u32(di)
			if hot_needed_by_sec[fidx] {
				sec_live_canon[rc_full.canon_type[m.func_types[di]]] = true
			}
			if is_sec_cold[fidx] {
				sec_live_canon[rc_full.canon_type[m.func_types[di]]] = true
				for tr in rc_full.body_refs[di].type_refs {
					if int(tr) < len(rc_full.canon_type) {
						sec_live_canon[rc_full.canon_type[tr]] = true
					}
				}
			}
		}

		sec_types := make([dynamic]Func_Type)
		defer delete(sec_types)
		sec_type_map := make([]u32, len(m.types))
		defer delete(sec_type_map)
		canon_rep := make([]int, rc_full.n_canon_types)
		defer delete(canon_rep)
		for i in 0 ..< rc_full.n_canon_types { canon_rep[i] = -1 }
		for i in 0 ..< len(m.types) {
			c := rc_full.canon_type[i]
			if canon_rep[c] == -1 { canon_rep[c] = i }
		}
		canon_to_sec := make([]u32, rc_full.n_canon_types)
		defer delete(canon_to_sec)
		for c in 0 ..< rc_full.n_canon_types {
			if sec_live_canon[c] && canon_rep[c] >= 0 {
				canon_to_sec[c] = u32(len(sec_types))
				append(&sec_types, m.types[canon_rep[c]])
			}
		}
		for i in 0 ..< len(m.types) {
			c := rc_full.canon_type[i]
			if sec_live_canon[c] { sec_type_map[i] = canon_to_sec[c] }
		}

		// Ensure () -> () type exists for secondary's start function `$__ws_sec_init`.
		sec_vv_type: u32 = 0
		found_vv := false
		for t, idx in sec_types {
			if bytes.equal(t.raw, void_void_raw) {
				sec_vv_type = u32(idx)
				found_vv = true
				break
			}
		}
		if !found_vv {
			sec_vv_type = u32(len(sec_types))
			append(&sec_types, Func_Type{raw = void_void_raw})
		}

		// Build secondary imports:
		//   1) Host func imports used by secondary (exact original module/field names)
		//   2) Hot funcs exported from primary (`__ws_prim.__ws_h_<orig_fidx>`)
		//   3) All original memories (`__ws_prim.__ws_mem_<i>`)
		//   4) All original tables (`__ws_prim.__ws_tbl_<i>`) + `__ws_prim.__ws_cold_tbl` (at index T_cold)
		//   5) All original tags (`__ws_prim.__ws_tag_<i>`)
		//   6) All original globals (`__ws_prim.__ws_g_<i>`) + `__ws_prim.__ws_loaded` (at index G_loaded)
		sec_imports := make([dynamic]Import)
		defer delete(sec_imports)
		sec_func_map := make([]u32, n_funcs)
		defer delete(sec_func_map)
		sec_fidx: u32 = 0

		// 1) Host func imports
		old_imp_f = 0
		for imp in m.imports {
			if imp.kind == .Func {
				if imp_needed_by_sec[old_imp_f] {
					sec_func_map[old_imp_f] = sec_fidx
					nimp := imp
					nimp.type_idx = sec_type_map[imp.type_idx]
					append(&sec_imports, nimp)
					sec_fidx += 1
				}
				old_imp_f += 1
			}
		}
		// 2) Hot funcs from primary
		for di in 0 ..< n_defs {
			fidx := m.n_func_imports + u32(di)
			if hot_needed_by_sec[fidx] {
				sec_func_map[fidx] = sec_fidx
				nm := make_prefixed_idx("__ws_h_", int(fidx))
				append(&alloc_strs, nm)
				append(&sec_imports, Import{
					module_name = "__ws_prim",
					field_name  = nm,
					kind        = .Func,
					type_idx    = sec_type_map[m.func_types[di]],
				})
				sec_fidx += 1
			}
		}
		sec_n_func_imports := sec_fidx

		// 3) Memories (imported + defined, in exact index order 0 ..< n_total_mems)
		mem_idx := 0
		for imp in m.imports {
			if imp.kind == .Memory {
				nm := make_prefixed_idx("__ws_mem_", mem_idx)
				append(&alloc_strs, nm)
				append(&sec_imports, Import{
					module_name = "__ws_prim",
					field_name  = nm,
					kind        = .Memory,
					raw_desc    = imp.raw_desc,
				})
				mem_idx += 1
			}
		}
		for desc in def_mem_descs {
			nm := make_prefixed_idx("__ws_mem_", mem_idx)
			append(&alloc_strs, nm)
			append(&sec_imports, Import{
				module_name = "__ws_prim",
				field_name  = nm,
				kind        = .Memory,
				raw_desc    = desc,
			})
			mem_idx += 1
		}

		// 4) Tables (imported + defined + cold_tbl at index T_cold)
		tbl_idx := 0
		for imp in m.imports {
			if imp.kind == .Table {
				nm := make_prefixed_idx("__ws_tbl_", tbl_idx)
				append(&alloc_strs, nm)
				append(&sec_imports, Import{
					module_name = "__ws_prim",
					field_name  = nm,
					kind        = .Table,
					raw_desc    = imp.raw_desc,
				})
				tbl_idx += 1
			}
		}
		for tbl in m.tables {
			nm := make_prefixed_idx("__ws_tbl_", tbl_idx)
			append(&alloc_strs, nm)
			desc := make_table_import_desc(tbl)
			append(&alloc_bufs, desc)
			append(&sec_imports, Import{
				module_name = "__ws_prim",
				field_name  = nm,
				kind        = .Table,
				raw_desc    = desc,
			})
			tbl_idx += 1
		}
		cold_tbl_imp_desc := make_funcref_table_raw(R)
		append(&alloc_bufs, cold_tbl_imp_desc)
		append(&sec_imports, Import{
			module_name = "__ws_prim",
			field_name  = "__ws_cold_tbl",
			kind        = .Table,
			raw_desc    = cold_tbl_imp_desc,
		})

		// 5) Tags (imported + defined, exact index order 0 ..< n_total_tags)
		tag_idx := 0
		for imp in m.imports {
			if imp.kind == .Tag {
				nm := make_prefixed_idx("__ws_tag_", tag_idx)
				append(&alloc_strs, nm)
				append(&sec_imports, Import{
					module_name = "__ws_prim",
					field_name  = nm,
					kind        = .Tag,
					tag_attr    = imp.tag_attr,
					type_idx    = sec_type_map[imp.type_idx],
				})
				tag_idx += 1
			}
		}
		for tg in m.tags {
			nm := make_prefixed_idx("__ws_tag_", tag_idx)
			append(&alloc_strs, nm)
			append(&sec_imports, Import{
				module_name = "__ws_prim",
				field_name  = nm,
				kind        = .Tag,
				tag_attr    = tg.attribute,
				type_idx    = sec_type_map[tg.type_idx],
			})
			tag_idx += 1
		}

		// 6) Globals (imported + defined + G_loaded)
		glob_idx := 0
		for imp in m.imports {
			if imp.kind == .Global {
				nm := make_prefixed_idx("__ws_g_", glob_idx)
				append(&alloc_strs, nm)
				append(&sec_imports, Import{
					module_name = "__ws_prim",
					field_name  = nm,
					kind        = .Global,
					raw_desc    = imp.raw_desc,
				})
				glob_idx += 1
			}
		}
		for g in m.globals {
			nm := make_prefixed_idx("__ws_g_", glob_idx)
			append(&alloc_strs, nm)
			gdesc := make([]u8, len(g.valtype) + 1)
			copy(gdesc, g.valtype)
			gdesc[len(g.valtype)] = g.mutable
			append(&alloc_bufs, gdesc)
			append(&sec_imports, Import{
				module_name = "__ws_prim",
				field_name  = nm,
				kind        = .Global,
				raw_desc    = gdesc,
			})
			glob_idx += 1
		}
		append(&sec_imports, Import{
			module_name = "__ws_prim",
			field_name  = "__ws_loaded",
			kind        = .Global,
			raw_desc    = []u8{0x7F, 0x01}, // mut i32
		})

		// Assign secondary defined function indices: all `is_sec_cold` + `$__ws_sec_init`.
		sec_cold_defs := make([dynamic]int)
		defer delete(sec_cold_defs)
		for di in 0 ..< n_defs {
			fidx := m.n_func_imports + u32(di)
			if is_sec_cold[fidx] {
				sec_func_map[fidx] = sec_fidx
				append(&sec_cold_defs, di)
				sec_fidx += 1
			}
		}
		sec_init_fidx := sec_fidx
		sec_fidx += 1

		// Secondary passive data & elem maps.
		sec_data_map := make([]u32, len(m.datas))
		defer delete(sec_data_map)
		sec_datas := make([dynamic]Data_Segment)
		defer delete(sec_datas)
		for di in 0 ..< len(m.datas) {
			if sec_live_data[di] {
				sec_data_map[di] = u32(len(sec_datas))
				if m.datas[di].flags == 1 {
					append(&sec_datas, m.datas[di])
				} else {
					append(&sec_datas, Data_Segment{flags = 1})
				}
			}
		}
		// Append cold active data segments AFTER passive segments so `sec_data_map` indices stay exact!
		// When secondary.wasm instantiates on the first cold call, WebAssembly automatically writes
		// these cold bytes into primary's live imported memory 0 BEFORE any cold function executes.
		for cd in sec_cold_active_datas {
			append(&sec_datas, cd)
		}

		sec_elem_map := make([]u32, len(m.elems))
		defer delete(sec_elem_map)
		sec_elems := make([dynamic]Elem_Segment)
		defer {
			for &e in sec_elems {
				delete(e.func_indices)
				delete(e.exprs)
			}
			delete(sec_elems)
		}

		sec_remap := Index_Remap{
			func_map = sec_func_map,
			type_map = sec_type_map,
			data_map = sec_data_map,
			elem_map = sec_elem_map,
		}

		// Copy any passive elem segments referenced by `table.init` / `elem.drop` in secondary first.
		for ei in 0 ..< len(m.elems) {
			if !sec_live_elem[ei] { continue }
			seg := m.elems[ei]
			if seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6 { continue }
			sec_elem_map[ei] = u32(len(sec_elems))
			nseg := Elem_Segment{
				flags     = seg.flags,
				elem_kind = seg.elem_kind,
				ref_type  = seg.ref_type,
			}
			if seg.flags <= 3 {
				nseg.func_indices = make([dynamic]u32, 0, len(seg.func_indices))
				for fi in seg.func_indices {
					append(&nseg.func_indices, sec_func_map[fi])
				}
			} else {
				nseg.exprs = make([dynamic][]u8, 0, len(seg.exprs))
				for ex in seg.exprs {
					rex, re_err := rewrite_const_expr(ex, &sec_remap)
					if re_err != .None { return out, re_err }
					append(&alloc_bufs, rex)
					append(&nseg.exprs, rex)
				}
			}
			append(&sec_elems, nseg)
		}

		// Active elem segment populating `cold_tbl[0..R-1]` at `table_idx = T_cold`!
		cold_tbl_funcs := make([dynamic]u32, 0, len(entry_cold_list))
		for orig_fidx in entry_cold_list {
			append(&cold_tbl_funcs, sec_func_map[orig_fidx])
		}
		zero_off := make_i32_const_expr_split(0)
		append(&alloc_bufs, zero_off)
		append(&sec_elems, Elem_Segment{
			flags        = 2, // active with explicit table index
			table_idx    = T_cold,
			offset_expr  = zero_off,
			elem_kind    = 0x00,
			func_indices = cold_tbl_funcs,
		})

		// Declarative elem segment for any `ref.func` used inside secondary bodies.
		decl_funcs := make([dynamic]u32)
		for fidx in 0 ..< n_funcs {
			if sec_ref_func_used[fidx] {
				append(&decl_funcs, sec_func_map[fidx])
			}
		}
		if len(decl_funcs) > 0 {
			append(&sec_elems, Elem_Segment{
				flags        = 3,
				elem_kind    = 0x00,
				func_indices = decl_funcs,
			})
		} else {
			delete(decl_funcs)
		}

		// Rewrite all secondary cold function bodies + append `$__ws_sec_init`.
		sec_func_types := make([dynamic]u32, 0, len(sec_cold_defs) + 1)
		defer delete(sec_func_types)
		sec_codes := make([dynamic][]u8, 0, len(sec_cold_defs) + 1)
		defer delete(sec_codes)

		for di in sec_cold_defs {
			append(&sec_func_types, sec_type_map[m.func_types[di]])
			rw, rerr := rewrite_code_body(m.codes[di], &sec_remap)
			if rerr != .None { return out, rerr }
			append(&alloc_bufs, rw)
			append(&sec_codes, rw)
		}
		// Start function `$__ws_sec_init`: sets `G_loaded = 1`.
		append(&sec_func_types, sec_vv_type)
		{
			b := make([dynamic]u8, 0, 12)
			write_byte(&b, 0x00) // 0 locals
			write_byte(&b, 0x41) // i32.const 1
			write_sleb32(&b, 1)
			write_byte(&b, 0x24) // global.set G_loaded
			write_uleb32(&b, G_loaded)
			write_byte(&b, 0x0B) // end
			append(&alloc_bufs, b[:])
			append(&sec_codes, b[:])
		}

		sec_mod: Module
		sec_mod.types = sec_types
		sec_mod.imports = sec_imports
		sec_mod.n_func_imports = sec_n_func_imports
		sec_mod.n_table_imports = T_cold + 1
		sec_mod.n_memory_imports = u32(n_total_mems)
		sec_mod.n_global_imports = G_loaded + 1
		sec_mod.n_tag_imports = u32(n_total_tags)
		sec_mod.func_types = sec_func_types
		sec_mod.has_start = true
		sec_mod.start_func = sec_init_fidx
		sec_mod.elems = sec_elems
		sec_mod.has_data_count = sec_any_data_idx_ref || len(sec_datas) > 0
		sec_mod.data_count = u32(len(sec_datas))
		sec_mod.codes = sec_codes
		sec_mod.datas = sec_datas
		sec_mod.total_bytes = m.total_bytes

		out.secondary_bytes = encode_module(&sec_mod, allocator)
		out.report.secondary_bytes = len(out.secondary_bytes)
	}

	return out, .None
}
