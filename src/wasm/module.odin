package wasm

// WebAssembly binary parser and encoder (zero external dependencies).
// Handles exact Wasm section ordering (including DataCount=12 before Code=10),
// all Element flags 0..7, Data flags 0..2, and Name custom section subsections.

SECTION_CUSTOM     :: u8(0)
SECTION_TYPE       :: u8(1)
SECTION_IMPORT     :: u8(2)
SECTION_FUNCTION   :: u8(3)
SECTION_TABLE      :: u8(4)
SECTION_MEMORY     :: u8(5)
SECTION_GLOBAL     :: u8(6)
SECTION_EXPORT     :: u8(7)
SECTION_START      :: u8(8)
SECTION_ELEMENT    :: u8(9)
SECTION_CODE       :: u8(10)
SECTION_DATA       :: u8(11)
SECTION_DATA_COUNT :: u8(12)
SECTION_TAG        :: u8(13)

Export_Kind :: enum u8 {
	Func   = 0x00,
	Table  = 0x01,
	Memory = 0x02,
	Global = 0x03,
	Tag    = 0x04,
}

Type_Kind :: enum u8 {
	Func   = 0x60,
	Struct = 0x5F,
	Array  = 0x5E,
}

Func_Type :: struct {
	raw:            []u8,      // exact canonical bytes in Type section (subtype bytes)
	params:         []u8,      // valid when kind == .Func (or zero-initialized legacy builders)
	results:        []u8,      // valid when kind == .Func (or zero-initialized legacy builders)
	kind:           Type_Kind, // .Func (0x60), .Struct (0x5F), .Array (0x5E)
	rec_group_id:   u32,       // owning Rec_Group index in m.rec_groups
	rec_group_size: u32,       // number of members in owning Rec_Group
	rec_member_idx: u32,       // 0-based position within owning Rec_Group
	is_final:       bool,      // true for bare comptype or 0x4F sub final; false for 0x50 sub
	supertypes:     []u32,     // supertype indices (owned by Module.owned_u32_slices when parsed)
	type_refs:      []u32,     // concrete typeidx references in supertypes/params/results/fields
}

Rec_Group :: struct {
	id:         u32,  // index in m.rec_groups
	explicit:   bool, // true if encoded with 0x4E rec header
	start_idx:  u32,  // first flat typeidx in m.types
	member_cnt: u32,  // number of subtypes in this rec group
	raw:        []u8, // exact bytes in Type section (including 0x4E <cnt> if explicit)
}

Memory_Def :: struct {
	flags:          u8,
	min:            u64,
	max:            u64,
	has_max:        bool,
	page_size_log2: u32, // 16 (64 KiB) by default; custom value when (flags & 0x08) != 0
	raw:            []u8,
}

Import :: struct {
	module_name: string,
	field_name:  string,
	kind:        Export_Kind,
	type_idx:    u32,  // valid when kind == .Func or .Tag
	tag_attr:    u8,   // valid when kind == .Tag (0x00 = exception)
	raw_desc:    []u8, // exact descriptor bytes when kind == .Table/.Memory/.Global
}

Tag_Def :: struct {
	attribute: u8,
	type_idx:  u32,
}

Table_Def :: struct {
	reftype:   []u8,
	flags:     u8,
	min:       u64,
	max:       u64,
	has_max:   bool,
	has_init:  bool,
	init_expr: []u8,
	raw:       []u8,
}

Global_Def :: struct {
	valtype:   []u8,
	mutable:   u8,
	init_expr: []u8,
}

Export :: struct {
	name:  string,
	kind:  Export_Kind,
	index: u32,
}

Elem_Segment :: struct {
	flags:        u32,
	table_idx:    u32,          // valid when active (flags 0,2,4,6); 0 for flags 0,4
	offset_expr:  []u8,         // valid when active
	elem_kind:    u8,           // valid when flags 1,2,3
	ref_type:     []u8,         // valid when flags 5,6,7
	func_indices: [dynamic]u32, // valid when flags 0..3
	exprs:        [dynamic][]u8,// valid when flags 4..7
}

Data_Segment :: struct {
	flags:       u32,
	mem_idx:     u32,  // valid when flags == 2 (0 for flags == 0)
	offset_expr: []u8, // valid when flags == 0 or 2
	bytes:       []u8,
}

Custom_Section :: struct {
	name:      string,
	payload:   []u8, // bytes AFTER name
	raw_full:  []u8, // full section payload (name + payload)
	after_sec: u8,   // section ID that preceded it (for ordering)
}

Section_Stat :: struct {
	id:    u8,
	bytes: int,
	name:  string, // non-empty for custom sections
}

