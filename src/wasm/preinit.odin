package wasm

import "core:strings"

// Wizer-style build-time startup & session pre-initialization (pure .wasm -> .wasm, zero source!):
//   1. `expose_globals_module`: exports every defined mutable scalar global (`__ws_g_<idx>`)
//      and memory 0 (`__ws_mem`) so a build-time Node harness can snapshot post-init state.
//   2. `preinit_module`: consumes a compact `WSS1` binary snapshot of post-init memory + globals,
//      raises memory[0] min pages if needed, patches mutable global initializers to exact constants,
//      neutralizes `--drop-start` and `--noop` one-shot init functions, and reconstructs zero-trimmed
//      active data segments from the snapshot!

Expose_Globals_Report :: struct {
	orig_bytes:       int,
	out_bytes:        int,
	exposed_globals:  int,
	exposed_memory:   bool,
}

Snapshot_Global :: struct {
	global_idx: u32,
	valtype:    u8,     // 0x7F=i32, 0x7E=i64, 0x7D=f32, 0x7C=f64
	raw_val:    [8]u8,  // little-endian 4 bytes (i32/f32) or 8 bytes (i64/f64)
}

Snapshot_Chunk :: struct {
	offset: u32,
	data:   []u8,
}

Snapshot :: struct {
	mem_pages: u32,
	globals:   [dynamic]Snapshot_Global,
	chunks:    [dynamic]Snapshot_Chunk,
}

snapshot_destroy :: proc(s: ^Snapshot) {
	delete(s.globals)
	delete(s.chunks)
}

Preinit_Options :: struct {
	snapshot_bytes: []u8,
	noop_funcs:     []string,
	drop_start:     bool,
}

Preinit_Report :: struct {
	orig_bytes:       int,
	out_bytes:        int,
	mem_pages:        u32,
	patched_globals:  int,
	nooped_funcs:     int,
	dropped_start:    bool,
	data_segments:    int,
	data_bytes:       int,
}

@(private="file")
u32_to_str :: proc(v: u32, buf: []u8) -> string {
	if v == 0 {
		buf[0] = '0'
		return string(buf[:1])
	}
	tmp: [16]u8
	i := 0
	n := v
	for n > 0 {
		tmp[i] = u8('0' + (n % 10))
		n /= 10
		i += 1
	}
	for j in 0 ..< i {
		buf[j] = tmp[i - 1 - j]
	}
	return string(buf[:i])
}

@(private="file")
parse_uint_decimal :: proc(s: string) -> (int, bool) {
	if len(s) == 0 { return 0, false }
	v := 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' { return 0, false }
		if v > 100_000_000 { return 0, false }
		v = v * 10 + int(ch - '0')
	}
	return v, true
}

@(private="file")
read_le_u32 :: proc(r: ^Reader) -> (u32, Error) {
	b, err := read_bytes(r, 4)
	if err != .None { return 0, err }
	return u32(b[0]) | (u32(b[1]) << 8) | (u32(b[2]) << 16) | (u32(b[3]) << 24), .None
}

@(private="file")
write_limits :: proc(buf: ^[dynamic]u8, flags: u8, min_v: u64, max_v: u64, has_max: bool) {
	write_byte(buf, flags)
	is64 := (flags & 0x04) != 0
	if is64 {
		// Encode u64 LEB
		v := min_v
		for {
			b := u8(v & 0x7f)
			v >>= 7
			if v != 0 { b |= 0x80 }
			write_byte(buf, b)
			if v == 0 { break }
		}
		if has_max {
			v = max_v
			for {
				b := u8(v & 0x7f)
				v >>= 7
				if v != 0 { b |= 0x80 }
				write_byte(buf, b)
				if v == 0 { break }
			}
		}
	} else {
		write_uleb32(buf, u32(min_v))
		if has_max {
			write_uleb32(buf, u32(max_v))
		}
	}
}

