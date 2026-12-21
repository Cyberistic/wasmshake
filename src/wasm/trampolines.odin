package wasm

// Cloudflare Workers Pre-Compiled Callback Trampoline Pool (`--cf-trampolines`).
//
// Eliminates runtime `WebAssembly.Module()` synthesis (e.g. Emscripten's
// `addFunction` / `convertJsFunctionToWasm`, the blocker that forced `dot-do/pglite`
// to fork Postgres from C source) at the binary level:
//   - Inspects `table 0` (indirect funcref table). When present, reserves a compact
//     pool of trampoline slots at the END of table 0 (never shifting any existing slot!).
//     When absent, creates an exported `funcref` table (`__indirect_function_table`)
//     only when `force_create_table` is true.
//   - For each Emscripten signature `S` with `K` slots (e.g. `vi:4`, `iii:4`):
//       * Adds ONE import `__ws_cb.invoke_<S>(slot_idx: i32, params...) -> ret`
//       * Adds `K` tiny defined trampoline functions (~8 bytes each):
//           i32.const <slot_idx>; local.get 0 ...; call $__ws_cb_invoke_<S>; end
//       * Populates the reserved table slots via a single active `elem` segment.

import "core:bytes"
import "core:strconv"
import "core:strings"

DEFAULT_CF_TRAMPOLINE_SPEC :: "v:2,vi:4,vii:4,viii:2,ii:4,iii:4,iiii:2"

Trampoline_Spec_Entry :: struct {
	sig:   string,
	count: u32,
}

Trampoline_Slot_Range :: struct {
	sig:       string,
	base_slot: u32,
	count:     u32,
}

Cf_Trampoline_Options :: struct {
	spec:               string, // empty => DEFAULT_CF_TRAMPOLINE_SPEC
	force_create_table: bool,   // create exported `__indirect_function_table` when no table exists
}

Cf_Trampoline_Report :: struct {
	applied:       bool,
	created_table: bool,
	orig_bytes:    int,
	out_bytes:     int,
	base_slot:     u32,
	total_slots:   u32,
	added_imports: int,
	added_funcs:   int,
	ranges:        [dynamic]Trampoline_Slot_Range,
}

cf_trampoline_report_destroy :: proc(r: ^Cf_Trampoline_Report) {
	for rg in r.ranges {
		delete(rg.sig)
	}
	delete(r.ranges)
	r^ = {}
}

@(private="file")
sig_char_to_valtype :: proc(ch: u8) -> (u8, bool) {
	switch ch {
	case 'i': return 0x7F, true // i32
	case 'j': return 0x7E, true // i64
	case 'f': return 0x7D, true // f32
	case 'd': return 0x7C, true // f64
	}
	return 0, false
}

// Parse Emscripten-style trampoline pool spec: "v:2,vi:4,vii:4,iii:4".
// First char of each signature is return type ('v','i','j','f','d'); remaining chars are params.
parse_cf_trampoline_spec :: proc(raw_spec: string, allocator := context.allocator) -> ([dynamic]Trampoline_Spec_Entry, Error) {
	context.allocator = allocator
	spec := strings.trim_space(raw_spec)
	if len(spec) == 0 {
		spec = DEFAULT_CF_TRAMPOLINE_SPEC
	}

	entries := make([dynamic]Trampoline_Spec_Entry)
	it := spec
	for part in strings.split_iterator(&it, ",") {
		item := strings.trim_space(part)
		if len(item) == 0 { continue }

		colon := strings.index_byte(item, ':')
		if colon <= 0 || colon + 1 >= len(item) {
			delete(entries)
			return nil, .Invalid_Type
		}
		sig := strings.trim_space(item[:colon])
		cnt_str := strings.trim_space(item[colon + 1:])
		if len(sig) == 0 || len(sig) > 32 {
			delete(entries)
			return nil, .Invalid_Type
		}
		// Validate return char (index 0) and param chars (index 1..).
		if sig[0] != 'v' {
			if _, ok := sig_char_to_valtype(sig[0]); !ok {
				delete(entries)
				return nil, .Invalid_Type
			}
		}
		for k in 1 ..< len(sig) {
			if _, ok := sig_char_to_valtype(sig[k]); !ok {
				delete(entries)
				return nil, .Invalid_Type
			}
		}
		cnt, ok := strconv.parse_uint(cnt_str)
		if !ok || cnt == 0 || cnt > 4096 {
			delete(entries)
			return nil, .Invalid_Type
		}

		merged := false
		for &ex in entries {
			if ex.sig == sig {
				ex.count += u32(cnt)
				merged = true
				break
			}
		}
		if !merged {
			append(&entries, Trampoline_Spec_Entry{sig = sig, count = u32(cnt)})
		}
	}

	if len(entries) == 0 {
		delete(entries)
		return nil, .Invalid_Type
	}
	return entries, .None
}

