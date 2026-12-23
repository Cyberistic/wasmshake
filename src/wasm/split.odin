package wasm

import "core:bytes"
import "core:strings"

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
	outlined_regions:      int, // cold arms of hot functions moved to the secondary
	outlined_bytes:        int,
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

// Collect non-stale custom sections to preserve on primary.wasm during splitting.
// Always preserves `dylink.0` (required by Emscripten dynamic-linking loaders at instantiation),
// and drops sections invalidated by index compaction/splitting (`linking`, `reloc.*`, `name`).
@(private = "file")
collect_primary_customs :: proc(m: ^Module, strip_custom: bool) -> [dynamic]Custom_Section {
	out := make([dynamic]Custom_Section)
	for c in m.customs {
		if c.name == "dylink.0" {
			append(&out, c)
			continue
		}
		if strip_custom { continue }
		if c.name == "linking" || c.name == "name" || strings.has_prefix(c.name, "reloc.") {
			continue
		}
		append(&out, c)
	}
	return out
}

split_module :: proc(
	m_in: ^Module,
	opts_in: Shake_Options,
	allocator := context.allocator,
) -> (Split_Output, Error) {
	context.allocator = allocator
	out := Split_Output{
		report = Split_Report{
			orig_bytes = m_in.total_bytes,
			orig_funcs = len(m_in.codes),
		},
	}
	// --prune-cold-blocks: a split cannot trap in a cold arm, so cold arms of hot functions move
	// into new functions (outline.odin), which the split below places in the secondary.
	m, opts := m_in, opts_in

	// Merge `--keep-funcs` / `--keep-pattern` / `--keep-runtime` into hot_defs BEFORE outlining,
	// and record `pinned_defs` so pinned runtime/goroutine functions stay intact in primary.
	merged_hot_defs: []bool
	defer delete(merged_hot_defs)
	pinned_defs: []bool
	defer delete(pinned_defs)
	if len(opts.keep_funcs) > 0 {
		n_hot := max(len(opts.profile_hot_defs), len(m_in.codes))
		merged_hot_defs = make([]bool, n_hot)
		if len(opts.profile_hot_defs) > 0 {
			copy(merged_hot_defs, opts.profile_hot_defs)
		}
		pinned_defs = make([]bool, n_hot)
		for kf in opts.keep_funcs {
			if int(kf) < n_hot {
				merged_hot_defs[kf] = true
				pinned_defs[kf] = true
			}
		}
		opts.profile_hot_defs = merged_hot_defs
	}

	ol: Outline_Output
	defer outline_output_destroy(&ol)
	if opts.prune_cold_blocks && len(opts.profile_hot_blocks) > 0 {
		min_bf := opts.profile_min_blk_func if opts.profile_min_blk_func > 0 else DEFAULT_MIN_BLOCK_FUNC
		min_ba := opts.profile_min_blk_arm if opts.profile_min_blk_arm > 0 else DEFAULT_MIN_BLOCK_ARM
		if o, ok := outline_cold_regions(m_in, opts.profile_hot_defs, opts.profile_hot_blocks, min_bf, min_ba, pinned_defs); ok {
			ol = o
			m = &ol.mod
			opts.profile_hot_defs = ol.hot_defs
			out.report.outlined_regions = ol.report.regions
			out.report.outlined_bytes = ol.report.moved_bytes
		}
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

		prim_customs := collect_primary_customs(m, opts.strip_custom)
		defer delete(prim_customs)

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
		prim_mod.customs = prim_customs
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

// =============================================================================
// Frontier 3 (v0.6.0): Multi-Chunk Co-Execution Lazy Splitting (`--clusters=K`
// and `--cluster-traces=a.json,b.json,...`).
// =============================================================================

Cluster_Trace_Input :: struct {
	name:            string, // e.g. "chunk_blur"
	hot_defs:        []bool, // len == len(m.codes)
	data_hot_blocks: []bool, // optional: len == num_blocks when --trace-data was used
}

Multi_Split_Options :: struct {
	shake:          Shake_Options,
	clusters:       int,                   // K for automatic call-graph clustering when cluster_traces is empty
	cluster_traces: []Cluster_Trace_Input, // explicit feature traces
	primary_name:   string,                // e.g. "primary.wasm" for manifest.json
}

Multi_Chunk_Output :: struct {
	id:               int,
	name:             string,
	file:             string,
	bytes:            []u8,
	func_count:       int,
	trampoline_count: int,
	slot_base:        int,
	exports:          [dynamic]string,
	prefetch_hints:   [dynamic]string,
}

Multi_Split_Output :: struct {
	primary_bytes: []u8,
	chunks:        [dynamic]Multi_Chunk_Output,
	manifest_json: []u8,
	orig_bytes:    int,
	hot_funcs:     int,
	dead_funcs:    int,
	trampolines:   int,
}

multi_split_output_destroy :: proc(out: ^Multi_Split_Output) {
	delete(out.primary_bytes)
	for &c in out.chunks {
		delete(c.name)
		delete(c.file)
		delete(c.bytes)
		delete(c.exports)
		for h in c.prefetch_hints { delete(h) }
		delete(c.prefetch_hints)
	}
	delete(out.chunks)
	delete(out.manifest_json)
}

@(private="file")
ms_append_str :: proc(b: ^[dynamic]u8, s: string) {
	append(b, ..transmute([]u8)s)
}

@(private="file")
ms_append_int :: proc(b: ^[dynamic]u8, v: int) {
	if v == 0 { append(b, '0'); return }
	n := v
	if n < 0 { append(b, '-'); n = -n }
	tmp: [24]u8
	k := 0
	for n > 0 { tmp[k] = u8('0' + (n % 10)); n /= 10; k += 1 }
	for j := k - 1; j >= 0; j -= 1 { append(b, tmp[j]) }
}

@(private="file")
ms_append_json_str :: proc(b: ^[dynamic]u8, s: string) {
	append(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':  ms_append_str(b, `\"`)
		case '\\': ms_append_str(b, `\\`)
		case '\n': ms_append_str(b, `\n`)
		case '\r': ms_append_str(b, `\r`)
		case '\t': ms_append_str(b, `\t`)
		case:      append(b, ch)
		}
	}
	append(b, '"')
}

@(private="file")
ms_clone_str :: proc(s: string, allocator := context.allocator) -> string {
	b := make([]u8, len(s), allocator)
	copy(b, transmute([]u8)s)
	return string(b)
}

@(private="file")
ms_concat_str :: proc(a: string, b: string, allocator := context.allocator) -> string {
	buf := make([]u8, len(a) + len(b), allocator)
	copy(buf[:len(a)], transmute([]u8)a)
	copy(buf[len(a):], transmute([]u8)b)
	return string(buf)
}

// Partition cold live defined functions into C disjoint chunks (0 ..< C) via either:
//   - Explicit feature traces (`cluster_traces` -> named chunks + optional `chunk_shared` + `chunk_rest`)
//   - Automatic balanced call-graph community clustering (`clusters = K`)
@(private="file")
partition_cold_chunks :: proc(
	m: ^Module,
	rc_full: ^Reachability,
	is_hot: []bool,
	opts: Multi_Split_Options,
	allocator := context.allocator,
) -> (chunk_of_def: []int, chunk_names: [dynamic]string) {
	n_defs := len(m.codes)
	chunk_of_def = make([]int, n_defs, allocator)
	for i in 0 ..< n_defs { chunk_of_def[i] = -1 }
	chunk_names = make([dynamic]string, allocator)

	// Collect all statically reachable cold defined function indices.
	cold_defs := make([dynamic]int)
	defer delete(cold_defs)
	for di in 0 ..< n_defs {
		fidx := m.n_func_imports + u32(di)
		if rc_full.live_func[fidx] && !is_hot[fidx] {
			append(&cold_defs, di)
		}
	}
	if len(cold_defs) == 0 {
		return chunk_of_def, chunk_names
	}

	if len(opts.cluster_traces) > 0 {
		T := len(opts.cluster_traces)
		shared_bucket := T
		rest_bucket := T + 1
		raw_bucket := make([]int, n_defs)
		defer delete(raw_bucket)
		for i in 0 ..< n_defs { raw_bucket[i] = -1 }

		bucket_counts := make([]int, T + 2)
		defer delete(bucket_counts)

		for di in cold_defs {
			hits := 0
			last_t := -1
			for ct, ti in opts.cluster_traces {
				if di < len(ct.hot_defs) && ct.hot_defs[di] {
					hits += 1
					last_t = ti
				}
			}
			b := rest_bucket
			if hits == 1 {
				b = last_t
			} else if hits >= 2 {
				b = shared_bucket
			}
			raw_bucket[di] = b
			bucket_counts[b] += 1
		}

		// Compact non-empty buckets into contiguous chunk IDs 0 ..< C.
		remap := make([]int, T + 2)
		defer delete(remap)
		for b in 0 ..< T + 2 {
			if bucket_counts[b] > 0 {
				remap[b] = len(chunk_names)
				if b < T {
					append(&chunk_names, ms_clone_str(opts.cluster_traces[b].name, allocator))
				} else if b == shared_bucket {
					append(&chunk_names, ms_clone_str("chunk_shared", allocator))
				} else {
					append(&chunk_names, ms_clone_str("chunk_rest", allocator))
				}
			} else {
				remap[b] = -1
			}
		}
		for di in cold_defs {
			chunk_of_def[di] = remap[raw_bucket[di]]
		}
		return chunk_of_def, chunk_names
	}

	// Automatic call-graph community clustering into K balanced chunks!
	K := opts.clusters
	if K < 2 { K = 2 }
	if K > len(cold_defs) { K = len(cold_defs) }

	// Map def_idx -> dense cold index [0 ..< N_cold)
	cold_id_of := make([]int, n_defs)
	defer delete(cold_id_of)
	for i in 0 ..< n_defs { cold_id_of[i] = -1 }
	for di, ci in cold_defs { cold_id_of[di] = ci }

	N := len(cold_defs)
	adj := make([][dynamic]int, N)
	defer {
		for &a in adj { delete(a) }
		delete(adj)
	}
	total_cold_bytes := 0
	for di, u in cold_defs {
		total_cold_bytes += len(m.codes[di])
		refs := &rc_full.body_refs[di]
		for c in refs.calls {
			if c >= m.n_func_imports {
				v := cold_id_of[int(c - m.n_func_imports)]
				if v >= 0 && v != u {
					append(&adj[u], v)
					append(&adj[v], u)
				}
			}
		}
		for rf in refs.ref_funcs {
			if rf >= m.n_func_imports {
				v := cold_id_of[int(rf - m.n_func_imports)]
				if v >= 0 && v != u {
					append(&adj[u], v)
					append(&adj[v], u)
				}
			}
		}
	}

	// Initial assignment: spread cold functions evenly across K chunks in code order,
	// preserving module locality as a strong initial seed.
	assign := make([]int, N)
	defer delete(assign)
	c_bytes := make([]int, K)
	defer delete(c_bytes)
	target_bytes := max(f64(total_cold_bytes) / f64(K), 1.0)

	{
		cur_c := 0
		for u in 0 ..< N {
			if cur_c < K - 1 && f64(c_bytes[cur_c]) >= target_bytes {
				cur_c += 1
			}
			assign[u] = cur_c
			c_bytes[cur_c] += len(m.codes[cold_defs[u]])
		}
	}

	// Balanced greedy affinity refinement (12 rounds minimizing cross-chunk call edges).
	edge_scores := make([]int, K)
	defer delete(edge_scores)
	for _ in 0 ..< 12 {
		moved := 0
		for u in 0 ..< N {
			if len(adj[u]) == 0 { continue }
			for c in 0 ..< K { edge_scores[c] = 0 }
			for v in adj[u] {
				edge_scores[assign[v]] += 1
			}
			cur := assign[u]
			u_sz := len(m.codes[cold_defs[u]])
			best_c := cur
			best_val := -1.0
			for c in 0 ..< K {
				if edge_scores[c] == 0 && c != cur { continue }
				proj := c_bytes[c] + (0 if c == cur else u_sz)
				penalty := 1.0 + 0.5 * (f64(proj) / target_bytes)
				val := f64(edge_scores[c]) / penalty
				if val > best_val + 1e-9 {
					best_val = val
					best_c = c
				}
			}
			if best_c != cur {
				c_bytes[cur] -= u_sz
				c_bytes[best_c] += u_sz
				assign[u] = best_c
				moved += 1
			}
		}
		if moved == 0 { break }
	}

	// Compact non-empty clusters into contiguous IDs.
	counts := make([]int, K)
	defer delete(counts)
	for u in 0 ..< N { counts[assign[u]] += 1 }
	remap := make([]int, K)
	defer delete(remap)
	for c in 0 ..< K {
		if counts[c] > 0 {
			id := len(chunk_names)
			remap[c] = id
			append(&chunk_names, make_prefixed_idx("chunk_", id, allocator))
		} else {
			remap[c] = -1
		}
	}
	for di, u in cold_defs {
		chunk_of_def[di] = remap[assign[u]]
	}
	return chunk_of_def, chunk_names
}

split_module_multi :: proc(
	m_in: ^Module,
	opts_in: Multi_Split_Options,
	allocator := context.allocator,
) -> (Multi_Split_Output, Error) {
	context.allocator = allocator
	out := Multi_Split_Output{
		orig_bytes = m_in.total_bytes,
	}

	m, opts := m_in, opts_in

	// Merge `--keep-funcs` / `--keep-pattern` / `--keep-runtime` into hot_defs BEFORE outlining,
	// and record `pinned_defs` so pinned runtime/goroutine functions stay intact in primary.
	merged_hot_defs: []bool
	defer delete(merged_hot_defs)
	pinned_defs: []bool
	defer delete(pinned_defs)
	if len(opts.shake.keep_funcs) > 0 {
		n_hot := max(len(opts.shake.profile_hot_defs), len(m_in.codes))
		merged_hot_defs = make([]bool, n_hot)
		if len(opts.shake.profile_hot_defs) > 0 {
			copy(merged_hot_defs, opts.shake.profile_hot_defs)
		}
		pinned_defs = make([]bool, n_hot)
		for kf in opts.shake.keep_funcs {
			if int(kf) < n_hot {
				merged_hot_defs[kf] = true
				pinned_defs[kf] = true
			}
		}
		opts.shake.profile_hot_defs = merged_hot_defs
	}

	ol: Outline_Output
	defer outline_output_destroy(&ol)
	if opts.shake.prune_cold_blocks && len(opts.shake.profile_hot_blocks) > 0 {
		min_bf := opts.shake.profile_min_blk_func if opts.shake.profile_min_blk_func > 0 else DEFAULT_MIN_BLOCK_FUNC
		min_ba := opts.shake.profile_min_blk_arm if opts.shake.profile_min_blk_arm > 0 else DEFAULT_MIN_BLOCK_ARM
		if o, ok := outline_cold_regions(m_in, opts.shake.profile_hot_defs, opts.shake.profile_hot_blocks, min_bf, min_ba, pinned_defs); ok {
			ol = o
			m = &ol.mod
			opts.shake.profile_hot_defs = ol.hot_defs
		}
	}

	// Step 1: Full static reachability.
	static_opts := opts.shake
	static_opts.has_profile = false
	static_opts.profile_hot_defs = nil
	static_opts.cold_policy = .Trap

	rc_full, ferr := analyze_reachability(m, static_opts)
	if ferr != .None { return out, ferr }
	defer reachability_destroy(&rc_full)

	n_funcs := int(total_func_count(m))
	n_defs := len(m.codes)

	// Step 2: Identify hot defined functions.
	is_hot := make([]bool, n_funcs)
	defer delete(is_hot)
	for di in 0 ..< n_defs {
		fidx := m.n_func_imports + u32(di)
		if !rc_full.live_func[fidx] { continue }
		hot := di < len(opts.shake.profile_hot_defs) && opts.shake.profile_hot_defs[di]
		if m.has_start && m.start_func == fidx { hot = true }
		if hot {
			is_hot[fidx] = true
			out.hot_funcs += 1
		}
	}

	// Step 3: Partition cold live defined functions into C chunks.
	chunk_of_def, chunk_names := partition_cold_chunks(m, &rc_full, is_hot, opts, allocator)
	defer delete(chunk_of_def)
	defer {
		for s in chunk_names { delete(s) }
		delete(chunk_names)
	}
	C := len(chunk_names)

	// Fast path: zero cold functions -> just emit shaken primary + empty manifest.
	if C == 0 {
		p_bytes, _, serr := shake_module(m, static_opts, allocator)
		if serr != .None { return out, serr }
		out.primary_bytes = p_bytes
		out.dead_funcs = n_defs - out.hot_funcs
		mb := make([dynamic]u8, 0, 256, allocator)
		pname := opts.primary_name if len(opts.primary_name) > 0 else "primary.wasm"
		ms_append_str(&mb, `{"version":1,"primary":`)
		ms_append_json_str(&mb, pname)
		ms_append_str(&mb, `,"origBytes":`); ms_append_int(&mb, m.total_bytes)
		ms_append_str(&mb, `,"primaryBytes":`); ms_append_int(&mb, len(p_bytes))
		ms_append_str(&mb, `,"hotExports":[],"chunks":[],"funcToChunk":{}}`)
		out.manifest_json = mb[:]
		return out, .None
	}

	chunk_of_func :: proc(m: ^Module, chunk_of_def: []int, fidx: u32) -> int {
		if fidx < m.n_func_imports { return -1 }
		di := int(fidx - m.n_func_imports)
		if di < 0 || di >= len(chunk_of_def) { return -1 }
		return chunk_of_def[di]
	}

	// Step 4: Identify ALL trampoline cold functions (referenced from primary OR from another chunk!),
	// plus primary/chunk import & bridge dependencies and cross-chunk call weights.
	is_trampoline := make([]bool, n_funcs)
	defer delete(is_trampoline)
	imp_needed_by_prim := make([]bool, int(m.n_func_imports))
	defer delete(imp_needed_by_prim)
	prim_live_data := make([]bool, len(m.datas))
	defer delete(prim_live_data)

	mark_prim_ref_m :: proc(m: ^Module, rc_full: ^Reachability, is_hot: []bool, is_tramp: []bool, imp_needed: []bool, fidx: u32) {
		if int(fidx) >= len(is_hot) { return }
		if fidx < m.n_func_imports { imp_needed[fidx] = true; return }
		if !rc_full.live_func[fidx] || is_hot[fidx] { return }
		is_tramp[fidx] = true
	}

	for ex, i in m.exports {
		if !rc_full.kept_export[i] { continue }
		if ex.kind == .Func {
			mark_prim_ref_m(m, &rc_full, is_hot, is_trampoline, imp_needed_by_prim, ex.index)
		}
	}
	if m.has_start {
		mark_prim_ref_m(m, &rc_full, is_hot, is_trampoline, imp_needed_by_prim, m.start_func)
	}
	for g in m.globals {
		r := reader_init(g.init_expr)
		gr: Expr_Refs
		defer expr_refs_destroy(&gr)
		if walk_expr(&r, &gr, nil, nil) == .None {
			for rf in gr.ref_funcs {
				mark_prim_ref_m(m, &rc_full, is_hot, is_trampoline, imp_needed_by_prim, rf)
			}
		}
	}
	for di in 0 ..< n_defs {
		fidx := m.n_func_imports + u32(di)
		if !is_hot[fidx] { continue }
		refs := &rc_full.body_refs[di]
		for c in refs.calls { mark_prim_ref_m(m, &rc_full, is_hot, is_trampoline, imp_needed_by_prim, c) }
		for rf in refs.ref_funcs { mark_prim_ref_m(m, &rc_full, is_hot, is_trampoline, imp_needed_by_prim, rf) }
		for d in refs.data_refs {
			if int(d) < len(prim_live_data) { prim_live_data[d] = true }
		}
	}
	for seg, di in m.datas {
		if seg.flags == 0 || seg.flags == 2 { prim_live_data[di] = true }
	}
	for seg, ei in m.elems {
		is_active := (seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6)
		if !is_active && !rc_full.live_elem[ei] { continue }
		if seg.flags <= 3 {
			for fi in seg.func_indices {
				mark_prim_ref_m(m, &rc_full, is_hot, is_trampoline, imp_needed_by_prim, fi)
			}
		} else {
			for ex in seg.exprs {
				r := reader_init(ex)
				er: Expr_Refs
				defer expr_refs_destroy(&er)
				if walk_expr(&r, &er, nil, nil) == .None {
					for rf in er.ref_funcs {
						mark_prim_ref_m(m, &rc_full, is_hot, is_trampoline, imp_needed_by_prim, rf)
					}
				}
			}
		}
	}

	// Scan every cold chunk's bodies for cross-chunk calls/refs, hot calls/refs, host imports, data/elem refs.
	chunk_imp_needed    := make([][]bool, C)
	chunk_hot_needed    := make([][]bool, C)
	chunk_tramp_needed  := make([][]bool, C)
	chunk_ref_func_used := make([][]bool, C)
	chunk_live_data     := make([][]bool, C)
	chunk_live_elem     := make([][]bool, C)
	chunk_any_data_ref  := make([]bool, C)
	cross_edges         := make([][]int, C)
	defer {
		for c in 0 ..< C {
			delete(chunk_imp_needed[c])
			delete(chunk_hot_needed[c])
			delete(chunk_tramp_needed[c])
			delete(chunk_ref_func_used[c])
			delete(chunk_live_data[c])
			delete(chunk_live_elem[c])
			delete(cross_edges[c])
		}
		delete(chunk_imp_needed)
		delete(chunk_hot_needed)
		delete(chunk_tramp_needed)
		delete(chunk_ref_func_used)
		delete(chunk_live_data)
		delete(chunk_live_elem)
		delete(chunk_any_data_ref)
		delete(cross_edges)
	}
	for c in 0 ..< C {
		chunk_imp_needed[c]    = make([]bool, int(m.n_func_imports))
		chunk_hot_needed[c]    = make([]bool, n_funcs)
		chunk_tramp_needed[c]  = make([]bool, n_funcs)
		chunk_ref_func_used[c] = make([]bool, n_funcs)
		chunk_live_data[c]     = make([]bool, len(m.datas))
		chunk_live_elem[c]     = make([]bool, len(m.elems))
		cross_edges[c]         = make([]int, C)
	}

	any_chunk_needs_hot   := make([]bool, n_funcs)
	any_chunk_needs_tramp := make([]bool, n_funcs)
	defer delete(any_chunk_needs_hot)
	defer delete(any_chunk_needs_tramp)

	record_chunk_fref :: proc(
		m: ^Module,
		c: int,
		target: u32,
		is_hot: []bool,
		chunk_of_def: []int,
		is_trampoline: []bool,
		chunk_imp_needed: [][]bool,
		chunk_hot_needed: [][]bool,
		chunk_tramp_needed: [][]bool,
		any_chunk_needs_hot: []bool,
		any_chunk_needs_tramp: []bool,
		cross_edges: [][]int,
	) {
		if int(target) >= len(is_hot) { return }
		if target < m.n_func_imports {
			chunk_imp_needed[c][target] = true
		} else if is_hot[target] {
			chunk_hot_needed[c][target] = true
			any_chunk_needs_hot[target] = true
		} else {
			tc := chunk_of_func(m, chunk_of_def, target)
			if tc >= 0 && tc != c {
				is_trampoline[target] = true
				chunk_tramp_needed[c][target] = true
				any_chunk_needs_tramp[target] = true
				cross_edges[c][tc] += 1
			}
		}
	}

	total_cold_kept := 0
	for di in 0 ..< n_defs {
		c := chunk_of_def[di]
		if c < 0 { continue }
		total_cold_kept += 1
		refs := &rc_full.body_refs[di]
		for callee in refs.calls {
			record_chunk_fref(m, c, callee, is_hot, chunk_of_def, is_trampoline,
				chunk_imp_needed, chunk_hot_needed, chunk_tramp_needed,
				any_chunk_needs_hot, any_chunk_needs_tramp, cross_edges)
		}
		for rf in refs.ref_funcs {
			if int(rf) < n_funcs { chunk_ref_func_used[c][rf] = true }
			record_chunk_fref(m, c, rf, is_hot, chunk_of_def, is_trampoline,
				chunk_imp_needed, chunk_hot_needed, chunk_tramp_needed,
				any_chunk_needs_hot, any_chunk_needs_tramp, cross_edges)
		}
		for d in refs.data_refs {
			if int(d) < len(m.datas) { chunk_live_data[c][d] = true }
			chunk_any_data_ref[c] = true
		}
		for e in refs.elem_refs {
			if int(e) < len(m.elems) && !chunk_live_elem[c][e] {
				chunk_live_elem[c][e] = true
				seg := m.elems[e]
				if seg.flags <= 3 {
					for fi in seg.func_indices {
						record_chunk_fref(m, c, fi, is_hot, chunk_of_def, is_trampoline,
							chunk_imp_needed, chunk_hot_needed, chunk_tramp_needed,
							any_chunk_needs_hot, any_chunk_needs_tramp, cross_edges)
					}
				} else {
					for ex in seg.exprs {
						r := reader_init(ex)
						er: Expr_Refs
						defer expr_refs_destroy(&er)
						if walk_expr(&r, &er, nil, nil) == .None {
							for rf in er.ref_funcs {
								record_chunk_fref(m, c, rf, is_hot, chunk_of_def, is_trampoline,
									chunk_imp_needed, chunk_hot_needed, chunk_tramp_needed,
									any_chunk_needs_hot, any_chunk_needs_tramp, cross_edges)
							}
						}
					}
				}
			}
		}
	}
	out.dead_funcs = n_defs - out.hot_funcs - total_cold_kept

	// Step 5: Group trampoline cold functions contiguously by chunk ID `0 ..< C`!
	tramp_list := make([dynamic]u32)
	defer delete(tramp_list)
	slot_base := make([]int, C)
	slot_count := make([]int, C)
	defer delete(slot_base)
	defer delete(slot_count)

	for c in 0 ..< C {
		slot_base[c] = len(tramp_list)
		for di in 0 ..< n_defs {
			fidx := m.n_func_imports + u32(di)
			if chunk_of_def[di] == c && is_trampoline[fidx] {
				append(&tramp_list, fidx)
			}
		}
		slot_count[c] = len(tramp_list) - slot_base[c]
	}
	R := u32(len(tramp_list))
	out.trampolines = int(R)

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

	// Optional Pass A (`--gc-data-profile`) for multi-chunk split:
	// Partition active `.data` bytes by trace ownership:
	//   - touched in hot trace -> stays in primary.wasm
	//   - touched in exactly 1 feature trace -> moves to that chunk's active data segment
	//   - touched in >= 2 feature traces -> moves to chunk_shared (or stays in primary if no shared chunk)
	//   - touched in 0 feature traces -> moves to chunk_rest (or stays in primary if no rest chunk)
	do_multi_data_gc := opts.shake.gc_data_profile && len(opts.shake.profile_hot_data) > 0 && opts.shake.profile_data_block > 0
	chunk_cold_datas := make([][dynamic]Data_Segment, C)
	defer {
		for &cd in chunk_cold_datas { delete(cd) }
		delete(chunk_cold_datas)
	}
	shared_cid := -1
	rest_cid := -1
	for c in 0 ..< C {
		if chunk_names[c] == "chunk_shared" { shared_cid = c }
		else if chunk_names[c] == "chunk_rest" { rest_cid = c }
	}
	// Map each Cluster_Trace_Input index `ti` to its compacted chunk ID (or -1 if empty).
	trace_to_cid := make([]int, len(opts.cluster_traces))
	defer delete(trace_to_cid)
	for ct, ti in opts.cluster_traces {
		trace_to_cid[ti] = -1
		for c in 0 ..< C {
			if chunk_names[c] == ct.name {
				trace_to_cid[ti] = c
				break
			}
		}
	}

	def_mem_descs, mderr := parse_defined_memory_descs(m, &alloc_bufs)
	if mderr != .None { return out, mderr }
	defer delete(def_mem_descs)

	n_total_mems := int(m.n_memory_imports) + len(def_mem_descs)
	n_total_tables := int(m.n_table_imports) + len(m.tables)
	n_total_globals := int(m.n_global_imports) + len(m.globals)
	n_total_tags := int(m.n_tag_imports) + len(m.tags)

	T_cold := u32(n_total_tables)
	G_loaded_base := u32(n_total_globals)

	void_void_raw := []u8{0x60, 0x00, 0x00}
	i32_void_raw  := []u8{0x60, 0x01, 0x7F, 0x00}

	// =========================================================================
	// Step 6: Build primary.wasm
	// =========================================================================
	{
		need_dead_trap := false
		for seg, ei in m.elems {
			is_active := (seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6)
			if !is_active && !rc_full.live_elem[ei] { continue }
			if seg.flags <= 3 {
				for fi in seg.func_indices {
					if int(fi) < n_funcs && !is_hot[fi] && !is_trampoline[fi] && !(fi < m.n_func_imports && imp_needed_by_prim[fi]) {
						need_dead_trap = true
						break
					}
				}
			}
			if need_dead_trap { break }
		}

		prim_func_map := make([]u32, n_funcs)
		defer delete(prim_func_map)
		prim_imports := make([dynamic]Import)
		defer delete(prim_imports)

		prim_fidx: u32 = 0
		old_imp_f: u32 = 0
		for imp in m.imports {
			if imp.kind == .Func {
				if opts.shake.keep_imports || imp_needed_by_prim[old_imp_f] {
					prim_func_map[old_imp_f] = prim_fidx
					append(&prim_imports, imp)
					prim_fidx += 1
				}
				old_imp_f += 1
			} else {
				append(&prim_imports, imp)
			}
		}

		// Primary compacted type table.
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
			} else if is_trampoline[fidx] {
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

		find_or_add_raw_type :: proc(types: ^[dynamic]Func_Type, raw: []u8) -> u32 {
			for t, idx in types^ {
				if bytes.equal(t.raw, raw) { return u32(idx) }
			}
			ti := u32(len(types^))
			append(types, Func_Type{raw = raw})
			return ti
		}
		prim_vv_type := find_or_add_raw_type(&prim_types, void_void_raw)
		prim_iv_type := find_or_add_raw_type(&prim_types, i32_void_raw)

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
			type_idx    = prim_iv_type, // (chunkId: i32) -> ()
		})
		prim_fidx += 1
		prim_n_func_imports := prim_fidx

		// Defined function layout in primary:
		//   1) Hot defined funcs
		//   2) C ensure helpers `$__ws_ensure_<c>() -> ()`
		//   3) R trampoline funcs (matching `tramp_list` order!)
		//   4) Optional dead_trap_stub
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
		ensure_base_fidx := prim_fidx
		prim_fidx += u32(C)

		for orig_fidx in tramp_list {
			prim_func_map[orig_fidx] = prim_fidx
			prim_fidx += 1
		}
		dead_trap_fidx: u32 = 0
		if need_dead_trap {
			dead_trap_fidx = prim_fidx
			prim_fidx += 1
		}

		// Data & elem maps for primary.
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

		// Primary tables: original + cold_tbl (size max(R, 1)).
		prim_tables := make([dynamic]Table_Def, 0, len(m.tables) + 1)
		defer delete(prim_tables)
		for tbl in m.tables { append(&prim_tables, tbl) }
		cold_tbl_sz := max(R, u32(1))
		cold_tbl_raw := make_funcref_table_raw(cold_tbl_sz)
		append(&alloc_bufs, cold_tbl_raw)
		append(&prim_tables, Table_Def{
			reftype = []u8{0x70},
			flags   = 0x01,
			min     = u64(cold_tbl_sz),
			max     = u64(cold_tbl_sz),
			has_max = true,
			raw     = cold_tbl_raw,
		})

		prim_tags := make([dynamic]Tag_Def, 0, len(m.tags))
		defer delete(prim_tags)
		for tg in m.tags {
			append(&prim_tags, Tag_Def{attribute = tg.attribute, type_idx = prim_type_map[tg.type_idx]})
		}

		// Primary globals: original + C per-chunk loaded flags (`G_loaded_base + c`).
		prim_globals := make([dynamic]Global_Def, 0, len(m.globals) + C)
		defer delete(prim_globals)
		for g in m.globals {
			ni, gerr := rewrite_const_expr(g.init_expr, &prim_remap)
			if gerr != .None { return out, gerr }
			append(&alloc_bufs, ni)
			append(&prim_globals, Global_Def{valtype = g.valtype, mutable = g.mutable, init_expr = ni})
		}
		for _ in 0 ..< C {
			append(&prim_globals, Global_Def{
				valtype   = []u8{0x7F},
				mutable   = 1,
				init_expr = []u8{0x41, 0x00, 0x0B},
			})
		}

		// Primary data segments (with optional --gc-data-profile + --trim-data-zeros).
		prim_datas := make([dynamic]Data_Segment, 0, len(prim_kept_datas))
		defer delete(prim_datas)
		do_trim_m := opts.shake.trim_data_zeros || do_multi_data_gc
		for di in prim_kept_datas {
			d := m.datas[di]
			if do_multi_data_gc && (d.flags == 0 || (d.flags == 2 && d.mem_idx == 0)) {
				base_off, ok := eval_const_i32_expr(d.offset_expr)
				if ok && base_off >= 0 && u64(base_off) + u64(len(d.bytes)) <= 0x7fffffff {
					n_b := len(d.bytes)
					prim_buf := make([]u8, n_b)
					append(&alloc_bufs, prim_buf)
					// Per-chunk cold byte slices (allocated lazily only when non-zero bytes route there).
					c_bufs := make([][]u8, C)
					defer delete(c_bufs)

					dmin := opts.shake.profile_data_min
					dbsz := opts.shake.profile_data_block
					hot_blocks := opts.shake.profile_hot_data

					for bi in 0 ..< n_b {
						bval := d.bytes[bi]
						if bval == 0 { continue }
						addr := u32(base_off) + u32(bi)
						is_hot_byte := true
						blk_idx := -1
						if addr >= dmin {
							blk_idx = int((addr - dmin) / dbsz)
							if blk_idx < len(hot_blocks) {
								is_hot_byte = hot_blocks[blk_idx]
							}
						}
						if is_hot_byte {
							prim_buf[bi] = bval
							continue
						}
						// Cold byte: route to the owning chunk!
						dest_c := -1
						if len(opts.cluster_traces) > 0 && blk_idx >= 0 {
							hits := 0
							last_c := -1
							for ct, ti in opts.cluster_traces {
								if blk_idx < len(ct.data_hot_blocks) && ct.data_hot_blocks[blk_idx] {
									hits += 1
									last_c = trace_to_cid[ti]
								}
							}
							if hits == 1 && last_c >= 0 {
								dest_c = last_c
							} else if hits >= 2 {
								dest_c = shared_cid
							} else {
								dest_c = rest_cid
							}
						} else if rest_cid >= 0 {
							dest_c = rest_cid
						}
						if dest_c >= 0 && dest_c < C {
							if len(c_bufs[dest_c]) == 0 {
								cb := make([]u8, n_b)
								append(&alloc_bufs, cb)
								c_bufs[dest_c] = cb
							}
							c_bufs[dest_c][bi] = bval
						} else {
							// Fallback: keep in primary so nothing is ever lost!
							prim_buf[bi] = bval
						}
					}

					prim_data_map[di] = u32(len(prim_datas))
					append_active_nonzero_chunks(&prim_datas, &alloc_bufs, d.flags, d.mem_idx, base_off, prim_buf)
					for c in 0 ..< C {
						if len(c_bufs[c]) > 0 {
							append_active_nonzero_chunks(&chunk_cold_datas[c], &alloc_bufs, 0, 0, base_off, c_bufs[c])
						}
					}
					continue
				}
			}
			if do_trim_m && (d.flags == 0 || d.flags == 2) {
				base_off, ok := eval_const_i32_expr(d.offset_expr)
				if ok && base_off >= 0 && u64(base_off) + u64(len(d.bytes)) <= 0x7fffffff {
					prim_data_map[di] = u32(len(prim_datas))
					append_active_nonzero_chunks(&prim_datas, &alloc_bufs, d.flags, d.mem_idx, base_off, d.bytes)
					continue
				}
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

		// Primary code bodies.
		n_prim_defs := len(hot_def_list) + C + len(tramp_list) + (1 if need_dead_trap else 0)
		prim_func_types := make([dynamic]u32, 0, n_prim_defs)
		defer delete(prim_func_types)
		prim_codes := make([dynamic][]u8, 0, n_prim_defs)
		defer delete(prim_codes)

		for di in hot_def_list {
			append(&prim_func_types, prim_type_map[m.func_types[di]])
			rw, rerr := rewrite_code_body(m.codes[di], &prim_remap)
			if rerr != .None { return out, rerr }
			append(&alloc_bufs, rw)
			append(&prim_codes, rw)
		}
		// C ensure helpers: if (G_loaded_c == 0) __ws_split.load(c)
		for c in 0 ..< C {
			append(&prim_func_types, prim_vv_type)
			b := make([dynamic]u8, 0, 20)
			write_byte(&b, 0x00) // 0 locals
			write_byte(&b, 0x23) // global.get G_loaded_c
			write_uleb32(&b, G_loaded_base + u32(c))
			write_byte(&b, 0x45) // i32.eqz
			write_byte(&b, 0x04) // if void
			write_byte(&b, 0x40)
			write_byte(&b, 0x41) // i32.const c
			write_sleb32(&b, i32(c))
			write_byte(&b, 0x10) // call __ws_split.load
			write_uleb32(&b, ws_load_fidx)
			write_byte(&b, 0x0B) // end if
			write_byte(&b, 0x0B) // end func
			append(&alloc_bufs, b[:])
			append(&prim_codes, b[:])
		}
		// R trampoline stubs.
		for orig_fidx, slot_k in tramp_list {
			di := int(orig_fidx - m.n_func_imports)
			c := chunk_of_def[di]
			orig_ti := m.func_types[di]
			new_ti := prim_type_map[orig_ti]
			n_params, perr := func_type_param_count(m.types[orig_ti])
			if perr != .None { return out, perr }
			append(&prim_func_types, new_ti)
			b := make([dynamic]u8, 0, 16 + int(n_params) * 2)
			write_byte(&b, 0x00) // 0 locals
			write_byte(&b, 0x10) // call $__ws_ensure_<c>
			write_uleb32(&b, ensure_base_fidx + u32(c))
			for p in 0 ..< n_params {
				write_byte(&b, 0x20)
				write_uleb32(&b, p)
			}
			write_byte(&b, 0x41)
			write_sleb32(&b, i32(slot_k))
			write_byte(&b, 0x11)
			write_uleb32(&b, new_ti)
			write_uleb32(&b, T_cold)
			write_byte(&b, 0x0B)
			append(&alloc_bufs, b[:])
			append(&prim_codes, b[:])
		}
		if need_dead_trap {
			append(&prim_func_types, prim_vv_type)
			stub := make([]u8, 3)
			stub[0] = 0x00; stub[1] = 0x00; stub[2] = 0x0B
			append(&alloc_bufs, stub)
			append(&prim_codes, stub)
		}

		// Primary exports: retained original exports + __ws_* bridges.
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
		for c in 0 ..< C {
			nm := make_prefixed_idx("__ws_loaded_", c)
			append(&alloc_strs, nm)
			append(&prim_exports, Export{name = nm, kind = .Global, index = G_loaded_base + u32(c)})
		}
		for tgi in 0 ..< n_total_tags {
			nm := make_prefixed_idx("__ws_tag_", tgi)
			append(&alloc_strs, nm)
			append(&prim_exports, Export{name = nm, kind = .Tag, index = u32(tgi)})
		}
		for di in 0 ..< n_defs {
			fidx := m.n_func_imports + u32(di)
			if any_chunk_needs_hot[fidx] {
				nm := make_prefixed_idx("__ws_h_", int(fidx))
				append(&alloc_strs, nm)
				append(&prim_exports, Export{name = nm, kind = .Func, index = prim_func_map[fidx]})
			}
			if any_chunk_needs_tramp[fidx] {
				nm := make_prefixed_idx("__ws_t_", int(fidx))
				append(&alloc_strs, nm)
				append(&prim_exports, Export{name = nm, kind = .Func, index = prim_func_map[fidx]})
			}
		}

		// Primary elem segments (exact slot preservation).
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
					if int(fi) < n_funcs && (is_hot[fi] || is_trampoline[fi] || (fi < m.n_func_imports && (opts.shake.keep_imports || imp_needed_by_prim[fi]))) {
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
							if int(fi) < n_funcs && !is_hot[fi] && !is_trampoline[fi] && !(fi < m.n_func_imports && imp_needed_by_prim[fi]) {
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

		prim_customs := collect_primary_customs(m, opts.shake.strip_custom)
		defer delete(prim_customs)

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
		prim_mod.has_data_count = m.has_data_count
		prim_mod.data_count = u32(len(prim_datas))
		prim_mod.codes = prim_codes
		prim_mod.datas = prim_datas
		prim_mod.customs = prim_customs
		prim_mod.total_bytes = m.total_bytes / 2 + 4096

		out.primary_bytes = encode_module(&prim_mod, allocator)
	}

	// =========================================================================
	// Step 7: Build each chunk_c.wasm (c = 0 ..< C)
	// =========================================================================
	out.chunks = make([dynamic]Multi_Chunk_Output, 0, C, allocator)
	cold_tbl_sz := max(R, u32(1))

	for c in 0 ..< C {
		c_live_canon := make([]bool, rc_full.n_canon_types)
		defer delete(c_live_canon)

		old_imp_f: u32 = 0
		for imp in m.imports {
			if imp.kind == .Func {
				if chunk_imp_needed[c][old_imp_f] {
					c_live_canon[rc_full.canon_type[imp.type_idx]] = true
				}
				old_imp_f += 1
			} else if imp.kind == .Tag {
				c_live_canon[rc_full.canon_type[imp.type_idx]] = true
			}
		}
		for tg in m.tags {
			c_live_canon[rc_full.canon_type[tg.type_idx]] = true
		}
		for di in 0 ..< n_defs {
			fidx := m.n_func_imports + u32(di)
			if chunk_hot_needed[c][fidx] || chunk_tramp_needed[c][fidx] {
				c_live_canon[rc_full.canon_type[m.func_types[di]]] = true
			}
			if chunk_of_def[di] == c {
				c_live_canon[rc_full.canon_type[m.func_types[di]]] = true
				for tr in rc_full.body_refs[di].type_refs {
					if int(tr) < len(rc_full.canon_type) {
						c_live_canon[rc_full.canon_type[tr]] = true
					}
				}
			}
		}

		c_types := make([dynamic]Func_Type)
		defer delete(c_types)
		c_type_map := make([]u32, len(m.types))
		defer delete(c_type_map)
		canon_rep := make([]int, rc_full.n_canon_types)
		defer delete(canon_rep)
		for i in 0 ..< rc_full.n_canon_types { canon_rep[i] = -1 }
		for i in 0 ..< len(m.types) {
			cn := rc_full.canon_type[i]
			if canon_rep[cn] == -1 { canon_rep[cn] = i }
		}
		canon_to_c := make([]u32, rc_full.n_canon_types)
		defer delete(canon_to_c)
		for cn in 0 ..< rc_full.n_canon_types {
			if c_live_canon[cn] && canon_rep[cn] >= 0 {
				canon_to_c[cn] = u32(len(c_types))
				append(&c_types, m.types[canon_rep[cn]])
			}
		}
		for i in 0 ..< len(m.types) {
			cn := rc_full.canon_type[i]
			if c_live_canon[cn] { c_type_map[i] = canon_to_c[cn] }
		}

		c_vv_type: u32 = 0
		found_vv := false
		for t, idx in c_types {
			if bytes.equal(t.raw, void_void_raw) { c_vv_type = u32(idx); found_vv = true; break }
		}
		if !found_vv {
			c_vv_type = u32(len(c_types))
			append(&c_types, Func_Type{raw = void_void_raw})
		}

		// Chunk imports:
		//  1) Host func imports used by chunk c
		//  2) Hot funcs from primary (`__ws_prim.__ws_h_<fidx>`)
		//  3) Cross-chunk trampolines from primary (`__ws_prim.__ws_t_<fidx>`)
		//  4) All memories, tables + __ws_cold_tbl, tags, all globals + __ws_loaded_<c>
		c_imports := make([dynamic]Import)
		defer delete(c_imports)
		c_func_map := make([]u32, n_funcs)
		defer delete(c_func_map)
		c_fidx: u32 = 0

		old_imp_f = 0
		for imp in m.imports {
			if imp.kind == .Func {
				if chunk_imp_needed[c][old_imp_f] {
					c_func_map[old_imp_f] = c_fidx
					nimp := imp
					nimp.type_idx = c_type_map[imp.type_idx]
					append(&c_imports, nimp)
					c_fidx += 1
				}
				old_imp_f += 1
			}
		}
		for di in 0 ..< n_defs {
			fidx := m.n_func_imports + u32(di)
			if chunk_hot_needed[c][fidx] {
				c_func_map[fidx] = c_fidx
				nm := make_prefixed_idx("__ws_h_", int(fidx))
				append(&alloc_strs, nm)
				append(&c_imports, Import{
					module_name = "__ws_prim",
					field_name  = nm,
					kind        = .Func,
					type_idx    = c_type_map[m.func_types[di]],
				})
				c_fidx += 1
			}
		}
		for di in 0 ..< n_defs {
			fidx := m.n_func_imports + u32(di)
			if chunk_tramp_needed[c][fidx] {
				c_func_map[fidx] = c_fidx
				nm := make_prefixed_idx("__ws_t_", int(fidx))
				append(&alloc_strs, nm)
				append(&c_imports, Import{
					module_name = "__ws_prim",
					field_name  = nm,
					kind        = .Func,
					type_idx    = c_type_map[m.func_types[di]],
				})
				c_fidx += 1
			}
		}
		c_n_func_imports := c_fidx

		// Memories
		mem_i := 0
		for imp in m.imports {
			if imp.kind == .Memory {
				nm := make_prefixed_idx("__ws_mem_", mem_i)
				append(&alloc_strs, nm)
				append(&c_imports, Import{module_name = "__ws_prim", field_name = nm, kind = .Memory, raw_desc = imp.raw_desc})
				mem_i += 1
			}
		}
		for desc in def_mem_descs {
			nm := make_prefixed_idx("__ws_mem_", mem_i)
			append(&alloc_strs, nm)
			append(&c_imports, Import{module_name = "__ws_prim", field_name = nm, kind = .Memory, raw_desc = desc})
			mem_i += 1
		}

		// Tables + __ws_cold_tbl
		tbl_i := 0
		for imp in m.imports {
			if imp.kind == .Table {
				nm := make_prefixed_idx("__ws_tbl_", tbl_i)
				append(&alloc_strs, nm)
				append(&c_imports, Import{module_name = "__ws_prim", field_name = nm, kind = .Table, raw_desc = imp.raw_desc})
				tbl_i += 1
			}
		}
		for tbl in m.tables {
			nm := make_prefixed_idx("__ws_tbl_", tbl_i)
			append(&alloc_strs, nm)
			desc := make_table_import_desc(tbl)
			append(&alloc_bufs, desc)
			append(&c_imports, Import{module_name = "__ws_prim", field_name = nm, kind = .Table, raw_desc = desc})
			tbl_i += 1
		}
		cold_tbl_desc := make_funcref_table_raw(cold_tbl_sz)
		append(&alloc_bufs, cold_tbl_desc)
		append(&c_imports, Import{module_name = "__ws_prim", field_name = "__ws_cold_tbl", kind = .Table, raw_desc = cold_tbl_desc})

		// Tags
		tag_i := 0
		for imp in m.imports {
			if imp.kind == .Tag {
				nm := make_prefixed_idx("__ws_tag_", tag_i)
				append(&alloc_strs, nm)
				append(&c_imports, Import{
					module_name = "__ws_prim",
					field_name  = nm,
					kind        = .Tag,
					tag_attr    = imp.tag_attr,
					type_idx    = c_type_map[imp.type_idx],
				})
				tag_i += 1
			}
		}
		for tg in m.tags {
			nm := make_prefixed_idx("__ws_tag_", tag_i)
			append(&alloc_strs, nm)
			append(&c_imports, Import{
				module_name = "__ws_prim",
				field_name  = nm,
				kind        = .Tag,
				tag_attr    = tg.attribute,
				type_idx    = c_type_map[tg.type_idx],
			})
			tag_i += 1
		}

		// Globals + this chunk's `__ws_loaded_<c>` at index `n_total_globals`.
		glob_i := 0
		for imp in m.imports {
			if imp.kind == .Global {
				nm := make_prefixed_idx("__ws_g_", glob_i)
				append(&alloc_strs, nm)
				append(&c_imports, Import{module_name = "__ws_prim", field_name = nm, kind = .Global, raw_desc = imp.raw_desc})
				glob_i += 1
			}
		}
		for g in m.globals {
			nm := make_prefixed_idx("__ws_g_", glob_i)
			append(&alloc_strs, nm)
			gdesc := make([]u8, len(g.valtype) + 1)
			copy(gdesc, g.valtype)
			gdesc[len(g.valtype)] = g.mutable
			append(&alloc_bufs, gdesc)
			append(&c_imports, Import{module_name = "__ws_prim", field_name = nm, kind = .Global, raw_desc = gdesc})
			glob_i += 1
		}
		loaded_nm := make_prefixed_idx("__ws_loaded_", c)
		append(&alloc_strs, loaded_nm)
		append(&c_imports, Import{
			module_name = "__ws_prim",
			field_name  = loaded_nm,
			kind        = .Global,
			raw_desc    = []u8{0x7F, 0x01},
		})
		G_loaded_local := u32(n_total_globals)

		// Defined functions in chunk c + start function `$__ws_chunk_init`.
		c_defs := make([dynamic]int)
		defer delete(c_defs)
		for di in 0 ..< n_defs {
			if chunk_of_def[di] == c {
				fidx := m.n_func_imports + u32(di)
				c_func_map[fidx] = c_fidx
				append(&c_defs, di)
				c_fidx += 1
			}
		}
		c_init_fidx := c_fidx
		c_fidx += 1

		// Passive data & elem maps.
		c_data_map := make([]u32, len(m.datas))
		defer delete(c_data_map)
		c_datas := make([dynamic]Data_Segment)
		defer delete(c_datas)
		for di in 0 ..< len(m.datas) {
			if chunk_live_data[c][di] {
				c_data_map[di] = u32(len(c_datas))
				if m.datas[di].flags == 1 {
					append(&c_datas, m.datas[di])
				} else {
					append(&c_datas, Data_Segment{flags = 1})
				}
			}
		}
		for cd in chunk_cold_datas[c] {
			append(&c_datas, cd)
		}

		c_elem_map := make([]u32, len(m.elems))
		defer delete(c_elem_map)
		c_elems := make([dynamic]Elem_Segment)
		defer {
			for &e in c_elems {
				delete(e.func_indices)
				delete(e.exprs)
			}
			delete(c_elems)
		}

		c_remap := Index_Remap{
			func_map = c_func_map,
			type_map = c_type_map,
			data_map = c_data_map,
			elem_map = c_elem_map,
		}

		for ei in 0 ..< len(m.elems) {
			if !chunk_live_elem[c][ei] { continue }
			seg := m.elems[ei]
			if seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6 { continue }
			c_elem_map[ei] = u32(len(c_elems))
			nseg := Elem_Segment{flags = seg.flags, elem_kind = seg.elem_kind, ref_type = seg.ref_type}
			if seg.flags <= 3 {
				nseg.func_indices = make([dynamic]u32, 0, len(seg.func_indices))
				for fi in seg.func_indices { append(&nseg.func_indices, c_func_map[fi]) }
			} else {
				nseg.exprs = make([dynamic][]u8, 0, len(seg.exprs))
				for ex in seg.exprs {
					rex, re_err := rewrite_const_expr(ex, &c_remap)
					if re_err != .None { return out, re_err }
					append(&alloc_bufs, rex)
					append(&nseg.exprs, rex)
				}
			}
			append(&c_elems, nseg)
		}

		// Active elem populating ONLY this chunk's contiguous slice of `__ws_cold_tbl`!
		if slot_count[c] > 0 {
			tbl_funcs := make([dynamic]u32, 0, slot_count[c])
			for k in 0 ..< slot_count[c] {
				orig_fidx := tramp_list[slot_base[c] + k]
				append(&tbl_funcs, c_func_map[orig_fidx])
			}
			base_off := make_i32_const_expr_split(i32(slot_base[c]))
			append(&alloc_bufs, base_off)
			append(&c_elems, Elem_Segment{
				flags        = 2,
				table_idx    = T_cold,
				offset_expr  = base_off,
				elem_kind    = 0x00,
				func_indices = tbl_funcs,
			})
		}

		// Declarative elem for `ref.func` inside chunk c.
		decl_funcs := make([dynamic]u32)
		for fidx in 0 ..< n_funcs {
			if chunk_ref_func_used[c][fidx] {
				append(&decl_funcs, c_func_map[fidx])
			}
		}
		if len(decl_funcs) > 0 {
			append(&c_elems, Elem_Segment{flags = 3, elem_kind = 0x00, func_indices = decl_funcs})
		} else {
			delete(decl_funcs)
		}

		c_func_types := make([dynamic]u32, 0, len(c_defs) + 1)
		defer delete(c_func_types)
		c_codes := make([dynamic][]u8, 0, len(c_defs) + 1)
		defer delete(c_codes)

		for di in c_defs {
			append(&c_func_types, c_type_map[m.func_types[di]])
			rw, rerr := rewrite_code_body(m.codes[di], &c_remap)
			if rerr != .None { return out, rerr }
			append(&alloc_bufs, rw)
			append(&c_codes, rw)
		}
		// Start function sets `G_loaded_local = 1`.
		append(&c_func_types, c_vv_type)
		{
			b := make([dynamic]u8, 0, 12)
			write_byte(&b, 0x00)
			write_byte(&b, 0x41)
			write_sleb32(&b, 1)
			write_byte(&b, 0x24)
			write_uleb32(&b, G_loaded_local)
			write_byte(&b, 0x0B)
			append(&alloc_bufs, b[:])
			append(&c_codes, b[:])
		}

		c_mod: Module
		c_mod.types = c_types
		c_mod.imports = c_imports
		c_mod.n_func_imports = c_n_func_imports
		c_mod.n_table_imports = T_cold + 1
		c_mod.n_memory_imports = u32(n_total_mems)
		c_mod.n_global_imports = G_loaded_local + 1
		c_mod.n_tag_imports = u32(n_total_tags)
		c_mod.func_types = c_func_types
		c_mod.has_start = true
		c_mod.start_func = c_init_fidx
		c_mod.elems = c_elems
		c_mod.has_data_count = chunk_any_data_ref[c] || len(c_datas) > 0
		c_mod.data_count = u32(len(c_datas))
		c_mod.codes = c_codes
		c_mod.datas = c_datas
		c_mod.total_bytes = max(m.total_bytes / C, 1024)

		c_bytes := encode_module(&c_mod, allocator)

		// Collect exported function names belonging to chunk c + prefetch hints sorted by cross-chunk calls.
		c_exps := make([dynamic]string, allocator)
		for ex, i in m.exports {
			if !rc_full.kept_export[i] || ex.kind != .Func { continue }
			if chunk_of_func(m, chunk_of_def, ex.index) == c {
				append(&c_exps, ex.name)
			}
		}
		hints := make([dynamic]string, allocator)
		// Pick target chunks with cross_edges[c][target] > 0 (sorted descending by edge count).
		Hint_Pair :: struct { tc: int, w: int }
		hp := make([dynamic]Hint_Pair)
		defer delete(hp)
		for tc in 0 ..< C {
			if tc != c && cross_edges[c][tc] > 0 {
				append(&hp, Hint_Pair{tc = tc, w = cross_edges[c][tc]})
			}
		}
		for a in 0 ..< len(hp) {
			for b in a + 1 ..< len(hp) {
				if hp[b].w > hp[a].w { hp[a], hp[b] = hp[b], hp[a] }
			}
		}
		for p in hp { append(&hints, ms_clone_str(chunk_names[p.tc], allocator)) }

		cname := ms_clone_str(chunk_names[c], allocator)
		cfile := ms_concat_str(cname, ".wasm", allocator)
		append(&out.chunks, Multi_Chunk_Output{
			id               = c,
			name             = cname,
			file             = cfile,
			bytes            = c_bytes,
			func_count       = len(c_defs),
			trampoline_count = slot_count[c],
			slot_base        = slot_base[c],
			exports          = c_exps,
			prefetch_hints   = hints,
		})
	}

	// =========================================================================
	// Step 8: Emit manifest.json
	// =========================================================================
	mb := make([dynamic]u8, 0, 2048, allocator)
	pname := opts.primary_name if len(opts.primary_name) > 0 else "primary.wasm"
	ms_append_str(&mb, `{"version":1,"primary":`)
	ms_append_json_str(&mb, pname)
	ms_append_str(&mb, `,"origBytes":`); ms_append_int(&mb, m.total_bytes)
	ms_append_str(&mb, `,"primaryBytes":`); ms_append_int(&mb, len(out.primary_bytes))
	ms_append_str(&mb, `,"hotFuncs":`); ms_append_int(&mb, out.hot_funcs)
	ms_append_str(&mb, `,"deadFuncs":`); ms_append_int(&mb, out.dead_funcs)
	ms_append_str(&mb, `,"trampolines":`); ms_append_int(&mb, out.trampolines)

	ms_append_str(&mb, `,"hotExports":[`)
	first := true
	for ex, i in m.exports {
		if !rc_full.kept_export[i] { continue }
		if ex.kind != .Func || is_hot[ex.index] {
			if !first { append(&mb, ',') }
			first = false
			ms_append_json_str(&mb, ex.name)
		}
	}
	ms_append_str(&mb, `],"chunks":[`)
	for ch, ci in out.chunks {
		if ci > 0 { append(&mb, ',') }
		ms_append_str(&mb, `{"id":`); ms_append_int(&mb, ch.id)
		ms_append_str(&mb, `,"name":`); ms_append_json_str(&mb, ch.name)
		ms_append_str(&mb, `,"file":`); ms_append_json_str(&mb, ch.file)
		ms_append_str(&mb, `,"bytes":`); ms_append_int(&mb, len(ch.bytes))
		ms_append_str(&mb, `,"funcCount":`); ms_append_int(&mb, ch.func_count)
		ms_append_str(&mb, `,"trampolineCount":`); ms_append_int(&mb, ch.trampoline_count)
		ms_append_str(&mb, `,"slotBase":`); ms_append_int(&mb, ch.slot_base)
		ms_append_str(&mb, `,"exports":[`)
		for en, ei in ch.exports {
			if ei > 0 { append(&mb, ',') }
			ms_append_json_str(&mb, en)
		}
		ms_append_str(&mb, `],"prefetchHints":[`)
		for hn, hi in ch.prefetch_hints {
			if hi > 0 { append(&mb, ',') }
			ms_append_json_str(&mb, hn)
		}
		ms_append_str(&mb, `]}`)
	}
	ms_append_str(&mb, `],"funcToChunk":{`)
	first_f := true
	for di in 0 ..< n_defs {
		c := chunk_of_def[di]
		if c >= 0 {
			if !first_f { append(&mb, ',') }
			first_f = false
			append(&mb, '"'); ms_append_int(&mb, di); append(&mb, '"'); append(&mb, ':')
			ms_append_json_str(&mb, out.chunks[c].name)
		}
	}
	ms_append_str(&mb, `}}`)
	out.manifest_json = mb[:]

	return out, .None
}
