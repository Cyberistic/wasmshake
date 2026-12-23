package wasm

import "core:bytes"
import "core:strings"

Cold_Policy :: enum u8 {
	Trap  = 0,
	Split = 1,
}

Shake_Options :: struct {
	exports:               []string, // if empty, retain all exports
	prune_indirect_by_sig: bool,     // signature-filtered call_indirect reachability on closed tables
	closed_tables:         bool,     // treat imported/exported tables as closed (opt-in for Emscripten/Rust)
	closed_table_indices:  []u32,    // specific table indices explicitly marked closed
	use_trap_stub:         bool,     // force shared unreachable trap stub instead of sparse active elem splitting
	trim_data_zeros:       bool,     // lossless active .data zero-run splitting & leading/trailing zero trimming
	gc_data_relocs:        bool,     // coupled 3-way CODE<->DATA<->TABLE reloc GC via --emit-relocs (implies trim_data_zeros)
	icf_mode:              Icf_Mode, // identical code folding (.None, .Safe, .All)
	devirt:                bool,     // single-target call_indirect guarded devirtualization (100% trap-preserving)
	devirt_unchecked:      bool,     // single-target call_indirect unchecked devirtualization (drop; call $f)
	keep_imports:          bool,     // if true, never drop unused function/tag imports
	keep_memory_export:    bool,     // if true (default in CLI), auto-retain exported memory
	strip_custom:          bool,     // strip all custom sections (including name/producers)
	strict_exports:        bool,     // fail with .Unknown_Export if any requested export is missing
	has_profile:           bool,     // profile-guided tree-shaking enabled
	profile_hot_defs:      []bool,   // len == len(m.codes); true iff defined func executed in trace
	cold_policy:           Cold_Policy,
	// v0.4.0 Extreme shrinking passes:
	gc_data_profile:         bool,     // Pass A: zero untouched .data blocks from profile (implies trim_data_zeros)
	gc_data_profile_guarded: bool,     // Fail-stop Pass A: zero untouched .data blocks AND guard every memory-0 read
	profile_data_min:        u32,
	profile_data_block:    u32,
	profile_hot_data:      []bool,   // len == num_blocks
	prune_cold_blocks:     bool,     // Pass B: replace cold if/else/switch arms with 1-byte `unreachable`
	profile_min_blk_func:  int,
	profile_min_blk_arm:   int,
	profile_hot_blocks:    []bool,   // len == total block sites across module
	// v0.5.0 Post-shake optimizer & compression-aware function reordering:
	opt:                   bool,     // Peephole/CFG cleanup + DAE + size-guarded tiny leaf inlining
	reorder_funcs:         bool,     // Compression-aware DFS call-graph + hot-LEB function reordering
	// v0.9.0 E-Graph algebraic superoptimizer, pure-Wasm Math import inliner, & bisector keep-funcs:
	superopt:              bool,     // Union-find E-Graph algebraic superoptimization
	inline_imports:        bool,     // Replace pure Math.* imports with pure-Wasm implementations
	keep_funcs:            []u32,    // Force specific defined func indices hot under --profile
}

Shake_Report :: struct {
	orig_bytes:                int,
	out_bytes:                 int,
	orig_funcs:                int,
	kept_funcs:                int,
	orig_func_imports:         int,
	kept_func_imports:         int,
	orig_tags:                 int,
	kept_tags:                 int,
	orig_tag_imports:          int,
	kept_tag_imports:          int,
	orig_types:                int,
	kept_types:                int,
	orig_globals:              int,
	kept_globals:              int,
	orig_exports:              int,
	kept_exports:              int,
	orig_table_slots:          int,
	live_table_slots:          int,
	pruned_table_slots:        int,
	sparse_elem_segments:      int,
	used_trap_stub:            bool,
	orig_code_bytes:           int,
	kept_code_bytes:           int,
	orig_datas:                int,
	kept_datas:                int,
	orig_data_bytes:           int,
	kept_data_bytes:           int,
	data_zero_bytes_trimmed:   int,
	data_segments_split:       int,
	reloc_dead_data_syms:      int,
	reloc_zeroed_data_bytes:   int,
	reloc_table_applied:       bool,
	icf_folded_funcs:          int,
	icf_saved_code_bytes:      int,
	devirt_sigs:               int,
	devirt_sites:              int,
	profile_applied:           bool,
	profile_hot_funcs:         int,
	profile_cold_funcs:        int,
	profile_cold_stubs:        int,
	profile_data_zeroed_bytes: int,
	profile_data_guard_sites:  int,
	profile_pruned_blocks:     int,
	profile_folded_cold_calls: int,
	profile_truncated_tails:   int,
	compact_nops_stripped:     int,
	compact_locals_removed:    int,
	// v0.5.0 optimizer & reordering stats:
	opt_peephole_edits:        int,
	opt_dae_funcs:             int,
	opt_dae_params:            int,
	opt_inlined_funcs:         int,
	opt_inlined_sites:         int,
	opt_bytes_saved:           int,
	reordered_funcs:           bool,
	// v0.9.0 superoptimizer & math import inliner stats:
	superopt_runs:             int,
	superopt_bytes_saved:      int,
	inlined_math_imports:      int,
}

Table_Open_Flag :: enum {
	Imported,
	Exported,
	Bytecode_Escape,
}
Table_Open_Reason :: bit_set[Table_Open_Flag]

@(private="file")
is_table_forced_closed :: proc(tbl: int, opts: Shake_Options) -> bool {
	if opts.closed_tables { return true }
	for idx in opts.closed_table_indices {
		if int(idx) == tbl { return true }
	}
	return false
}

@(private="file")
make_i32_const_expr :: proc(val: i32, allocator := context.allocator) -> []u8 {
	buf := make([dynamic]u8, 0, 7, allocator)
	write_byte(&buf, 0x41)
	write_sleb32(&buf, val)
	write_byte(&buf, 0x0B)
	return buf[:]
}

@(private="file")
make_active_data_off_expr :: proc(is_global_rel: bool, gidx: u32, val: i32, allocator := context.allocator) -> []u8 {
	if !is_global_rel {
		return make_i32_const_expr(val, allocator)
	}
	buf := make([dynamic]u8, 0, 14, allocator)
	write_byte(&buf, 0x23) // global.get
	write_uleb32(&buf, gidx)
	if val != 0 {
		write_byte(&buf, 0x41) // i32.const
		write_sleb32(&buf, val)
		write_byte(&buf, 0x6A) // i32.add
	}
	write_byte(&buf, 0x0B) // end
	return buf[:]
}

rewrite_name_section :: proc(payload: []u8, live_func: []bool, func_map: []u32, drop_local_names := false, allocator := context.allocator) -> []u8 {
	r := reader_init(payload)
	out := make([dynamic]u8, 0, len(payload), allocator)
	write_name(&out, "name")

	sub_buf := make([dynamic]u8)
	defer delete(sub_buf)

	for reader_remaining(&r) > 0 {
		sub_id, e1 := read_byte(&r)
		if e1 != .None { break }
		sub_len, e2 := read_uleb32(&r)
		if e2 != .None { break }
		sub_bytes, e3 := read_bytes(&r, int(sub_len))
		if e3 != .None { break }

		switch sub_id {
		case 0: // module name: unchanged
			write_byte(&out, sub_id)
			write_uleb32(&out, u32(len(sub_bytes)))
			write_bytes(&out, sub_bytes)

		case 1: // function names: filter & remap funcidx
			sr := reader_init(sub_bytes)
			cnt, ce := read_uleb32(&sr)
			if ce != .None { continue }
			Entry :: struct { idx: u32, name: string }
			kept := make([dynamic]Entry)
			defer delete(kept)
			for _ in 0 ..< cnt {
				fi, fe := read_uleb32(&sr)
				if fe != .None { break }
				nm, ne := read_name(&sr)
				if ne != .None { break }
				if int(fi) < len(live_func) && live_func[fi] {
					append(&kept, Entry{idx = func_map[fi], name = nm})
				}
			}
			clear(&sub_buf)
			write_uleb32(&sub_buf, u32(len(kept)))
			for k in kept {
				write_uleb32(&sub_buf, k.idx)
				write_name(&sub_buf, k.name)
			}
			write_byte(&out, 1)
			write_uleb32(&out, u32(len(sub_buf)))
			write_bytes(&out, sub_buf[:])

		case 2: // local names: filter & remap outer funcidx
			if drop_local_names { continue }
			sr := reader_init(sub_bytes)
			cnt, ce := read_uleb32(&sr)
			if ce != .None { continue }
			Local_Entry :: struct { idx: u32, raw_locals: []u8 }
			kept := make([dynamic]Local_Entry)
			defer delete(kept)
			for _ in 0 ..< cnt {
				fi, fe := read_uleb32(&sr)
				if fe != .None { break }
				lstart := sr.pos
				lcnt, lce := read_uleb32(&sr)
				if lce != .None { break }
				bad := false
				for _ in 0 ..< lcnt {
					_, e_li := read_uleb32(&sr)
					_, e_ln := read_name(&sr)
					if e_li != .None || e_ln != .None { bad = true; break }
				}
				if bad { break }
				if int(fi) < len(live_func) && live_func[fi] {
					append(&kept, Local_Entry{idx = func_map[fi], raw_locals = sub_bytes[lstart:sr.pos]})
				}
			}
			clear(&sub_buf)
			write_uleb32(&sub_buf, u32(len(kept)))
			for k in kept {
				write_uleb32(&sub_buf, k.idx)
				write_bytes(&sub_buf, k.raw_locals)
			}
			write_byte(&out, 2)
			write_uleb32(&out, u32(len(sub_buf)))
			write_bytes(&out, sub_buf[:])
		}
	}
	return out[:]
}

// Compute structural canonical type ID for each type in `m.types` in O(T).
// Identical `(params) -> (results)` byte encodings map to the same canonical ID.
compute_canonical_types :: proc(m: ^Module, allocator := context.allocator) -> ([]u32, int) {
	canon := make([]u32, len(m.types), allocator)
	seen := make(map[string]u32, len(m.types))
	defer delete(seen)
	next_id: u32 = 0

	for i in 0 ..< len(m.types) {
		key := string(m.types[i].raw)
		if cid, ok := seen[key]; ok {
			canon[i] = cid
		} else {
			seen[key] = next_id
			canon[i] = next_id
			next_id += 1
		}
	}
	return canon, int(next_id)
}