@(private="file")
encode_func_type_raw :: proc(params: []u8, results: []u8, allocator := context.allocator) -> []u8 {
	buf := make([dynamic]u8, 0, 4 + len(params) + len(results), allocator)
	write_byte(&buf, 0x60)
	write_uleb32(&buf, u32(len(params)))
	write_bytes(&buf, params)
	write_uleb32(&buf, u32(len(results)))
	write_bytes(&buf, results)
	return buf[:]
}

@(private="file")
find_or_add_func_type :: proc(
	types: ^[dynamic]Func_Type,
	alloc_bufs: ^[dynamic][]u8,
	params: []u8,
	results: []u8,
) -> u32 {
	raw := encode_func_type_raw(params, results)
	for t, i in types^ {
		if bytes.equal(t.raw, raw) {
			delete(raw)
			return u32(i)
		}
	}
	append(alloc_bufs, raw)
	// Slice params & results directly inside raw for consistency.
	r := reader_init(raw[1:])
	np, _ := read_uleb32(&r)
	pstart := 1 + r.pos
	pend := pstart + int(np)
	r2 := reader_init(raw[pend:])
	nr, _ := read_uleb32(&r2)
	rstart := pend + r2.pos
	rend := rstart + int(nr)
	idx := u32(len(types^))
	append(types, Func_Type{
		raw     = raw,
		params  = raw[pstart:pend],
		results = raw[rstart:rend],
	})
	return idx
}

@(private="file")
encode_table_limits :: proc(buf: ^[dynamic]u8, flags: u8, min_v: u64, max_v: u64, has_max: bool) {
	write_byte(buf, flags)
	is64 := (flags & 0x04) != 0
	if is64 {
		write_uleb64(buf, min_v)
		if has_max { write_uleb64(buf, max_v) }
	} else {
		write_uleb32(buf, u32(min_v))
		if has_max { write_uleb32(buf, u32(max_v)) }
	}
}

// Write the `trampolines` JSON object:
// {"baseSlot":4,"totalSlots":22,"createdTable":false,"sigs":{"v":{"baseSlot":4,"count":2},...}}
write_trampolines_json :: proc(b: ^[dynamic]u8, rep: ^Cf_Trampoline_Report) {
	app_str :: proc(buf: ^[dynamic]u8, s: string) { append(buf, ..transmute([]u8)s) }
	app_u32 :: proc(buf: ^[dynamic]u8, v: u32) {
		if v == 0 { append(buf, '0'); return }
		tmp: [16]u8
		n := v
		i := 0
		for n > 0 { tmp[i] = u8('0' + (n % 10)); n /= 10; i += 1 }
		for j := i - 1; j >= 0; j -= 1 { append(buf, tmp[j]) }
	}
	app_str(b, `{"baseSlot":`)
	app_u32(b, rep.base_slot)
	app_str(b, `,"totalSlots":`)
	app_u32(b, rep.total_slots)
	app_str(b, `,"createdTable":`)
	app_str(b, "true" if rep.created_table else "false")
	app_str(b, `,"sigs":{`)
	for rg, i in rep.ranges {
		if i > 0 { append(b, ',') }
		append(b, '"')
		app_str(b, rg.sig)
		app_str(b, `":{"baseSlot":`)
		app_u32(b, rg.base_slot)
		app_str(b, `,"count":`)
		app_u32(b, rg.count)
		append(b, '}')
	}
	app_str(b, `}}`)
}

