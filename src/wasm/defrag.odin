package wasm

// Frontier 1 (v0.7.0): Linear-Memory Defragmentation & RAM Compaction (`wasmshake defrag`).
//
// Two complementary RAM-compaction engines:
//   1. Relocation-Exact `.data` Compaction (`--defrag-relocs`):
//      On `--emit-relocs` binaries, computes coupled 3-way live DATA symbols, merges
//      overlapping/aliased symbols into atomic alignment-preserving clusters (1..16B),
//      packs them tightly from a low aligned base, rewrites EVERY R_WASM_MEMORY_ADDR_*
//      relocation in reloc.CODE / reloc.DATA / reloc.GLOBAL (preserving addends), updates
//      __data_end / __heap_base (and __stack_pointer if requested), lowers memory[0].min
//      pages tightly, and strips relocs cleanly.
//   2. Dynamic Working-Set Memory Min-Page Tightening (`--shrink-memory-min=<pages|auto>`):
//      Tightens bloated initial `memory[0].min` reservations on stripped binaries using
//      active data bounds and/or `--trace-mem-hwm` profile data (keeping `max` growable).

import "core:encoding/endian"
import "core:slice"
import "core:strings"

Defrag_Options :: struct {
	defrag_relocs:         bool,
	shrink_memory_min:     int,      // -1 = disabled, 0 = auto, >0 = explicit page floor
	stack_size:            int,      // >0 = override stack size (aligned to 16B) for stack-first reloc defrag
	data_base:             int,      // >0 = explicit compacted data base address
	has_profile:           bool,
	profile_mem_hwm:       u32,      // from --profile mem_hwm.max_addr
	exports:               []string, // optional export filter (also shakes dead funcs after reloc defrag)
	prune_indirect_by_sig: bool,
	closed_tables:         bool,
	trim_data_zeros:       bool,
	opt:                   bool,
	strip_custom:          bool,
}

Defrag_Report :: struct {
	orig_bytes:          int,
	out_bytes:           int,
	orig_mem_min:        u64,
	out_mem_min:         u64,
	orig_mem_bytes:      u64,
	out_mem_bytes:       u64,
	orig_data_span:      u64,
	out_data_span:       u64,
	live_data_syms:      int,
	dead_data_syms:      int,
	clusters_packed:     int,
	code_relocs_fixed:   int,
	data_relocs_fixed:   int,
	global_relocs_fixed: int,
	globals_updated:     int,
	relocs_defragged:    bool,
	mem_min_shrunk:      bool,
}

@(private="file")
Defrag_Sym :: struct {
	kind:    Link_Sym_Kind,
	defined: bool,
	name:    string,
	index:   u32,
	seg:     u32,
	off:     u32,
	size:    u32,
}

@(private="file")
Reloc_Entry :: struct {
	rtype:   u8,
	offset:  u32,
	sym_idx: u32,
	addend:  i64,
}

@(private="file")
Data_Cluster :: struct {
	seg:      u32,
	start:    u32, // offset within segment
	end:      u32, // exclusive offset within segment
	align:    u32, // 1, 2, 4, 8, or 16
	new_addr: u32,
}

@(private="file")
defrag_reloc_has_addend :: proc(rtype: u8) -> bool {
	switch rtype {
	case 3, 4, 5, 8, 9, 11, 14, 15, 16, 17, 21, 22, 23, 25:
		return true
	}
	return false
}

@(private="file")
defrag_is_mem_addr_reloc :: proc(rtype: u8) -> bool {
	switch rtype {
	case 3, 4, 5, 11, 14, 15, 16, 17:
		return true
	}
	return false
}

@(private="file")
align_up_u32 :: proc(v: u32, align: u32) -> u32 {
	if align <= 1 { return v }
	return (v + align - 1) & ~(align - 1)
}

@(private="file")
natural_align_u32 :: proc(addr: u32) -> u32 {
	if addr == 0 { return 16 }
	lsb := addr & (~addr + 1)
	if lsb >= 16 { return 16 }
	if lsb >= 8  { return 8 }
	if lsb >= 4  { return 4 }
	if lsb >= 2  { return 2 }
	return 1
}

@(private="file")
parse_linking_syms_named :: proc(payload: []u8, syms: ^[dynamic]Defrag_Sym) -> bool {
	r := reader_init(payload)
	ver, verr := read_uleb32(&r)
	if verr != .None || ver != 2 { return false }

	found_symtab := false
	for reader_remaining(&r) > 0 {
		sub_id, e1 := read_byte(&r)
		if e1 != .None { return false }
		sub_len, e2 := read_uleb32(&r)
		if e2 != .None { return false }
		sub_bytes, e3 := read_bytes(&r, int(sub_len))
		if e3 != .None { return false }

		if sub_id == 8 { // WASM_SYMBOL_TABLE
			found_symtab = true
			sr := reader_init(sub_bytes)
			cnt, ce := read_uleb32(&sr)
			if ce != .None { return false }
			reserve(syms, bounded_cap(cnt, reader_remaining(&sr), 3))
			for _ in 0 ..< cnt {
				kb, ke := read_byte(&sr)
				if ke != .None { return false }
				flags, fe := read_uleb32(&sr)
				if fe != .None { return false }
				is_undef := (flags & 0x10) != 0
				is_explicit := (flags & 0x40) != 0
				sym := Defrag_Sym{kind = Link_Sym_Kind(kb), defined = !is_undef}
				switch kb {
				case 1: // SYMTAB_DATA
					nm, ne := read_name(&sr)
					if ne != .None { return false }
					sym.name = nm
					if !is_undef {
						seg, e_s := read_uleb32(&sr)
						off, e_o := read_uleb32(&sr)
						sz, e_z := read_uleb32(&sr)
						if e_s != .None || e_o != .None || e_z != .None { return false }
						sym.seg = seg
						sym.off = off
						sym.size = sz
					}
				case 3: // SYMTAB_SECTION
					idx, se := read_uleb32(&sr)
					if se != .None { return false }
					sym.index = idx
				case 0, 2, 4, 5:
					idx, ie := read_uleb32(&sr)
					if ie != .None { return false }
					sym.index = idx
					if !is_undef || is_explicit {
						nm, ne := read_name(&sr)
						if ne != .None { return false }
						sym.name = nm
					}
				case:
					return false
				}
				append(syms, sym)
			}
		}
	}
	return found_symtab
}