Module :: struct {
	types:          [dynamic]Func_Type,
	rec_groups:     [dynamic]Rec_Group,
	imports:        [dynamic]Import,
	imp_func_types: [dynamic]u32, // imported functions' type indices (O(1) lookup)
	func_types:     [dynamic]u32, // defined functions' type indices
	tables:         [dynamic]Table_Def,
	memories:       [dynamic]Memory_Def,
	memory_raw:     []u8,
	memory_raw_orig: []u8, // original parsed memory_raw slice to detect in-place legacy mutations (e.g. defrag.odin)
	has_memory:     bool,
	tags:           [dynamic]Tag_Def,
	globals:        [dynamic]Global_Def,
	exports:        [dynamic]Export,
	has_start:      bool,
	start_func:     u32,
	elems:          [dynamic]Elem_Segment,
	has_data_count: bool,
	data_count:     u32,
	codes:          [dynamic][]u8, // raw function bodies (locals + expr)
	datas:          [dynamic]Data_Segment,
	customs:        [dynamic]Custom_Section,

	// Derived counts from imports (imports precede definitions in each index space).
	n_func_imports:   u32,
	n_table_imports:  u32,
	n_memory_imports: u32,
	n_global_imports: u32,
	n_tag_imports:    u32,

	// Parsed function names from custom "name" section (funcidx -> name), if present.
	func_names:          map[u32]string,
	section_stats:       [dynamic]Section_Stat,
	code_spans:          [dynamic][2]int, // [start, end) of each defined body in Code section payload
	data_payload_starts: [dynamic]int,    // start offset of each data segment's bytes in Data section payload
	owned_u32_slices:    [dynamic][]u32,   // owns Func_Type.supertypes & type_refs so shallow copies never double-free
	total_bytes:         int,
}

module_destroy :: proc(m: ^Module) {
	delete(m.types)
	delete(m.rec_groups)
	delete(m.imports)
	delete(m.imp_func_types)
	delete(m.func_types)
	delete(m.tables)
	delete(m.memories)
	delete(m.tags)
	delete(m.globals)
	delete(m.exports)
	for &e in m.elems {
		delete(e.func_indices)
		delete(e.exprs)
	}
	delete(m.elems)
	delete(m.codes)
	delete(m.datas)
	delete(m.customs)
	delete(m.func_names)
	delete(m.section_stats)
	delete(m.code_spans)
	delete(m.data_payload_starts)
	for s in m.owned_u32_slices {
		delete(s)
	}
	delete(m.owned_u32_slices)
}

// Clamp an untrusted u32 element count for pre-allocation capacity against remaining
// input bytes (safe on both 64-bit and 32-bit js_wasm32 targets).
bounded_cap :: proc(cnt: u32, remaining: int, min_item_bytes := 1) -> int {
	if remaining <= 0 || min_item_bytes <= 0 { return 0 }
	max_items := remaining / min_item_bytes
	if u64(cnt) >= u64(max_items) { return max_items }
	return int(cnt)
}

section_order_rank :: proc(id: u8) -> int {
	switch id {
	case SECTION_TYPE:       return 1
	case SECTION_IMPORT:     return 2
	case SECTION_FUNCTION:   return 3
	case SECTION_TABLE:      return 4
	case SECTION_MEMORY:     return 5
	case SECTION_TAG:        return 6
	case SECTION_GLOBAL:     return 7
	case SECTION_EXPORT:     return 8
	case SECTION_START:      return 9
	case SECTION_ELEMENT:    return 10
	case SECTION_DATA_COUNT: return 11
	case SECTION_CODE:       return 12
	case SECTION_DATA:       return 13
	}
	return -1
}

section_name :: proc(id: u8) -> string {
	switch id {
	case SECTION_CUSTOM:     return "Custom"
	case SECTION_TYPE:       return "Type"
	case SECTION_IMPORT:     return "Import"
	case SECTION_FUNCTION:   return "Function"
	case SECTION_TABLE:      return "Table"
	case SECTION_MEMORY:     return "Memory"
	case SECTION_GLOBAL:     return "Global"
	case SECTION_EXPORT:     return "Export"
	case SECTION_START:      return "Start"
	case SECTION_ELEMENT:    return "Element"
	case SECTION_CODE:       return "Code"
	case SECTION_DATA:       return "Data"
	case SECTION_DATA_COUNT: return "DataCount"
	case SECTION_TAG:        return "Tag"
	}
	return "Unknown"
}

@(private="file")
read_valtype_and_ref :: proc(r: ^Reader) -> (slice: []u8, type_idx: u32, has_type_ref: bool, err: Error) {
	start := r.pos
	b, e := read_byte(r)
	if e != .None { return nil, 0, false, e }
	if b == 0x63 || b == 0x64 {
		ht, he := read_sleb33(r)
		if he != .None { return nil, 0, false, he }
		if ht >= 0 {
			return r.data[start:r.pos], u32(ht), true, .None
		}
	}
	return r.data[start:r.pos], 0, false, .None
}

@(private="file")
read_valtype_slice :: proc(r: ^Reader) -> ([]u8, Error) {
	sl, _, _, err := read_valtype_and_ref(r)
	return sl, err
}

@(private="file")
read_fieldtype_and_ref :: proc(r: ^Reader) -> (type_idx: u32, has_type_ref: bool, err: Error) {
	if r.pos >= len(r.data) { return 0, false, .Unexpected_EOF }
	b := r.data[r.pos]
	if b == 0x78 || b == 0x77 { // packed storage types: i8 (0x78), i16 (0x77)
		r.pos += 1
	} else {
		_, ti, has_ti, ve := read_valtype_and_ref(r)
		if ve != .None { return 0, false, ve }
		type_idx = ti
		has_type_ref = has_ti
	}
	mut_b, me := read_byte(r)
	if me != .None { return 0, false, me }
	if mut_b > 1 { return 0, false, .Invalid_Type }
	return type_idx, has_type_ref, .None
}

