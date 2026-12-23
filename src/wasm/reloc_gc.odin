package wasm

// Coupled 3-way `CODE <-> DATA <-> TABLE` relocation reachability & active `.data`/`.rodata` GC
// (`--gc-data-relocs` / `--gc-relocs`).
//
// When a Wasm binary is linked with `wasm-ld --emit-relocs`, LLVM emits `linking`
// (symbol table mapping function/global/table/data symbols to exact indices and
// `(seg, offset, size)` ranges) plus `reloc.CODE`, `reloc.DATA`, and optional `reloc.GLOBAL`.
//
// Coupled fixed-point (zero address shifts, zero instruction patching):
//   - Live func -> `reloc.CODE` `MEMORY_ADDR_*` -> live DATA symbol
//   - Live func -> `reloc.CODE` `TABLE_INDEX_*` -> live table-addressed func
//   - Live DATA symbol -> `reloc.DATA` `MEMORY_ADDR_*` -> transitive live DATA symbols
//   - Live DATA symbol -> `reloc.DATA` `TABLE_INDEX_*` -> ONLY funcs inside THAT live vtable!
//   - Closed table `call_indirect` -> ONLY funcs that are BOTH table-addressed AND match sig!
//   - Dead defined DATA symbols are zeroed and stripped via `--trim-data-zeros`.

Link_Sym_Kind :: enum u8 {
	Function = 0,
	Data     = 1,
	Global   = 2,
	Section  = 3,
	Event    = 4,
	Table    = 5,
}

Link_Sym :: struct {
	kind:    Link_Sym_Kind,
	defined: bool,
	index:   u32, // Wasm entity index for Function / Global / Section / Event / Table
	seg:     u32, // Data segment index (for kind == .Data)
	off:     u32, // Byte offset within segment (for kind == .Data)
	size:    u32, // Byte length (for kind == .Data)
}

Reloc_Graph :: struct {
	valid:                 bool,
	can_prune_tables:      bool,
	syms:                  [dynamic]Link_Sym,
	// Indexed by defined function index `def_f = fidx - m.n_func_imports`:
	func_data_refs:        [][dynamic]u32, // DATA symbol indices
	func_table_func_refs:  [][dynamic]u32, // Wasm funcidx taken via TABLE_INDEX_*
	func_direct_func_refs: [][dynamic]u32, // Wasm funcidx via FUNCTION_INDEX_*
	func_global_refs:      [][dynamic]u32, // Wasm globalidx via GLOBAL_INDEX_*
	func_has_sec_reloc:    []bool,         // true if func has a SYMTAB_SECTION reloc (must bail)
	// Indexed by DATA symbol index:
	data_to_data:          map[u32][dynamic]u32, // DATA sym -> DATA sym
	data_to_table_func:    map[u32][dynamic]u32, // DATA sym -> Wasm funcidx (e.g. vtable slot!)
	// Conservative roots (from reloc.GLOBAL or unowned/anonymous data bytes):
	root_data_syms:        [dynamic]u32,
	root_table_funcs:      [dynamic]u32,
	// Defined DATA symbols grouped by data segment index:
	seg_syms:              [][dynamic]u32,
}

reloc_graph_destroy :: proc(rg: ^Reloc_Graph) {
	delete(rg.syms)
	for &row in rg.func_data_refs { delete(row) }
	delete(rg.func_data_refs)
	for &row in rg.func_table_func_refs { delete(row) }
	delete(rg.func_table_func_refs)
	for &row in rg.func_direct_func_refs { delete(row) }
	delete(rg.func_direct_func_refs)
	for &row in rg.func_global_refs { delete(row) }
	delete(rg.func_global_refs)
	delete(rg.func_has_sec_reloc)
	for _, &v in rg.data_to_data { delete(v) }
	delete(rg.data_to_data)
	for _, &v in rg.data_to_table_func { delete(v) }
	delete(rg.data_to_table_func)
	delete(rg.root_data_syms)
	delete(rg.root_table_funcs)
	for &row in rg.seg_syms { delete(row) }
	delete(rg.seg_syms)
}