// Export all defined mutable scalar globals (`__ws_g_<global_idx>`) and memory 0 (`__ws_mem`).
expose_globals_module :: proc(m: ^Module, allocator := context.allocator) -> ([]u8, Expose_Globals_Report, Error) {
	context.allocator = allocator
	rep := Expose_Globals_Report{orig_bytes = m.total_bytes}

	existing := make(map[string]bool, len(m.exports))
	defer delete(existing)
	for ex in m.exports {
		existing[ex.name] = true
	}

	new_exports := make([dynamic]Export, 0, len(m.exports) + len(m.globals) + 1)
	defer delete(new_exports)
	append(&new_exports, ..m.exports[:])

	owned_names := make([dynamic]string)
	defer {
		for nm in owned_names { delete(nm) }
		delete(owned_names)
	}

	// Export memory 0 as `__ws_mem` if present (defined or imported) and not already named `__ws_mem`.
	if (m.has_memory || m.n_memory_imports > 0) && !existing["__ws_mem"] {
		append(&new_exports, Export{name = "__ws_mem", kind = .Memory, index = 0})
		rep.exposed_memory = true
	}

	// Export every defined mutable scalar global (`i32`/`i64`/`f32`/`f64`) as `__ws_g_<global_idx>`.
	num_buf: [16]u8
	for g, di in m.globals {
		if g.mutable != 1 || len(g.valtype) != 1 { continue }
		vt := g.valtype[0]
		if vt != 0x7F && vt != 0x7E && vt != 0x7D && vt != 0x7C { continue }
		gidx := m.n_global_imports + u32(di)
		digits := u32_to_str(gidx, num_buf[:])
		nm := strings.concatenate({"__ws_g_", digits})
		if existing[nm] {
			delete(nm)
			continue
		}
		append(&owned_names, nm)
		append(&new_exports, Export{name = nm, kind = .Global, index = gidx})
		rep.exposed_globals += 1
	}

	out_mod := m^
	out_mod.exports = new_exports
	out_mod.total_bytes = m.total_bytes + rep.exposed_globals * 16 + 32

	out_bytes := encode_module(&out_mod, allocator)
	rep.out_bytes = len(out_bytes)
	return out_bytes, rep, .None
}

// Parse compact `WSS1` snapshot binary.
parse_snapshot :: proc(data: []u8, allocator := context.allocator) -> (Snapshot, Error) {
	context.allocator = allocator
	snap: Snapshot
	r := reader_init(data)

	magic, merr := read_bytes(&r, 4)
	if merr != .None || magic[0] != 'W' || magic[1] != 'S' || magic[2] != 'S' || magic[3] != '1' {
		return snap, .Invalid_Snapshot
	}
	mem_pages, e1 := read_le_u32(&r)
	num_globals, e2 := read_le_u32(&r)
	num_chunks, e3 := read_le_u32(&r)
	if e1 != .None || e2 != .None || e3 != .None {
		return snap, .Invalid_Snapshot
	}
	if num_globals > 1_000_000 || num_chunks > 10_000_000 {
		return snap, .Invalid_Snapshot
	}
	snap.mem_pages = mem_pages
	max_mem_bytes := u64(mem_pages) * 65536

	reserve(&snap.globals, bounded_cap(num_globals, reader_remaining(&r), 9))
	for _ in 0 ..< num_globals {
		gidx, ge := read_le_u32(&r)
		if ge != .None { snapshot_destroy(&snap); return {}, .Invalid_Snapshot }
		vt, ve := read_byte(&r)
		if ve != .None { snapshot_destroy(&snap); return {}, .Invalid_Snapshot }
		val_len := 0
		switch vt {
		case 0x7F, 0x7D: val_len = 4
		case 0x7E, 0x7C: val_len = 8
		case:
			snapshot_destroy(&snap)
			return {}, .Invalid_Snapshot
		}
		vb, vbe := read_bytes(&r, val_len)
		if vbe != .None { snapshot_destroy(&snap); return {}, .Invalid_Snapshot }
		sg := Snapshot_Global{global_idx = gidx, valtype = vt}
		copy(sg.raw_val[:val_len], vb)
		append(&snap.globals, sg)
	}

	reserve(&snap.chunks, bounded_cap(num_chunks, reader_remaining(&r), 8))
	for _ in 0 ..< num_chunks {
		off, oe := read_le_u32(&r)
		clen, le := read_le_u32(&r)
		if oe != .None || le != .None { snapshot_destroy(&snap); return {}, .Invalid_Snapshot }
		if u64(off) + u64(clen) > max_mem_bytes || u64(clen) > u64(reader_remaining(&r)) {
			snapshot_destroy(&snap)
			return {}, .Invalid_Snapshot
		}
		cb, cbe := read_bytes(&r, int(clen))
		if cbe != .None { snapshot_destroy(&snap); return {}, .Invalid_Snapshot }
		append(&snap.chunks, Snapshot_Chunk{offset = off, data = cb})
	}

	return snap, .None
}