@(private="file")
parse_subtype :: proc(
	sr: ^Reader,
	payload: []u8,
	m: ^Module,
	rec_group_id: u32,
	rec_group_size: u32,
	rec_member_idx: u32,
) -> (Func_Type, Error) {
	ft: Func_Type
	ft.rec_group_id = rec_group_id
	ft.rec_group_size = rec_group_size
	ft.rec_member_idx = rec_member_idx

	tstart := sr.pos
	tag, te := read_byte(sr)
	if te != .None { return ft, te }

	trefs := make([dynamic]u32)
	defer delete(trefs)

	if tag == 0x50 || tag == 0x4F {
		// 0x50 = sub (non-final), 0x4F = sub final
		ft.is_final = (tag == 0x4F)
		n_sup, se := read_uleb32(sr)
		if se != .None { return ft, se }
		if u64(n_sup) > u64(reader_remaining(sr)) { return ft, .Unexpected_EOF }
		if n_sup > 0 {
			supers := make([]u32, int(n_sup))
			append(&m.owned_u32_slices, supers)
			for i in 0 ..< int(n_sup) {
				si, sie := read_uleb32(sr)
				if sie != .None { return ft, sie }
				supers[i] = si
				append(&trefs, si)
			}
			ft.supertypes = supers
		}
		tag, te = read_byte(sr)
		if te != .None { return ft, te }
	} else {
		ft.is_final = true
	}

	switch tag {
	case 0x60: // func
		ft.kind = .Func
		np, pe := read_uleb32(sr)
		if pe != .None { return ft, pe }
		pstart := sr.pos
		for _ in 0 ..< np {
			_, ti, has_ti, ve := read_valtype_and_ref(sr)
			if ve != .None { return ft, ve }
			if has_ti { append(&trefs, ti) }
		}
		pend := sr.pos
		nr, re := read_uleb32(sr)
		if re != .None { return ft, re }
		rstart := sr.pos
		for _ in 0 ..< nr {
			_, ti, has_ti, ve := read_valtype_and_ref(sr)
			if ve != .None { return ft, ve }
			if has_ti { append(&trefs, ti) }
		}
		rend := sr.pos
		ft.params = payload[pstart:pend]
		ft.results = payload[rstart:rend]

	case 0x5F: // struct
		ft.kind = .Struct
		nf, fe := read_uleb32(sr)
		if fe != .None { return ft, fe }
		for _ in 0 ..< nf {
			ti, has_ti, fte := read_fieldtype_and_ref(sr)
			if fte != .None { return ft, fte }
			if has_ti { append(&trefs, ti) }
		}

	case 0x5E: // array
		ft.kind = .Array
		ti, has_ti, fte := read_fieldtype_and_ref(sr)
		if fte != .None { return ft, fte }
		if has_ti { append(&trefs, ti) }

	case:
		return ft, .Invalid_Type
	}

	ft.raw = payload[tstart:sr.pos]
	if len(trefs) > 0 {
		tr := make([]u32, len(trefs))
		copy(tr, trefs[:])
		append(&m.owned_u32_slices, tr)
		ft.type_refs = tr
	}
	return ft, .None
}

// Read WebAssembly memory limits (supports standard bits 0..2 plus Custom Page Sizes bit 3 = 0x08).
// Returns page_size_log2 = 16 (64 KiB) when bit 3 is clear.
read_memory_limits :: proc(r: ^Reader) -> (flags: u8, min: u64, max: u64, has_max: bool, page_size_log2: u32, err: Error) {
	flags, err = read_byte(r)
	if err != .None { return 0, 0, 0, false, 16, err }
	// flags bits: bit 0 = has_max, bit 1 = shared (requires has_max), bit 2 = memory64, bit 3 = custom_page_size
	if (flags & ~u8(0x0F)) != 0 || ((flags & 0x02) != 0 && (flags & 0x01) == 0) {
		return 0, 0, 0, false, 16, .Invalid_Limits
	}
	is64 := (flags & 0x04) != 0
	has_max = (flags & 0x01) != 0
	has_custom_page := (flags & 0x08) != 0
	if is64 {
		min, err = read_uleb64(r)
		if err != .None { return 0, 0, 0, false, 16, err }
		if has_max {
			max, err = read_uleb64(r)
			if err != .None { return 0, 0, 0, false, 16, err }
		}
	} else {
		min32, e := read_uleb32(r)
		if e != .None { return 0, 0, 0, false, 16, e }
		min = u64(min32)
		if has_max {
			max32, e2 := read_uleb32(r)
			if e2 != .None { return 0, 0, 0, false, 16, e2 }
			max = u64(max32)
		}
	}
	if has_max && min > max {
		return 0, 0, 0, false, 16, .Invalid_Limits
	}
	page_size_log2 = 16
	if has_custom_page {
		psl2, pe := read_uleb32(r)
		if pe != .None { return 0, 0, 0, false, 16, pe }
		if psl2 > 16 { return 0, 0, 0, false, 16, .Invalid_Limits }
		page_size_log2 = psl2
	}
	return flags, min, max, has_max, page_size_log2, .None
}

write_memory_limits :: proc(buf: ^[dynamic]u8, mem: Memory_Def) {
	write_byte(buf, mem.flags)
	is64 := (mem.flags & 0x04) != 0
	has_max := (mem.flags & 0x01) != 0 || mem.has_max
	if is64 {
		write_uleb64(buf, mem.min)
		if has_max { write_uleb64(buf, mem.max) }
	} else {
		write_uleb32(buf, u32(mem.min))
		if has_max { write_uleb32(buf, u32(mem.max)) }
	}
	if (mem.flags & 0x08) != 0 {
		write_uleb32(buf, mem.page_size_log2)
	}
}