@(private="file")
reloc_has_addend :: proc(rtype: u8) -> bool {
	// Per LLVM BinaryFormat/WasmRelocs.def:
	// Addend-carrying: MEMORY_ADDR_* (3,4,5,11,14,15,16,17,21,23,25),
	// FUNCTION_OFFSET_I32/I64 (8,22), SECTION_OFFSET_I32 (9).
	switch rtype {
	case 3, 4, 5, 8, 9, 11, 14, 15, 16, 17, 21, 22, 23, 25:
		return true
	}
	return false
}

@(private="file")
is_table_index_reloc :: proc(rtype: u8) -> bool {
	// R_WASM_TABLE_INDEX_{SLEB=1, I32=2, REL_SLEB=12, SLEB64=18, I64=19, REL_SLEB64=24}
	switch rtype {
	case 1, 2, 12, 18, 19, 24:
		return true
	}
	return false
}

@(private="file")
is_memory_addr_reloc :: proc(rtype: u8) -> bool {
	// R_WASM_MEMORY_ADDR_{LEB=3, SLEB=4, I32=5, REL_SLEB=11, LEB64=14, SLEB64=15, I64=16, REL_SLEB64=17, TLS_SLEB=21, LOCREL_I32=23, TLS_SLEB64=25}
	switch rtype {
	case 3, 4, 5, 11, 14, 15, 16, 17, 21, 23, 25:
		return true
	}
	return false
}

@(private="file")
is_func_index_reloc :: proc(rtype: u8) -> bool {
	// R_WASM_FUNCTION_INDEX_LEB=0, R_WASM_FUNCTION_INDEX_I32=26
	return rtype == 0 || rtype == 26
}

@(private="file")
is_global_index_reloc :: proc(rtype: u8) -> bool {
	// R_WASM_GLOBAL_INDEX_LEB=7, R_WASM_GLOBAL_INDEX_I32=13
	return rtype == 7 || rtype == 13
}