@(private="file")
make_const_expr_from_snap_global :: proc(sg: Snapshot_Global, allocator := context.allocator) -> []u8 {
	raw := sg.raw_val
	buf := make([dynamic]u8, 0, 12, allocator)
	switch sg.valtype {
	case 0x7F: // i32
		u := u32(raw[0]) | (u32(raw[1]) << 8) | (u32(raw[2]) << 16) | (u32(raw[3]) << 24)
		write_byte(&buf, 0x41)
		write_sleb32(&buf, i32(u))
	case 0x7E: // i64
		u := u64(raw[0]) | (u64(raw[1]) << 8) | (u64(raw[2]) << 16) | (u64(raw[3]) << 24) |
		     (u64(raw[4]) << 32) | (u64(raw[5]) << 40) | (u64(raw[6]) << 48) | (u64(raw[7]) << 56)
		write_byte(&buf, 0x42)
		write_sleb64(&buf, i64(u))
	case 0x7D: // f32
		write_byte(&buf, 0x43)
		write_bytes(&buf, raw[:4])
	case 0x7C: // f64
		write_byte(&buf, 0x44)
		write_bytes(&buf, raw[:8])
	}
	write_byte(&buf, 0x0B)
	return buf[:]
}

// Emit minimal valid no-op body for `ft`: `0x00 [<const per result>...] 0x0B`.
// If `has_i32_ret` is true and `ft` returns a single `i32`, emits `i32.const i32_ret`!
@(private="file")
make_noop_body :: proc(ft: Func_Type, has_i32_ret := false, i32_ret: i32 = 0, allocator := context.allocator) -> ([]u8, bool) {
	buf := make([dynamic]u8, 0, 16, allocator)
	write_byte(&buf, 0x00) // 0 local decl groups
	r := reader_init(ft.results)
	res_idx := 0
	for reader_remaining(&r) > 0 {
		vt, err := read_byte(&r)
		if err != .None { delete(buf); return nil, false }
		switch vt {
		case 0x7F:
			write_byte(&buf, 0x41)
			if has_i32_ret && res_idx == 0 {
				write_sleb32(&buf, i32_ret)
			} else {
				write_byte(&buf, 0x00) // i32.const 0
			}
		case 0x7E: write_byte(&buf, 0x42); write_byte(&buf, 0x00) // i64.const 0
		case 0x7D: write_byte(&buf, 0x43); write_bytes(&buf, []u8{0, 0, 0, 0}) // f32.const 0
		case 0x7C: write_byte(&buf, 0x44); write_bytes(&buf, []u8{0, 0, 0, 0, 0, 0, 0, 0}) // f64.const 0
		case 0x7B: // v128.const 0
			write_byte(&buf, 0xFD); write_uleb32(&buf, 0x0C)
			for _ in 0 ..< 16 { write_byte(&buf, 0) }
		case 0x70, 0x6F: // ref.null func / extern
			write_byte(&buf, 0xD0); write_sleb33(&buf, i64(i8(vt)))
		case:
			delete(buf)
			return nil, false
		}
		res_idx += 1
	}
	write_byte(&buf, 0x0B) // end
	return buf[:], true
}

@(private="file")
make_i32_off_expr :: proc(val: i32, allocator := context.allocator) -> []u8 {
	buf := make([dynamic]u8, 0, 7, allocator)
	write_byte(&buf, 0x41)
	write_sleb32(&buf, val)
	write_byte(&buf, 0x0B)
	return buf[:]
}