// Reachability result used by `shake_module`, `inspect`, and `bloat`.
Reachability :: struct {
	live_func:             []bool,
	cold_stub_func:        []bool, // defined funcs marked cold by --profile yet referenced by hot code/exports/tables
	live_global:           []bool,
	live_tag:              []bool,
	live_data:             []bool,
	live_elem:             []bool,
	kept_export:           []bool,
	table_open:            []bool,
	table_open_reasons:    []Table_Open_Reason,
	any_indirect_on_table: []bool,
	ref_func_used:         []bool,
	body_refs:             []Expr_Refs,
	canon_type:            []u32,
	n_canon_types:         int,
	called_sigs:           [][]bool, // [table_idx][canon_type_id]
	elem_targets_table:    [][]bool, // [elem_idx][table_idx]
	// Coupled 3-way relocation reachability state (populated when opts.gc_data_relocs is active):
	reloc_graph:           Reloc_Graph,
	reloc_applied:         bool,
	reloc_table_applied:   bool,
	reloc_live_data_sym:   []bool,
	reloc_live_table_func: []bool,
}

reachability_destroy :: proc(rc: ^Reachability) {
	delete(rc.live_func)
	delete(rc.cold_stub_func)
	delete(rc.live_global)
	delete(rc.live_tag)
	delete(rc.live_data)
	delete(rc.live_elem)
	delete(rc.kept_export)
	delete(rc.table_open)
	delete(rc.table_open_reasons)
	delete(rc.any_indirect_on_table)
	delete(rc.ref_func_used)
	for &br in rc.body_refs {
		expr_refs_destroy(&br)
	}
	delete(rc.body_refs)
	delete(rc.canon_type)
	for row in rc.called_sigs { delete(row) }
	delete(rc.called_sigs)
	for row in rc.elem_targets_table { delete(row) }
	delete(rc.elem_targets_table)
	reloc_graph_destroy(&rc.reloc_graph)
	delete(rc.reloc_live_data_sym)
	delete(rc.reloc_live_table_func)
}

