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

// Layout strategies for function reordering (`reorder_module_funcs`).
Layout_Mode :: enum u8 {
	Default_Locality = 0, // Legacy default (LEB1 hot-packing + DFS when unweighted; C³ density when weighted)
	Compressed       = 1, // LZ77/Brotli-friendly: C³ clustering + name-prefix/type/size grouping, NO LEB1 scatter
	Warmup           = 2, // Streaming-compile-first: hot C³ clusters first, pathological giant bodies pushed to tail
}

@(private="file")
C3_MAX_CLUSTER_SIZE :: u64(64 * 1024)

@(private="file")
C3_MAX_DENSITY_DEGRADE :: u128(8)

@(private="file")
WARMUP_GIANT_BODY_THRESHOLD :: 32 * 1024

// Extract a zero-allocation namespace/module prefix from a symbol or demangled function name.
@(private="file")
extract_name_prefix :: proc(name: string) -> string {
	s := name
	for len(s) > 0 && (s[0] == '_' || s[0] == '$') {
		s = s[1:]
	}
	if len(s) == 0 { return "" }
	// Rust / C++ namespace separator `::`
	if idx := strings.last_index(s, "::"); idx > 0 {
		return s[:idx]
	}
	// Odin / Go / JS module separator `.`
	if idx := strings.last_index_byte(s, '.'); idx > 0 {
		return s[:idx]
	}
	// C / Emscripten prefix up to first `_` (at least 2 chars)
	if idx := strings.index_byte(s, '_'); idx >= 2 {
		return s[:idx]
	}
	return ""
}