// Reconstruct a pre-initialized `.wasm` module from `m` and a `WSS1` post-init snapshot.
preinit_module :: proc(m: ^Module, opts: Preinit_Options, allocator := context.allocator) -> ([]u8, Preinit_Report, Error) {
	context.allocator = allocator
	rep := Preinit_Report{orig_bytes = m.total_bytes}

	snap, serr := parse_snapshot(opts.snapshot_bytes)
	if serr != .None { return nil, rep, serr }
	defer snapshot_destroy(&snap)
	rep.mem_pages = snap.mem_pages

	owned_bufs := make([dynamic][]u8)
	defer {
		for b in owned_bufs { delete(b) }
		delete(owned_bufs)
	}

	// 1. Copy imports & raise imported memory[0] min pages if snap.mem_pages > orig_min.
	new_imports := make([dynamic]Import, len(m.imports))
	defer delete(new_imports)
	copy(new_imports[:], m.imports[:])
	if snap.mem_pages > 0 && m.n_memory_imports > 0 {
		for &imp in new_imports {
			if imp.kind == .Memory {
				mr := reader_init(imp.raw_desc)
				flags, min_v, max_v, has_max, lerr := read_limits(&mr)
				if lerr == .None && u64(snap.mem_pages) > min_v {
					new_min := u64(snap.mem_pages)
					new_max := max_v
					if has_max && new_min > new_max { new_max = new_min }
					dbuf := make([dynamic]u8, 0, 16)
					write_limits(&dbuf, flags, new_min, new_max, has_max)
					imp.raw_desc = dbuf[:]
					append(&owned_bufs, dbuf[:])
				}
				break // memory 0 only
			}
		}
	}

	// 2. Raise defined memory[0] min pages if snap.mem_pages > orig_min.
	new_memory_raw := m.memory_raw
	if snap.mem_pages > 0 && m.has_memory && m.n_memory_imports == 0 && len(m.memory_raw) > 0 {
		mr := reader_init(m.memory_raw)
		cnt, cerr := read_uleb32(&mr)
		if cerr == .None && cnt > 0 {
			flags, min_v, max_v, has_max, lerr := read_limits(&mr)
			if lerr == .None && u64(snap.mem_pages) > min_v {
				new_min := u64(snap.mem_pages)
				new_max := max_v
				if has_max && new_min > new_max { new_max = new_min }
				mbuf := make([dynamic]u8, 0, len(m.memory_raw) + 8)
				write_uleb32(&mbuf, cnt)
				write_limits(&mbuf, flags, new_min, new_max, has_max)
				if mr.pos < len(m.memory_raw) {
					write_bytes(&mbuf, m.memory_raw[mr.pos:])
				}
				new_memory_raw = mbuf[:]
				append(&owned_bufs, mbuf[:])
			}
		}
	}

	// 3. Patch defined mutable global initializers from snapshot.
	new_globals := make([dynamic]Global_Def, len(m.globals))
	defer delete(new_globals)
	copy(new_globals[:], m.globals[:])
	for sg in snap.globals {
		if sg.global_idx < m.n_global_imports { continue }
		di := int(sg.global_idx - m.n_global_imports)
		if di < 0 || di >= len(new_globals) { continue }
		g := &new_globals[di]
		if g.mutable != 1 || len(g.valtype) != 1 || g.valtype[0] != sg.valtype { continue }
		expr := make_const_expr_from_snap_global(sg)
		append(&owned_bufs, expr)
		g.init_expr = expr
		rep.patched_globals += 1
	}

	// 4. Neutralize `--noop` functions and `--drop-start`.
	new_codes := make([dynamic][]u8, len(m.codes))
	defer delete(new_codes)
	copy(new_codes[:], m.codes[:])

	if len(opts.noop_funcs) > 0 {
		Noop_Spec :: struct {
			active:      bool,
			has_i32_ret: bool,
			i32_ret:     i32,
		}
		want_noop := make(map[string]Noop_Spec, len(opts.noop_funcs))
		defer delete(want_noop)
		noop_def := make([]Noop_Spec, len(m.codes))
		defer delete(noop_def)

		for raw_nm in opts.noop_funcs {
			item := strings.trim_space(raw_nm)
			if len(item) == 0 { continue }
			spec := Noop_Spec{active = true}
			nm := item
			if eq := strings.index_byte(item, '='); eq > 0 {
				nm = strings.trim_space(item[:eq])
				val_s := strings.trim_space(item[eq + 1:])
				neg := false
				if strings.has_prefix(val_s, "-") {
					neg = true
					val_s = val_s[1:]
				}
				if v, ok := parse_uint_decimal(val_s); ok {
					spec.has_i32_ret = true
					spec.i32_ret = -i32(v) if neg else i32(v)
				}
			}
			if strings.has_prefix(nm, "#") {
				if idx, ok := parse_uint_decimal(nm[1:]); ok && idx >= 0 && idx < len(m.codes) {
					noop_def[idx] = spec
				}
				continue
			}
			want_noop[nm] = spec
		}

		// Match against export names.
		for ex in m.exports {
			if ex.kind == .Func && ex.index >= m.n_func_imports {
				if spec, ok := want_noop[ex.name]; ok {
					di := int(ex.index - m.n_func_imports)
					if di >= 0 && di < len(noop_def) { noop_def[di] = spec }
				}
			}
		}
		// Match against custom "name" section function names.
		for fidx, fnm in m.func_names {
			if fidx >= m.n_func_imports {
				if spec, ok := want_noop[fnm]; ok {
					di := int(fidx - m.n_func_imports)
					if di >= 0 && di < len(noop_def) { noop_def[di] = spec }
				}
			}
		}

		for di in 0 ..< len(m.codes) {
			spec := noop_def[di]
			if !spec.active { continue }
			ft := m.types[m.func_types[di]]
			nb, ok := make_noop_body(ft, spec.has_i32_ret, spec.i32_ret)
			if ok {
				append(&owned_bufs, nb)
				new_codes[di] = nb
				rep.nooped_funcs += 1
			}
		}
	}

	has_start := m.has_start
	if opts.drop_start && has_start {
		has_start = false
		rep.dropped_start = true
	}

	// 5. Check whether any surviving non-start/active code body references a data segment index
	//    (via `memory.init` or `data.drop`). Also ignore references inside the dropped `start_func`
	//    if it is unreachable? To keep validation 100% airtight BEFORE shaking, scan ALL bodies in `new_codes`.
	//    Wait: if `--drop-start` dropped `start_func` and no other function calls `start_func`, we can also
	//    neutralize `start_func` body so its passive `memory.init` refs vanish cleanly right here!
	if rep.dropped_start && m.start_func >= m.n_func_imports {
		sdi := int(m.start_func - m.n_func_imports)
		if sdi >= 0 && sdi < len(new_codes) {
			// Only neutralize start_func if it isn't exported or referenced anywhere in
			// codes, elems, globals, or table initializers.
			start_used := false
			for ex in m.exports {
				if ex.kind == .Func && ex.index == m.start_func { start_used = true; break }
			}
			if !start_used {
				for body, di in new_codes {
					if di == sdi { continue }
					refs: Expr_Refs
					serr_b := scan_code_body(body, &refs)
					if serr_b != .None {
						start_used = true
					} else {
						for c in refs.calls {
							if c == m.start_func { start_used = true; break }
						}
						if !start_used {
							for rf in refs.ref_funcs {
								if rf == m.start_func { start_used = true; break }
							}
						}
					}
					expr_refs_destroy(&refs)
					if start_used { break }
				}
			}
			if !start_used {
				for e in m.elems {
					if e.flags <= 3 {
						for fi in e.func_indices {
							if fi == m.start_func { start_used = true; break }
						}
					} else {
						for ex in e.exprs {
							er := reader_init(ex)
							refs: Expr_Refs
							if walk_expr(&er, &refs) != .None {
								start_used = true
							} else {
								for rf in refs.ref_funcs {
									if rf == m.start_func { start_used = true; break }
								}
							}
							expr_refs_destroy(&refs)
							if start_used { break }
						}
					}
					if start_used { break }
				}
			}
			if !start_used {
				for g in m.globals {
					gr := reader_init(g.init_expr)
					refs: Expr_Refs
					if walk_expr(&gr, &refs) != .None {
						start_used = true
					} else {
						for rf in refs.ref_funcs {
							if rf == m.start_func { start_used = true; break }
						}
					}
					expr_refs_destroy(&refs)
					if start_used { break }
				}
			}
			if !start_used {
				for tbl in m.tables {
					if !tbl.has_init { continue }
					tr := reader_init(tbl.init_expr)
					refs: Expr_Refs
					if walk_expr(&tr, &refs) != .None {
						start_used = true
					} else {
						for rf in refs.ref_funcs {
							if rf == m.start_func { start_used = true; break }
						}
					}
					expr_refs_destroy(&refs)
					if start_used { break }
				}
			}
			if !start_used {
				ft := m.types[m.func_types[sdi]]
				if nb, ok := make_noop_body(ft); ok {
					append(&owned_bufs, nb)
					new_codes[sdi] = nb
				}
			}
		}
	}

	has_any_data_ref := false
	for body in new_codes {
		refs: Expr_Refs
		if scan_code_body(body, &refs) == .None && len(refs.data_refs) > 0 {
			has_any_data_ref = true
		}
		expr_refs_destroy(&refs)
		if has_any_data_ref { break }
	}

	// 6. Reconstruct zero-trimmed active data segments from snapshot chunks.
	ZERO_SPLIT_THRESHOLD :: 16
	new_datas := make([dynamic]Data_Segment, 0, len(snap.chunks) + 16)
	defer delete(new_datas)

	if has_any_data_ref {
		// Preserve original data indices 0..<len(m.datas) so existing memory.init/data.drop remain valid;
		// replace old active segments with empty passive segments so they don't overwrite snapshot memory!
		for orig_d in m.datas {
			if orig_d.flags == 1 {
				append(&new_datas, orig_d)
			} else {
				append(&new_datas, Data_Segment{flags = 1, bytes = nil})
			}
		}
	}

	for ch in snap.chunks {
		n := len(ch.data)
		p := 0
		for p < n {
			for p < n && ch.data[p] == 0 { p += 1 }
			if p >= n { break }
			run_start := p
			for p < n {
				if ch.data[p] == 0 {
					zstart := p
					for p < n && ch.data[p] == 0 { p += 1 }
					if p >= n || (p - zstart) >= ZERO_SPLIT_THRESHOLD {
						chunk := ch.data[run_start:zstart]
						off_expr := make_i32_off_expr(i32(ch.offset) + i32(run_start))
						append(&owned_bufs, off_expr)
						append(&new_datas, Data_Segment{
							flags       = 0,
							offset_expr = off_expr,
							bytes       = chunk,
						})
						rep.data_segments += 1
						rep.data_bytes += len(chunk)
						run_start = -1
						break
					}
				} else {
					p += 1
				}
			}
			if run_start >= 0 && run_start < n {
				chunk := ch.data[run_start:n]
				off_expr := make_i32_off_expr(i32(ch.offset) + i32(run_start))
				append(&owned_bufs, off_expr)
				append(&new_datas, Data_Segment{
					flags       = 0,
					offset_expr = off_expr,
					bytes       = chunk,
				})
				rep.data_segments += 1
				rep.data_bytes += len(chunk)
			}
		}
	}

	// Drop stale reloc/linking custom sections; keep others.
	new_customs := make([dynamic]Custom_Section)
	defer delete(new_customs)
	for c in m.customs {
		if c.name == "linking" || strings.has_prefix(c.name, "reloc.") { continue }
		append(&new_customs, c)
	}

	out_mod := m^
	out_mod.imports = new_imports
	out_mod.memory_raw = new_memory_raw
	out_mod.globals = new_globals
	out_mod.has_start = has_start
	out_mod.codes = new_codes
	out_mod.datas = new_datas
	out_mod.has_data_count = has_any_data_ref
	out_mod.data_count = u32(len(new_datas))
	out_mod.customs = new_customs
	out_mod.total_bytes = m.total_bytes + rep.data_bytes + 4096

	out_bytes := encode_module(&out_mod, allocator)
	rep.out_bytes = len(out_bytes)
	return out_bytes, rep, .None
}