read_limits :: proc(r: ^Reader, allow_custom_page_size := false) -> (flags: u8, min: u64, max: u64, has_max: bool, err: Error) {
	if allow_custom_page_size {
		fl, mn, mx, hm, _, e := read_memory_limits(r)
		return fl, mn, mx, hm, e
	}
	flags, err = read_byte(r)
	if err != .None { return 0, 0, 0, false, err }
	// flags bits: bit 0 = has_max, bit 1 = shared (requires has_max), bit 2 = memory64
	if (flags & ~u8(0x07)) != 0 || ((flags & 0x02) != 0 && (flags & 0x01) == 0) {
		return 0, 0, 0, false, .Invalid_Limits
	}
	is64 := (flags & 0x04) != 0
	has_max = (flags & 0x01) != 0
	if is64 {
		min, err = read_uleb64(r)
		if err != .None { return 0, 0, 0, false, err }
		if has_max {
			max, err = read_uleb64(r)
			if err != .None { return 0, 0, 0, false, err }
		}
	} else {
		min32, e := read_uleb32(r)
		if e != .None { return 0, 0, 0, false, e }
		min = u64(min32)
		if has_max {
			max32, e2 := read_uleb32(r)
			if e2 != .None { return 0, 0, 0, false, e2 }
			max = u64(max32)
		}
	}
	if has_max && min > max {
		return 0, 0, 0, false, .Invalid_Limits
	}
	return flags, min, max, has_max, .None
}

@(private="file")
read_const_expr_slice :: proc(r: ^Reader) -> ([]u8, Error) {
	start := r.pos
	err := walk_expr(r, nil, nil, nil)
	if err != .None { return nil, err }
	return r.data[start:r.pos], .None
}

@(private="file")
parse_name_subsections :: proc(payload: []u8, func_names: ^map[u32]string) {
	r := reader_init(payload)
	for reader_remaining(&r) > 0 {
		sub_id, err := read_byte(&r)
		if err != .None { return }
		sub_len, err2 := read_uleb32(&r)
		if err2 != .None { return }
		sub_bytes, err3 := read_bytes(&r, int(sub_len))
		if err3 != .None { return }
		if sub_id == 1 { // Function names subsection
			sr := reader_init(sub_bytes)
			cnt, e := read_uleb32(&sr)
			if e != .None { return }
			for _ in 0 ..< cnt {
				fidx, e1 := read_uleb32(&sr)
				if e1 != .None { return }
				nm, e2 := read_name(&sr)
				if e2 != .None { return }
				func_names[fidx] = nm
			}
		}
	}
}