analyze_reachability :: proc(m: ^Module, opts: Shake_Options) -> (Reachability, Error) {
	rc: Reachability
	n_funcs := int(total_func_count(m))
	n_globals := int(m.n_global_imports) + len(m.globals)
	n_tags := int(m.n_tag_imports) + len(m.tags)
	n_tables := int(m.n_table_imports) + len(m.tables)

	rc.live_func = make([]bool, n_funcs)
	rc.cold_stub_func = make([]bool, n_funcs)
	rc.live_global = make([]bool, n_globals)
	rc.live_tag = make([]bool, n_tags)
	rc.live_data = make([]bool, len(m.datas))
	rc.live_elem = make([]bool, len(m.elems))
	rc.kept_export = make([]bool, len(m.exports))
	rc.table_open = make([]bool, n_tables)
	rc.table_open_reasons = make([]Table_Open_Reason, n_tables)
	rc.any_indirect_on_table = make([]bool, n_tables)
	rc.ref_func_used = make([]bool, n_funcs)
	rc.body_refs = make([]Expr_Refs, len(m.codes))
	rc.canon_type, rc.n_canon_types = compute_canonical_types(m)

	rc.called_sigs = make([][]bool, n_tables)
	for t in 0 ..< n_tables {
		rc.called_sigs[t] = make([]bool, rc.n_canon_types)
	}
	rc.elem_targets_table = make([][]bool, len(m.elems))
	for e in 0 ..< len(m.elems) {
		rc.elem_targets_table[e] = make([]bool, n_tables)
	}

	// Pre-scan all defined function bodies once.
	for i in 0 ..< len(m.codes) {
		err := scan_code_body(m.codes[i], &rc.body_refs[i])
		if err != .None {
			reachability_destroy(&rc)
			return rc, err
		}
	}

	// Pre-scan global init expressions.
	global_refs := make([]Expr_Refs, len(m.globals))
	defer {
		for &gr in global_refs { expr_refs_destroy(&gr) }
		delete(global_refs)
	}
	for i in 0 ..< len(m.globals) {
		r := reader_init(m.globals[i].init_expr)
		err := walk_expr(&r, &global_refs[i], nil, nil)
		if err != .None {
			reachability_destroy(&rc)
			return rc, err
		}
	}

	// Pre-scan elem offset/item expressions.
	elem_expr_refs := make([]Expr_Refs, len(m.elems))
	defer {
		for &er in elem_expr_refs { expr_refs_destroy(&er) }
		delete(elem_expr_refs)
	}
	for i in 0 ..< len(m.elems) {
		seg := m.elems[i]
		if seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6 {
			r := reader_init(seg.offset_expr)
			err := walk_expr(&r, &elem_expr_refs[i], nil, nil)
			if err != .None {
				reachability_destroy(&rc)
				return rc, err
			}
			if int(seg.table_idx) < n_tables {
				rc.elem_targets_table[i][seg.table_idx] = true
			}
		}
		if seg.flags >= 4 {
			for ex in seg.exprs {
				r := reader_init(ex)
				err := walk_expr(&r, &elem_expr_refs[i], nil, nil)
				if err != .None {
					reachability_destroy(&rc)
					return rc, err
				}
			}
		}
	}

	// Pre-scan active data offset expressions.
	data_off_refs := make([]Expr_Refs, len(m.datas))
	defer {
		for &dr in data_off_refs { expr_refs_destroy(&dr) }
		delete(data_off_refs)
	}
	for i in 0 ..< len(m.datas) {
		seg := m.datas[i]
		if seg.flags == 0 || seg.flags == 2 {
			rc.live_data[i] = true // active data segments are always live
			r := reader_init(seg.offset_expr)
			err := walk_expr(&r, &data_off_refs[i], nil, nil)
			if err != .None {
				reachability_destroy(&rc)
				return rc, err
			}
		}
	}

	// Select retained exports.
	if len(opts.exports) == 0 {
		for i in 0 ..< len(m.exports) {
			rc.kept_export[i] = true
		}
	} else {
		want := make(map[string]bool)
		defer delete(want)
		for name in opts.exports {
			trimmed := strings.trim_space(name)
			if len(trimmed) > 0 {
				want[trimmed] = true
			}
		}
		found_count := 0
		seen_want := make(map[string]bool)
		defer delete(seen_want)

		for ex, i in m.exports {
			if want[ex.name] {
				rc.kept_export[i] = true
				if !seen_want[ex.name] {
					seen_want[ex.name] = true
					found_count += 1
				}
			} else if ex.kind == .Memory && opts.keep_memory_export {
				rc.kept_export[i] = true
			}
		}
		if opts.strict_exports && found_count < len(want) {
			reachability_destroy(&rc)
			return rc, .Unknown_Export
		}
	}

	// Worklists.
	func_work := make([dynamic]u32)
	defer delete(func_work)
	global_work := make([dynamic]u32)
	defer delete(global_work)
	data_sym_work := make([dynamic]u32)
	defer delete(data_sym_work)

	// Optional coupled 3-way CODE <-> DATA <-> TABLE relocation graph (`--gc-data-relocs` / `--gc-relocs`).
	reloc_aborted := false
	if opts.gc_data_relocs {
		rc.reloc_graph = parse_reloc_graph(m)
		if rc.reloc_graph.valid {
			rc.reloc_live_data_sym = make([]bool, len(rc.reloc_graph.syms))
			rc.reloc_live_table_func = make([]bool, n_funcs)
			for dsym in rc.reloc_graph.root_data_syms {
				if int(dsym) < len(rc.reloc_live_data_sym) && !rc.reloc_live_data_sym[dsym] {
					rc.reloc_live_data_sym[dsym] = true
					append(&data_sym_work, dsym)
				}
			}
			for tf in rc.reloc_graph.root_table_funcs {
				if int(tf) < len(rc.reloc_live_table_func) {
					rc.reloc_live_table_func[tf] = true
				}
			}
		}
	}

	is_cold_def :: proc(m: ^Module, opts: Shake_Options, fidx: u32) -> bool {
		if !opts.has_profile || fidx < m.n_func_imports { return false }
		di := int(fidx - m.n_func_imports)
		return di >= len(opts.profile_hot_defs) || !opts.profile_hot_defs[di]
	}

	mark_func :: proc(m: ^Module, opts: Shake_Options, rc: ^Reachability, work: ^[dynamic]u32, fidx: u32) -> bool {
		if int(fidx) >= len(rc.live_func) || rc.live_func[fidx] { return false }
		rc.live_func[fidx] = true
		if is_cold_def(m, opts, fidx) {
			rc.cold_stub_func[fidx] = true
			return true
		}
		append(work, fidx)
		return true
	}

	mark_global :: proc(rc: ^Reachability, work: ^[dynamic]u32, gidx: u32) -> bool {
		if int(gidx) >= len(rc.live_global) || rc.live_global[gidx] { return false }
		rc.live_global[gidx] = true
		append(work, gidx)
		return true
	}

	mark_data_sym :: proc(rc: ^Reachability, work: ^[dynamic]u32, si: u32) -> bool {
		if int(si) >= len(rc.reloc_live_data_sym) || rc.reloc_live_data_sym[si] { return false }
		rc.reloc_live_data_sym[si] = true
		append(work, si)
		return true
	}

	// Seed roots.
	for t in 0 ..< int(m.n_table_imports) {
		rc.table_open_reasons[t] += {.Imported}
		if !is_table_forced_closed(t, opts) {
			rc.table_open[t] = true
		}
	}
	for ex, i in m.exports {
		if !rc.kept_export[i] { continue }
		switch ex.kind {
		case .Func:
			mark_func(m, opts, &rc, &func_work, ex.index)
		case .Global:
			mark_global(&rc, &global_work, ex.index)
		case .Table:
			if int(ex.index) < n_tables {
				rc.table_open_reasons[ex.index] += {.Exported}
				if !is_table_forced_closed(int(ex.index), opts) {
					rc.table_open[ex.index] = true
				}
			}
		case .Tag:
			if int(ex.index) < len(rc.live_tag) {
				rc.live_tag[ex.index] = true
			}
		case .Memory:
		}
	}
	if m.has_start {
		mark_func(m, opts, &rc, &func_work, m.start_func)
	}
	// Active data offset global refs.
	for i in 0 ..< len(m.datas) {
		if rc.live_data[i] {
			for g in data_off_refs[i].globals {
				mark_global(&rc, &global_work, g)
			}
		}
	}
	// Active elem offset global refs.
	for i in 0 ..< len(m.elems) {
		seg := m.elems[i]
		if seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6 {
			for g in elem_expr_refs[i].globals {
				mark_global(&rc, &global_work, g)
			}
		}
	}

	// Fixed-point loop.
	for {
		changed := false

		// Drain global worklist.
		for len(global_work) > 0 {
			gidx := pop(&global_work)
			if gidx >= m.n_global_imports {
				def_g := int(gidx - m.n_global_imports)
				if def_g < len(global_refs) {
					for f in global_refs[def_g].ref_funcs {
						rc.ref_func_used[f] = true
						if mark_func(m, opts, &rc, &func_work, f) { changed = true }
					}
					for g2 in global_refs[def_g].globals {
						if mark_global(&rc, &global_work, g2) { changed = true }
					}
				}
			}
		}

		// Drain function worklist.
		for len(func_work) > 0 {
			fidx := pop(&func_work)
			if fidx < m.n_func_imports { continue }
			def_f := int(fidx - m.n_func_imports)
			refs := &rc.body_refs[def_f]

			for callee in refs.calls {
				if mark_func(m, opts, &rc, &func_work, callee) { changed = true }
			}
			for rf in refs.ref_funcs {
				if int(rf) < len(rc.ref_func_used) {
					rc.ref_func_used[rf] = true
				}
				if mark_func(m, opts, &rc, &func_work, rf) { changed = true }
			}
			for g in refs.globals {
				if mark_global(&rc, &global_work, g) { changed = true }
			}
			for tg in refs.tags {
				if int(tg) < len(rc.live_tag) && !rc.live_tag[tg] {
					rc.live_tag[tg] = true
					changed = true
				}
			}
			for d in refs.data_refs {
				if int(d) < len(rc.live_data) && !rc.live_data[d] {
					rc.live_data[d] = true
					changed = true
				}
			}
			for e in refs.elem_refs {
				if int(e) < len(rc.live_elem) && !rc.live_elem[e] {
					rc.live_elem[e] = true
					changed = true
				}
			}
			for ti in refs.table_inits {
				if int(ti.elem_idx) < len(m.elems) && int(ti.table_idx) < n_tables {
					if !rc.elem_targets_table[ti.elem_idx][ti.table_idx] {
						rc.elem_targets_table[ti.elem_idx][ti.table_idx] = true
						changed = true
					}
				}
			}
			for tbl in refs.table_escapes {
				if int(tbl) < n_tables {
					rc.table_open_reasons[tbl] += {.Bytecode_Escape}
					if !rc.table_open[tbl] {
						rc.table_open[tbl] = true
						changed = true
					}
				}
			}
			for ic in refs.indirect_calls {
				if int(ic.table_idx) < n_tables {
					if !rc.any_indirect_on_table[ic.table_idx] {
						rc.any_indirect_on_table[ic.table_idx] = true
						changed = true
					}
					if int(ic.type_idx) < len(rc.canon_type) {
						cs := rc.canon_type[ic.type_idx]
						if !rc.called_sigs[ic.table_idx][cs] {
							rc.called_sigs[ic.table_idx][cs] = true
							changed = true
						}
					}
				}
			}

			// Coupled CODE -> DATA / TABLE edges from reloc.CODE.
			if rc.reloc_graph.valid && !reloc_aborted && def_f < len(rc.reloc_graph.func_has_sec_reloc) {
				if rc.reloc_graph.func_has_sec_reloc[def_f] {
					reloc_aborted = true
					changed = true
				} else {
					for dsym in rc.reloc_graph.func_data_refs[def_f] {
						if mark_data_sym(&rc, &data_sym_work, dsym) { changed = true }
					}
					for tf in rc.reloc_graph.func_table_func_refs[def_f] {
						if int(tf) < len(rc.reloc_live_table_func) && !rc.reloc_live_table_func[tf] {
							rc.reloc_live_table_func[tf] = true
							changed = true
						}
					}
					for df in rc.reloc_graph.func_direct_func_refs[def_f] {
						if mark_func(m, opts, &rc, &func_work, df) { changed = true }
					}
					for g in rc.reloc_graph.func_global_refs[def_f] {
						if mark_global(&rc, &global_work, g) { changed = true }
					}
				}
			}
		}

		// Drain DATA symbol worklist (DATA -> DATA & DATA -> TABLE_INDEX vtable slots!).
		if rc.reloc_graph.valid && !reloc_aborted {
			for len(data_sym_work) > 0 {
				dsym := pop(&data_sym_work)
				if nbrs, ok := rc.reloc_graph.data_to_data[dsym]; ok {
					for dst in nbrs {
						if mark_data_sym(&rc, &data_sym_work, dst) { changed = true }
					}
				}
				if tfs, ok := rc.reloc_graph.data_to_table_func[dsym]; ok {
					for tf in tfs {
						if int(tf) < len(rc.reloc_live_table_func) && !rc.reloc_live_table_func[tf] {
							rc.reloc_live_table_func[tf] = true
							changed = true
						}
					}
				}
			}
		}

		// Propagate table -> elem -> function reachability.
		for ei in 0 ..< len(m.elems) {
			seg := m.elems[ei]
			is_active := (seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6)
			if !is_active && !rc.live_elem[ei] {
				continue
			}

			for t in 0 ..< n_tables {
				if !rc.elem_targets_table[ei][t] { continue }
				use_reloc_table := rc.reloc_graph.valid && rc.reloc_graph.can_prune_tables && !reloc_aborted && !rc.table_open[t] && t == 0
				keep_all := rc.table_open[t] || (!use_reloc_table && !opts.prune_indirect_by_sig && rc.any_indirect_on_table[t])
				filter_by_sig := !keep_all && !use_reloc_table && opts.prune_indirect_by_sig && rc.any_indirect_on_table[t]
				reloc_active := use_reloc_table && rc.any_indirect_on_table[t]
				if !keep_all && !filter_by_sig && !reloc_active { continue }

				if seg.flags <= 3 {
					skip_closed_cold := opts.has_profile && opts.cold_policy == .Trap && !rc.table_open[t]
					for fi in seg.func_indices {
						if skip_closed_cold && is_cold_def(m, opts, fi) { continue }
						if keep_all {
							if mark_func(m, opts, &rc, &func_work, fi) { changed = true }
						} else if reloc_active {
							if int(fi) < len(rc.reloc_live_table_func) && rc.reloc_live_table_func[fi] {
								sig_ok := true
								if opts.prune_indirect_by_sig {
									ft, ok := func_type_index(m, fi)
									sig_ok = ok && int(ft) < len(rc.canon_type) && rc.called_sigs[t][rc.canon_type[ft]]
								}
								if sig_ok {
									if mark_func(m, opts, &rc, &func_work, fi) { changed = true }
								}
							}
						} else if filter_by_sig {
							ft, ok := func_type_index(m, fi)
							if ok && int(ft) < len(rc.canon_type) {
								cs := rc.canon_type[ft]
								if rc.called_sigs[t][cs] {
									if mark_func(m, opts, &rc, &func_work, fi) { changed = true }
								}
							}
						}
					}
				} else {
					// Expr-based elem segments (flags 4..7): inspect ref_funcs in exprs.
					skip_closed_cold := opts.has_profile && opts.cold_policy == .Trap && !rc.table_open[t]
					for fi in elem_expr_refs[ei].ref_funcs {
						if skip_closed_cold && is_cold_def(m, opts, fi) { continue }
						if keep_all {
							if mark_func(m, opts, &rc, &func_work, fi) { changed = true }
						} else if reloc_active {
							if int(fi) < len(rc.reloc_live_table_func) && rc.reloc_live_table_func[fi] {
								sig_ok := true
								if opts.prune_indirect_by_sig {
									ft, ok := func_type_index(m, fi)
									sig_ok = ok && int(ft) < len(rc.canon_type) && rc.called_sigs[t][rc.canon_type[ft]]
								}
								if sig_ok {
									if mark_func(m, opts, &rc, &func_work, fi) { changed = true }
								}
							}
						} else if filter_by_sig {
							ft, ok := func_type_index(m, fi)
							if ok && int(ft) < len(rc.canon_type) && rc.called_sigs[t][rc.canon_type[ft]] {
								if mark_func(m, opts, &rc, &func_work, fi) { changed = true }
							}
						}
					}
					for g in elem_expr_refs[ei].globals {
						if mark_global(&rc, &global_work, g) { changed = true }
					}
				}
			}
		}

		if !changed && len(func_work) == 0 && len(global_work) == 0 && len(data_sym_work) == 0 {
			break
		}
	}

	rc.reloc_applied = rc.reloc_graph.valid && !reloc_aborted
	rc.reloc_table_applied = rc.reloc_applied && rc.reloc_graph.can_prune_tables
	return rc, .None
}

