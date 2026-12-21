package wasm

// Polyglot Cross-Language WebAssembly Fusion (`wasmshake fuse`).
//
// Fuses 2+ valid `.wasm` modules from different languages (e.g. Odin + Rust + C) into ONE
// single valid WebAssembly Multi-Memory + Multi-Table binary with zero linear-memory or
// indirect-table address collisions:
//   - Each input module keeps its own isolated linear memory (mem 0, mem 1, ..., mem K-1)
//     and its own function table(s) (tbl 0, tbl 1, ...).
//   - Rewrites ALL load/store/memory.size/memory.grow/memory.copy/memory.fill/memory.init/
//     SIMD/atomic memargs & active data segments to each module's target memidx.
//   - Rewrites ALL call_indirect/table.*/active elem segments to each module's target tableidx.
//   - Deduplicates identical imports and canonicalizes all function types across modules.
//   - Merges globals, tags, functions, start functions, and exports (prefixing collisions or
//     applying explicit --prefixes=a_,b_,...).
//   - Runs cross-language --icf=safe + --opt + --trim-data-zeros + --reorder-funcs!

import "core:bytes"

Fuse_Options :: struct {
	prefixes:     []string, // optional per-module export prefixes (len == 0 or len == len(modules))
	run_opt:      bool,     // default true: run cross-language icf=safe + opt + trim-data-zeros + reorder
	strip_custom: bool,
}

Fuse_Report :: struct {
	input_modules:      int,
	sum_input_bytes:    int,
	out_bytes:          int,
	total_memories:     int,
	total_tables:       int,
	orig_funcs:         int,
	kept_funcs:         int,
	orig_imports:       int,
	deduped_imports:    int,
	exports_count:      int,
	icf_folded_funcs:   int,
	icf_saved_bytes:    int,
	opt_bytes_saved:    int,
}

@(private="file")
fuse_parse_defined_memories :: proc(m: ^Module) -> ([][]u8, Error) {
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
	return descs, .None
}

@(private="file")
fuse_make_prefix_name :: proc(prefix: string, name: string, allocator := context.allocator) -> string {
	buf := make([]u8, len(prefix) + len(name), allocator)
	copy(buf[:len(prefix)], transmute([]u8)prefix)
	copy(buf[len(prefix):], transmute([]u8)name)
	return string(buf)
}

@(private="file")
fuse_make_auto_prefix :: proc(mod_idx: int, name: string, allocator := context.allocator) -> string {
	buf := make([dynamic]u8, 0, len(name) + 8, allocator)
	append(&buf, 'm')
	if mod_idx == 0 {
		append(&buf, '0')
	} else {
		tmp: [16]u8
		n := mod_idx
		k := 0
		for n > 0 {
			tmp[k] = u8('0' + (n % 10))
			n /= 10
			k += 1
		}
		for j := k - 1; j >= 0; j -= 1 { append(&buf, tmp[j]) }
	}
	append(&buf, '_')
	append(&buf, ..transmute([]u8)name)
	return string(buf[:])
}