@(private="file")
parse_reloc_section :: proc(payload: []u8, out: ^[dynamic]Reloc_Entry) -> bool {
	r := reader_init(payload)
	_, e0 := read_uleb32(&r) // target section index
	cnt, e1 := read_uleb32(&r)
	if e0 != .None || e1 != .None { return false }
	reserve(out, bounded_cap(cnt, reader_remaining(&r), 3))
	for _ in 0 ..< cnt {
		rt, er := read_byte(&r)
		off, eo := read_uleb32(&r)
		si, es := read_uleb32(&r)
		if er != .None || eo != .None || es != .None { return false }
		addend: i64 = 0
		if defrag_reloc_has_addend(rt) {
			a, ea := read_sleb64(&r)
			if ea != .None { return false }
			addend = a
		}
		append(out, Reloc_Entry{rtype = rt, offset = off, sym_idx = si, addend = addend})
	}
	return true
}

@(private="package")
read_memory0_limits :: proc(m: ^Module) -> (is_import: bool, flags: u8, min_p: u64, max_p: u64, has_max: bool, ok: bool) {
	if m.n_memory_imports > 0 {
		for imp in m.imports {
			if imp.kind == .Memory {
				r := reader_init(imp.raw_desc)
				fl, mn, mx, hm, err := read_limits(&r)
				if err != .None { return true, 0, 0, 0, false, false }
				return true, fl, mn, mx, hm, true
			}
		}
	}
	if m.has_memory && len(m.memory_raw) > 0 {
		r := reader_init(m.memory_raw)
		cnt, ce := read_uleb32(&r)
		if ce != .None || cnt == 0 { return false, 0, 0, 0, false, false }
		fl, mn, mx, hm, err := read_limits(&r)
		if err != .None { return false, 0, 0, 0, false, false }
		return false, fl, mn, mx, hm, true
	}
	return false, 0, 0, 0, false, false
}

@(private="file")
encode_limits_buf :: proc(buf: ^[dynamic]u8, flags: u8, min_p: u64, max_p: u64, has_max: bool) {
	write_byte(buf, flags)
	is64 := (flags & 0x04) != 0
	if is64 {
		write_uleb64(buf, min_p)
		if has_max { write_uleb64(buf, max_p) }
	} else {
		write_uleb32(buf, u32(min_p))
		if has_max { write_uleb32(buf, u32(max_p)) }
	}
}

@(private="file")
rewrite_memory0_min :: proc(m: ^Module, new_min: u64, alloc_bufs: ^[dynamic][]u8) -> bool {
	is_imp, flags, orig_min, max_p, has_max, ok := read_memory0_limits(m)
	if !ok || new_min >= orig_min { return false }
	actual_max := max_p
	if has_max && actual_max < new_min {
		actual_max = new_min
	}
	if is_imp {
		for &imp in m.imports {
			if imp.kind == .Memory {
				b := make([dynamic]u8, 0, 16)
				encode_limits_buf(&b, flags, new_min, actual_max, has_max)
				imp.raw_desc = b[:]
				append(alloc_bufs, b[:])
				return true
			}
		}
		return false
	}
	// Defined memory section: rewrite memory 0 and keep any additional memories intact.
	r := reader_init(m.memory_raw)
	cnt, ce := read_uleb32(&r)
	if ce != .None || cnt == 0 { return false }
	_, _, _, _, lerr := read_limits(&r)
	if lerr != .None { return false }
	rest := m.memory_raw[r.pos:]

	b := make([dynamic]u8, 0, len(m.memory_raw) + 8)
	write_uleb32(&b, cnt)
	encode_limits_buf(&b, flags, new_min, actual_max, has_max)
	write_bytes(&b, rest)
	m.memory_raw = b[:]
	append(alloc_bufs, b[:])
	return true
}

@(private="package")
compute_active_data_bounds :: proc(m: ^Module) -> (min_addr: u64, max_addr: u64, has_active: bool) {
	first := true
	for d in m.datas {
		if d.flags != 0 && !(d.flags == 2 && d.mem_idx == 0) { continue }
		if len(d.bytes) == 0 { continue }
		off_i32, ok := eval_const_i32_expr(d.offset_expr)
		if !ok { continue }
		s := u64(u32(off_i32))
		e := s + u64(len(d.bytes))
		if first {
			min_addr = s
			max_addr = e
			first = false
		} else {
			if s < min_addr { min_addr = s }
			if e > max_addr { max_addr = e }
		}
	}
	return min_addr, max_addr, !first
}

@(private="file")
write_padded_uleb32 :: proc(dst: []u8, val: u32, width: int) -> bool {
	if width <= 0 || width > 5 { return false }
	v := val
	for i in 0 ..< width {
		b := u8(v & 0x7f)
		v >>= 7
		if i < width - 1 { b |= 0x80 }
		dst[i] = b
	}
	return v == 0
}

@(private="file")
write_padded_sleb32 :: proc(dst: []u8, val: i32, width: int) -> bool {
	if width <= 0 || width > 5 { return false }
	v := i64(val)
	for i in 0 ..< width {
		b := u8(v & 0x7f)
		v >>= 7
		if i < width - 1 { b |= 0x80 }
		dst[i] = b
	}
	return true
}