// Shake `m` according to `opts` and return a newly encoded `.wasm` binary + detailed report.
shake_module :: proc(m: ^Module, raw_opts: Shake_Options, allocator := context.allocator) -> ([]u8, Shake_Report, Error) {
	context.allocator = allocator
	opts := raw_opts

	// v0.9.0 Pure-Wasm Math import inliner pre-pass (`--inline-imports`).
	if opts.inline_imports {
		inl_bytes, inl_rep, ierr := inline_math_imports_module(m)
		if ierr != .None { return nil, {}, ierr }
		defer delete(inl_bytes)
		if inl_rep.inlined_count > 0 {
			m_inl, perr := parse_module(inl_bytes)
			if perr != .None { return nil, {}, perr }
			defer module_destroy(&m_inl)

			sub_opts := opts
			sub_opts.inline_imports = false
			ext_hot: []bool
			defer delete(ext_hot)
			if sub_opts.has_profile && len(sub_opts.profile_hot_defs) > 0 {
				ext_hot = make([]bool, len(m_inl.codes))
				copy(ext_hot[:min(len(ext_hot), len(sub_opts.profile_hot_defs))], sub_opts.profile_hot_defs)
				for k in len(m.codes) ..< len(m_inl.codes) {
					ext_hot[k] = true
				}
				sub_opts.profile_hot_defs = ext_hot
			}
			out_b, sub_rep, serr := shake_module(&m_inl, sub_opts, allocator)
			if serr != .None { return nil, sub_rep, serr }
			sub_rep.orig_bytes = m.total_bytes
			sub_rep.orig_func_imports = int(m.n_func_imports)
			sub_rep.inlined_math_imports = inl_rep.inlined_count
			return out_b, sub_rep, .None
		}
	}

	// v0.9.0 `--keep-funcs` / `--keep-pattern` / `--keep-runtime` override under `--profile`.
	merged_hot_defs: []bool
	defer delete(merged_hot_defs)
	pinned_defs: []bool
	defer delete(pinned_defs)
	if opts.has_profile && len(opts.keep_funcs) > 0 && len(opts.profile_hot_defs) > 0 {
		n_hot := max(len(opts.profile_hot_defs), len(m.codes))
		merged_hot_defs = make([]bool, n_hot)
		copy(merged_hot_defs, opts.profile_hot_defs)
		pinned_defs = make([]bool, n_hot)
		for kf in opts.keep_funcs {
			if int(kf) < n_hot {
				merged_hot_defs[kf] = true
				pinned_defs[kf] = true
			}
		}
		opts.profile_hot_defs = merged_hot_defs
	}

	report := Shake_Report{
		orig_bytes        = m.total_bytes,
		orig_funcs        = len(m.codes),
		orig_func_imports = int(m.n_func_imports),
		orig_tags         = len(m.tags),
		orig_tag_imports  = int(m.n_tag_imports),
		orig_types        = len(m.types),
		orig_globals      = len(m.globals),
		orig_exports      = len(m.exports),
		orig_datas        = len(m.datas),
	}
	for c in m.codes { report.orig_code_bytes += len(c) }
	for d in m.datas { report.orig_data_bytes += len(d.bytes) }
	for e in m.elems {
		if e.flags <= 3 { report.orig_table_slots += len(e.func_indices) } else { report.orig_table_slots += len(e.exprs) }
	}

	// Analyze data layout once if profile-guided data GC or block pruning is requested.
	dl := Data_Layout{start_def_idx = -1}
	defer data_layout_destroy(&dl)
	has_dl := ((opts.gc_data_profile || opts.gc_data_profile_guarded) && len(opts.profile_hot_data) > 0) || (opts.prune_cold_blocks && len(opts.profile_hot_blocks) > 0)
	if has_dl {
		dl = analyze_data_layout(m)
	}

	// --- Pre-Pass B: Cold-block pruning + cold-call folding + unreachable-tail truncation ---
	// Runs BEFORE reachability so newly unreachable callees, stubs, globals, types, and imports vanish!
	work_mod := m^
	work_codes := make([dynamic][]u8, len(m.codes))
	owned_work_codes := make([dynamic][]u8)
	defer {
		delete(work_codes)
		for b in owned_work_codes { delete(b) }
		delete(owned_work_codes)
	}
	copy(work_codes[:], m.codes[:])
	work_mod.codes = work_codes

	if opts.has_profile && opts.cold_policy == .Trap {
		prune_stats: Prune_Body_Stats
		do_blocks := opts.prune_cold_blocks && len(opts.profile_hot_blocks) > 0
		min_bf := opts.profile_min_blk_func if opts.profile_min_blk_func > 0 else DEFAULT_MIN_BLOCK_FUNC
		min_ba := opts.profile_min_blk_arm if opts.profile_min_blk_arm > 0 else DEFAULT_MIN_BLOCK_ARM

		// First enumerate block sites in EXACT instrument_module order to verify 100% alignment.
		all_sites: [][dynamic]Block_Site
		base_sites: []int
		defer {
			for &s in all_sites { delete(s) }
			delete(all_sites)
			delete(base_sites)
		}
		if do_blocks {
			all_sites = make([][dynamic]Block_Site, len(m.codes))
			base_sites = make([]int, len(m.codes))
			total_s := 0
			for di in 0 ..< len(m.codes) {
				if di == dl.start_def_idx { continue }
				if len(m.codes[di]) < min_bf { continue }
				eoff, eerr := skip_locals(m.codes[di])
				if eerr != .None { return nil, report, eerr }
				sites, serr := find_block_sites(m.codes[di][eoff:], min_ba)
				if serr != .None { return nil, report, serr }
				base_sites[di] = total_s
				all_sites[di] = sites
				total_s += len(sites)
			}
			if total_s != len(opts.profile_hot_blocks) {
				// Mismatched block profile: fail safely by skipping block pruning.
				do_blocks = false
			}
		}

		for di in 0 ..< len(m.codes) {
			is_hot := di < len(opts.profile_hot_defs) && opts.profile_hot_defs[di]
			if !is_hot { continue }
			if di == dl.start_def_idx { continue } // keep start_func passive-init offsets intact

			is_pinned := di < len(pinned_defs) && pinned_defs[di]
			sites_slice: []Block_Site = nil
			bsid := 0
			if do_blocks && !is_pinned && len(all_sites[di]) > 0 {
				sites_slice = all_sites[di][:]
				bsid = base_sites[di]
			}
			pruned, did_change, perr := prune_code_body(
				m.codes[di],
				m.n_func_imports,
				opts.profile_hot_defs,
				true,
				sites_slice,
				bsid,
				opts.profile_hot_blocks if (do_blocks && !is_pinned) else nil,
				&prune_stats,
			)
			if perr != .None { return nil, report, perr }
			if did_change {
				work_codes[di] = pruned
				append(&owned_work_codes, pruned)
			}
		}
		report.profile_pruned_blocks = prune_stats.pruned_blocks
		report.profile_folded_cold_calls = prune_stats.folded_cold_calls
		report.profile_truncated_tails = prune_stats.truncated_tail_ops
	}

	rc, err := analyze_reachability(&work_mod, opts)
	if err != .None { return nil, report, err }
	defer reachability_destroy(&rc)
	report.reloc_table_applied = rc.reloc_table_applied

	// Optional Identical Code Folding (`--icf` / `--icf=safe` / `--icf=all`).
	icf_res, icf_err := compute_icf(&work_mod, &rc, opts.icf_mode)
	if icf_err != .None { return nil, report, icf_err }
	defer icf_result_destroy(&icf_res)
	report.icf_folded_funcs = icf_res.folded_funcs
	report.icf_saved_code_bytes = icf_res.saved_code_bytes

	// Check whether any live bytecode references elem indices or initializes tables dynamically.
	n_tables := int(m.n_table_imports) + len(m.tables)
	any_elem_idx_ref := false
	table_has_init := make([]bool, n_tables)
	defer delete(table_has_init)
	for i in 0 ..< len(m.codes) {
		fidx := m.n_func_imports + u32(i)
		if !rc.live_func[fidx] { continue }
		if len(rc.body_refs[i].elem_refs) > 0 { any_elem_idx_ref = true }
		for ti in rc.body_refs[i].table_inits {
			if int(ti.table_idx) < n_tables { table_has_init[ti.table_idx] = true }
		}
	}

	// Count active elem segments targeting table 0 to verify non-overlap.
	active_t0_count := 0
	for e in m.elems {
		if (e.flags == 0 || e.flags == 4) || ((e.flags == 2 || e.flags == 6) && e.table_idx == 0) {
			active_t0_count += 1
		}
	}

	// Decide for each elem segment whether it is structurally splittable and whether dead slots need trap stub.
	seg_is_splittable := make([]bool, len(m.elems))
	defer delete(seg_is_splittable)
	seg_can_split := make([]bool, len(m.elems))
	defer delete(seg_can_split)
	need_trap_stub := false

	for seg, ei in m.elems {
		if !opts.use_trap_stub &&
		   !any_elem_idx_ref &&
		   seg.flags == 0 &&
		   active_t0_count == 1 &&
		   m.n_table_imports == 0 &&
		   len(m.tables) > 0 &&
		   !rc.table_open[0] {
			off, ok := eval_const_i32_expr(seg.offset_expr)
			if ok && off >= 0 && u64(off) + u64(len(seg.func_indices)) <= m.tables[0].min {
				seg_is_splittable[ei] = true
			}
		}

		has_dead := false
		if seg.flags <= 3 {
			reloc_t0 := seg.flags == 0 && rc.reloc_table_applied && len(rc.table_open) > 0 && !rc.table_open[0]
			for fi in seg.func_indices {
				if int(fi) < len(rc.live_func) {
					if !rc.live_func[fi] || (reloc_t0 && !rc.reloc_live_table_func[fi]) {
						has_dead = true
						break
					}
				}
			}
		}
		if !has_dead { continue }

		can_split := seg_is_splittable[ei]

		// Passive/declarative segments not referenced by live code can be emptied/dropped cleanly
		// only when no live bytecode indexes elem segments (otherwise elemidx would shift).
		if !any_elem_idx_ref && (seg.flags == 1 || seg.flags == 3) {
			if !rc.live_elem[ei] {
				can_split = true // will drop/filter dead funcs
			}
		}

		seg_can_split[ei] = can_split
		if !can_split && seg.flags <= 3 {
			need_trap_stub = true
		}
	}

	// --- Build new Function & Tag index maps ---
	n_total_funcs := int(total_func_count(m))
	func_map := make([]u32, n_total_funcs)
	defer delete(func_map)

	n_total_tags := int(m.n_tag_imports) + len(m.tags)
	tag_map := make([]u32, n_total_tags)
	defer delete(tag_map)

	new_imports := make([dynamic]Import)
	defer delete(new_imports)
	new_func_idx: u32 = 0
	old_func_imp_idx: u32 = 0
	new_tag_idx: u32 = 0
	old_tag_imp_idx: u32 = 0

	for imp in m.imports {
		if imp.kind == .Func {
			keep := opts.keep_imports || rc.live_func[old_func_imp_idx]
			if keep {
				func_map[old_func_imp_idx] = new_func_idx
				append(&new_imports, imp)
				new_func_idx += 1
				report.kept_func_imports += 1
			}
			old_func_imp_idx += 1
		} else if imp.kind == .Tag {
			keep := opts.keep_imports || (int(old_tag_imp_idx) < len(rc.live_tag) && rc.live_tag[old_tag_imp_idx])
			if keep {
				tag_map[old_tag_imp_idx] = new_tag_idx
				append(&new_imports, imp)
				new_tag_idx += 1
				report.kept_tag_imports += 1
			}
			old_tag_imp_idx += 1
		} else {
			append(&new_imports, imp)
		}
	}

	new_n_func_imports := new_func_idx
	new_n_tag_imports := new_tag_idx
	kept_def_indices := make([dynamic]int)
	defer delete(kept_def_indices)

	need_cold_trap_sig := make([]bool, rc.n_canon_types)
	defer delete(need_cold_trap_sig)
	cold_trap_fidx := make([]u32, rc.n_canon_types)
	defer delete(cold_trap_fidx)

	for i in 0 ..< len(m.func_types) {
		old_fidx := m.n_func_imports + u32(i)
		if !rc.live_func[old_fidx] { continue }
		if rc.cold_stub_func[old_fidx] {
			cs := rc.canon_type[m.func_types[i]]
			need_cold_trap_sig[cs] = true
			report.profile_cold_funcs += 1
		} else if icf_res.canon_func[old_fidx] == old_fidx {
			func_map[old_fidx] = new_func_idx
			append(&kept_def_indices, i)
			new_func_idx += 1
		}
	}
	// Map ICF-folded hot functions to their canonical representative's new index.
	for i in 0 ..< len(m.func_types) {
		old_fidx := m.n_func_imports + u32(i)
		if rc.live_func[old_fidx] && !rc.cold_stub_func[old_fidx] && icf_res.canon_func[old_fidx] != old_fidx {
			func_map[old_fidx] = func_map[icf_res.canon_func[old_fidx]]
		}
	}
	// Cold functions that are still referenced become 3-byte `unreachable` stubs. In profile trap
	// mode each gets its OWN stub, so a trap names exactly which function the training missed (a
	// shared stub reached through a table slot or an export would stand in for every cold function
	// of its signature, and healing it would have to keep them all). Otherwise one shared stub per
	// canonical signature.
	unique_stubs := opts.has_profile && opts.cold_policy == .Trap
	if unique_stubs {
		for i in 0 ..< len(m.func_types) {
			old_fidx := m.n_func_imports + u32(i)
			if !rc.cold_stub_func[old_fidx] { continue }
			func_map[old_fidx] = new_func_idx
			new_func_idx += 1
			report.profile_cold_stubs += 1
		}
	} else {
		for cs in 0 ..< rc.n_canon_types {
			if need_cold_trap_sig[cs] {
				cold_trap_fidx[cs] = new_func_idx
				new_func_idx += 1
				report.profile_cold_stubs += 1
			}
		}
		for i in 0 ..< len(m.func_types) {
			old_fidx := m.n_func_imports + u32(i)
			if rc.cold_stub_func[old_fidx] {
				cs := rc.canon_type[m.func_types[i]]
				func_map[old_fidx] = cold_trap_fidx[cs]
			}
		}
	}
	if opts.has_profile {
		report.profile_applied = true
		report.profile_hot_funcs = len(kept_def_indices) + report.icf_folded_funcs
	}

	kept_tag_defs := make([dynamic]int)
	defer delete(kept_tag_defs)
	for i in 0 ..< len(m.tags) {
		old_tidx := m.n_tag_imports + u32(i)
		if rc.live_tag[old_tidx] {
			tag_map[old_tidx] = new_tag_idx
			append(&kept_tag_defs, i)
			new_tag_idx += 1
		}
	}
	report.kept_tags = len(kept_tag_defs)

	trap_stub_func_idx: u32 = 0
	if need_trap_stub {
		trap_stub_func_idx = new_func_idx
		new_func_idx += 1
		report.used_trap_stub = true
	}
	report.kept_funcs = len(kept_def_indices) + report.profile_cold_stubs + (1 if need_trap_stub else 0)

	// --- Build new Global index map ---
	n_total_globals := int(m.n_global_imports) + len(m.globals)
	global_map := make([]u32, n_total_globals)
	defer delete(global_map)
	for i in 0 ..< int(m.n_global_imports) {
		global_map[i] = u32(i)
	}
	new_global_idx := m.n_global_imports
	kept_global_defs := make([dynamic]int)
	defer delete(kept_global_defs)
	for i in 0 ..< len(m.globals) {
		old_gidx := m.n_global_imports + u32(i)
		if rc.live_global[old_gidx] {
			global_map[old_gidx] = new_global_idx
			append(&kept_global_defs, i)
			new_global_idx += 1
		}
	}
	report.kept_globals = len(kept_global_defs)

	// --- Build new Data index map (active segments preserved; dead passive segments dropped) ---
	data_map := make([]u32, len(m.datas))
	defer delete(data_map)
	kept_data_indices := make([dynamic]int)
	defer delete(kept_data_indices)
	for i in 0 ..< len(m.datas) {
		if rc.live_data[i] {
			data_map[i] = u32(len(kept_data_indices))
			append(&kept_data_indices, i)
		}
	}

	// --- Build new Type index map (prune unused + deduplicate identical structural types) ---
	type_map := make([]u32, len(m.types))
	defer delete(type_map)
	canon_to_new := make([]u32, rc.n_canon_types)
	defer delete(canon_to_new)
	new_types := make([dynamic]Func_Type)
	defer delete(new_types)
	trap_stub_type_idx: u32 = 0
	void_void_raw := []u8{0x60, 0x00, 0x00}

	{
		live_canon := make([]bool, rc.n_canon_types)
		defer delete(live_canon)
		// Mark canonical types used by kept imports, kept defined tags, kept defined funcs, cold stubs, and kept bodies.
		for imp in new_imports {
			if (imp.kind == .Func || imp.kind == .Tag) && int(imp.type_idx) < len(rc.canon_type) {
				live_canon[rc.canon_type[imp.type_idx]] = true
			}
		}
		for ti in kept_tag_defs {
			type_i := m.tags[ti].type_idx
			if int(type_i) < len(rc.canon_type) {
				live_canon[rc.canon_type[type_i]] = true
			}
		}
		for di in kept_def_indices {
			ti := m.func_types[di]
			if int(ti) < len(rc.canon_type) {
				live_canon[rc.canon_type[ti]] = true
			}
			for tr in rc.body_refs[di].type_refs {
				if int(tr) < len(rc.canon_type) {
					live_canon[rc.canon_type[tr]] = true
				}
			}
		}
		for cs in 0 ..< rc.n_canon_types {
			if need_cold_trap_sig[cs] {
				live_canon[cs] = true
			}
		}

		canon_rep := make([]int, rc.n_canon_types)
		defer delete(canon_rep)
		for i in 0 ..< rc.n_canon_types { canon_rep[i] = -1 }
		for i in 0 ..< len(m.types) {
			c := rc.canon_type[i]
			if canon_rep[c] == -1 { canon_rep[c] = i }
		}
		for c in 0 ..< rc.n_canon_types {
			if live_canon[c] && canon_rep[c] >= 0 {
				canon_to_new[c] = u32(len(new_types))
				append(&new_types, m.types[canon_rep[c]])
			}
		}
		for i in 0 ..< len(m.types) {
			c := rc.canon_type[i]
			if live_canon[c] {
				type_map[i] = canon_to_new[c]
			}
		}
	}

	if need_trap_stub {
		found_vv := -1
		for t, idx in new_types {
			if bytes.equal(t.raw, void_void_raw) {
				found_vv = idx
				break
			}
		}
		if found_vv >= 0 {
			trap_stub_type_idx = u32(found_vv)
		} else {
			trap_stub_type_idx = u32(len(new_types))
			append(&new_types, Func_Type{raw = void_void_raw})
		}
	}
	report.kept_types = len(new_types)

	// --- Optional single-target call_indirect devirtualization on closed tables ---
	devirt: [][]Devirt_Target
	devirt_pruned_sig: [][]bool
	defer {
		for row in devirt { delete(row) }
		delete(devirt)
		for row in devirt_pruned_sig { delete(row) }
		delete(devirt_pruned_sig)
	}

	if (opts.devirt || opts.devirt_unchecked) && n_tables > 0 && rc.n_canon_types > 0 {
		devirt = make([][]Devirt_Target, n_tables)
		devirt_pruned_sig = make([][]bool, n_tables)
		for t in 0 ..< n_tables {
			devirt[t] = make([]Devirt_Target, rc.n_canon_types)
			devirt_pruned_sig[t] = make([]bool, rc.n_canon_types)
		}

		for t in 0 ..< n_tables {
			if rc.table_open[t] || !rc.any_indirect_on_table[t] || table_has_init[t] {
				continue
			}
			// Reconstruct exact static slot -> funcidx map for table `t`.
			slot_func := make(map[u32]u32)
			defer delete(slot_func)
			all_static := true
			for seg in m.elems {
				is_active := (seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6)
				if !is_active { continue }
				seg_tbl := u32(0)
				if seg.flags == 2 || seg.flags == 6 { seg_tbl = seg.table_idx }
				if int(seg_tbl) != t { continue }
				if seg.flags >= 4 {
					all_static = false
					break
				}
				off, ok := eval_const_i32_expr(seg.offset_expr)
				if !ok || off < 0 {
					all_static = false
					break
				}
				for fi, j in seg.func_indices {
					slot_func[u32(off) + u32(j)] = fi
				}
			}
			if !all_static { continue }

			for cs in 0 ..< rc.n_canon_types {
				if !rc.called_sigs[t][cs] { continue }
				match_slots := 0
				only_slot: u32 = 0
				unique_func: u32 = 0
				same_func := true
				for slot, fi in slot_func {
					if int(fi) >= len(rc.live_func) || !rc.live_func[fi] { continue }
					if t == 0 && rc.reloc_table_applied && !rc.reloc_live_table_func[fi] { continue }
					ft, ok := func_type_index(m, fi)
					if !ok || int(ft) >= len(rc.canon_type) || int(rc.canon_type[ft]) != cs { continue }
					if match_slots == 0 {
						only_slot = slot
						unique_func = fi
					} else if func_map[fi] != func_map[unique_func] {
						same_func = false
					}
					match_slots += 1
				}
				if opts.devirt_unchecked && match_slots >= 1 && same_func {
					devirt[t][cs] = Devirt_Target{
						enabled   = true,
						unchecked = true,
						slot      = only_slot,
						func_idx  = func_map[unique_func],
					}
					devirt_pruned_sig[t][cs] = true
					report.devirt_sigs += 1
				} else if opts.devirt && match_slots == 1 {
					devirt[t][cs] = Devirt_Target{
						enabled   = true,
						unchecked = false,
						slot      = only_slot,
						func_idx  = func_map[unique_func],
					}
					devirt_pruned_sig[t][cs] = true
					report.devirt_sigs += 1
				}
			}
		}
	}

	remap := Index_Remap{
		func_map     = func_map,
		type_map     = type_map,
		global_map   = global_map,
		tag_map      = tag_map,
		data_map     = data_map,
		canon_type   = rc.canon_type,
		devirt       = devirt,
		devirt_sites = &report.devirt_sites,
	}

	// --- Assemble output Module ---
	out_mod: Module
	out_mod.types = new_types
	out_mod.n_func_imports = new_n_func_imports
	out_mod.n_table_imports = m.n_table_imports
	out_mod.n_memory_imports = m.n_memory_imports
	out_mod.n_global_imports = m.n_global_imports
	out_mod.n_tag_imports = new_n_tag_imports
	out_mod.tables = m.tables
	out_mod.has_memory = m.has_memory
	out_mod.memory_raw = m.memory_raw

	// Remap import type indices (both Func and Tag imports).
	for &imp in new_imports {
		if imp.kind == .Func || imp.kind == .Tag {
			imp.type_idx = type_map[imp.type_idx]
		}
	}
	out_mod.imports = new_imports

	// Tags (remapped type_idx).
	new_tags := make([dynamic]Tag_Def, 0, len(kept_tag_defs))
	defer delete(new_tags)
	for ti in kept_tag_defs {
		tg := m.tags[ti]
		append(&new_tags, Tag_Def{
			attribute = tg.attribute,
			type_idx  = type_map[tg.type_idx],
		})
	}
	out_mod.tags = new_tags

	// Scratch allocations shared by Data, Code, Elem, and Custom emission.
	alloc_exprs := make([dynamic][]u8)
	defer {
		for b in alloc_exprs { delete(b) }
		delete(alloc_exprs)
	}

	// --- Build Data segments & final `data_map` BEFORE rewriting Code bodies ---
	// This allows both active segments AND passive start-init segments (e.g., Emscripten -pthread)
	// to split zero runs >= 16 B cleanly while keeping every `memory.init`/`data.drop` index exact!
	reloc_gc: Reloc_GC_Result
	defer reloc_gc_result_destroy(&reloc_gc)
	if opts.gc_data_relocs && rc.reloc_applied {
		reloc_gc = apply_reloc_data_gc(m, &rc.reloc_graph, rc.reloc_live_data_sym)
		if reloc_gc.applied {
			report.reloc_dead_data_syms = reloc_gc.dead_syms
			report.reloc_zeroed_data_bytes = reloc_gc.zeroed_bytes
		}
	}
	do_profile_data_gc := (opts.gc_data_profile || opts.gc_data_profile_guarded) && len(opts.profile_hot_data) > 0 && dl.has_data && opts.profile_data_block > 0
	do_trim_zeros := opts.trim_data_zeros || (opts.gc_data_relocs && reloc_gc.applied) || do_profile_data_gc
	pruned_block_mask: []bool
	defer delete(pruned_block_mask)
	max_pruned_end: u64 = 0
	if opts.gc_data_profile_guarded && do_profile_data_gc {
		pruned_block_mask = make([]bool, len(opts.profile_hot_data))
	}

	ZERO_SPLIT_THRESHOLD :: 16
	new_datas := make([dynamic]Data_Segment, 0, len(kept_data_indices))
	defer delete(new_datas)
	passive_split_plans := make(map[int]Passive_Chunk_Plan)
	defer {
		for _, &pl in passive_split_plans {
			delete(pl.new_seg_ids)
			delete(pl.chunk_offs)
			delete(pl.chunk_lens)
		}
		delete(passive_split_plans)
	}
	orig_kept_data_bytes := 0

	for di in kept_data_indices {
		d := m.datas[di]
		if reloc_gc.applied && di < len(reloc_gc.data_slices) {
			d.bytes = reloc_gc.data_slices[di]
		}
		orig_kept_data_bytes += len(d.bytes)

		// Active segment: optional Pass A profile-guided block zeroing (mem 0) + zero-run splitting (any mem).
		if d.flags == 0 || d.flags == 2 {
			base_off, ok := eval_const_i32_expr(d.offset_expr)
			is_global_rel := false
			rel_gidx: u32 = 0
			if !ok {
				rg, roff, rok := eval_global_rel_i32_expr(d.offset_expr)
				if rok && is_immutable_i32_global_import(m, rg) {
					base_off = roff
					rel_gidx = global_map[rg]
					is_global_rel = true
					ok = true
				}
			}
			if ok && base_off >= 0 && u64(base_off) + u64(len(d.bytes)) <= 0x7fffffff {
				if do_profile_data_gc && (d.flags == 0 || d.mem_idx == 0) && (is_global_rel == dl.has_base_global) {
					zeroed_slice: []u8
					zcnt: int
					if opts.gc_data_profile_guarded {
						zeroed_slice, zcnt = zero_untouched_segment_tracked(
							d.bytes, u32(base_off), opts.profile_data_min, opts.profile_data_block, opts.profile_hot_data, pruned_block_mask, &max_pruned_end,
						)
					} else {
						zeroed_slice, zcnt = zero_untouched_segment(
							d.bytes, u32(base_off), opts.profile_data_min, opts.profile_data_block, opts.profile_hot_data,
						)
					}
					append(&alloc_exprs, zeroed_slice)
					d.bytes = zeroed_slice
					report.profile_data_zeroed_bytes += zcnt
				}
				if do_trim_zeros {
					data_map[di] = u32(len(new_datas))
					n := len(d.bytes)
					p := 0
					emitted := 0
					for p < n {
						for p < n && d.bytes[p] == 0 { p += 1 }
						if p >= n { break }
						run_start := p
						for p < n {
							if d.bytes[p] == 0 {
								zstart := p
								for p < n && d.bytes[p] == 0 { p += 1 }
								if p >= n || (p - zstart) >= ZERO_SPLIT_THRESHOLD {
									chunk := d.bytes[run_start:zstart]
									off_expr := make_active_data_off_expr(is_global_rel, rel_gidx, base_off + i32(run_start))
									append(&alloc_exprs, off_expr)
									append(&new_datas, Data_Segment{
										flags       = d.flags,
										mem_idx     = d.mem_idx,
										offset_expr = off_expr,
										bytes       = chunk,
									})
									report.kept_data_bytes += len(chunk)
									emitted += 1
									run_start = -1
									break
								}
							} else {
								p += 1
							}
						}
						if run_start >= 0 && run_start < n {
							chunk := d.bytes[run_start:n]
							off_expr := make_active_data_off_expr(is_global_rel, rel_gidx, base_off + i32(run_start))
							append(&alloc_exprs, off_expr)
							append(&new_datas, Data_Segment{
								flags       = d.flags,
								mem_idx     = d.mem_idx,
								offset_expr = off_expr,
								bytes       = chunk,
							})
							report.kept_data_bytes += len(chunk)
							emitted += 1
						}
					}
					if emitted > 1 {
						report.data_segments_split += emitted - 1
					}
					continue
				}
			}
		} else if do_profile_data_gc && !opts.gc_data_profile_guarded && d.flags == 1 && di < len(dl.passive_dst) && dl.passive_dst[di] >= 0 {
			// Passive start-init segment: zero untouched blocks & split on zero runs >= 16 B!
			dst := u32(dl.passive_dst[di])
			zeroed_slice, zcnt := zero_untouched_segment(
				d.bytes, dst, opts.profile_data_min, opts.profile_data_block, opts.profile_hot_data,
			)
			append(&alloc_exprs, zeroed_slice)
			report.profile_data_zeroed_bytes += zcnt

			plan := Passive_Chunk_Plan{orig_seg = di, dst = dst}
			n := len(zeroed_slice)
			p := 0
			for p < n {
				for p < n && zeroed_slice[p] == 0 { p += 1 }
				if p >= n { break }
				run_start := p
				for p < n {
					if zeroed_slice[p] == 0 {
						zstart := p
						for p < n && zeroed_slice[p] == 0 { p += 1 }
						if p >= n || (p - zstart) >= ZERO_SPLIT_THRESHOLD {
							chunk := zeroed_slice[run_start:zstart]
							nid := u32(len(new_datas))
							append(&new_datas, Data_Segment{flags = 1, bytes = chunk})
							append(&plan.new_seg_ids, nid)
							append(&plan.chunk_offs, u32(run_start))
							append(&plan.chunk_lens, u32(len(chunk)))
							report.kept_data_bytes += len(chunk)
							run_start = -1
							break
						}
					} else {
						p += 1
					}
				}
				if run_start >= 0 && run_start < n {
					chunk := zeroed_slice[run_start:n]
					nid := u32(len(new_datas))
					append(&new_datas, Data_Segment{flags = 1, bytes = chunk})
					append(&plan.new_seg_ids, nid)
					append(&plan.chunk_offs, u32(run_start))
					append(&plan.chunk_lens, u32(len(chunk)))
					report.kept_data_bytes += len(chunk)
				}
			}
			if len(plan.new_seg_ids) > 1 {
				report.data_segments_split += len(plan.new_seg_ids) - 1
			}
			passive_split_plans[di] = plan
			continue
		}

		// Default: keep data segment intact, recording exact final index in `data_map`.
		data_map[di] = u32(len(new_datas))
		nd := d
		if d.flags == 0 || d.flags == 2 {
			ne, derr := rewrite_const_expr(d.offset_expr, &remap)
			if derr != .None { return nil, report, derr }
			append(&alloc_exprs, ne)
			nd.offset_expr = ne
		}
		report.kept_data_bytes += len(nd.bytes)
		append(&new_datas, nd)
	}
	report.kept_datas = len(new_datas)
	report.data_zero_bytes_trimmed = orig_kept_data_bytes - report.kept_data_bytes
	out_mod.datas = new_datas
	out_mod.has_data_count = m.has_data_count || len(passive_split_plans) > 0
	out_mod.data_count = u32(len(new_datas))

	// Function types + rewritten & compacted Code bodies.
	new_func_types := make([dynamic]u32, 0, report.kept_funcs)
	defer delete(new_func_types)
	new_codes := make([dynamic][]u8, 0, report.kept_funcs)
	defer {
		for c in new_codes { delete(c) }
		delete(new_codes)
	}

	compact_stats: Compact_Stats
	for di in kept_def_indices {
		append(&new_func_types, type_map[m.func_types[di]])
		src_body := work_mod.codes[di]
		rewritten: []u8
		rerr: Error
		if len(passive_split_plans) > 0 && di == dl.start_def_idx {
			split_body, sperr := rewrite_start_passive_splits(src_body, dl.start_init_sites[:], passive_split_plans, data_map)
			if sperr != .None { return nil, report, sperr }
			defer delete(split_body)
			remap_no_data := remap
			remap_no_data.data_map = nil
			rewritten, rerr = rewrite_code_body(split_body, &remap_no_data)
		} else {
			rewritten, rerr = rewrite_code_body(src_body, &remap)
		}
		if rerr != .None { return nil, report, rerr }

		// Pass C: strip `nop` and compact dead locals.
		n_params, perr := func_param_count(m.types[m.func_types[di]])
		if perr == .None {
			compacted, did_compact, cerr := compact_code_body(rewritten, n_params, &compact_stats)
			if cerr == .None && did_compact {
				delete(rewritten)
				rewritten = compacted
			}
		}

		report.kept_code_bytes += len(rewritten)
		append(&new_codes, rewritten)
	}
	report.compact_nops_stripped = compact_stats.nops_stripped
	report.compact_locals_removed = compact_stats.locals_removed
	// Cold stubs, in the order their indices were allocated above.
	emit_stub :: proc(new_func_types: ^[dynamic]u32, new_codes: ^[dynamic][]u8, report: ^Shake_Report, tidx: u32) {
		append(new_func_types, tidx)
		stub := make([]u8, 3)
		stub[0] = 0x00 // 0 local decl groups
		stub[1] = 0x00 // unreachable
		stub[2] = 0x0B // end
		report.kept_code_bytes += len(stub)
		append(new_codes, stub)
	}
	if unique_stubs {
		for i in 0 ..< len(m.func_types) {
			if rc.cold_stub_func[m.n_func_imports + u32(i)] { emit_stub(&new_func_types, &new_codes, &report, canon_to_new[rc.canon_type[m.func_types[i]]]) }
		}
	} else {
		for cs in 0 ..< rc.n_canon_types {
			if need_cold_trap_sig[cs] { emit_stub(&new_func_types, &new_codes, &report, canon_to_new[cs]) }
		}
	}
	if need_trap_stub {
		append(&new_func_types, trap_stub_type_idx)
		stub := make([]u8, 3)
		stub[0] = 0x00 // 0 local decl groups
		stub[1] = 0x00 // unreachable
		stub[2] = 0x0B // end
		report.kept_code_bytes += len(stub)
		append(&new_codes, stub)
	}

	// Fail-stop guarded data pruning: emit guard helpers & wrap every memory-0 read in kept code.
	if opts.gc_data_profile_guarded && do_profile_data_gc && len(pruned_block_mask) > 0 {
		bs := opts.profile_data_block
		if bs > 0 && (bs & (bs - 1)) == 0 {
			first_blk := len(pruned_block_mask)
			last_blk := -1
			for pruned, b_i in pruned_block_mask {
				if pruned {
					if b_i < first_blk { first_blk = b_i }
					last_blk = b_i
				}
			}
			if first_blk <= last_blk {
				shift: u32 = 0
				for (u32(1) << shift) < bs { shift += 1 }
				guard_dmin := u64(opts.profile_data_min) + u64(first_blk) * u64(bs)
				guard_n_blocks := u32(last_blk - first_blk + 1)
				guard_dmax := guard_dmin + (u64(guard_n_blocks) << shift)
				if max_pruned_end > guard_dmin && max_pruned_end < guard_dmax {
					guard_dmax = max_pruned_end
				}
				n_words := int((u64(guard_n_blocks) + 63) / 64)
				guard_words := make([]u64, n_words)
				defer delete(guard_words)
				for b_rel in 0 ..< int(guard_n_blocks) {
					if pruned_block_mask[first_blk + b_rel] {
						guard_words[b_rel >> 6] |= (u64(1) << u64(b_rel & 63))
					}
				}

				word_raw := make([]u8, 5); copy(word_raw, []u8{0x60, 0x01, 0x7F, 0x01, 0x7E}); append(&alloc_exprs, word_raw)
				load_raw := make([]u8, 7); copy(load_raw, []u8{0x60, 0x03, 0x7F, 0x7F, 0x7F, 0x01, 0x7F}); append(&alloc_exprs, load_raw)
				word_tidx := find_or_append_func_type(&new_types, word_raw, word_raw[2:3], word_raw[4:5])
				load_tidx := find_or_append_func_type(&new_types, load_raw, load_raw[2:5], load_raw[6:7])
				out_mod.types = new_types
				report.kept_types = len(new_types)

				fn_guard_word := new_n_func_imports + u32(len(new_codes))
				word_body := emit_guard_word_fn(guard_words)
				append(&new_func_types, word_tidx)
				append(&new_codes, word_body)
				report.kept_code_bytes += len(word_body)

				fn_guard_load := new_n_func_imports + u32(len(new_codes))
				base_gidx: u32 = global_map[dl.base_global_idx] if dl.has_base_global else 0
				load_body := emit_guard_load_fn(guard_dmin, guard_dmax, shift, guard_n_blocks, fn_guard_word, dl.has_base_global, base_gidx)
				append(&new_func_types, load_tidx)
				append(&new_codes, load_body)
				report.kept_code_bytes += len(load_body)

				for di, k in kept_def_indices {
					n_params, perr := func_param_count(m.types[m.func_types[di]])
					if perr != .None { return nil, report, perr }
					guarded_body, sites, gerr := insert_data_guards_body(new_codes[k], n_params, fn_guard_load,
						Guard_Filter{enabled = !dl.has_base_global, dmin = guard_dmin, dmax = guard_dmax})
					if gerr != .None { return nil, report, gerr }
					if sites > 0 {
						report.kept_code_bytes += len(guarded_body) - len(new_codes[k])
						delete(new_codes[k])
						new_codes[k] = guarded_body
						report.profile_data_guard_sites += sites
					}
				}
				report.kept_funcs = len(new_codes)
			}
		}
	}

	out_mod.func_types = new_func_types
	out_mod.codes = new_codes

	// Globals (rewritten init_expr).
	new_globals := make([dynamic]Global_Def, 0, len(kept_global_defs))
	defer {
		for g in new_globals { delete(g.init_expr) }
		delete(new_globals)
	}
	for gi in kept_global_defs {
		g := m.globals[gi]
		new_init, gerr := rewrite_const_expr(g.init_expr, &remap)
		if gerr != .None { return nil, report, gerr }
		append(&new_globals, Global_Def{
			valtype   = g.valtype,
			mutable   = g.mutable,
			init_expr = new_init,
		})
	}
	out_mod.globals = new_globals

	// Exports.
	new_exports := make([dynamic]Export)
	defer delete(new_exports)
	for ex, i in m.exports {
		if !rc.kept_export[i] { continue }
		nex := ex
		switch ex.kind {
		case .Func:   nex.index = func_map[ex.index]
		case .Global: nex.index = global_map[ex.index]
		case .Tag:    nex.index = tag_map[ex.index]
		case .Table, .Memory:
		}
		append(&new_exports, nex)
	}
	out_mod.exports = new_exports
	report.kept_exports = len(new_exports)

	// Start.
	if m.has_start {
		out_mod.has_start = true
		out_mod.start_func = func_map[m.start_func]
	}

	// Elements (sparse active splitting or shared trap stubbing, ZERO table index shift!).
	new_elems := make([dynamic]Elem_Segment)
	defer {
		for &e in new_elems {
			delete(e.func_indices)
			delete(e.exprs)
		}
		delete(new_elems)
	}

	slot_is_live_in_t0 :: proc(m: ^Module, rc: ^Reachability, devirt_pruned_sig: [][]bool, fi: u32) -> bool {
		if int(fi) >= len(rc.live_func) || !rc.live_func[fi] { return false }
		if rc.reloc_table_applied && len(rc.table_open) > 0 && !rc.table_open[0] && !rc.reloc_live_table_func[fi] {
			return false
		}
		if len(devirt_pruned_sig) > 0 {
			if ft, ok := func_type_index(m, fi); ok && int(ft) < len(rc.canon_type) {
				cs := rc.canon_type[ft]
				if int(cs) < len(devirt_pruned_sig[0]) && devirt_pruned_sig[0][cs] {
					return false
				}
			}
		}
		return true
	}

	for seg, ei in m.elems {
		if seg.flags <= 3 {
			// Also split if devirtualization pruned any slot in a splittable table-0 segment!
			should_split_t0 := seg_can_split[ei] && seg.flags == 0
			if !should_split_t0 && seg_is_splittable[ei] && seg.flags == 0 && len(devirt_pruned_sig) > 0 {
				for fi in seg.func_indices {
					if !slot_is_live_in_t0(m, &rc, devirt_pruned_sig, fi) {
						should_split_t0 = true
						break
					}
				}
			}

			if should_split_t0 {
				// Emit contiguous live runs as sparse active elem segments at exact original indices.
				base_off, _ := eval_const_i32_expr(seg.offset_expr)
				n := len(seg.func_indices)
				idx := 0
				for idx < n {
					for idx < n && !slot_is_live_in_t0(m, &rc, devirt_pruned_sig, seg.func_indices[idx]) {
						report.pruned_table_slots += 1
						idx += 1
					}
					if idx >= n { break }
					run_start := idx
					run_funcs := make([dynamic]u32)
					for idx < n && slot_is_live_in_t0(m, &rc, devirt_pruned_sig, seg.func_indices[idx]) {
						append(&run_funcs, func_map[seg.func_indices[idx]])
						report.live_table_slots += 1
						idx += 1
					}
					off_expr := make_i32_const_expr(base_off + i32(run_start))
					append(&alloc_exprs, off_expr)
					append(&new_elems, Elem_Segment{
						flags        = 0,
						table_idx    = 0,
						offset_expr  = off_expr,
						func_indices = run_funcs,
					})
					report.sparse_elem_segments += 1
				}
			} else if seg_can_split[ei] && (seg.flags == 1 || seg.flags == 3) {
				// Unreferenced passive or declarative segment: keep only live ref.func declarations if declarative.
				if seg.flags == 3 {
					kept_decl := make([dynamic]u32)
					for fi in seg.func_indices {
						if int(fi) < len(rc.live_func) && rc.live_func[fi] && rc.ref_func_used[fi] {
							append(&kept_decl, func_map[fi])
						} else {
							report.pruned_table_slots += 1
						}
					}
					if len(kept_decl) > 0 {
						report.live_table_slots += len(kept_decl)
						append(&new_elems, Elem_Segment{
							flags        = 3,
							elem_kind    = seg.elem_kind,
							func_indices = kept_decl,
						})
					} else {
						delete(kept_decl)
					}
				} else {
					report.pruned_table_slots += len(seg.func_indices)
				}
			} else {
				// Preserve segment slot-for-slot; replace dead slots with shared trap stub.
				nseg := Elem_Segment{
					flags     = seg.flags,
					table_idx = seg.table_idx,
					elem_kind = seg.elem_kind,
				}
				if len(seg.offset_expr) > 0 {
					ne, oerr := rewrite_const_expr(seg.offset_expr, &remap)
					if oerr != .None { return nil, report, oerr }
					append(&alloc_exprs, ne)
					nseg.offset_expr = ne
				}
				nseg.func_indices = make([dynamic]u32, 0, len(seg.func_indices))
				for fi in seg.func_indices {
					if int(fi) < len(rc.live_func) && rc.live_func[fi] {
						append(&nseg.func_indices, func_map[fi])
						report.live_table_slots += 1
					} else {
						append(&nseg.func_indices, trap_stub_func_idx)
						report.pruned_table_slots += 1
					}
				}
				append(&new_elems, nseg)
			}
		} else {
			// Expr-based elem segment (flags 4..7): rewrite offset & item exprs.
			nseg := Elem_Segment{
				flags     = seg.flags,
				table_idx = seg.table_idx,
				ref_type  = seg.ref_type,
			}
			if len(seg.offset_expr) > 0 {
				ne, oerr := rewrite_const_expr(seg.offset_expr, &remap)
				if oerr != .None { return nil, report, oerr }
				append(&alloc_exprs, ne)
				nseg.offset_expr = ne
			}
			nseg.exprs = make([dynamic][]u8, 0, len(seg.exprs))
			for ex in seg.exprs {
				// If item is a simple `ref.func dead`, replace with `ref.null func` (0xD0 0x70 0x0B).
				r_ex := reader_init(ex)
				op0, _ := read_byte(&r_ex)
				if op0 == 0xD2 {
					fi, e_fi := read_uleb32(&r_ex)
					end_b, e_end := read_byte(&r_ex)
					if e_fi == .None && e_end == .None && end_b == 0x0B && r_ex.pos == len(ex) {
						if int(fi) < len(rc.live_func) && !rc.live_func[fi] {
							null_expr := make([]u8, 3)
							null_expr[0] = 0xD0
							null_expr[1] = 0x70
							null_expr[2] = 0x0B
							append(&alloc_exprs, null_expr)
							append(&nseg.exprs, null_expr)
							report.pruned_table_slots += 1
							continue
						}
					}
				}
				rex, re_err := rewrite_const_expr(ex, &remap)
				if re_err != .None { return nil, report, re_err }
				append(&alloc_exprs, rex)
				append(&nseg.exprs, rex)
				report.live_table_slots += 1
			}
			append(&new_elems, nseg)
		}
	}
	// Ensure any cold stub referenced via `ref.func` is declared in an elem segment.
	if report.profile_cold_stubs > 0 {
		need_decl := make([]bool, rc.n_canon_types)
		defer delete(need_decl)
		any_missing := false
		for i in 0 ..< len(m.func_types) {
			old_fidx := m.n_func_imports + u32(i)
			if rc.cold_stub_func[old_fidx] && rc.ref_func_used[old_fidx] {
				cs := rc.canon_type[m.func_types[i]]
				need_decl[cs] = true
				any_missing = true
			}
		}
		if any_missing {
			extra_decl := make([dynamic]u32)
			if unique_stubs {
				for i in 0 ..< len(m.func_types) {
					old_fidx := m.n_func_imports + u32(i)
					if rc.cold_stub_func[old_fidx] && rc.ref_func_used[old_fidx] { append(&extra_decl, func_map[old_fidx]) }
				}
			} else {
				for cs in 0 ..< rc.n_canon_types {
					if need_decl[cs] {
						append(&extra_decl, cold_trap_fidx[cs])
					}
				}
			}
			append(&new_elems, Elem_Segment{
				flags        = 3,
				elem_kind    = 0x00,
				func_indices = extra_decl,
			})
		}
	}
	out_mod.elems = new_elems

	// Custom sections.
	new_customs := make([dynamic]Custom_Section)
	defer delete(new_customs)
	if !opts.strip_custom {
		for c in m.customs {
			if c.name == "linking" || strings.has_prefix(c.name, "reloc.") {
				continue // stale after index compaction
			}
			if c.name == "name" {
				// Filter name section to kept representative functions (so no duplicate funcidx after ICF).
				kept_rep_mask := make([]bool, len(rc.live_func))
				defer delete(kept_rep_mask)
				for i in 0 ..< int(m.n_func_imports) {
					if rc.live_func[i] || opts.keep_imports { kept_rep_mask[i] = true }
				}
				for di in kept_def_indices {
					kept_rep_mask[m.n_func_imports + u32(di)] = true
				}
				rewritten_name := rewrite_name_section(c.payload, kept_rep_mask, func_map, report.compact_locals_removed > 0)
				append(&alloc_exprs, rewritten_name)
				append(&new_customs, Custom_Section{
					name     = "name",
					raw_full = rewritten_name,
				})
			} else {
				append(&new_customs, c)
			}
		}
	}
	out_mod.customs = new_customs
	out_mod.total_bytes = report.kept_code_bytes + report.kept_data_bytes + 4096

	out_bytes := encode_module(&out_mod, allocator)
	report.out_bytes = len(out_bytes)

	// v0.5.0 Post-shake bytecode optimizer (`--opt`).
	if opts.opt {
		m_opt, perr := parse_module(out_bytes)
		if perr != .None {
			delete(out_bytes)
			return nil, report, perr
		}
		opt_bytes, orep, oerr := opt_module(&m_opt, opts.icf_mode, opts.strip_custom, allocator)
		module_destroy(&m_opt)
		if oerr != .None {
			delete(out_bytes)
			return nil, report, oerr
		}
		delete(out_bytes)
		out_bytes = opt_bytes
		report.opt_peephole_edits = orep.peephole_nops + orep.peephole_drops + orep.peephole_elses + orep.peephole_blocks + orep.peephole_ifs
		report.opt_dae_funcs = orep.dae_funcs
		report.opt_dae_params = orep.dae_params_removed
		report.opt_inlined_funcs = orep.inlined_funcs
		report.opt_inlined_sites = orep.inlined_sites
		report.opt_bytes_saved = orep.bytes_saved
		report.out_bytes = len(out_bytes)
	}

	// v0.9.0 Pure-Odin E-Graph Algebraic Superoptimizer (`--superopt`).
	if opts.superopt {
		m_sup, perr := parse_module(out_bytes)
		if perr != .None {
			delete(out_bytes)
			return nil, report, perr
		}
		sup_bytes, srep, serr := superopt_module(&m_sup, allocator)
		module_destroy(&m_sup)
		if serr != .None {
			delete(out_bytes)
			return nil, report, serr
		}
		delete(out_bytes)
		out_bytes = sup_bytes
		report.superopt_runs = srep.runs_rewritten
		report.superopt_bytes_saved = srep.bytes_saved
		report.out_bytes = len(out_bytes)
	}

	// v0.5.0 Compression-aware function reordering (`--reorder-funcs`).
	if opts.reorder_funcs {
		m_re, perr := parse_module(out_bytes)
		if perr != .None {
			delete(out_bytes)
			return nil, report, perr
		}
		re_bytes, rerr := reorder_module_funcs(&m_re, allocator)
		module_destroy(&m_re)
		if rerr != .None {
			delete(out_bytes)
			return nil, report, rerr
		}
		delete(out_bytes)
		out_bytes = re_bytes
		report.reordered_funcs = true
		report.out_bytes = len(out_bytes)
	}

	return out_bytes, report, .None
}