// Fuse `modules` (2 or more parsed Modules) into a single valid Multi-Memory + Multi-Table `.wasm`.
fuse_modules :: proc(
	modules: []^Module,
	opts := Fuse_Options{run_opt = true},
	allocator := context.allocator,
) -> ([]u8, Fuse_Report, Error) {
	context.allocator = allocator
	rep := Fuse_Report{input_modules = len(modules)}
	if len(modules) == 0 {
		return nil, rep, .Invalid_Magic
	}
	for m in modules {
		rep.sum_input_bytes += m.total_bytes
		rep.orig_funcs += len(m.codes)
		rep.orig_imports += len(m.imports)
	}
	if len(modules) == 1 {
		out := encode_module(modules[0], allocator)
		rep.out_bytes = len(out)
		rep.kept_funcs = len(modules[0].codes)
		rep.exports_count = len(modules[0].exports)
		return out, rep, .None
	}

	K := len(modules)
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

	// 1. Canonicalize & merge Type sections across all modules.
	fused_types := make([dynamic]Func_Type)
	defer delete(fused_types)
	type_maps := make([][]u32, K)
	defer {
		for tm in type_maps { delete(tm) }
		delete(type_maps)
	}
	for m, mi in modules {
		type_maps[mi] = make([]u32, len(m.types))
		for t, ti in m.types {
			found := -1
			for ft, fi in fused_types {
				if bytes.equal(ft.raw, t.raw) {
					found = fi
					break
				}
			}
			if found < 0 {
				found = len(fused_types)
				append(&fused_types, t)
			}
			type_maps[mi][ti] = u32(found)
		}
	}

	// 2. Parse defined memory descriptors for each module.
	def_mems := make([][][]u8, K)
	defer {
		for dm in def_mems { delete(dm) }
		delete(def_mems)
	}
	for m, mi in modules {
		dm, err := fuse_parse_defined_memories(m)
		if err != .None { return nil, rep, err }
		def_mems[mi] = dm
	}

	// 3. Deduplicate & merge Imports across all modules (imported items ALWAYS precede defined items).
	fused_imports := make([dynamic]Import)
	defer delete(fused_imports)

	func_maps   := make([][]u32, K)
	table_maps  := make([][]u32, K)
	mem_maps    := make([][]u32, K)
	global_maps := make([][]u32, K)
	tag_maps    := make([][]u32, K)
	data_maps   := make([][]u32, K)
	elem_maps   := make([][]u32, K)
	defer {
		for a in func_maps   { delete(a) }
		for a in table_maps  { delete(a) }
		for a in mem_maps    { delete(a) }
		for a in global_maps { delete(a) }
		for a in tag_maps    { delete(a) }
		for a in data_maps   { delete(a) }
		for a in elem_maps   { delete(a) }
		delete(func_maps)
		delete(table_maps)
		delete(mem_maps)
		delete(global_maps)
		delete(tag_maps)
		delete(data_maps)
		delete(elem_maps)
	}

	for m, mi in modules {
		func_maps[mi]   = make([]u32, int(total_func_count(m)))
		table_maps[mi]  = make([]u32, int(m.n_table_imports) + len(m.tables))
		mem_maps[mi]    = make([]u32, int(m.n_memory_imports) + len(def_mems[mi]))
		global_maps[mi] = make([]u32, int(m.n_global_imports) + len(m.globals))
		tag_maps[mi]    = make([]u32, int(m.n_tag_imports) + len(m.tags))
		data_maps[mi]   = make([]u32, len(m.datas))
		elem_maps[mi]   = make([]u32, len(m.elems))
	}

	// Track per-kind imported indices in fused_imports.
	imp_func_idx:   u32 = 0
	imp_table_idx:  u32 = 0
	imp_mem_idx:    u32 = 0
	imp_global_idx: u32 = 0
	imp_tag_idx:    u32 = 0

	// Store the assigned kind-index alongside each fused_imports entry for dedup lookup.
	fused_imp_kind_idx := make([dynamic]u32)
	defer delete(fused_imp_kind_idx)

	for m, mi in modules {
		lf, lt, lm, lg, ltg: u32 = 0, 0, 0, 0, 0
		for imp in m.imports {
			remapped := imp
			if imp.kind == .Func || imp.kind == .Tag {
				remapped.type_idx = type_maps[mi][imp.type_idx]
			}
			// Deduplicate identical imports (module_name, field_name, kind, signature/desc).
			// Note: do NOT dedup Memory or Table imports from different modules unless they share
			// exact module+field name, which is already checked below (if two modules import the same
			// external memory/table by name, sharing is expected; otherwise distinct names stay isolated).
			found := -1
			for existing, ei in fused_imports {
				if existing.kind == remapped.kind &&
				   existing.module_name == remapped.module_name &&
				   existing.field_name == remapped.field_name {
					same := false
					switch remapped.kind {
					case .Func:
						same = existing.type_idx == remapped.type_idx
					case .Tag:
						same = existing.tag_attr == remapped.tag_attr && existing.type_idx == remapped.type_idx
					case .Table, .Memory, .Global:
						same = bytes.equal(existing.raw_desc, remapped.raw_desc)
					}
					if same {
						found = ei
						break
					}
				}
			}

			assigned_idx: u32
			if found >= 0 {
				assigned_idx = fused_imp_kind_idx[found]
				rep.deduped_imports += 1
			} else {
				switch remapped.kind {
				case .Func:
					assigned_idx = imp_func_idx
					imp_func_idx += 1
				case .Table:
					assigned_idx = imp_table_idx
					imp_table_idx += 1
				case .Memory:
					assigned_idx = imp_mem_idx
					imp_mem_idx += 1
				case .Global:
					assigned_idx = imp_global_idx
					imp_global_idx += 1
				case .Tag:
					assigned_idx = imp_tag_idx
					imp_tag_idx += 1
				}
				append(&fused_imports, remapped)
				append(&fused_imp_kind_idx, assigned_idx)
			}

			switch remapped.kind {
			case .Func:   func_maps[mi][lf] = assigned_idx; lf += 1
			case .Table:  table_maps[mi][lt] = assigned_idx; lt += 1
			case .Memory: mem_maps[mi][lm] = assigned_idx; lm += 1
			case .Global: global_maps[mi][lg] = assigned_idx; lg += 1
			case .Tag:    tag_maps[mi][ltg] = assigned_idx; ltg += 1
			}
		}
	}

	// 4. Assign defined indices across all index spaces!
	next_func   := imp_func_idx
	next_table  := imp_table_idx
	next_mem    := imp_mem_idx
	next_global := imp_global_idx
	next_tag    := imp_tag_idx
	next_data:  u32 = 0
	next_elem:  u32 = 0

	for m, mi in modules {
		for di in 0 ..< len(m.codes) {
			func_maps[mi][int(m.n_func_imports) + di] = next_func
			next_func += 1
		}
		for ti in 0 ..< len(m.tables) {
			table_maps[mi][int(m.n_table_imports) + ti] = next_table
			next_table += 1
		}
		for mmi in 0 ..< len(def_mems[mi]) {
			mem_maps[mi][int(m.n_memory_imports) + mmi] = next_mem
			next_mem += 1
		}
		for gi in 0 ..< len(m.globals) {
			global_maps[mi][int(m.n_global_imports) + gi] = next_global
			next_global += 1
		}
		for tgi in 0 ..< len(m.tags) {
			tag_maps[mi][int(m.n_tag_imports) + tgi] = next_tag
			next_tag += 1
		}
		for di in 0 ..< len(m.datas) {
			data_maps[mi][di] = next_data
			next_data += 1
		}
		for ei in 0 ..< len(m.elems) {
			elem_maps[mi][ei] = next_elem
			next_elem += 1
		}
	}

	rep.total_memories = int(next_mem)
	rep.total_tables = int(next_table)

	// 5. Assemble defined Memory section (all defined memories across all modules).
	total_def_mems := int(next_mem - imp_mem_idx)
	fused_mem_buf := make([dynamic]u8)
	defer delete(fused_mem_buf)
	if total_def_mems > 0 {
		write_uleb32(&fused_mem_buf, u32(total_def_mems))
		for mi in 0 ..< K {
			for desc in def_mems[mi] {
				write_bytes(&fused_mem_buf, desc)
			}
		}
	}

	// 6. Assemble Tables, Tags, Globals, Elems, Datas, Functions (rewriting every index & memarg!).
	fused_tables     := make([dynamic]Table_Def)
	fused_tags       := make([dynamic]Tag_Def)
	fused_globals    := make([dynamic]Global_Def)
	fused_elems      := make([dynamic]Elem_Segment)
	fused_datas      := make([dynamic]Data_Segment)
	fused_func_types := make([dynamic]u32)
	fused_codes      := make([dynamic][]u8)
	defer delete(fused_tables)
	defer delete(fused_tags)
	defer delete(fused_globals)
	defer {
		for &e in fused_elems {
			delete(e.func_indices)
			delete(e.exprs)
		}
		delete(fused_elems)
	}
	defer delete(fused_datas)
	defer delete(fused_func_types)
	defer delete(fused_codes)

	any_data_count := false
	start_funcs := make([dynamic]u32)
	defer delete(start_funcs)

	for m, mi in modules {
		if m.has_data_count { any_data_count = true }
		if m.has_start {
			append(&start_funcs, func_maps[mi][m.start_func])
		}

		remap := Index_Remap{
			func_map   = func_maps[mi],
			type_map   = type_maps[mi],
			global_map = global_maps[mi],
			tag_map    = tag_maps[mi],
			data_map   = data_maps[mi],
			elem_map   = elem_maps[mi],
			mem_map    = mem_maps[mi],
			table_map  = table_maps[mi],
		}

		// Tables
		for tbl in m.tables {
			if !tbl.has_init {
				append(&fused_tables, tbl)
			} else {
				nie, err := rewrite_const_expr(tbl.init_expr, &remap)
				if err != .None { return nil, rep, err }
				append(&alloc_bufs, nie)
				// Rebuild raw bytes with rewritten init_expr
				tbuf := make([dynamic]u8, 0, len(tbl.raw) + 8)
				write_byte(&tbuf, 0x40)
				write_byte(&tbuf, 0x00)
				write_bytes(&tbuf, tbl.reftype)
				write_byte(&tbuf, tbl.flags)
				if (tbl.flags & 0x04) != 0 {
					write_uleb64(&tbuf, tbl.min)
					if tbl.has_max { write_uleb64(&tbuf, tbl.max) }
				} else {
					write_uleb32(&tbuf, u32(tbl.min))
					if tbl.has_max { write_uleb32(&tbuf, u32(tbl.max)) }
				}
				write_bytes(&tbuf, nie)
				append(&alloc_bufs, tbuf[:])
				nt := tbl
				nt.init_expr = nie
				nt.raw = tbuf[:]
				append(&fused_tables, nt)
			}
		}

		// Tags
		for tg in m.tags {
			append(&fused_tags, Tag_Def{
				attribute = tg.attribute,
				type_idx  = type_maps[mi][tg.type_idx],
			})
		}

		// Globals
		for g in m.globals {
			nie, err := rewrite_const_expr(g.init_expr, &remap)
			if err != .None { return nil, rep, err }
			append(&alloc_bufs, nie)
			append(&fused_globals, Global_Def{
				valtype   = g.valtype,
				mutable   = g.mutable,
				init_expr = nie,
			})
		}

		// Elems (upgrade active table_idx > 0 from flags 0->2 or 4->6!)
		for seg in m.elems {
			nseg := Elem_Segment{
				flags     = seg.flags,
				table_idx = seg.table_idx,
				elem_kind = seg.elem_kind,
				ref_type  = seg.ref_type,
			}
			is_active := seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6
			if is_active {
				old_tbl: u32 = seg.table_idx if (seg.flags == 2 || seg.flags == 6) else 0
				new_tbl := table_maps[mi][old_tbl] if int(old_tbl) < len(table_maps[mi]) else old_tbl
				nseg.table_idx = new_tbl
				if seg.flags == 0 && new_tbl != 0 {
					nseg.flags = 2
					nseg.elem_kind = 0x00
				} else if seg.flags == 4 && new_tbl != 0 {
					nseg.flags = 6
					nseg.ref_type = []u8{0x70}
				}
				ne, oerr := rewrite_const_expr(seg.offset_expr, &remap)
				if oerr != .None { return nil, rep, oerr }
				append(&alloc_bufs, ne)
				nseg.offset_expr = ne
			}
			if seg.flags <= 3 {
				nseg.func_indices = make([dynamic]u32, 0, len(seg.func_indices))
				for fi in seg.func_indices {
					append(&nseg.func_indices, func_maps[mi][fi])
				}
			} else {
				nseg.exprs = make([dynamic][]u8, 0, len(seg.exprs))
				for ex in seg.exprs {
					rex, re_err := rewrite_const_expr(ex, &remap)
					if re_err != .None { return nil, rep, re_err }
					append(&alloc_bufs, rex)
					append(&nseg.exprs, rex)
				}
			}
			append(&fused_elems, nseg)
		}

		// Datas (upgrade active mem_idx > 0 from flags 0 -> flags 2!)
		for seg in m.datas {
			nseg := seg
			if seg.flags == 0 || seg.flags == 2 {
				old_mem: u32 = seg.mem_idx if seg.flags == 2 else 0
				new_mem := mem_maps[mi][old_mem] if int(old_mem) < len(mem_maps[mi]) else old_mem
				nseg.mem_idx = new_mem
				if new_mem != 0 {
					nseg.flags = 2
				} else {
					nseg.flags = 0
				}
				ne, derr := rewrite_const_expr(seg.offset_expr, &remap)
				if derr != .None { return nil, rep, derr }
				append(&alloc_bufs, ne)
				nseg.offset_expr = ne
			}
			append(&fused_datas, nseg)
		}

		// Defined Functions & Code Bodies
		for body, di in m.codes {
			append(&fused_func_types, type_maps[mi][m.func_types[di]])
			rw, rerr := rewrite_code_body(body, &remap)
			if rerr != .None { return nil, rep, rerr }
			append(&alloc_bufs, rw)
			append(&fused_codes, rw)
		}
	}

	// 7. Start function: if >= 2 modules had start funcs, synthesize unified wrapper!
	has_start := false
	start_func: u32 = 0
	if len(start_funcs) == 1 {
		has_start = true
		start_func = start_funcs[0]
	} else if len(start_funcs) >= 2 {
		vv_raw := []u8{0x60, 0x00, 0x00}
		vv_ti: u32 = 0
		found_vv := false
		for t, idx in fused_types {
			if bytes.equal(t.raw, vv_raw) {
				vv_ti = u32(idx)
				found_vv = true
				break
			}
		}
		if !found_vv {
			vv_ti = u32(len(fused_types))
			append(&fused_types, Func_Type{raw = vv_raw})
		}
		sb := make([dynamic]u8, 0, 2 + len(start_funcs) * 3)
		write_byte(&sb, 0x00) // 0 locals
		for sf in start_funcs {
			write_byte(&sb, 0x10) // call
			write_uleb32(&sb, sf)
		}
		write_byte(&sb, 0x0B) // end
		append(&alloc_bufs, sb[:])
		start_func = next_func
		append(&fused_func_types, vv_ti)
		append(&fused_codes, sb[:])
		next_func += 1
		has_start = true
	}

	// 8. Merge Exports (explicit --prefixes OR collision-only auto-prefix `m<k>_`).
	export_name_counts := make(map[string]int)
	defer delete(export_name_counts)
	for m in modules {
		for ex in m.exports {
			export_name_counts[ex.name] += 1
		}
	}

	fused_exports := make([dynamic]Export)
	defer delete(fused_exports)
	used_export_names := make(map[string]bool)
	defer delete(used_export_names)

	for m, mi in modules {
		explicit_prefix := opts.prefixes[mi] if mi < len(opts.prefixes) else ""
		for ex in m.exports {
			new_idx := ex.index
			switch ex.kind {
			case .Func:   new_idx = func_maps[mi][ex.index]
			case .Table:  new_idx = table_maps[mi][ex.index]
			case .Memory: new_idx = mem_maps[mi][ex.index]
			case .Global: new_idx = global_maps[mi][ex.index]
			case .Tag:    new_idx = tag_maps[mi][ex.index]
			}

			out_name: string
			if len(explicit_prefix) > 0 {
				out_name = fuse_make_prefix_name(explicit_prefix, ex.name)
				append(&alloc_strs, out_name)
			} else if export_name_counts[ex.name] > 1 || used_export_names[ex.name] {
				out_name = fuse_make_auto_prefix(mi, ex.name)
				append(&alloc_strs, out_name)
			} else {
				out_name = ex.name
			}
			// Guarantee uniqueness even if an explicit prefix collided with another module's raw name.
			for used_export_names[out_name] {
				out_name = fuse_make_auto_prefix(mi, out_name)
				append(&alloc_strs, out_name)
			}
			used_export_names[out_name] = true
			append(&fused_exports, Export{name = out_name, kind = ex.kind, index = new_idx})
		}
	}
	rep.exports_count = len(fused_exports)

	fused_mod: Module
	fused_mod.types = fused_types
	fused_mod.imports = fused_imports
	fused_mod.imp_func_types = make([dynamic]u32, 0, int(imp_func_idx))
	defer delete(fused_mod.imp_func_types)
	for imp in fused_imports {
		if imp.kind == .Func { append(&fused_mod.imp_func_types, imp.type_idx) }
	}
	fused_mod.n_func_imports = imp_func_idx
	fused_mod.n_table_imports = imp_table_idx
	fused_mod.n_memory_imports = imp_mem_idx
	fused_mod.n_global_imports = imp_global_idx
	fused_mod.n_tag_imports = imp_tag_idx
	fused_mod.func_types = fused_func_types
	fused_mod.tables = fused_tables
	fused_mod.has_memory = total_def_mems > 0
	fused_mod.memory_raw = fused_mem_buf[:]
	fused_mod.tags = fused_tags
	fused_mod.globals = fused_globals
	fused_mod.exports = fused_exports
	fused_mod.has_start = has_start
	fused_mod.start_func = start_func
	fused_mod.elems = fused_elems
	fused_mod.has_data_count = any_data_count
	fused_mod.data_count = u32(len(fused_datas))
	fused_mod.codes = fused_codes
	fused_mod.datas = fused_datas
	fused_mod.total_bytes = rep.sum_input_bytes

	// 9. Optional cross-language optimization pass: --icf=safe + --opt + --trim-data-zeros + --reorder-funcs!
	if opts.run_opt {
		// Encode and re-parse cleanly so shake_module sees canonical section slices (zero aliased memory).
		raw_fused := encode_module(&fused_mod)
		defer delete(raw_fused)
		pm, perr := parse_module(raw_fused)
		if perr != .None { return nil, rep, perr }
		defer module_destroy(&pm)

		sopts := Shake_Options{
			prune_indirect_by_sig = true,
			trim_data_zeros       = true,
			icf_mode              = .Safe,
			keep_memory_export    = true,
			strip_custom          = opts.strip_custom,
			opt                   = true,
			reorder_funcs         = true,
		}
		out_bytes, srep, serr := shake_module(&pm, sopts, allocator)
		if serr != .None { return nil, rep, serr }
		rep.out_bytes = len(out_bytes)
		rep.kept_funcs = srep.kept_funcs
		rep.icf_folded_funcs = srep.icf_folded_funcs
		rep.icf_saved_bytes = srep.icf_saved_code_bytes
		rep.opt_bytes_saved = srep.opt_bytes_saved
		return out_bytes, rep, .None
	}

	out_bytes := encode_module(&fused_mod, allocator)
	rep.out_bytes = len(out_bytes)
	rep.kept_funcs = len(fused_codes)
	return out_bytes, rep, .None
}