@(private="file")
write_padded_uleb64 :: proc(dst: []u8, val: u64, width: int) -> bool {
	if width <= 0 || width > 10 { return false }
	v := val
	for i in 0 ..< width {
		b := u8(v & 0x7f)
		v >>= 7
		if i < width - 1 { b |= 0x80 }
		dst[i] = b
	}
	return v == 0
}

@(private="file")
write_padded_sleb64 :: proc(dst: []u8, val: i64, width: int) -> bool {
	if width <= 0 || width > 10 { return false }
	v := val
	for i in 0 ..< width {
		b := u8(v & 0x7f)
		v >>= 7
		if i < width - 1 { b |= 0x80 }
		dst[i] = b
	}
	return true
}

// Patch a single R_WASM_MEMORY_ADDR_* site inside `buf` at `pos` by adding `delta`.
// Returns false if width overflow or invalid site.
@(private="file")
patch_mem_addr_in_place :: proc(buf: []u8, pos: int, rtype: u8, delta: i64) -> bool {
	if pos < 0 || pos >= len(buf) { return false }
	switch rtype {
	case 3: // R_WASM_MEMORY_ADDR_LEB (unsigned 32-bit LEB)
		r := Reader{data = buf, pos = pos}
		orig, err := read_uleb32(&r)
		if err != .None { return false }
		w := r.pos - pos
		nv := i64(orig) + delta
		if nv < 0 || nv > 0xFFFFFFFF { return false }
		return write_padded_uleb32(buf[pos:r.pos], u32(nv), w)
	case 4, 11: // R_WASM_MEMORY_ADDR_SLEB, R_WASM_MEMORY_ADDR_REL_SLEB
		r := Reader{data = buf, pos = pos}
		orig, err := read_sleb32(&r)
		if err != .None { return false }
		w := r.pos - pos
		nv := i64(orig) + delta
		return write_padded_sleb32(buf[pos:r.pos], i32(nv), w)
	case 5: // R_WASM_MEMORY_ADDR_I32 (4-byte little-endian)
		if pos + 4 > len(buf) { return false }
		orig, _ := endian.get_u32(buf[pos : pos + 4], .Little)
		nv := u32(i64(orig) + delta)
		endian.put_u32(buf[pos : pos + 4], .Little, nv)
		return true
	case 14: // R_WASM_MEMORY_ADDR_LEB64
		r := Reader{data = buf, pos = pos}
		orig, err := read_uleb64(&r)
		if err != .None { return false }
		w := r.pos - pos
		nv := u64(i64(orig) + delta)
		return write_padded_uleb64(buf[pos:r.pos], nv, w)
	case 15, 17: // R_WASM_MEMORY_ADDR_SLEB64, R_WASM_MEMORY_ADDR_REL_SLEB64
		r := Reader{data = buf, pos = pos}
		orig, err := read_sleb64(&r)
		if err != .None { return false }
		w := r.pos - pos
		nv := orig + delta
		return write_padded_sleb64(buf[pos:r.pos], nv, w)
	case 16: // R_WASM_MEMORY_ADDR_I64 (8-byte little-endian)
		if pos + 8 > len(buf) { return false }
		orig, _ := endian.get_u64(buf[pos : pos + 8], .Little)
		nv := u64(i64(orig) + delta)
		endian.put_u64(buf[pos : pos + 8], .Little, nv)
		return true
	}
	return false
}

