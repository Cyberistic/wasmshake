package wasm

import "core:strings"

// Simple zero-RTTI in-place heapsort (avoids core:slice typeinfo bloat in wasmshake.wasm).
@(private="file")
sort_by_less :: proc(s: []$T, less: proc(a, b: T) -> bool) {
	n := len(s)
	if n < 2 { return }
	sift_down :: proc(s: []T, start, end: int, less: proc(a, b: T) -> bool) {
		root := start
		for {
			child := 2 * root + 1
			if child >= end { break }
			if child + 1 < end && less(s[child], s[child + 1]) {
				child += 1
			}
			if less(s[root], s[child]) {
				s[root], s[child] = s[child], s[root]
				root = child
			} else {
				break
			}
		}
	}
	for start := n / 2 - 1; start >= 0; start -= 1 {
		sift_down(s, start, n, less)
	}
	for end := n - 1; end > 0; end -= 1 {
		s[0], s[end] = s[end], s[0]
		sift_down(s, 0, end, less)
	}
}

// Compression-aware function reordering (`--reorder-funcs`):
//   1. Packs the hottest directly-called functions into 1-byte LEB128 slots (< 128)
//      to shrink raw `call <fidx>` encodings.
//   2. Orders remaining functions by DFS call-graph locality from exports/start,
//      then clusters indirect-only functions by (type_idx, size_bucket) + DFS so
//      Brotli-11 / Gzip-9 LZ77 windows match shared idioms and call neighborhoods!
//   3. Remaps ALL function indices across Code, Exports, Start, Globals, Elements,
//      and custom "name" section (preserving strict ascending index order in "name").

@(private="file")
Name_Entry :: struct {
	idx:  u32,
	name: string,
}

@(private="file")
Local_Name_Entry :: struct {
	idx:        u32,
	raw_locals: []u8,
}

@(private="file")
rewrite_name_section_sorted :: proc(payload: []u8, func_map: []u32, allocator := context.allocator) -> []u8 {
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
		case 0:
			write_byte(&out, sub_id)
			write_uleb32(&out, u32(len(sub_bytes)))
			write_bytes(&out, sub_bytes)
		case 1:
			sr := reader_init(sub_bytes)
			cnt, ce := read_uleb32(&sr)
			if ce != .None { continue }
			kept := make([dynamic]Name_Entry, 0, int(cnt))
			defer delete(kept)
			for _ in 0 ..< cnt {
				fi, fe := read_uleb32(&sr)
				if fe != .None { break }
				nm, ne := read_name(&sr)
				if ne != .None { break }
				if int(fi) < len(func_map) {
					append(&kept, Name_Entry{idx = func_map[fi], name = nm})
				}
			}
			sort_by_less(kept[:], proc(a, b: Name_Entry) -> bool { return a.idx < b.idx })
			clear(&sub_buf)
			write_uleb32(&sub_buf, u32(len(kept)))
			for k in kept {
				write_uleb32(&sub_buf, k.idx)
				write_name(&sub_buf, k.name)
			}
			write_byte(&out, 1)
			write_uleb32(&out, u32(len(sub_buf)))
			write_bytes(&out, sub_buf[:])
		case 2:
			sr := reader_init(sub_bytes)
			cnt, ce := read_uleb32(&sr)
			if ce != .None { continue }
			kept := make([dynamic]Local_Name_Entry, 0, int(cnt))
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
				if int(fi) < len(func_map) {
					append(&kept, Local_Name_Entry{idx = func_map[fi], raw_locals = sub_bytes[lstart:sr.pos]})
				}
			}
			sort_by_less(kept[:], proc(a, b: Local_Name_Entry) -> bool { return a.idx < b.idx })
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