// Pure-Odin C³ (Call-Chain Clustering, Ottoni & Maher CGO '17 / lld CallGraphSort)
// producing a defined-function permutation `perm` (new_di -> old_di).
@(private="file")
build_c3_permutation :: proc(
	m: ^Module,
	mode: Layout_Mode,
	profile_hot_defs: []bool,
	func_weights: []u64,
	perm: ^[dynamic]int,
) -> Error {
	n_defs := len(m.codes)

	is_hot := make([]bool, n_defs)
	defer delete(is_hot)
	self_weight := make([]u64, n_defs)
	defer delete(self_weight)

	has_weights := len(func_weights) > 0
	has_profile := len(profile_hot_defs) > 0

	for di in 0 ..< n_defs {
		w: u64 = func_weights[di] if (has_weights && di < len(func_weights)) else 0
		h := (has_profile && di < len(profile_hot_defs) && profile_hot_defs[di]) || w > 0
		is_hot[di] = h
		if w > 0 {
			self_weight[di] = w
		} else if h {
			self_weight[di] = 100
		}
	}

	// Mark export/start entrypoints for deterministic tie-breaking.
	is_entry := make([]bool, n_defs)
	defer delete(is_entry)
	if m.has_start && m.start_func >= m.n_func_imports {
		sdi := int(m.start_func - m.n_func_imports)
		if sdi >= 0 && sdi < n_defs { is_entry[sdi] = true }
	}
	for ex in m.exports {
		if ex.kind == .Func && ex.index >= m.n_func_imports {
			edi := int(ex.index - m.n_func_imports)
			if edi >= 0 && edi < n_defs { is_entry[edi] = true }
		}
	}

	// Scan direct call graph and record best incoming caller (predecessor) per callee.
	in_weight := make([]u64, n_defs)
	defer delete(in_weight)
	best_pred := make([]int, n_defs)
	defer delete(best_pred)
	best_pred_w := make([]u64, n_defs)
	defer delete(best_pred_w)
	for i in 0 ..< n_defs { best_pred[i] = -1 }

	site_counts := make(map[int]u64)
	defer delete(site_counts)

	for di in 0 ..< n_defs {
		refs: Expr_Refs
		defer expr_refs_destroy(&refs)
		err := scan_code_body(m.codes[di], &refs)
		if err != .None { return err }
		clear(&site_counts)
		for callee in refs.calls {
			if callee < m.n_func_imports { continue }
			cdi := int(callee - m.n_func_imports)
			if cdi < 0 || cdi >= n_defs || cdi == di { continue }
			site_counts[cdi] = site_counts[cdi] + 1
		}
		for cdi, cnt in site_counts {
			ew: u64
			if has_weights {
				wu := self_weight[di]
				wv := self_weight[cdi]
				if wu > 0 && wv > 0 {
					ew = min(wu, wv) * cnt
				} else {
					mx := max(wu, wv)
					ew = (max(u64(1), mx / 10) if mx > 0 else 1) * cnt
				}
			} else if has_profile {
				if is_hot[di] && is_hot[cdi] {
					ew = 100 * cnt
				} else if !is_hot[di] && !is_hot[cdi] {
					ew = 5 * cnt
				} else {
					ew = cnt
				}
			} else {
				ew = cnt
			}
			in_weight[cdi] += ew
			if ew > best_pred_w[cdi] || (ew == best_pred_w[cdi] && ew > 0 && (best_pred[cdi] < 0 || di < best_pred[cdi])) {
				best_pred_w[cdi] = ew
				best_pred[cdi] = di
			}
		}
	}

	Cluster :: struct {
		members:  [dynamic]int,
		weight:   u64,
		size:     u64,
		is_hot:   bool,
		is_giant: bool,
		is_entry: bool,
		merged:   bool,
		leader:   int,
		prefix:   string,
		dom_ty:   u32,
		sz_bkt:   int,
	}

	clusters := make([]Cluster, n_defs)
	defer {
		for &c in clusters { delete(c.members) }
		delete(clusters)
	}
	parent := make([]int, n_defs)
	defer delete(parent)

	for di in 0 ..< n_defs {
		parent[di] = di
		sz := u64(len(m.codes[di]))
		eff_sz := max(sz, u64(16))
		fidx := m.n_func_imports + u32(di)
		fname := m.func_names[fidx]
		c := Cluster{
			weight   = self_weight[di] + in_weight[di],
			size     = eff_sz,
			is_hot   = is_hot[di],
			is_giant = len(m.codes[di]) > WARMUP_GIANT_BODY_THRESHOLD,
			is_entry = is_entry[di],
			leader   = di,
			prefix   = extract_name_prefix(fname),
			dom_ty   = m.func_types[di],
			sz_bkt   = len(m.codes[di]) / 64,
		}
		append(&c.members, di)
		clusters[di] = c
	}

	find_cluster :: proc(parent: []int, x: int) -> int {
		r := x
		for parent[r] != r {
			parent[r] = parent[parent[r]]
			r = parent[r]
		}
		return r
	}

	// Order candidate functions by descending (is_hot, weight / size) density.
	Cand :: struct {
		di:     int,
		is_hot: bool,
		weight: u64,
		size:   u64,
	}
	cands := make([]Cand, n_defs)
	defer delete(cands)
	for di in 0 ..< n_defs {
		cands[di] = Cand{
			di     = di,
			is_hot = clusters[di].is_hot,
			weight = clusters[di].weight,
			size   = clusters[di].size,
		}
	}
	sort_by_less(cands, proc(a, b: Cand) -> bool {
		if a.is_hot != b.is_hot { return a.is_hot }
		lhs := u128(a.weight) * u128(b.size)
		rhs := u128(b.weight) * u128(a.size)
		if lhs != rhs { return lhs > rhs }
		return a.di < b.di
	})

	// Greedily merge each function's cluster onto its hottest caller's cluster (C³).
	for cand in cands {
		v := cand.di
		u := best_pred[v]
		if u < 0 || best_pred_w[v] == 0 { continue }

		cu := find_cluster(parent, u)
		cv := find_cluster(parent, v)
		if cu == cv { continue }

		// In Warmup mode, keep cold giant bodies isolated so they never pollute hot/normal chains.
		if mode == .Warmup {
			u_cold_giant := !clusters[cu].is_hot && clusters[cu].is_giant
			v_cold_giant := !clusters[cv].is_hot && clusters[cv].is_giant
			if u_cold_giant || v_cold_giant { continue }
			// Also avoid merging a cold cluster into a hot cluster if it isn't hot.
			if clusters[cu].is_hot != clusters[cv].is_hot { continue }
		}

		combined_sz := clusters[cu].size + clusters[cv].size
		if combined_sz > C3_MAX_CLUSTER_SIZE { continue }

		// Density degradation guard (8x max degradation vs the denser of cu, cv).
		combined_w := clusters[cu].weight + clusters[cv].weight
		if clusters[cu].weight > 0 || clusters[cv].weight > 0 {
			hotter_w := clusters[cu].weight
			hotter_s := clusters[cu].size
			if u128(clusters[cv].weight) * u128(hotter_s) > u128(hotter_w) * u128(clusters[cv].size) {
				hotter_w = clusters[cv].weight
				hotter_s = clusters[cv].size
			}
			if u128(combined_w) * u128(hotter_s) * C3_MAX_DENSITY_DEGRADE < u128(hotter_w) * u128(combined_sz) {
				continue
			}
		}

		// Merge cv onto tail of cu (caller precedes callee).
		append(&clusters[cu].members, ..clusters[cv].members[:])
		clusters[cu].size = combined_sz
		clusters[cu].weight = combined_w
		clusters[cu].is_hot = clusters[cu].is_hot || clusters[cv].is_hot
		clusters[cu].is_giant = clusters[cu].is_giant || clusters[cv].is_giant
		clusters[cu].is_entry = clusters[cu].is_entry || clusters[cv].is_entry
		clusters[cv].merged = true
		parent[cv] = cu
	}

	// Collect surviving root clusters and sort according to layout mode.
	Sort_Cluster :: struct {
		cid:      int,
		tier:     u8,
		weight:   u64,
		size:     u64,
		is_entry: bool,
		leader:   int,
		prefix:   string,
		dom_ty:   u32,
		sz_bkt:   int,
	}
	roots := make([dynamic]Sort_Cluster, 0, n_defs)
	defer delete(roots)
	for cid in 0 ..< n_defs {
		if clusters[cid].merged { continue }
		c := &clusters[cid]
		tier: u8 = 0
		if mode == .Warmup {
			if c.is_hot && !c.is_giant {
				tier = 0
			} else if c.is_hot && c.is_giant {
				tier = 1
			} else if !c.is_hot && !c.is_giant {
				tier = 2
			} else {
				tier = 3 // cold pathological giant functions pushed to very tail
			}
		} else {
			tier = 0 if c.is_hot else 1
		}
		append(&roots, Sort_Cluster{
			cid      = cid,
			tier     = tier,
			weight   = c.weight,
			size     = c.size,
			is_entry = c.is_entry,
			leader   = c.leader,
			prefix   = c.prefix,
			dom_ty   = c.dom_ty,
			sz_bkt   = c.sz_bkt,
		})
	}

	switch mode {
	case .Warmup:
		sort_by_less(roots[:], proc(a, b: Sort_Cluster) -> bool {
			if a.tier != b.tier { return a.tier < b.tier }
			if a.tier == 3 {
				// Push biggest pathological cold giants to the very end.
				if a.size != b.size { return a.size < b.size }
				return a.leader < b.leader
			}
			lhs := u128(a.weight) * u128(b.size)
			rhs := u128(b.weight) * u128(a.size)
			if lhs != rhs { return lhs > rhs }
			if a.is_entry != b.is_entry { return a.is_entry }
			return a.leader < b.leader
		})
	case .Compressed:
		// LZ77/Brotli-friendly: group C³ chains by name prefix, function type, and size bucket
		// without destructive LEB1 hot-packing scatter.
		sort_by_less(roots[:], proc(a, b: Sort_Cluster) -> bool {
			a_has := len(a.prefix) > 0
			b_has := len(b.prefix) > 0
			if a_has != b_has { return a_has }
			if a.prefix != b.prefix { return a.prefix < b.prefix }
			if a.dom_ty != b.dom_ty { return a.dom_ty < b.dom_ty }
			if a.sz_bkt != b.sz_bkt { return a.sz_bkt < b.sz_bkt }
			lhs := u128(a.weight) * u128(b.size)
			rhs := u128(b.weight) * u128(a.size)
			if lhs != rhs { return lhs > rhs }
			return a.leader < b.leader
		})
	case .Default_Locality:
		sort_by_less(roots[:], proc(a, b: Sort_Cluster) -> bool {
			if a.tier != b.tier { return a.tier < b.tier }
			lhs := u128(a.weight) * u128(b.size)
			rhs := u128(b.weight) * u128(a.size)
			if lhs != rhs { return lhs > rhs }
			if a.is_entry != b.is_entry { return a.is_entry }
			return a.leader < b.leader
		})
	}

	for rc in roots {
		append(perm, ..clusters[rc.cid].members[:])
	}
	return .None
}

reorder_module_funcs :: proc(
	m: ^Module,
	allocator := context.allocator,
	mode := Layout_Mode.Default_Locality,
	profile_hot_defs: []bool = nil,
	func_weights: []u64 = nil,
) -> ([]u8, Error) {
	context.allocator = allocator
	n_defs := len(m.codes)
	if n_defs <= 1 {
		return encode_module(m, allocator), .None
	}

	// Build permutation `perm` (new_di -> old_di).
	perm := make([dynamic]int, 0, n_defs)
	defer delete(perm)

	use_c3 := mode != .Default_Locality || len(profile_hot_defs) > 0 || len(func_weights) > 0
	if use_c3 {
		if err := build_c3_permutation(m, mode, profile_hot_defs, func_weights, &perm); err != .None {
			return nil, err
		}
	} else {
		// Legacy Default_Locality (unweighted): LEB1 hot-packing + DFS call-graph locality.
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

		visited := make([]bool, n_defs)
		defer delete(visited)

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