// Compute live defined functions & live DATA symbols via coupled 3-way reachability
// matching `shake.odin` semantics.
@(private="file")
compute_live_reloc_sets :: proc(
	m: ^Module,
	rg: ^Reloc_Graph,
	opts: Defrag_Options,
) -> (live_func: []bool, live_sym: []bool, err: Error) {
	n_total_funcs := int(total_func_count(m))
	n_defs := len(m.codes)
	live_func = make([]bool, n_total_funcs)
	live_sym = make([]bool, len(rg.syms))

	// Canonicalize function types for signature-filtered indirect calls.
	canon_type := make([]u32, len(m.types))
	defer delete(canon_type)
	type_canon_map := make(map[string]u32)
	defer delete(type_canon_map)
	n_canon: u32 = 0
	for t, ti in m.types {
		key := string(t.raw)
		if cid, ok := type_canon_map[key]; ok {
			canon_type[ti] = cid
		} else {
			type_canon_map[key] = n_canon
			canon_type[ti] = n_canon
			n_canon += 1
		}
	}

	// Scan all defined function bodies for calls, indirect calls, ref.func.
	func_refs := make([]Expr_Refs, n_defs)
	defer {
		for &fr in func_refs { expr_refs_destroy(&fr) }
		delete(func_refs)
	}
	for body, di in m.codes {
		if serr := scan_code_body(body, &func_refs[di]); serr != .None {
			delete(live_func)
			delete(live_sym)
			return nil, nil, serr
		}
	}

	// Collect all table-referenced functions (conservative fallback if !rg.can_prune_tables).
	all_elem_funcs := make([dynamic]u32)
	defer delete(all_elem_funcs)
	for e in m.elems {
		if e.flags <= 3 {
			for fi in e.func_indices { append(&all_elem_funcs, fi) }
		} else {
			for ex in e.exprs {
				er: Expr_Refs
				defer expr_refs_destroy(&er)
				r := reader_init(ex)
				if walk_expr(&r, &er, nil, nil) == .None {
					for fi in er.ref_funcs { append(&all_elem_funcs, fi) }
				}
			}
		}
	}

	// Seed worklists from requested exports (or all exports if opts.exports is empty) + start.
	func_wl := make([dynamic]u32)
	defer delete(func_wl)
	sym_wl := make([dynamic]u32)
	defer delete(sym_wl)

	push_func :: proc(live_f: []bool, wl: ^[dynamic]u32, fidx: u32) {
		if int(fidx) < len(live_f) && !live_f[fidx] {
			live_f[fidx] = true
			append(wl, fidx)
		}
	}
	push_sym :: proc(live_s: []bool, wl: ^[dynamic]u32, si: u32) {
		if int(si) < len(live_s) && !live_s[si] {
			live_s[si] = true
			append(wl, si)
		}
	}

	want_export := make(map[string]bool)
	defer delete(want_export)
	for nm in opts.exports { want_export[nm] = true }

	for ex in m.exports {
		if len(opts.exports) > 0 && !want_export[ex.name] { continue }
		if ex.kind == .Func {
			push_func(live_func, &func_wl, ex.index)
		}
	}
	if m.has_start {
		push_func(live_func, &func_wl, m.start_func)
	}
	for rs in rg.root_data_syms {
		push_sym(live_sym, &sym_wl, rs)
	}

	table_addressed := make([]bool, n_total_funcs)
	defer delete(table_addressed)
	for rf in rg.root_table_funcs {
		if int(rf) < n_total_funcs { table_addressed[rf] = true }
	}
	if !rg.can_prune_tables {
		for ef in all_elem_funcs {
			if int(ef) < n_total_funcs { table_addressed[ef] = true }
		}
	}

	live_indirect_sigs := make([]bool, max(int(n_canon), 1))
	defer delete(live_indirect_sigs)
	any_indirect := false

	// Coupled 3-way fixed-point: CODE <-> DATA <-> TABLE.
	changed := true
	for changed {
		changed = false
		for len(func_wl) > 0 {
			fidx := pop(&func_wl)
			if fidx < m.n_func_imports { continue }
			di := int(fidx - m.n_func_imports)
			if di < 0 || di >= n_defs { continue }
			fr := &func_refs[di]
			for c in fr.calls {
				if int(c) < n_total_funcs && !live_func[c] {
					push_func(live_func, &func_wl, c)
					changed = true
				}
			}
			for rf in fr.ref_funcs {
				if int(rf) < n_total_funcs && !live_func[rf] {
					push_func(live_func, &func_wl, rf)
					changed = true
				}
			}
			for ic in fr.indirect_calls {
				any_indirect = true
				if int(ic.type_idx) < len(canon_type) {
					cs := canon_type[ic.type_idx]
					if !live_indirect_sigs[cs] {
						live_indirect_sigs[cs] = true
						changed = true
					}
				}
			}
			for si in rg.func_data_refs[di] {
				if int(si) < len(live_sym) && !live_sym[si] {
					push_sym(live_sym, &sym_wl, si)
					changed = true
				}
			}
			for tf in rg.func_table_func_refs[di] {
				if int(tf) < n_total_funcs && !table_addressed[tf] {
					table_addressed[tf] = true
					changed = true
				}
			}
			for df in rg.func_direct_func_refs[di] {
				if int(df) < n_total_funcs && !live_func[df] {
					push_func(live_func, &func_wl, df)
					changed = true
				}
			}
		}

		for len(sym_wl) > 0 {
			si := pop(&sym_wl)
			if lst, ok := rg.data_to_data[si]; ok {
				for tgt in lst {
					if int(tgt) < len(live_sym) && !live_sym[tgt] {
						push_sym(live_sym, &sym_wl, tgt)
						changed = true
					}
				}
			}
			if flist, ok := rg.data_to_table_func[si]; ok {
				for tf in flist {
					if int(tf) < n_total_funcs && !table_addressed[tf] {
						table_addressed[tf] = true
						changed = true
					}
				}
			}
		}

		if any_indirect {
			for ef in all_elem_funcs {
				if int(ef) >= n_total_funcs || live_func[ef] { continue }
				if !table_addressed[ef] { continue }
				if opts.prune_indirect_by_sig {
					ti, ok := func_type_index(m, ef)
					if !ok || int(ti) >= len(canon_type) { continue }
					if !live_indirect_sigs[canon_type[ti]] { continue }
				}
				push_func(live_func, &func_wl, ef)
				changed = true
			}
		}
	}

	return live_func, live_sym, .None
}