reorder_module_funcs :: proc(m: ^Module, allocator := context.allocator) -> ([]u8, Error) {
	context.allocator = allocator
	n_defs := len(m.codes)
	if n_defs <= 1 {
		return encode_module(m, allocator), .None
	}

	// Step 1: Build direct call counts and call adjacency lists for defined functions.
	call_count := make([]int, n_defs)
	defer delete(call_count)
	callees := make([][dynamic]int, n_defs)
	defer {
		for &c in callees { delete(c) }
		delete(callees)
	}

	for di in 0 ..< n_defs {
		refs: Expr_Refs
		defer expr_refs_destroy(&refs)
		err := scan_code_body(m.codes[di], &refs)
		if err != .None { return nil, err }
		seen_c := make(map[int]bool)
		defer delete(seen_c)
		for callee in refs.calls {
			if callee < m.n_func_imports { continue }
			cdi := int(callee - m.n_func_imports)
			if cdi < 0 || cdi >= n_defs { continue }
			call_count[cdi] += 1
			if cdi != di && !seen_c[cdi] {
				seen_c[cdi] = true
				append(&callees[di], cdi)
			}
		}
	}

	// Step 2: Build permutation `perm` (new_di -> old_di).
	visited := make([]bool, n_defs)
	defer delete(visited)
	perm := make([dynamic]int, 0, n_defs)
	defer delete(perm)

	// Iterative DFS helper (avoids stack overflow on deep call graphs!).
	dfs_from :: proc(root: int, callees: [][dynamic]int, visited: []bool, perm: ^[dynamic]int) {
		if root < 0 || root >= len(visited) || visited[root] { return }
		stk := make([dynamic]int, 0, 32)
		defer delete(stk)
		append(&stk, root)
		for len(stk) > 0 {
			u := pop(&stk)
			if visited[u] { continue }
			visited[u] = true
			append(perm, u)
			// Push children in reverse instruction order so first callee is visited first!
			cs := callees[u]
			for j := len(cs) - 1; j >= 0; j -= 1 {
				v := cs[j]
				if !visited[v] {
					append(&stk, v)
				}
			}
		}
	}

	// 2a. Pack top frequently-called functions into 1-byte LEB128 slots (< 128) when beneficial.
	leb1_slots := 128 - int(m.n_func_imports)
	if leb1_slots > 0 && n_defs > leb1_slots {
		Hot_Item :: struct { di: int, cnt: int }
		hot := make([dynamic]Hot_Item, 0, n_defs)
		defer delete(hot)
		for di in 0 ..< n_defs {
			if call_count[di] >= 3 {
				append(&hot, Hot_Item{di = di, cnt = call_count[di]})
			}
		}
		sort_by_less(hot[:], proc(a, b: Hot_Item) -> bool {
			if a.cnt != b.cnt { return a.cnt > b.cnt }
			return a.di < b.di
		})
		take := min(len(hot), leb1_slots)
		for i in 0 ..< take {
			di := hot[i].di
			visited[di] = true
			append(&perm, di)
		}
	}

	// 2b. DFS call-graph traversal from start_func and exports.
	if m.has_start && m.start_func >= m.n_func_imports {
		dfs_from(int(m.start_func - m.n_func_imports), callees, visited, &perm)
	}
	for ex in m.exports {
		if ex.kind == .Func && ex.index >= m.n_func_imports {
			dfs_from(int(ex.index - m.n_func_imports), callees, visited, &perm)
		}
	}

	// 2c. Cluster remaining unvisited functions (e.g. indirect-table-only) by (type_idx, size_bucket) + DFS!
	Rem_Item :: struct {
		di:      int,
		ty:      u32,
		sz_bkt:  int,
	}
	rem := make([dynamic]Rem_Item, 0, n_defs - len(perm))
	defer delete(rem)
	for di in 0 ..< n_defs {
		if !visited[di] {
			append(&rem, Rem_Item{
				di     = di,
				ty     = m.func_types[di],
				sz_bkt = len(m.codes[di]) / 64,
			})
		}
	}
	sort_by_less(rem[:], proc(a, b: Rem_Item) -> bool {
		if a.ty != b.ty { return a.ty < b.ty }
		if a.sz_bkt != b.sz_bkt { return a.sz_bkt < b.sz_bkt }
		return a.di < b.di
	})
	for item in rem {
		dfs_from(item.di, callees, visited, &perm)
	}

	// Check if permutation is identity (skip rewrite if unchanged).
	is_identity := true
	for old_di, new_di in perm {
		if old_di != new_di { is_identity = false; break }
	}
	if is_identity {
		return encode_module(m, allocator), .None
	}

	// Step 3: Build old funcidx -> new funcidx map.
	n_total_funcs := int(total_func_count(m))
	func_map := make([]u32, n_total_funcs)
	defer delete(func_map)
	for i in 0 ..< int(m.n_func_imports) {
		func_map[i] = u32(i)
	}
	for old_di, new_di in perm {
		func_map[int(m.n_func_imports) + old_di] = m.n_func_imports + u32(new_di)
	}

	remap := Index_Remap{func_map = func_map}
	owned_bufs := make([dynamic][]u8)
	defer {
		for b in owned_bufs { delete(b) }
		delete(owned_bufs)
	}

	// Reorder & rewrite Function + Code sections.
	new_func_types := make([dynamic]u32, n_defs)
	defer delete(new_func_types)
	new_codes := make([dynamic][]u8, n_defs)
	defer delete(new_codes)
	for old_di, new_di in perm {
		new_func_types[new_di] = m.func_types[old_di]
		rb, rerr := rewrite_code_body(m.codes[old_di], &remap)
		if rerr != .None { return nil, rerr }
		append(&owned_bufs, rb)
		new_codes[new_di] = rb
	}

	// Remap Globals (`ref.func` in init_expr).
	new_globals := make([dynamic]Global_Def, len(m.globals))
	defer delete(new_globals)
	for g, i in m.globals {
		ng := g
		ri, rerr := rewrite_const_expr(g.init_expr, &remap)
		if rerr != .None { return nil, rerr }
		append(&owned_bufs, ri)
		ng.init_expr = ri
		new_globals[i] = ng
	}

	// Remap Exports.
	new_exports := make([dynamic]Export, len(m.exports))
	defer delete(new_exports)
	for ex, i in m.exports {
		nex := ex
		if nex.kind == .Func && int(nex.index) < len(func_map) {
			nex.index = func_map[nex.index]
		}
		new_exports[i] = nex
	}

	// Remap Start.
	new_start := m.start_func
	if m.has_start && int(m.start_func) < len(func_map) {
		new_start = func_map[m.start_func]
	}

	// Remap Elements.
	new_elems := make([dynamic]Elem_Segment, len(m.elems))
	defer {
		for &e in new_elems {
			delete(e.func_indices)
			delete(e.exprs)
		}
		delete(new_elems)
	}
	for seg, ei in m.elems {
		nseg := Elem_Segment{
			flags       = seg.flags,
			table_idx   = seg.table_idx,
			offset_expr = seg.offset_expr,
			elem_kind   = seg.elem_kind,
			ref_type    = seg.ref_type,
		}
		if seg.flags <= 3 {
			nseg.func_indices = make([dynamic]u32, len(seg.func_indices))
			for fi, j in seg.func_indices {
				nseg.func_indices[j] = func_map[fi] if int(fi) < len(func_map) else fi
			}
		} else {
			nseg.exprs = make([dynamic][]u8, len(seg.exprs))
			for ex, j in seg.exprs {
				rex, rerr := rewrite_const_expr(ex, &remap)
				if rerr != .None { return nil, rerr }
				append(&owned_bufs, rex)
				nseg.exprs[j] = rex
			}
		}
		new_elems[ei] = nseg
	}

	// Remap Custom sections (sort "name" entries by ascending new funcidx; drop stale reloc/linking).
	new_customs := make([dynamic]Custom_Section)
	defer delete(new_customs)
	for c in m.customs {
		if c.name == "linking" || strings.has_prefix(c.name, "reloc.") { continue }
		if c.name == "name" {
			rn := rewrite_name_section_sorted(c.payload, func_map)
			append(&owned_bufs, rn)
			append(&new_customs, Custom_Section{name = "name", raw_full = rn})
		} else {
			append(&new_customs, c)
		}
	}

	out_mod := m^
	out_mod.func_types = new_func_types
	out_mod.codes = new_codes
	out_mod.globals = new_globals
	out_mod.exports = new_exports
	out_mod.start_func = new_start
	out_mod.elems = new_elems
	out_mod.customs = new_customs
	return encode_module(&out_mod, allocator), .None
}