parse_module :: proc(data: []u8, allocator := context.allocator) -> (Module, Error) {
	context.allocator = allocator
	m: Module
	m.total_bytes = len(data)
	r := reader_init(data)

	hdr, herr := read_bytes(&r, 8)
	if herr != .None { return m, herr }
	if hdr[0] != 0x00 || hdr[1] != 0x61 || hdr[2] != 0x73 || hdr[3] != 0x6D {
		return m, .Invalid_Magic
	}
	if hdr[4] != 0x01 || hdr[5] != 0x00 || hdr[6] != 0x00 || hdr[7] != 0x00 {
		return m, .Unsupported_Version
	}

	last_rank := 0
	last_sec_id: u8 = 0
	seen: [16]bool

	for reader_remaining(&r) > 0 {
		sec_start := r.pos
		sec_id, e1 := read_byte(&r)
		if e1 != .None { module_destroy(&m); return m, e1 }
		sec_len, e2 := read_uleb32(&r)
		if e2 != .None { module_destroy(&m); return m, e2 }
		payload, e3 := read_bytes(&r, int(sec_len))
		if e3 != .None { module_destroy(&m); return m, e3 }
		sec_total := r.pos - sec_start

		if sec_id == SECTION_CUSTOM {
			sr := reader_init(payload)
			cname, cerr := read_name(&sr)
			if cerr != .None { module_destroy(&m); return m, cerr }
			cpayload := payload[sr.pos:]
			append(&m.customs, Custom_Section{
				name      = cname,
				payload   = cpayload,
				raw_full  = payload,
				after_sec = last_sec_id,
			})
			append(&m.section_stats, Section_Stat{id = SECTION_CUSTOM, bytes = sec_total, name = cname})
			if cname == "name" {
				parse_name_subsections(cpayload, &m.func_names)
			}
			continue
		}

		rank := section_order_rank(sec_id)
		if rank < 0 {
			module_destroy(&m)
			return m, .Unsupported_Section
		}
		if sec_id < 16 && seen[sec_id] {
			module_destroy(&m)
			return m, .Duplicate_Section
		}
		if rank <= last_rank {
			module_destroy(&m)
			return m, .Invalid_Section_Order
		}
		seen[sec_id] = true
		last_rank = rank
		last_sec_id = sec_id
		append(&m.section_stats, Section_Stat{id = sec_id, bytes = sec_total})

		sr := reader_init(payload)
		err: Error = .None

		switch sec_id {
		case SECTION_TYPE:
			cnt, ce := read_uleb32(&sr)
			if ce != .None { err = ce; break }
			reserve(&m.rec_groups, bounded_cap(cnt, reader_remaining(&sr), 1))
			reserve(&m.types, bounded_cap(cnt, reader_remaining(&sr), 1))
			for _ in 0 ..< cnt {
				if sr.pos >= len(sr.data) { err = .Unexpected_EOF; break }
				gstart := sr.pos
				gid := u32(len(m.rec_groups))
				start_idx := u32(len(m.types))
				if sr.data[sr.pos] == 0x4E {
					sr.pos += 1
					mcnt, me := read_uleb32(&sr)
					if me != .None { err = me; break }
					for mi in u32(0) ..< mcnt {
						ft, fe := parse_subtype(&sr, payload, &m, gid, mcnt, mi)
						if fe != .None { err = fe; break }
						append(&m.types, ft)
					}
					if err != .None { break }
					append(&m.rec_groups, Rec_Group{
						id         = gid,
						explicit   = true,
						start_idx  = start_idx,
						member_cnt = mcnt,
						raw        = payload[gstart:sr.pos],
					})
				} else {
					ft, fe := parse_subtype(&sr, payload, &m, gid, 1, 0)
					if fe != .None { err = fe; break }
					append(&m.types, ft)
					append(&m.rec_groups, Rec_Group{
						id         = gid,
						explicit   = false,
						start_idx  = start_idx,
						member_cnt = 1,
						raw        = payload[gstart:sr.pos],
					})
				}
			}

		case SECTION_IMPORT:
			cnt, ce := read_uleb32(&sr)
			if ce != .None { err = ce; break }
			for _ in 0 ..< cnt {
				mod_name, me := read_name(&sr)
				if me != .None { err = me; break }
				fld_name, fe := read_name(&sr)
				if fe != .None { err = fe; break }
				kind_b, ke := read_byte(&sr)
				if ke != .None { err = ke; break }
				if kind_b > 0x04 { err = .Invalid_Import_Kind; break }
				imp := Import{
					module_name = mod_name,
					field_name  = fld_name,
					kind        = Export_Kind(kind_b),
				}
				dstart := sr.pos
				switch imp.kind {
				case .Func:
					ti, tie := read_uleb32(&sr)
					if tie != .None { err = tie; break }
					imp.type_idx = ti
					append(&m.imp_func_types, ti)
					m.n_func_imports += 1
				case .Table:
					_, ve := read_valtype_slice(&sr)
					if ve != .None { err = ve; break }
					_, _, _, _, le := read_limits(&sr)
					if le != .None { err = le; break }
					imp.raw_desc = payload[dstart:sr.pos]
					m.n_table_imports += 1
				case .Memory:
					_, _, _, _, _, le := read_memory_limits(&sr)
					if le != .None { err = le; break }
					imp.raw_desc = payload[dstart:sr.pos]
					m.n_memory_imports += 1
				case .Global:
					_, ve := read_valtype_slice(&sr)
					if ve != .None { err = ve; break }
					_, mue := read_byte(&sr)
					if mue != .None { err = mue; break }
					imp.raw_desc = payload[dstart:sr.pos]
					m.n_global_imports += 1
				case .Tag:
					attr, ae := read_byte(&sr)
					if ae != .None { err = ae; break }
					ti, tie := read_uleb32(&sr)
					if tie != .None { err = tie; break }
					imp.tag_attr = attr
					imp.type_idx = ti
					m.n_tag_imports += 1
				}
				if err != .None { break }
				append(&m.imports, imp)
			}

		case SECTION_FUNCTION:
			cnt, ce := read_uleb32(&sr)
			if ce != .None { err = ce; break }
			reserve(&m.func_types, bounded_cap(cnt, reader_remaining(&sr), 1))
			for _ in 0 ..< cnt {
				ti, tie := read_uleb32(&sr)
				if tie != .None { err = tie; break }
				append(&m.func_types, ti)
			}

		case SECTION_TABLE:
			cnt, ce := read_uleb32(&sr)
			if ce != .None { err = ce; break }
			for _ in 0 ..< cnt {
				tstart := sr.pos
				has_init := false
				if sr.pos < len(sr.data) && sr.data[sr.pos] == 0x40 {
					// Function-references proposal: table with init expression (0x40 0x00 <reftype> <limits> <expr>)
					sr.pos += 1
					zero_b, ze := read_byte(&sr)
					if ze != .None || zero_b != 0x00 { err = .Invalid_Type; break }
					has_init = true
				}
				rt, rte := read_valtype_slice(&sr)
				if rte != .None { err = rte; break }
				flags, min_v, max_v, has_max, le := read_limits(&sr)
				if le != .None { err = le; break }
				init_expr: []u8 = nil
				if has_init {
					ie, iee := read_const_expr_slice(&sr)
					if iee != .None { err = iee; break }
					init_expr = ie
				}
				append(&m.tables, Table_Def{
					reftype   = rt,
					flags     = flags,
					min       = min_v,
					max       = max_v,
					has_max   = has_max,
					has_init  = has_init,
					init_expr = init_expr,
					raw       = payload[tstart:sr.pos],
				})
			}

		case SECTION_MEMORY:
			m.has_memory = true
			m.memory_raw = payload
			m.memory_raw_orig = payload
			cnt, ce := read_uleb32(&sr)
			if ce != .None { err = ce; break }
			if cnt == 0 && sr.pos < len(payload) {
				// Preserve backward compatibility with legacy synthetic tests passing an
				// opaque raw memory_raw without a leading vector count.
				sr.pos = len(payload)
				break
			}
			reserve(&m.memories, bounded_cap(cnt, reader_remaining(&sr), 2))
			for _ in 0 ..< cnt {
				mstart := sr.pos
				flags, min_v, max_v, has_max, psl2, le := read_memory_limits(&sr)
				if le != .None { err = le; break }
				append(&m.memories, Memory_Def{
					flags          = flags,
					min            = min_v,
					max            = max_v,
					has_max        = has_max,
					page_size_log2 = psl2,
					raw            = payload[mstart:sr.pos],
				})
			}

		case SECTION_TAG:
			cnt, ce := read_uleb32(&sr)
			if ce != .None { err = ce; break }
			reserve(&m.tags, bounded_cap(cnt, reader_remaining(&sr), 2))
			for _ in 0 ..< cnt {
				attr, ae := read_byte(&sr)
				if ae != .None { err = ae; break }
				ti, tie := read_uleb32(&sr)
				if tie != .None { err = tie; break }
				append(&m.tags, Tag_Def{attribute = attr, type_idx = ti})
			}

		case SECTION_GLOBAL:
			cnt, ce := read_uleb32(&sr)
			if ce != .None { err = ce; break }
			for _ in 0 ..< cnt {
				vt, ve := read_valtype_slice(&sr)
				if ve != .None { err = ve; break }
				mut_b, me := read_byte(&sr)
				if me != .None { err = me; break }
				expr, ee := read_const_expr_slice(&sr)
				if ee != .None { err = ee; break }
				append(&m.globals, Global_Def{
					valtype   = vt,
					mutable   = mut_b,
					init_expr = expr,
				})
			}

		case SECTION_EXPORT:
			cnt, ce := read_uleb32(&sr)
			if ce != .None { err = ce; break }
			for _ in 0 ..< cnt {
				en, ne := read_name(&sr)
				if ne != .None { err = ne; break }
				kb, ke := read_byte(&sr)
				if ke != .None { err = ke; break }
				if kb > 0x04 { err = .Invalid_Export_Kind; break }
				idx, ie := read_uleb32(&sr)
				if ie != .None { err = ie; break }
				append(&m.exports, Export{
					name  = en,
					kind  = Export_Kind(kb),
					index = idx,
				})
			}

		case SECTION_START:
			idx, ie := read_uleb32(&sr)
			if ie != .None { err = ie; break }
			m.has_start = true
			m.start_func = idx

		case SECTION_ELEMENT:
			cnt, ce := read_uleb32(&sr)
			if ce != .None { err = ce; break }
			for _ in 0 ..< cnt {
				flags, fe := read_uleb32(&sr)
				if fe != .None { err = fe; break }
				if flags > 7 { err = .Invalid_Elem_Flags; break }
				seg := Elem_Segment{flags = flags}
				// Active table index
				if flags == 2 || flags == 6 {
					tidx, te := read_uleb32(&sr)
					if te != .None { err = te; break }
					seg.table_idx = tidx
				}
				// Active offset expression
				if flags == 0 || flags == 2 || flags == 4 || flags == 6 {
					off, oe := read_const_expr_slice(&sr)
					if oe != .None { err = oe; break }
					seg.offset_expr = off
				}
				// Elem kind or ref type
				if flags == 1 || flags == 2 || flags == 3 {
					ek, eke := read_byte(&sr)
					if eke != .None { err = eke; break }
					seg.elem_kind = ek
				} else if flags == 5 || flags == 6 || flags == 7 {
					rt, rte := read_valtype_slice(&sr)
					if rte != .None { err = rte; break }
					seg.ref_type = rt
				}
				// Vector of funcidx (0..3) or exprs (4..7)
				n_items, ne := read_uleb32(&sr)
				if ne != .None { err = ne; break }
				if flags <= 3 {
					reserve(&seg.func_indices, bounded_cap(n_items, reader_remaining(&sr), 1))
					for _ in 0 ..< n_items {
						fi, fie := read_uleb32(&sr)
						if fie != .None { err = fie; break }
						append(&seg.func_indices, fi)
					}
				} else {
					reserve(&seg.exprs, bounded_cap(n_items, reader_remaining(&sr), 1))
					for _ in 0 ..< n_items {
						ex, exe := read_const_expr_slice(&sr)
						if exe != .None { err = exe; break }
						append(&seg.exprs, ex)
					}
				}
				if err != .None { break }
				append(&m.elems, seg)
			}

		case SECTION_DATA_COUNT:
			dc, de := read_uleb32(&sr)
			if de != .None { err = de; break }
			m.has_data_count = true
			m.data_count = dc

		case SECTION_CODE:
			cnt, ce := read_uleb32(&sr)
			if ce != .None { err = ce; break }
			cap_n := bounded_cap(cnt, reader_remaining(&sr), 1)
			reserve(&m.codes, cap_n)
			reserve(&m.code_spans, cap_n)
			for _ in 0 ..< cnt {
				blen, be := read_uleb32(&sr)
				if be != .None { err = be; break }
				bstart := sr.pos
				body, bde := read_bytes(&sr, int(blen))
				if bde != .None { err = bde; break }
				append(&m.codes, body)
				append(&m.code_spans, [2]int{bstart, sr.pos})
			}

		case SECTION_DATA:
			cnt, ce := read_uleb32(&sr)
			if ce != .None { err = ce; break }
			cap_n := bounded_cap(cnt, reader_remaining(&sr), 2)
			reserve(&m.datas, cap_n)
			reserve(&m.data_payload_starts, cap_n)
			for _ in 0 ..< cnt {
				flags, fe := read_uleb32(&sr)
				if fe != .None { err = fe; break }
				if flags > 2 { err = .Invalid_Data_Flags; break }
				seg := Data_Segment{flags = flags}
				if flags == 2 {
					mi, mie := read_uleb32(&sr)
					if mie != .None { err = mie; break }
					seg.mem_idx = mi
				}
				if flags == 0 || flags == 2 {
					off, oe := read_const_expr_slice(&sr)
					if oe != .None { err = oe; break }
					seg.offset_expr = off
				}
				dlen, dle := read_uleb32(&sr)
				if dle != .None { err = dle; break }
				dstart := sr.pos
				db, dbe := read_bytes(&sr, int(dlen))
				if dbe != .None { err = dbe; break }
				seg.bytes = db
				append(&m.datas, seg)
				append(&m.data_payload_starts, dstart)
			}
		}

		if err != .None {
			module_destroy(&m)
			return m, err
		}
		if sr.pos != len(payload) {
			module_destroy(&m)
			return m, .Section_Size_Mismatch
		}
	}

	if len(m.func_types) != len(m.codes) {
		module_destroy(&m)
		return m, .Func_Code_Count_Mismatch
	}
	if m.has_data_count && int(m.data_count) != len(m.datas) {
		module_destroy(&m)
		return m, .DataCount_Mismatch
	}
	return m, .None
}

