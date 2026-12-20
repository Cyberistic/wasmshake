package wasm

// Relocation-guided active `.data` / `.rodata` / `.odinti` GC (`--gc-data-relocs`).
// When a Wasm binary is linked with `wasm-ld --emit-relocs`, LLVM emits `linking`
// (symbol table with exact DATA symbol `(seg, offset, size)` ranges) plus `reloc.CODE`
// and `reloc.DATA` custom sections.
//
// Algorithm (zero address shifts, zero instruction patching):
//   1. Seed live DATA symbols from `reloc.CODE` entries inside live functions (and any `reloc.GLOBAL`).
//   2. Propagate transitively across `reloc.DATA` pointers from live DATA symbols.
//   3. Zero out bytes belonging EXCLUSIVELY to unreachable defined DATA symbols.
//   4. Combine with `--trim-data-zeros` to split the zeroed dead ranges completely out of active data!

@(private="file")
Link_Sym_Kind :: enum u8 {
	Function = 0,
	Data     = 1,
	Global   = 2,
	Section  = 3,
	Event    = 4,
	Table    = 5,
}

@(private="file")
Link_Sym :: struct {
	kind:    Link_Sym_Kind,
	defined: bool,
	seg:     u32,
	off:     u32,
	size:    u32,
}

@(private="file")
reloc_has_addend :: proc(rtype: u8) -> bool {
	switch rtype {
	case 3, 4, 5, 8, 9, 10, 14, 15, 16, 17, 18, 22:
		return true
	}
	return false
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
			reserve(syms, int(cnt))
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
					_, se := read_uleb32(&sr)
					if se != .None { return false }
				case 0, 2, 4, 5: // FUNCTION, GLOBAL, EVENT/TAG, TABLE
					_, ie := read_uleb32(&sr)
					if ie != .None { return false }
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

Reloc_GC_Result :: struct {
	applied:       bool,
	data_slices:   [][]u8, // parallel to m.datas; owned copy if modified, else m.datas[i].bytes
	owned_mask:    []bool, // which slices in data_slices must be freed
	dead_syms:     int,
	zeroed_bytes:  int,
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

gc_data_via_relocs :: proc(m: ^Module, live_func: []bool, allocator := context.allocator) -> Reloc_GC_Result {
	context.allocator = allocator
	res: Reloc_GC_Result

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
	if len(link_payload) == 0 || len(reloc_code) == 0 || len(m.datas) == 0 {
		return res
	}

	syms := make([dynamic]Link_Sym)
	defer delete(syms)
	if !parse_linking_symtab(link_payload, &syms) || len(syms) == 0 {
		return res
	}

	live_sym := make([]bool, len(syms))
	defer delete(live_sym)
	work := make([dynamic]u32)
	defer delete(work)

	mark_sym :: proc(live_sym: []bool, work: ^[dynamic]u32, idx: u32) {
		if int(idx) < len(live_sym) && !live_sym[idx] {
			live_sym[idx] = true
			append(work, idx)
		}
	}

	// 1. Seed from reloc.CODE entries belonging to live defined functions.
	{
		r := reader_init(reloc_code)
		_, e0 := read_uleb32(&r) // target section index
		cnt, e1 := read_uleb32(&r)
		if e0 != .None || e1 != .None { return res }
		for _ in 0 ..< cnt {
			rt, er := read_byte(&r)
			off, eo := read_uleb32(&r)
			si, es := read_uleb32(&r)
			if er != .None || eo != .None || es != .None { return res }
			if reloc_has_addend(rt) {
				_, ea := read_sleb32(&r)
				if ea != .None { return res }
			}
			def_f := find_func_for_code_offset(m.code_spans[:], int(off))
			if def_f >= 0 {
				fidx := m.n_func_imports + u32(def_f)
				if int(fidx) < len(live_func) && live_func[fidx] {
					if int(si) < len(syms) {
						if syms[si].kind == .Section {
							// Conservatively bail if a live function uses a raw section-relative relocation.
							return res
						}
						if syms[si].kind == .Data {
							mark_sym(live_sym, &work, si)
						}
					}
				}
			}
		}
	}

	// 2. Conservatively seed any DATA symbol referenced from reloc.GLOBAL (if present).
	if len(reloc_global) > 0 {
		r := reader_init(reloc_global)
		_, e0 := read_uleb32(&r)
		cnt, e1 := read_uleb32(&r)
		if e0 != .None || e1 != .None { return res }
		for _ in 0 ..< cnt {
			rt, er := read_byte(&r)
			_, eo := read_uleb32(&r)
			si, es := read_uleb32(&r)
			if er != .None || eo != .None || es != .None { return res }
			if reloc_has_addend(rt) {
				_, ea := read_sleb32(&r)
				if ea != .None { return res }
			}
			if int(si) < len(syms) && syms[si].kind == .Data {
				mark_sym(live_sym, &work, si)
			}
		}
	}

	// 3. Build data-symbol -> data-symbol edges from reloc.DATA and run transitive closure.
	// Group defined DATA symbol indices by data segment for fast containment lookup.
	seg_syms := make([][dynamic]u32, len(m.datas))
	defer {
		for &row in seg_syms { delete(row) }
		delete(seg_syms)
	}
	for s, si in syms {
		if s.kind == .Data && s.defined && s.size > 0 && int(s.seg) < len(m.datas) {
			append(&seg_syms[s.seg], u32(si))
		}
	}

	edges := make(map[u32][dynamic]u32)
	defer {
		for _, &v in edges { delete(v) }
		delete(edges)
	}

	if len(reloc_data) > 0 {
		r := reader_init(reloc_data)
		_, e0 := read_uleb32(&r)
		cnt, e1 := read_uleb32(&r)
		if e0 != .None || e1 != .None { return res }
		for _ in 0 ..< cnt {
			rt, er := read_byte(&r)
			off, eo := read_uleb32(&r)
			si, es := read_uleb32(&r)
			if er != .None || eo != .None || es != .None { return res }
			if reloc_has_addend(rt) {
				_, ea := read_sleb32(&r)
				if ea != .None { return res }
			}
			if int(si) >= len(syms) || syms[si].kind != .Data { continue }
			seg_idx, local_off := find_seg_for_data_offset(m.data_payload_starts[:], m.datas[:], int(off))
			if seg_idx < 0 { continue }
			matched_owner := false
			for owner in seg_syms[seg_idx] {
				os := syms[owner]
				if u32(local_off) >= os.off && u32(local_off) < os.off + os.size {
					matched_owner = true
					lst := edges[owner]
					append(&lst, si)
					edges[owner] = lst
				}
			}
			if !matched_owner {
				// Pointer sits in unnamed/anonymous data bytes -> conservatively keep target live!
				mark_sym(live_sym, &work, si)
			}
		}
	}

	for len(work) > 0 {
		cur := pop(&work)
		if nbrs, ok := edges[cur]; ok {
			for dst in nbrs {
				mark_sym(live_sym, &work, dst)
			}
		}
	}

	// 4. Zero out bytes covered EXCLUSIVELY by dead defined DATA symbols.
	res.data_slices = make([][]u8, len(m.datas), allocator)
	res.owned_mask = make([]bool, len(m.datas), allocator)
	for d, sidx in m.datas {
		res.data_slices[sidx] = d.bytes
	}

	for sidx in 0 ..< len(m.datas) {
		if len(seg_syms[sidx]) == 0 || len(m.datas[sidx].bytes) == 0 { continue }
		n := len(m.datas[sidx].bytes)
		// Default: keep all bytes (untouched unless exclusively inside a dead DATA symbol).
		keep_byte := make([]bool, n)
		defer delete(keep_byte)
		for i in 0 ..< n { keep_byte[i] = true }

		has_dead_in_seg := false
		for si in seg_syms[sidx] {
			if !live_sym[si] {
				res.dead_syms += 1
				has_dead_in_seg = true
				s := syms[si]
				start := min(int(s.off), n)
				end := min(int(s.off + s.size), n)
				for k in start ..< end { keep_byte[k] = false }
			}
		}
		if !has_dead_in_seg { continue }

		// Re-protect every byte belonging to any live DATA symbol (handles overlapping aliases).
		for si in seg_syms[sidx] {
			if live_sym[si] {
				s := syms[si]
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