// Inject a pre-compiled Cloudflare Workers callback trampoline pool into `m`.
// Preserves every existing table slot index (0 shift!) by appending slots at the end of table 0.
inject_cf_trampolines :: proc(
	m: ^Module,
	opts := Cf_Trampoline_Options{},
	allocator := context.allocator,
) -> (out_bytes: []u8, rep: Cf_Trampoline_Report, err: Error) {
	rep.orig_bytes = m.total_bytes

	entries, perr := parse_cf_trampoline_spec(opts.spec)
	if perr != .None {
		return nil, rep, perr
	}
	defer delete(entries)

	total_slots: u32 = 0
	for e in entries {
		total_slots += e.count
	}
	if total_slots == 0 {
		out_bytes = encode_module(m, allocator)
		rep.out_bytes = len(out_bytes)
		return out_bytes, rep, .None
	}

	// Inspect table 0 (imported or defined).
	has_table0 := m.n_table_imports > 0 || len(m.tables) > 0
	if !has_table0 && !opts.force_create_table {
		out_bytes = encode_module(m, allocator)
		rep.out_bytes = len(out_bytes)
		return out_bytes, rep, .None
	}

	tbl0_is_imported := m.n_table_imports > 0
	tbl0_imp_idx := -1
	tbl0_flags: u8 = 0
	tbl0_min: u64 = 0
	tbl0_max: u64 = 0
	tbl0_has_max := false
	tbl0_reftype: []u8 = {0x70}

	if has_table0 {
		if tbl0_is_imported {
			for imp, ii in m.imports {
				if imp.kind == .Table {
					tbl0_imp_idx = ii
					r := reader_init(imp.raw_desc)
					rt_start := r.pos
					if verr := skip_valtype(&r); verr != .None { return nil, rep, verr }
					tbl0_reftype = imp.raw_desc[rt_start:r.pos]
					fl, mn, mx, hm, lerr := read_limits(&r)
					if lerr != .None { return nil, rep, lerr }
					tbl0_flags = fl
					tbl0_min = mn
					tbl0_max = mx
					tbl0_has_max = hm
					break
				}
			}
		} else {
			t0 := m.tables[0]
			tbl0_reftype = t0.reftype
			tbl0_flags = t0.flags
			tbl0_min = t0.min
			tbl0_max = t0.max
			tbl0_has_max = t0.has_max
		}

		// Require funcref (0x70) for indirect callback table.
		if len(tbl0_reftype) != 1 || tbl0_reftype[0] != 0x70 {
			if !opts.force_create_table {
				out_bytes = encode_module(m, allocator)
				rep.out_bytes = len(out_bytes)
				return out_bytes, rep, .None
			}
			return nil, rep, .Invalid_Type
		}
	}

	// Compute max active element end on table 0 so we never overwrite an existing slot.
	max_elem_end: u64 = 0
	for seg in m.elems {
		is_t0_active := seg.flags == 0 || seg.flags == 4 || ((seg.flags == 2 || seg.flags == 6) && seg.table_idx == 0)
		if !is_t0_active { continue }
		if off, ok := eval_const_i32_expr(seg.offset_expr); ok && off >= 0 {
			n_items := u64(len(seg.func_indices)) if seg.flags <= 3 else u64(len(seg.exprs))
			end := u64(off) + n_items
			if end > max_elem_end { max_elem_end = end }
		}
	}

	// Reserve slot 0 as null callback pointer (Emscripten/C convention); never shift existing slots.
	base_u64 := max(tbl0_min, max_elem_end)
	if base_u64 == 0 { base_u64 = 1 }
	base_slot := u32(base_u64)
	new_min := base_u64 + u64(total_slots)
	new_max := tbl0_max
	if tbl0_has_max && new_min > new_max {
		new_max = new_min
	}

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

	out_mod: Module
	out_mod.has_memory = m.has_memory
	out_mod.memory_raw = m.memory_raw
	out_mod.has_data_count = m.has_data_count
	out_mod.data_count = m.data_count

	// 1. Types: copy existing + ensure fn_type and imp_type exist for every signature.
	new_types := make([dynamic]Func_Type, len(m.types))
	defer delete(new_types)
	copy(new_types[:], m.types[:])

	n_sigs := len(entries)
	fn_type_idxs := make([]u32, n_sigs)
	defer delete(fn_type_idxs)
	imp_type_idxs := make([]u32, n_sigs)
	defer delete(imp_type_idxs)

	for e, ei in entries {
		n_params := len(e.sig) - 1
		params := make([]u8, n_params)
		imp_params := make([]u8, 1 + n_params)
		imp_params[0] = 0x7F // slot_idx: i32
		for p in 0 ..< n_params {
			vt, _ := sig_char_to_valtype(e.sig[1 + p])
			params[p] = vt
			imp_params[1 + p] = vt
		}
		res_buf: [1]u8
		results: []u8 = nil
		if e.sig[0] != 'v' {
			rvt, _ := sig_char_to_valtype(e.sig[0])
			res_buf[0] = rvt
			results = res_buf[:]
		}
		fn_type_idxs[ei] = find_or_add_func_type(&new_types, &alloc_bufs, params, results)
		imp_type_idxs[ei] = find_or_add_func_type(&new_types, &alloc_bufs, imp_params, results)
		delete(params)
		delete(imp_params)
	}
	out_mod.types = new_types

	// 2. Imports: copy existing (updating imported table 0 limits if applicable) + append __ws_cb.invoke_<S>.
	new_imports := make([dynamic]Import, 0, len(m.imports) + n_sigs)
	defer delete(new_imports)
	for imp, ii in m.imports {
		nimp := imp
		if tbl0_is_imported && ii == tbl0_imp_idx {
			dbuf := make([dynamic]u8, 0, 16)
			write_bytes(&dbuf, tbl0_reftype)
			encode_table_limits(&dbuf, tbl0_flags, new_min, new_max, tbl0_has_max)
			append(&alloc_bufs, dbuf[:])
			nimp.raw_desc = dbuf[:]
		}
		append(&new_imports, nimp)
	}

	invoke_fidxs := make([]u32, n_sigs)
	defer delete(invoke_fidxs)
	for e, ei in entries {
		fname_buf := make([dynamic]u8, 0, 7 + len(e.sig))
		append(&fname_buf, ..transmute([]u8)string("invoke_"))
		append(&fname_buf, ..transmute([]u8)e.sig)
		fname := string(fname_buf[:])
		append(&alloc_strs, fname)
		invoke_fidxs[ei] = m.n_func_imports + u32(ei)
		append(&new_imports, Import{
			module_name = "__ws_cb",
			field_name  = fname,
			kind        = .Func,
			type_idx    = imp_type_idxs[ei],
		})
	}
	out_mod.imports = new_imports
	out_mod.n_func_imports = m.n_func_imports + u32(n_sigs)

	// Function index remap: existing imported funcs unchanged; existing defined funcs shift by +n_sigs.
	old_total_funcs := int(total_func_count(m))
	func_map := make([]u32, old_total_funcs)
	defer delete(func_map)
	for fi in 0 ..< old_total_funcs {
		if u32(fi) < m.n_func_imports {
			func_map[fi] = u32(fi)
		} else {
			func_map[fi] = u32(fi) + u32(n_sigs)
		}
	}
	remap := Index_Remap{func_map = func_map}

	// 3. Tables: create or grow table 0; rewrite init_expr if present.
	new_tables := make([dynamic]Table_Def, 0, max(len(m.tables), 1))
	defer delete(new_tables)
	if !has_table0 {
		tbuf := make([dynamic]u8, 0, 8)
		write_byte(&tbuf, 0x70) // funcref
		encode_table_limits(&tbuf, 0x00, new_min, 0, false)
		append(&alloc_bufs, tbuf[:])
		append(&new_tables, Table_Def{
			reftype = []u8{0x70},
			flags   = 0x00,
			min     = new_min,
			raw     = tbuf[:],
		})
		rep.created_table = true
	} else {
		for tbl, ti in m.tables {
			ntbl := tbl
			need_rebuild := (!tbl0_is_imported && ti == 0) || tbl.has_init
			if need_rebuild {
				tbuf := make([dynamic]u8, 0, len(tbl.raw) + 8)
				if tbl.has_init {
					write_byte(&tbuf, 0x40)
					write_byte(&tbuf, 0x00)
				}
				write_bytes(&tbuf, tbl.reftype)
				if !tbl0_is_imported && ti == 0 {
					encode_table_limits(&tbuf, tbl.flags, new_min, new_max, tbl.has_max)
					ntbl.min = new_min
					ntbl.max = new_max
				} else {
					encode_table_limits(&tbuf, tbl.flags, tbl.min, tbl.max, tbl.has_max)
				}
				if tbl.has_init {
					nie, ierr := rewrite_const_expr(tbl.init_expr, &remap)
					if ierr != .None {
						delete(tbuf)
						return nil, rep, ierr
					}
					write_bytes(&tbuf, nie)
					delete(nie)
				}
				append(&alloc_bufs, tbuf[:])
				ntbl.raw = tbuf[:]
			}
			append(&new_tables, ntbl)
		}
	}
	out_mod.tables = new_tables

	// 4. Tags (unchanged).
	out_mod.tags = m.tags

	// 5. Globals: rewrite init_expr (may contain ref.func).
	new_globals := make([dynamic]Global_Def, 0, len(m.globals))
	defer delete(new_globals)
	for g in m.globals {
		ng := g
		nie, gerr := rewrite_const_expr(g.init_expr, &remap)
		if gerr != .None { return nil, rep, gerr }
		append(&alloc_bufs, nie)
		ng.init_expr = nie
		append(&new_globals, ng)
	}
	out_mod.globals = new_globals

	// 6. Exports: remap .Func exports + export created table if needed.
	new_exports := make([dynamic]Export, 0, len(m.exports) + 1)
	defer delete(new_exports)
	for ex in m.exports {
		nex := ex
		if nex.kind == .Func && int(nex.index) < len(func_map) {
			nex.index = func_map[nex.index]
		}
		append(&new_exports, nex)
	}
	if rep.created_table {
		append(&new_exports, Export{
			name  = "__indirect_function_table",
			kind  = .Table,
			index = 0,
		})
	}
	out_mod.exports = new_exports

	// 7. Start function.
	if m.has_start {
		out_mod.has_start = true
		out_mod.start_func = func_map[m.start_func] if int(m.start_func) < len(func_map) else m.start_func
	}

	// 8. Function types & Code bodies: remap existing defined funcs, then append trampoline funcs.
	new_func_types := make([dynamic]u32, 0, len(m.func_types) + int(total_slots))
	defer delete(new_func_types)
	new_codes := make([dynamic][]u8, 0, len(m.codes) + int(total_slots))
	defer delete(new_codes)

	for ti in m.func_types {
		append(&new_func_types, ti)
	}
	for body in m.codes {
		rbody, rerr := rewrite_code_body(body, &remap)
		if rerr != .None { return nil, rep, rerr }
		append(&alloc_bufs, rbody)
		append(&new_codes, rbody)
	}

	tramp_fidxs := make([dynamic]u32, 0, int(total_slots))
	rep.ranges = make([dynamic]Trampoline_Slot_Range, 0, n_sigs, allocator)
	cur_slot := base_slot
	for e, ei in entries {
		append(&rep.ranges, Trampoline_Slot_Range{
			sig       = strings.clone(e.sig, allocator),
			base_slot = cur_slot,
			count     = e.count,
		})
		n_params := len(e.sig) - 1
		for j in 0 ..< e.count {
			slot := cur_slot + j
			fidx := out_mod.n_func_imports + u32(len(new_func_types))
			append(&new_func_types, fn_type_idxs[ei])

			body := make([dynamic]u8, 0, 10 + 2 * n_params)
			write_byte(&body, 0x00) // 0 local declarations
			write_byte(&body, 0x41) // i32.const <slot>
			write_sleb32(&body, i32(slot))
			for p in 0 ..< n_params {
				write_byte(&body, 0x20) // local.get <p>
				write_uleb32(&body, u32(p))
			}
			write_byte(&body, 0x10) // call $__ws_cb.invoke_<sig>
			write_uleb32(&body, invoke_fidxs[ei])
			write_byte(&body, 0x0B) // end
			append(&alloc_bufs, body[:])
			append(&new_codes, body[:])
			append(&tramp_fidxs, fidx)
		}
		cur_slot += e.count
	}
	out_mod.func_types = new_func_types
	out_mod.codes = new_codes

	// 9. Elements: remap existing elem segments + append 1 compact active elem for trampolines.
	new_elems := make([dynamic]Elem_Segment, 0, len(m.elems) + 1)
	defer {
		for &e in new_elems {
			delete(e.func_indices)
			delete(e.exprs)
		}
		delete(new_elems)
	}
	for seg in m.elems {
		nseg := Elem_Segment{
			flags     = seg.flags,
			table_idx = seg.table_idx,
			elem_kind = seg.elem_kind,
			ref_type  = seg.ref_type,
		}
		if len(seg.offset_expr) > 0 {
			ne, oerr := rewrite_const_expr(seg.offset_expr, &remap)
			if oerr != .None {
				delete(tramp_fidxs)
				cf_trampoline_report_destroy(&rep)
				return nil, rep, oerr
			}
			append(&alloc_bufs, ne)
			nseg.offset_expr = ne
		}
		if seg.flags <= 3 {
			nseg.func_indices = make([dynamic]u32, len(seg.func_indices))
			for fi, k in seg.func_indices {
				nseg.func_indices[k] = func_map[fi] if int(fi) < len(func_map) else fi
			}
		} else {
			nseg.exprs = make([dynamic][]u8, 0, len(seg.exprs))
			for ex in seg.exprs {
				rex, eerr := rewrite_const_expr(ex, &remap)
				if eerr != .None {
					delete(tramp_fidxs)
					cf_trampoline_report_destroy(&rep)
					return nil, rep, eerr
				}
				append(&alloc_bufs, rex)
				append(&nseg.exprs, rex)
			}
		}
		append(&new_elems, nseg)
	}

	off_buf := make([dynamic]u8, 0, 7)
	write_byte(&off_buf, 0x41)
	write_sleb32(&off_buf, i32(base_slot))
	write_byte(&off_buf, 0x0B)
	append(&alloc_bufs, off_buf[:])
	append(&new_elems, Elem_Segment{
		flags        = 0,
		table_idx    = 0,
		offset_expr  = off_buf[:],
		func_indices = tramp_fidxs,
	})
	out_mod.elems = new_elems

	// 10. Datas (unchanged).
	out_mod.datas = m.datas

	// 11. Custom sections: remap "name" subsection func indices if present.
	new_customs := make([dynamic]Custom_Section, 0, len(m.customs))
	defer delete(new_customs)
	if len(m.customs) > 0 {
		all_live := make([]bool, old_total_funcs)
		defer delete(all_live)
		for k in 0 ..< old_total_funcs { all_live[k] = true }
		for c in m.customs {
			if c.name == "name" {
				rn := rewrite_name_section(c.payload, all_live, func_map, false)
				append(&alloc_bufs, rn)
				append(&new_customs, Custom_Section{name = "name", raw_full = rn})
			} else {
				append(&new_customs, c)
			}
		}
	}
	out_mod.customs = new_customs
	out_mod.total_bytes = m.total_bytes + int(total_slots) * 16 + 256

	out_bytes = encode_module(&out_mod, allocator)
	rep.applied = true
	rep.out_bytes = len(out_bytes)
	rep.base_slot = base_slot
	rep.total_slots = total_slots
	rep.added_imports = n_sigs
	rep.added_funcs = int(total_slots)
	return out_bytes, rep, .None
}