// Helper: get the type_idx of any function (imported or defined) in O(1).
func_type_index :: proc(m: ^Module, func_idx: u32) -> (u32, bool) {
	if func_idx < m.n_func_imports {
		if int(func_idx) < len(m.imp_func_types) {
			return m.imp_func_types[func_idx], true
		}
		return 0, false
	}
	def_idx := int(func_idx - m.n_func_imports)
	if def_idx < 0 || def_idx >= len(m.func_types) {
		return 0, false
	}
	return m.func_types[def_idx], true
}

total_func_count :: proc(m: ^Module) -> u32 {
	return m.n_func_imports + u32(len(m.func_types))
}

// Re-encode a Module into a canonical WebAssembly binary.
encode_module :: proc(m: ^Module, allocator := context.allocator) -> []u8 {
	context.allocator = allocator
	out := make([dynamic]u8, 0, max(m.total_bytes, 256))
	// Header: \0asm v1
	write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})

	// Emscripten dynamic-linking ABI requires `dylink.0` as the very first section (before Type).
	for c in m.customs {
		if c.name == "dylink.0" {
			write_section(&out, SECTION_CUSTOM, c.raw_full)
		}
	}

	sec := make([dynamic]u8)
	defer delete(sec)

	// 1. Type (preserve explicit 0x4E rec-group boundaries when m.rec_groups is populated)
	if len(m.types) > 0 || len(m.rec_groups) > 0 {
		clear(&sec)
		rec_covered: u32 = 0
		rec_valid := len(m.rec_groups) > 0
		for rg in m.rec_groups {
			if rg.start_idx != rec_covered {
				rec_valid = false
				break
			}
			rec_covered += rg.member_cnt
		}
		if rec_valid && int(rec_covered) <= len(m.types) {
			extra := len(m.types) - int(rec_covered)
			write_uleb32(&sec, u32(len(m.rec_groups) + extra))
			for rg in m.rec_groups {
				if rg.explicit || rg.member_cnt != 1 {
					if len(rg.raw) > 0 {
						write_bytes(&sec, rg.raw)
					} else {
						write_byte(&sec, 0x4E)
						write_uleb32(&sec, rg.member_cnt)
						for i in rg.start_idx ..< rg.start_idx + rg.member_cnt {
							write_bytes(&sec, m.types[i].raw)
						}
					}
				} else {
					write_bytes(&sec, m.types[rg.start_idx].raw)
				}
			}
			for i in int(rec_covered) ..< len(m.types) {
				write_bytes(&sec, m.types[i].raw)
			}
		} else {
			write_uleb32(&sec, u32(len(m.types)))
			for t in m.types {
				write_bytes(&sec, t.raw)
			}
		}
		write_section(&out, SECTION_TYPE, sec[:])
	}

	// 2. Import
	if len(m.imports) > 0 {
		clear(&sec)
		write_uleb32(&sec, u32(len(m.imports)))
		for imp in m.imports {
			write_name(&sec, imp.module_name)
			write_name(&sec, imp.field_name)
			write_byte(&sec, u8(imp.kind))
			if imp.kind == .Func {
				write_uleb32(&sec, imp.type_idx)
			} else if imp.kind == .Tag {
				write_byte(&sec, imp.tag_attr)
				write_uleb32(&sec, imp.type_idx)
			} else {
				write_bytes(&sec, imp.raw_desc)
			}
		}
		write_section(&out, SECTION_IMPORT, sec[:])
	}

	// 3. Function
	if len(m.func_types) > 0 {
		clear(&sec)
		write_uleb32(&sec, u32(len(m.func_types)))
		for ti in m.func_types {
			write_uleb32(&sec, ti)
		}
		write_section(&out, SECTION_FUNCTION, sec[:])
	}

	// 4. Table
	if len(m.tables) > 0 {
		clear(&sec)
		write_uleb32(&sec, u32(len(m.tables)))
		for tbl in m.tables {
			write_bytes(&sec, tbl.raw)
		}
		write_section(&out, SECTION_TABLE, sec[:])
	}

	// 5. Memory (support structured multi-memory m.memories while preserving legacy memory_raw mutations)
	memory_raw_mutated := m.has_memory && len(m.memory_raw) > 0 &&
		(len(m.memories) == 0 ||
			raw_data(m.memory_raw) != raw_data(m.memory_raw_orig) ||
			len(m.memory_raw) != len(m.memory_raw_orig))
	if memory_raw_mutated {
		write_section(&out, SECTION_MEMORY, m.memory_raw)
	} else if len(m.memories) > 0 {
		clear(&sec)
		write_uleb32(&sec, u32(len(m.memories)))
		for mem in m.memories {
			if len(mem.raw) > 0 {
				write_bytes(&sec, mem.raw)
			} else {
				write_memory_limits(&sec, mem)
			}
		}
		write_section(&out, SECTION_MEMORY, sec[:])
	} else if m.has_memory {
		write_section(&out, SECTION_MEMORY, m.memory_raw)
	}

	// 13. Tag (between Memory and Global)
	if len(m.tags) > 0 {
		clear(&sec)
		write_uleb32(&sec, u32(len(m.tags)))
		for tg in m.tags {
			write_byte(&sec, tg.attribute)
			write_uleb32(&sec, tg.type_idx)
		}
		write_section(&out, SECTION_TAG, sec[:])
	}

	// 6. Global
	if len(m.globals) > 0 {
		clear(&sec)
		write_uleb32(&sec, u32(len(m.globals)))
		for g in m.globals {
			write_bytes(&sec, g.valtype)
			write_byte(&sec, g.mutable)
			write_bytes(&sec, g.init_expr)
		}
		write_section(&out, SECTION_GLOBAL, sec[:])
	}

	// 7. Export
	if len(m.exports) > 0 {
		clear(&sec)
		write_uleb32(&sec, u32(len(m.exports)))
		for ex in m.exports {
			write_name(&sec, ex.name)
			write_byte(&sec, u8(ex.kind))
			write_uleb32(&sec, ex.index)
		}
		write_section(&out, SECTION_EXPORT, sec[:])
	}

	// 8. Start
	if m.has_start {
		clear(&sec)
		write_uleb32(&sec, m.start_func)
		write_section(&out, SECTION_START, sec[:])
	}

	// 9. Element
	if len(m.elems) > 0 {
		clear(&sec)
		write_uleb32(&sec, u32(len(m.elems)))
		for e in m.elems {
			write_uleb32(&sec, e.flags)
			if e.flags == 2 || e.flags == 6 {
				write_uleb32(&sec, e.table_idx)
			}
			if e.flags == 0 || e.flags == 2 || e.flags == 4 || e.flags == 6 {
				write_bytes(&sec, e.offset_expr)
			}
			if e.flags == 1 || e.flags == 2 || e.flags == 3 {
				write_byte(&sec, e.elem_kind)
			} else if e.flags == 5 || e.flags == 6 || e.flags == 7 {
				write_bytes(&sec, e.ref_type)
			}
			if e.flags <= 3 {
				write_uleb32(&sec, u32(len(e.func_indices)))
				for fi in e.func_indices {
					write_uleb32(&sec, fi)
				}
			} else {
				write_uleb32(&sec, u32(len(e.exprs)))
				for ex in e.exprs {
					write_bytes(&sec, ex)
				}
			}
		}
		write_section(&out, SECTION_ELEMENT, sec[:])
	}

	// 12. DataCount (MUST precede Code section 10!)
	if m.has_data_count {
		clear(&sec)
		write_uleb32(&sec, u32(len(m.datas)))
		write_section(&out, SECTION_DATA_COUNT, sec[:])
	}

	// 10. Code
	if len(m.codes) > 0 {
		clear(&sec)
		write_uleb32(&sec, u32(len(m.codes)))
		for body in m.codes {
			write_uleb32(&sec, u32(len(body)))
			write_bytes(&sec, body)
		}
		write_section(&out, SECTION_CODE, sec[:])
	}

	// 11. Data
	if len(m.datas) > 0 {
		clear(&sec)
		write_uleb32(&sec, u32(len(m.datas)))
		for d in m.datas {
			write_uleb32(&sec, d.flags)
			if d.flags == 2 {
				write_uleb32(&sec, d.mem_idx)
			}
			if d.flags == 0 || d.flags == 2 {
				write_bytes(&sec, d.offset_expr)
			}
			write_uleb32(&sec, u32(len(d.bytes)))
			write_bytes(&sec, d.bytes)
		}
		write_section(&out, SECTION_DATA, sec[:])
	}

	// 0. Custom sections
	for c in m.customs {
		if c.name == "dylink.0" { continue }
		write_section(&out, SECTION_CUSTOM, c.raw_full)
	}

	return out[:]
}