@(private="file")
parse_linking_symtab :: proc(payload: []u8, syms: ^[dynamic]Link_Sym) -> bool {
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
				sym := Link_Sym{kind = Link_Sym_Kind(kb), defined = !is_undef}
				switch kb {
				case 1: // SYMTAB_DATA
					_, ne := read_name(&sr)
					if ne != .None { return false }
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
				case 0, 2, 4, 5: // FUNCTION, GLOBAL, EVENT/TAG, TABLE
					idx, ie := read_uleb32(&sr)
					if ie != .None { return false }
					sym.index = idx
					if !is_undef || is_explicit {
						_, ne := read_name(&sr)
						if ne != .None { return false }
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
find_func_for_code_offset :: proc(spans: [][2]int, off: int) -> int {
	lo := 0
	hi := len(spans) - 1
	for lo <= hi {
		mid := lo + (hi - lo) / 2
		if off < spans[mid][0] {
			hi = mid - 1
		} else if off >= spans[mid][1] {
			lo = mid + 1
		} else {
			return mid
		}
	}
	return -1
}

@(private="file")
find_seg_for_data_offset :: proc(starts: []int, datas: []Data_Segment, off: int) -> (int, int) {
	lo := 0
	hi := len(starts) - 1
	for lo <= hi {
		mid := lo + (hi - lo) / 2
		s := starts[mid]
		e := s + len(datas[mid].bytes)
		if off < s {
			hi = mid - 1
		} else if off >= e {
			lo = mid + 1
		} else {
			return mid, off - s
		}
	}
	return -1, 0
}

// Helper: if a MEMORY_ADDR relocation has an addend pointing outside `sym`'s own
// `[off, off+size)` span, also include any defined DATA symbol in the same segment
// containing `sym.off + addend`.
@(private="file")
append_data_sym_with_addend :: proc(
	rg: ^Reloc_Graph,
	dst: ^[dynamic]u32,
	si: u32,
	addend: i64,
) {
	append(dst, si)
	if addend == 0 || int(si) >= len(rg.syms) { return }
	s := rg.syms[si]
	if s.kind != .Data || !s.defined || int(s.seg) >= len(rg.seg_syms) { return }
	target := i64(s.off) + addend
	if target < 0 { return }
	toff := u32(target)
	if toff >= s.off && toff < s.off + s.size { return }
	for other in rg.seg_syms[s.seg] {
		if other == si { continue }
		os := rg.syms[other]
		if toff >= os.off && toff < os.off + os.size {
			append(dst, other)
		}
	}
}

parse_reloc_graph :: proc(m: ^Module, allocator := context.allocator) -> Reloc_Graph {
	context.allocator = allocator
	rg: Reloc_Graph

	link_payload: []u8
	reloc_code: []u8
	reloc_data: []u8
	reloc_global: []u8
	for c in m.customs {
		switch c.name {
		case "linking":      link_payload = c.payload
		case "reloc.CODE":   reloc_code = c.payload
		case "reloc.DATA":   reloc_data = c.payload
		case "reloc.GLOBAL": reloc_global = c.payload
		}
	}
	if len(link_payload) == 0 || len(reloc_code) == 0 {
		return rg
	}

	if !parse_linking_symtab(link_payload, &rg.syms) || len(rg.syms) == 0 {
		reloc_graph_destroy(&rg)
		return Reloc_Graph{}
	}

	rg.func_data_refs = make([][dynamic]u32, len(m.codes))
	rg.func_table_func_refs = make([][dynamic]u32, len(m.codes))
	rg.func_direct_func_refs = make([][dynamic]u32, len(m.codes))
	rg.func_global_refs = make([][dynamic]u32, len(m.codes))
	rg.func_has_sec_reloc = make([]bool, len(m.codes))
	rg.seg_syms = make([][dynamic]u32, len(m.datas))
	for s, si in rg.syms {
		if s.kind == .Data && s.defined && s.size > 0 && int(s.seg) < len(m.datas) {
			append(&rg.seg_syms[s.seg], u32(si))
		}
	}

	can_prune_tables := true
	seen_code_table_reloc := false

	// 1. Parse reloc.CODE
	{
		r := reader_init(reloc_code)
		_, e0 := read_uleb32(&r) // target section index
		cnt, e1 := read_uleb32(&r)
		if e0 != .None || e1 != .None {
			reloc_graph_destroy(&rg)
			return Reloc_Graph{}
		}
		for _ in 0 ..< cnt {
			rt, er := read_byte(&r)
			off, eo := read_uleb32(&r)
			si, es := read_uleb32(&r)
			if er != .None || eo != .None || es != .None {
				reloc_graph_destroy(&rg)
				return Reloc_Graph{}
			}
			addend: i64 = 0
			if reloc_has_addend(rt) {
				a, ea := read_sleb64(&r)
				if ea != .None {
					reloc_graph_destroy(&rg)
					return Reloc_Graph{}
				}
				addend = a
			}
			if rt > 26 {
				can_prune_tables = false
				continue
			}
			def_f := find_func_for_code_offset(m.code_spans[:], int(off))
			if int(si) >= len(rg.syms) {
				if is_table_index_reloc(rt) { can_prune_tables = false }
				continue
			}
			sym := rg.syms[si]
			if sym.kind == .Section {
				if def_f >= 0 {
					rg.func_has_sec_reloc[def_f] = true
				} else {
					reloc_graph_destroy(&rg)
					return Reloc_Graph{}
				}
				continue
			}

			if is_memory_addr_reloc(rt) {
				if sym.kind == .Data {
					if def_f >= 0 {
						append_data_sym_with_addend(&rg, &rg.func_data_refs[def_f], si, addend)
					} else {
						append_data_sym_with_addend(&rg, &rg.root_data_syms, si, addend)
					}
				}
			} else if is_table_index_reloc(rt) {
				seen_code_table_reloc = true
				if sym.kind == .Function {
					if def_f >= 0 {
						append(&rg.func_table_func_refs[def_f], sym.index)
					} else {
						append(&rg.root_table_funcs, sym.index)
					}
				} else {
					can_prune_tables = false
				}
			} else if is_func_index_reloc(rt) {
				if sym.kind == .Function && def_f >= 0 {
					append(&rg.func_direct_func_refs[def_f], sym.index)
				}
			} else if is_global_index_reloc(rt) {
				if sym.kind == .Global && def_f >= 0 {
					append(&rg.func_global_refs[def_f], sym.index)
				}
			}
		}
	}

	// 2. Parse reloc.GLOBAL (conservatively treat any DATA or TABLE_INDEX ref as live root)
	if len(reloc_global) > 0 {
		r := reader_init(reloc_global)
		_, e0 := read_uleb32(&r)
		cnt, e1 := read_uleb32(&r)
		if e0 != .None || e1 != .None {
			reloc_graph_destroy(&rg)
			return Reloc_Graph{}
		}
		for _ in 0 ..< cnt {
			rt, er := read_byte(&r)
			_, eo := read_uleb32(&r)
			si, es := read_uleb32(&r)
			if er != .None || eo != .None || es != .None {
				reloc_graph_destroy(&rg)
				return Reloc_Graph{}
			}
			addend: i64 = 0
			if reloc_has_addend(rt) {
				a, ea := read_sleb64(&r)
				if ea != .None {
					reloc_graph_destroy(&rg)
					return Reloc_Graph{}
				}
				addend = a
			}
			if int(si) >= len(rg.syms) {
				if is_table_index_reloc(rt) { can_prune_tables = false }
				continue
			}
			sym := rg.syms[si]
			if sym.kind == .Section {
				reloc_graph_destroy(&rg)
				return Reloc_Graph{}
			}
			if is_memory_addr_reloc(rt) && sym.kind == .Data {
				append_data_sym_with_addend(&rg, &rg.root_data_syms, si, addend)
			} else if is_table_index_reloc(rt) {
				if sym.kind == .Function {
					append(&rg.root_table_funcs, sym.index)
				} else {
					can_prune_tables = false
				}
			}
		}
	}

	// 3. Parse reloc.DATA (DATA -> DATA and DATA -> TABLE_INDEX function pointers / vtables!)
	if len(reloc_data) > 0 {
		r := reader_init(reloc_data)
		_, e0 := read_uleb32(&r)
		cnt, e1 := read_uleb32(&r)
		if e0 != .None || e1 != .None {
			reloc_graph_destroy(&rg)
			return Reloc_Graph{}
		}
		for _ in 0 ..< cnt {
			rt, er := read_byte(&r)
			off, eo := read_uleb32(&r)
			si, es := read_uleb32(&r)
			if er != .None || eo != .None || es != .None {
				reloc_graph_destroy(&rg)
				return Reloc_Graph{}
			}
			addend: i64 = 0
			if reloc_has_addend(rt) {
				a, ea := read_sleb64(&r)
				if ea != .None {
					reloc_graph_destroy(&rg)
					return Reloc_Graph{}
				}
				addend = a
			}
			if int(si) >= len(rg.syms) {
				if is_table_index_reloc(rt) { can_prune_tables = false }
				continue
			}
			sym := rg.syms[si]
			if sym.kind == .Section {
				reloc_graph_destroy(&rg)
				return Reloc_Graph{}
			}

			seg_idx, local_off := find_seg_for_data_offset(m.data_payload_starts[:], m.datas[:], int(off))
			if is_memory_addr_reloc(rt) && sym.kind == .Data {
				if seg_idx < 0 {
					append_data_sym_with_addend(&rg, &rg.root_data_syms, si, addend)
					continue
				}
				matched_owner := false
				for owner in rg.seg_syms[seg_idx] {
					os := rg.syms[owner]
					if u32(local_off) >= os.off && u32(local_off) < os.off + os.size {
						matched_owner = true
						lst := rg.data_to_data[owner]
						append_data_sym_with_addend(&rg, &lst, si, addend)
						rg.data_to_data[owner] = lst
					}
				}
				if !matched_owner {
					append_data_sym_with_addend(&rg, &rg.root_data_syms, si, addend)
				}
			} else if is_table_index_reloc(rt) || is_func_index_reloc(rt) {
				if sym.kind != .Function {
					can_prune_tables = false
					continue
				}
				if seg_idx < 0 {
					append(&rg.root_table_funcs, sym.index)
					continue
				}
				matched_owner := false
				for owner in rg.seg_syms[seg_idx] {
					os := rg.syms[owner]
					if u32(local_off) >= os.off && u32(local_off) < os.off + os.size {
						matched_owner = true
						lst := rg.data_to_table_func[owner]
						append(&lst, sym.index)
						rg.data_to_table_func[owner] = lst
					}
				}
				if !matched_owner {
					// Function pointer sits in unnamed/anonymous data bytes -> conservatively keep live!
					append(&rg.root_table_funcs, sym.index)
				}
			}
		}
	} else if len(m.datas) > 0 && !seen_code_table_reloc {
		// Module has data segments but no reloc.DATA and no table relocs in reloc.CODE:
		// still valid for DATA GC (no data pointers), and safe for table pruning only if no data segments hold hidden pointers.
		// If data segments exist without reloc.DATA, check if any elem slots exist: if yes and no code table relocs,
		// keep table pruning conservative unless reloc.DATA is present or code table relocs exist.
		if len(m.elems) > 0 {
			can_prune_tables = false
		}
	}

	rg.valid = true
	rg.can_prune_tables = can_prune_tables
	return rg
}

Reloc_GC_Result :: struct {
	applied:      bool,
	data_slices:  [][]u8, // parallel to m.datas; owned copy if modified, else m.datas[i].bytes
	owned_mask:   []bool, // which slices in data_slices must be freed
	dead_syms:    int,
	zeroed_bytes: int,
}

reloc_gc_result_destroy :: proc(res: ^Reloc_GC_Result) {
	for s, i in res.data_slices {
		if i < len(res.owned_mask) && res.owned_mask[i] {
			delete(s)
		}
	}
	delete(res.data_slices)
	delete(res.owned_mask)
}

// Zero out bytes covered EXCLUSIVELY by unreachable defined DATA symbols using
// `live_sym` computed during the coupled 3-way fixed-point reachability pass.
apply_reloc_data_gc :: proc(
	m: ^Module,
	rg: ^Reloc_Graph,
	live_sym: []bool,
	allocator := context.allocator,
) -> Reloc_GC_Result {
	context.allocator = allocator
	res: Reloc_GC_Result
	if !rg.valid || len(m.datas) == 0 || len(live_sym) != len(rg.syms) {
		return res
	}

	res.data_slices = make([][]u8, len(m.datas), allocator)
	res.owned_mask = make([]bool, len(m.datas), allocator)
	for d, sidx in m.datas {
		res.data_slices[sidx] = d.bytes
	}

	for sidx in 0 ..< len(m.datas) {
		if len(rg.seg_syms[sidx]) == 0 || len(m.datas[sidx].bytes) == 0 { continue }
		n := len(m.datas[sidx].bytes)
		keep_byte := make([]bool, n)
		defer delete(keep_byte)
		for i in 0 ..< n { keep_byte[i] = true }

		has_dead_in_seg := false
		for si in rg.seg_syms[sidx] {
			if !live_sym[si] {
				res.dead_syms += 1
				has_dead_in_seg = true
				s := rg.syms[si]
				start := min(int(s.off), n)
				end := min(int(s.off + s.size), n)
				for k in start ..< end { keep_byte[k] = false }
			}
		}
		if !has_dead_in_seg { continue }

		// Re-protect every byte belonging to any live DATA symbol (handles overlapping aliases).
		for si in rg.seg_syms[sidx] {
			if live_sym[si] {
				s := rg.syms[si]
				start := min(int(s.off), n)
				end := min(int(s.off + s.size), n)
				for k in start ..< end { keep_byte[k] = true }
			}
		}

		buf := make([]u8, n, allocator)
		copy(buf, m.datas[sidx].bytes)
		zeroed_here := 0
		for k in 0 ..< n {
			if !keep_byte[k] && buf[k] != 0 {
				buf[k] = 0
				zeroed_here += 1
			}
		}
		res.data_slices[sidx] = buf
		res.owned_mask[sidx] = true
		res.zeroed_bytes += zeroed_here
	}

	res.applied = true
	return res
}