// Defragment linear memory and/or tighten `memory[0].min` on `m`.
defrag_module :: proc(
	m: ^Module,
	opts: Defrag_Options,
	allocator := context.allocator,
) -> ([]u8, Defrag_Report, Error) {
	context.allocator = allocator
	rep := Defrag_Report{orig_bytes = m.total_bytes}

	_, _, orig_min, _, _, has_mem := read_memory0_limits(m)
	if has_mem {
		rep.orig_mem_min = orig_min
		rep.orig_mem_bytes = orig_min * 65536
		rep.out_mem_min = orig_min
		rep.out_mem_bytes = orig_min * 65536
	}
	orig_dmin, orig_dmax, has_orig_data := compute_active_data_bounds(m)
	if has_orig_data {
		rep.orig_data_span = orig_dmax - orig_dmin
		rep.out_data_span = rep.orig_data_span
	}

	// Working shallow copy of Module so we never mutate caller's Module.
	work := m^
	work.imports = make([dynamic]Import, len(m.imports))
	copy(work.imports[:], m.imports[:])
	work.globals = make([dynamic]Global_Def, len(m.globals))
	copy(work.globals[:], m.globals[:])
	work.codes = make([dynamic][]u8, len(m.codes))
	copy(work.codes[:], m.codes[:])
	work.datas = make([dynamic]Data_Segment, len(m.datas))
	copy(work.datas[:], m.datas[:])
	work.customs = make([dynamic]Custom_Section, len(m.customs))
	copy(work.customs[:], m.customs[:])

	alloc_bufs := make([dynamic][]u8)
	owns_pruned_elems := false
	defer {
		for b in alloc_bufs { delete(b) }
		delete(alloc_bufs)
		delete(work.imports)
		delete(work.globals)
		delete(work.codes)
		delete(work.datas)
		delete(work.customs)
		if owns_pruned_elems {
			for &e in work.elems {
				delete(e.func_indices)
				delete(e.exprs)
			}
			delete(work.elems)
		}
	}

	// =========================================================================
	// PASS 1: Relocation-Exact `.data` Compaction (`--defrag-relocs`)
	// =========================================================================
	if opts.defrag_relocs {
		link_payload: []u8
		reloc_code_raw: []u8
		reloc_data_raw: []u8
		reloc_global_raw: []u8
		for c in m.customs {
			switch c.name {
			case "linking":      link_payload = c.payload
			case "reloc.CODE":   reloc_code_raw = c.payload
			case "reloc.DATA":   reloc_data_raw = c.payload
			case "reloc.GLOBAL": reloc_global_raw = c.payload
			}
		}
		if len(link_payload) == 0 || len(reloc_code_raw) == 0 {
			return nil, rep, .Invalid_Profile // no --emit-relocs metadata
		}

		rg := parse_reloc_graph(m)
		defer reloc_graph_destroy(&rg)
		if !rg.valid {
			return nil, rep, .Invalid_Profile
		}

		syms := make([dynamic]Defrag_Sym)
		defer delete(syms)
		if !parse_linking_syms_named(link_payload, &syms) || len(syms) != len(rg.syms) {
			return nil, rep, .Invalid_Profile
		}

		code_relocs := make([dynamic]Reloc_Entry)
		defer delete(code_relocs)
		if !parse_reloc_section(reloc_code_raw, &code_relocs) {
			return nil, rep, .Invalid_Profile
		}
		data_relocs := make([dynamic]Reloc_Entry)
		defer delete(data_relocs)
		if len(reloc_data_raw) > 0 && !parse_reloc_section(reloc_data_raw, &data_relocs) {
			return nil, rep, .Invalid_Profile
		}
		global_relocs := make([dynamic]Reloc_Entry)
		defer delete(global_relocs)
		if len(reloc_global_raw) > 0 && !parse_reloc_section(reloc_global_raw, &global_relocs) {
			return nil, rep, .Invalid_Profile
		}

		// Verify all active memory-0 data segments have constant i32 offsets.
		seg_bases := make([]u32, len(m.datas))
		seg_is_active := make([]bool, len(m.datas))
		defer delete(seg_bases)
		defer delete(seg_is_active)
		for d, sidx in m.datas {
			if d.flags == 0 || (d.flags == 2 && d.mem_idx == 0) {
				off_v, ok := eval_const_i32_expr(d.offset_expr)
				if !ok { return nil, rep, .Invalid_Data_Flags }
				seg_bases[sidx] = u32(off_v)
				seg_is_active[sidx] = true
			}
		}

		// Compute live functions and live DATA symbols.
		live_func, live_sym, rerr := compute_live_reloc_sets(m, &rg, opts)
		if rerr != .None { return nil, rep, rerr }
		defer delete(live_func)
		defer delete(live_sym)

		// Track minimum negative addend across live relocs so new_addr + addend never underflows.
		min_addend: i64 = 0

		// Collect live intervals per data segment.
		Interval :: struct { start: u32, end: u32 }
		seg_intervals := make([][dynamic]Interval, len(m.datas))
		defer {
			for &si in seg_intervals { delete(si) }
			delete(seg_intervals)
		}

		for s, si in syms {
			if s.kind != .Data || !s.defined || s.size == 0 || int(s.seg) >= len(m.datas) { continue }
			if live_sym[si] {
				rep.live_data_syms += 1
				s_end := min(u32(len(m.datas[s.seg].bytes)), s.off + s.size)
				if s.off < s_end {
					append(&seg_intervals[s.seg], Interval{start = s.off, end = s_end})
				}
			} else {
				rep.dead_data_syms += 1
			}
		}

		// Also extend intervals for any positive out-of-range addends on live relocs
		// (e.g. LLVM merged rodata constants accessed at `sym + addend` past `sym.size`).
		check_reloc_addend :: proc(
			re: Reloc_Entry,
			syms: []Defrag_Sym,
			live_sym: []bool,
			datas: []Data_Segment,
			seg_intervals: [][dynamic]Interval,
			min_addend: ^i64,
		) {
			if !defrag_is_mem_addr_reloc(re.rtype) { return }
			if int(re.sym_idx) >= len(syms) || !live_sym[re.sym_idx] { return }
			s := syms[re.sym_idx]
			if s.kind != .Data || !s.defined || int(s.seg) >= len(datas) { return }
			if re.addend < min_addend^ { min_addend^ = re.addend }
			if re.addend > 0 && u32(re.addend) >= s.size {
				seg_len := u32(len(datas[s.seg].bytes))
				ext_end := min(seg_len, s.off + u32(re.addend) + 8)
				if s.off < ext_end {
					append(&seg_intervals[s.seg], Interval{start = s.off, end = ext_end})
				}
			}
		}

		// Find defined func index for each code offset (binary search on code_spans).
		find_def_func :: proc(spans: [][2]int, off: int) -> int {
			lo, hi := 0, len(spans) - 1
			for lo <= hi {
				mid := lo + (hi - lo) / 2
				if off < spans[mid][0] { hi = mid - 1 }
				else if off >= spans[mid][1] { lo = mid + 1 }
				else { return mid }
			}
			return -1
		}

		for re in code_relocs {
			df := find_def_func(m.code_spans[:], int(re.offset))
			if df >= 0 && live_func[int(m.n_func_imports) + df] {
				check_reloc_addend(re, syms[:], live_sym, m.datas[:], seg_intervals, &min_addend)
			}
		}
		for re in data_relocs {
			check_reloc_addend(re, syms[:], live_sym, m.datas[:], seg_intervals, &min_addend)
		}
		for re in global_relocs {
			check_reloc_addend(re, syms[:], live_sym, m.datas[:], seg_intervals, &min_addend)
		}

		// Merge overlapping intervals within each segment into disjoint atomic clusters.
		clusters := make([dynamic]Data_Cluster)
		defer delete(clusters)
		for sidx in 0 ..< len(m.datas) {
			if !seg_is_active[sidx] || len(seg_intervals[sidx]) == 0 { continue }
			ivs := seg_intervals[sidx][:]
			slice.sort_by(ivs, proc(a, b: Interval) -> bool {
				if a.start != b.start { return a.start < b.start }
				return a.end > b.end
			})
			cur := ivs[0]
			for k in 1 ..< len(ivs) {
				if ivs[k].start <= cur.end {
					if ivs[k].end > cur.end { cur.end = ivs[k].end }
				} else {
					orig_addr := seg_bases[sidx] + cur.start
					append(&clusters, Data_Cluster{
						seg   = u32(sidx),
						start = cur.start,
						end   = cur.end,
						align = natural_align_u32(orig_addr),
					})
					cur = ivs[k]
				}
			}
			orig_addr := seg_bases[sidx] + cur.start
			append(&clusters, Data_Cluster{
				seg   = u32(sidx),
				start = cur.start,
				end   = cur.end,
				align = natural_align_u32(orig_addr),
			})
		}

		// Identify __stack_pointer, __data_end, __heap_base global indices.
		sp_gidx := -1
		data_end_gidx := -1
		heap_base_gidx := -1
		for s in syms {
			if s.kind == .Global && s.defined {
				switch s.name {
				case "__stack_pointer": sp_gidx = int(s.index)
				case "__data_end":      data_end_gidx = int(s.index)
				case "__heap_base":     heap_base_gidx = int(s.index)
				}
			}
		}
		for ex in m.exports {
			if ex.kind == .Global {
				if ex.name == "__data_end" && data_end_gidx < 0 { data_end_gidx = int(ex.index) }
				if ex.name == "__heap_base" && heap_base_gidx < 0 { heap_base_gidx = int(ex.index) }
			}
		}
		// Fallback for rust/clang where __stack_pointer is global 0 (mutable i32 matching orig_dmin).
		if sp_gidx < 0 && m.n_global_imports == 0 && len(m.globals) > 0 {
			g0 := m.globals[0]
			if g0.mutable == 1 && len(g0.valtype) == 1 && g0.valtype[0] == 0x7F {
				if v, ok := eval_const_i32_expr(g0.init_expr); ok && u64(u32(v)) == orig_dmin {
					sp_gidx = 0
				}
			}
		}

		// Determine data_base & optional stack compaction.
		min_safe_base := align_up_u32(u32(-min_addend) + 256, 16) if min_addend < 0 else u32(16)
		data_base: u32 = u32(orig_dmin)
		new_sp_val: i32 = -1
		is_data_first := false
		orig_stack_sz: u32 = 0

		if sp_gidx >= int(m.n_global_imports) {
			sp_def := sp_gidx - int(m.n_global_imports)
			if sp_def >= 0 && sp_def < len(work.globals) {
				if sp_v, ok := eval_const_i32_expr(work.globals[sp_def].init_expr); ok {
					sp_u := u32(sp_v)
					if u64(sp_u) <= orig_dmin {
						// Stack-first layout: [0..sp) stack, [sp..data_end) data.
						if opts.stack_size > 0 {
							req_sp := align_up_u32(max(u32(opts.stack_size), min_safe_base), 16)
							if req_sp < sp_u {
								new_sp_val = i32(req_sp)
								data_base = req_sp
							} else {
								data_base = max(sp_u, min_safe_base)
							}
						} else {
							data_base = max(sp_u, min_safe_base)
						}
					} else {
						// Data-first layout: [orig_dmin..orig_dmax) data, stack above.
						is_data_first = true
						orig_stack_sz = sp_u - u32(orig_dmax)
						if opts.stack_size > 0 { orig_stack_sz = align_up_u32(u32(opts.stack_size), 16) }
						data_base = max(u32(orig_dmin), min_safe_base)
					}
				}
			}
		} else {
			data_base = max(u32(1024), min_safe_base)
		}
		if opts.data_base > 0 {
			data_base = align_up_u32(max(u32(opts.data_base), min_safe_base), 16)
		}

		// Pack all clusters tightly starting from `data_base`, preserving 1..16B natural alignment!
		cursor := data_base
		for &cl in clusters {
			cursor = align_up_u32(cursor, cl.align)
			cl.new_addr = cursor
			cursor += cl.end - cl.start
		}
		packed_len := int(cursor - data_base)
		new_data_end := align_up_u32(cursor, 16)
		rep.clusters_packed = len(clusters)
		rep.out_data_span = u64(packed_len)

		// Map each live DATA symbol to its exact new linear-memory address and delta.
		sym_delta := make([]i64, len(syms))
		sym_mapped := make([]bool, len(syms))
		defer delete(sym_delta)
		defer delete(sym_mapped)

		// Helper to locate cluster for `(seg, off)`.
		find_cluster :: proc(clusters: []Data_Cluster, seg: u32, off: u32) -> int {
			for cl, ci in clusters {
				if cl.seg == seg && off >= cl.start && off < cl.end {
					return ci
				}
			}
			return -1
		}

		for s, si in syms {
			if s.kind != .Data || !s.defined || !live_sym[si] || int(s.seg) >= len(m.datas) { continue }
			if s.size == 0 { continue }
			ci := find_cluster(clusters[:], s.seg, s.off)
			if ci < 0 { continue }
			cl := clusters[ci]
			orig_addr := i64(seg_bases[s.seg] + s.off)
			new_addr := i64(cl.new_addr + (s.off - cl.start))
			sym_delta[si] = new_addr - orig_addr
			sym_mapped[si] = true
		}

		// Assemble compacted data buffer.
		packed_buf := make([]u8, packed_len)
		append(&alloc_bufs, packed_buf)
		for cl in clusters {
			dst_off := int(cl.new_addr - data_base)
			copy(packed_buf[dst_off : dst_off + int(cl.end - cl.start)], m.datas[cl.seg].bytes[cl.start : cl.end])
		}

		// Patch `reloc.DATA` pointers inside `packed_buf`.
		for re in data_relocs {
			if !defrag_is_mem_addr_reloc(re.rtype) { continue }
			if int(re.sym_idx) >= len(syms) || !sym_mapped[re.sym_idx] { continue }
			// Find which segment & offset this data reloc lives in.
			seg_idx := -1
			local_off := 0
			for s_i in 0 ..< len(m.datas) {
				ds := m.data_payload_starts[s_i]
				de := ds + len(m.datas[s_i].bytes)
				if int(re.offset) >= ds && int(re.offset) < de {
					seg_idx = s_i
					local_off = int(re.offset) - ds
					break
				}
			}
			if seg_idx < 0 { continue }
			ci := find_cluster(clusters[:], u32(seg_idx), u32(local_off))
			if ci < 0 { continue }
			cl := clusters[ci]
			packed_pos := int(cl.new_addr - data_base) + (local_off - int(cl.start))
			if !patch_mem_addr_in_place(packed_buf, packed_pos, re.rtype, sym_delta[re.sym_idx]) {
				return nil, rep, .Invalid_Data_Flags
			}
			rep.data_relocs_fixed += 1
		}

		// Patch `reloc.CODE` memory-address immediates inside live function bodies.
		copied_code := make([]bool, len(work.codes))
		defer delete(copied_code)
		for re in code_relocs {
			if !defrag_is_mem_addr_reloc(re.rtype) { continue }
			if int(re.sym_idx) >= len(syms) || !sym_mapped[re.sym_idx] { continue }
			df := find_def_func(m.code_spans[:], int(re.offset))
			if df < 0 { continue }
			if !live_func[int(m.n_func_imports) + df] { continue }
			if !copied_code[df] {
				cp := make([]u8, len(work.codes[df]))
				copy(cp, work.codes[df])
				work.codes[df] = cp
				append(&alloc_bufs, cp)
				copied_code[df] = true
			}
			body_pos := int(re.offset) - m.code_spans[df][0]
			if !patch_mem_addr_in_place(work.codes[df], body_pos, re.rtype, sym_delta[re.sym_idx]) {
				return nil, rep, .Unsupported_Opcode
			}
			rep.code_relocs_fixed += 1
		}

		// Patch `reloc.GLOBAL` if present (rare, e.g. global initialized to data symbol addr).
		if len(global_relocs) > 0 {
			for re in global_relocs {
				if !defrag_is_mem_addr_reloc(re.rtype) { continue }
				if int(re.sym_idx) >= len(syms) || !sym_mapped[re.sym_idx] { continue }
				// Update matching constant global init expression whose value matches orig sym addr + addend.
				s := syms[re.sym_idx]
				expected := i32(i64(seg_bases[s.seg] + s.off) + re.addend)
				for &g in work.globals {
					if v, ok := eval_const_i32_expr(g.init_expr); ok && v == expected {
						new_v := i32(i64(v) + sym_delta[re.sym_idx])
						expr := make([dynamic]u8, 0, 8)
						write_byte(&expr, 0x41); write_sleb32(&expr, new_v); write_byte(&expr, 0x0B)
						g.init_expr = expr[:]
						append(&alloc_bufs, expr[:])
						rep.global_relocs_fixed += 1
						break
					}
				}
			}
		}

		// Update __stack_pointer, __data_end, __heap_base globals.
		set_i32_global :: proc(work: ^Module, gidx: int, val: i32, alloc_bufs: ^[dynamic][]u8, rep: ^Defrag_Report) {
			if gidx < int(work.n_global_imports) { return }
			di := gidx - int(work.n_global_imports)
			if di < 0 || di >= len(work.globals) { return }
			expr := make([dynamic]u8, 0, 8)
			write_byte(&expr, 0x41); write_sleb32(&expr, val); write_byte(&expr, 0x0B)
			work.globals[di].init_expr = expr[:]
			append(alloc_bufs, expr[:])
			rep.globals_updated += 1
		}
		if is_data_first && sp_gidx >= 0 {
			new_sp := align_up_u32(new_data_end + orig_stack_sz, 16)
			set_i32_global(&work, sp_gidx, i32(new_sp), &alloc_bufs, &rep)
			if new_sp > new_data_end { new_data_end = new_sp }
		} else if new_sp_val >= 0 && sp_gidx >= 0 {
			set_i32_global(&work, sp_gidx, new_sp_val, &alloc_bufs, &rep)
		}
		if data_end_gidx >= 0 {
			set_i32_global(&work, data_end_gidx, i32(new_data_end), &alloc_bufs, &rep)
		}
		if heap_base_gidx >= 0 {
			set_i32_global(&work, heap_base_gidx, i32(align_up_u32(new_data_end, 16)), &alloc_bufs, &rep)
		}

		// Replace active memory-0 data segments with the single compacted segment (trimming trailing zeros!).
		new_datas := make([dynamic]Data_Segment)
		defer delete(new_datas)
		// Trim trailing zeros (linear memory is zero-initialized by Wasm spec).
		trim_end := packed_len
		for trim_end > 0 && packed_buf[trim_end - 1] == 0 {
			trim_end -= 1
		}
		if trim_end > 0 {
			off_expr := make([dynamic]u8, 0, 8)
			write_byte(&off_expr, 0x41); write_sleb32(&off_expr, i32(data_base)); write_byte(&off_expr, 0x0B)
			append(&alloc_bufs, off_expr[:])
			append(&new_datas, Data_Segment{
				flags       = 0,
				mem_idx     = 0,
				offset_expr = off_expr[:],
				bytes       = packed_buf[:trim_end],
			})
		}
		// Keep any passive or non-memory-0 data segments untouched.
		for d, sidx in m.datas {
			if !seg_is_active[sidx] {
				append(&new_datas, d)
			}
		}
		clear(&work.datas)
		for nd in new_datas { append(&work.datas, nd) }
		if work.has_data_count { work.data_count = u32(len(work.datas)) }

		// Lower memory[0].min pages tightly to cover [0, new_data_end).
		need_pages := max(u64(1), (u64(new_data_end) + 65535) / 65536)
		if has_mem && need_pages < orig_min {
			if rewrite_memory0_min(&work, need_pages, &alloc_bufs) {
				rep.out_mem_min = need_pages
				rep.out_mem_bytes = need_pages * 65536
				rep.mem_min_shrunk = true
			}
		}

		// Prune unreachable table slots when coupled 3-way reloc reachability proved table safety!
		if rg.can_prune_tables && len(opts.exports) > 0 && len(work.elems) > 0 {
			pruned_elems := make([dynamic]Elem_Segment)
			for e in work.elems {
				if e.flags == 0 && len(e.func_indices) > 0 {
					base_off, ok := eval_const_i32_expr(e.offset_expr)
					if ok {
						j := 0
						for j < len(e.func_indices) {
							for j < len(e.func_indices) && !live_func[e.func_indices[j]] { j += 1 }
							if j >= len(e.func_indices) { break }
							run_start := j
							for j < len(e.func_indices) && live_func[e.func_indices[j]] { j += 1 }
							off_e := make([dynamic]u8, 0, 8)
							write_byte(&off_e, 0x41)
							write_sleb32(&off_e, base_off + i32(run_start))
							write_byte(&off_e, 0x0B)
							append(&alloc_bufs, off_e[:])
							fids := make([dynamic]u32, j - run_start)
							copy(fids[:], e.func_indices[run_start:j])
							append(&pruned_elems, Elem_Segment{
								flags        = 0,
								table_idx    = e.table_idx,
								offset_expr  = off_e[:],
								func_indices = fids,
							})
						}
						continue
					}
				}
				// Copy untouched segment cleanly.
				ne := e
				ne.func_indices = make([dynamic]u32, len(e.func_indices))
				copy(ne.func_indices[:], e.func_indices[:])
				ne.exprs = make([dynamic][]u8, len(e.exprs))
				copy(ne.exprs[:], e.exprs[:])
				append(&pruned_elems, ne)
			}
			work.elems = pruned_elems
			owns_pruned_elems = true
		}

		// Strip linking & reloc.* custom sections (addresses have moved!).
		clean_customs := make([dynamic]Custom_Section)
		for c in work.customs {
			if c.name == "linking" || strings.has_prefix(c.name, "reloc.") { continue }
			append(&clean_customs, c)
		}
		delete(work.customs)
		work.customs = clean_customs
		rep.relocs_defragged = true
	}

	// =========================================================================
	// PASS 2: Dynamic Working-Set Memory Min-Page Tightening
	// =========================================================================
	if opts.shrink_memory_min >= 0 && has_mem {
		_, _, cur_min, _, _, cur_ok := read_memory0_limits(&work)
		if cur_ok {
			_, active_max, _ := compute_active_data_bounds(&work)
			data_pages := (active_max + 65535) / 65536
			target_pages: u64 = 0

			if opts.shrink_memory_min > 0 {
				target_pages = max(u64(opts.shrink_memory_min), data_pages)
			} else {
				// Auto mode: use observed HWM from `--profile` if provided, otherwise safe floor (data + stack ptr).
				hwm_bytes: u64 = active_max
				if opts.has_profile && opts.profile_mem_hwm > 0 {
					if u64(opts.profile_mem_hwm) > hwm_bytes {
						hwm_bytes = u64(opts.profile_mem_hwm)
					}
					// Add 1 page of headroom if HWM is near a page boundary, clamped to orig_min.
					target_pages = max(u64(1), (hwm_bytes + 65535) / 65536)
				} else {
					// No profile: conservatively preserve global 0 (__stack_pointer) if inside [0, orig_min * 65536].
					if work.n_global_imports == 0 && len(work.globals) > 0 {
						g0 := work.globals[0]
						if g0.mutable == 1 && len(g0.valtype) == 1 && g0.valtype[0] == 0x7F {
							if v, ok := eval_const_i32_expr(g0.init_expr); ok && v > 0 {
								vu := u64(u32(v))
								if vu <= cur_min * 65536 && vu > hwm_bytes {
									hwm_bytes = vu
								}
							}
						}
					}
					target_pages = max(u64(1), (hwm_bytes + 65535) / 65536)
				}
			}

			if target_pages < 1 { target_pages = 1 }
			if target_pages < cur_min {
				if rewrite_memory0_min(&work, target_pages, &alloc_bufs) {
					rep.out_mem_min = target_pages
					rep.out_mem_bytes = target_pages * 65536
					rep.mem_min_shrunk = true
				}
			}
		}
	}

	encoded := encode_module(&work, allocator)

	// Optional post-defrag shake (when --exports / --trim-data-zeros / --opt / --strip-custom requested).
	if len(opts.exports) > 0 || opts.trim_data_zeros || opts.opt || opts.strip_custom {
		defer delete(encoded)
		pm, perr := parse_module(encoded)
		if perr != .None { return nil, rep, perr }
		defer module_destroy(&pm)

		sopts := Shake_Options{
			exports               = opts.exports,
			prune_indirect_by_sig = opts.prune_indirect_by_sig,
			closed_tables         = opts.closed_tables,
			trim_data_zeros       = opts.trim_data_zeros,
			opt                   = opts.opt,
			strip_custom          = opts.strip_custom,
			keep_memory_export    = true,
		}
		shaken, _, serr := shake_module(&pm, sopts, allocator)
		if serr != .None { return nil, rep, serr }
		rep.out_bytes = len(shaken)
		return shaken, rep, .None
	}

	rep.out_bytes = len(encoded)
	return encoded, rep, .None
}
