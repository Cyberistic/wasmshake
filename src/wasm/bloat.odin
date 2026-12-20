package wasm

import "core:fmt"
import "core:slice"

// Built-in Retainer / Bloat Profiler (`wasmshake bloat`), inspired by Rust `twiggy`:
// Computes exact dominator tree (Cooper-Harvey-Kennedy iterative algorithm) and
// retained code bytes for every live function and `call_indirect` signature group,
// prints shortest retainer chains from exports, and recommends actionable flags.

Bloat_Options :: struct {
	top_n: int,
	shake: Shake_Options,
}

Bloat_Node_Kind :: enum u8 {
	Root,
	Export,
	Func,
	Sig_Group,
}

Bloat_Node :: struct {
	kind:          Bloat_Node_Kind,
	label:         string,
	fidx:          u32,
	table_idx:     int,
	canon_sig:     int,
	slot_count:    int,
	shallow_bytes: int,
	retained_bytes:int,
	idom:          int,
	bfs_parent:    int,
}

Bloat_Report :: struct {
	total_bytes:       int,
	live_code_bytes:   int,
	total_data_bytes:  int,
	active_zero_bytes: int,
	custom_bytes:      int,
	nodes:             [dynamic]Bloat_Node,
	edges:             [][dynamic]int,
}

bloat_report_destroy :: proc(rep: ^Bloat_Report) {
	delete(rep.nodes)
	for &e in rep.edges { delete(e) }
	delete(rep.edges)
}

@(private="file")
compute_dominators :: proc(n: int, root: int, adj: [][dynamic]int, idom_out: []int) {
	// Iterative DFS to compute reverse post-order (RPO) over reachable nodes from `root`.
	visited := make([]bool, n)
	defer delete(visited)
	post := make([dynamic]int, 0, n)
	defer delete(post)

	Frame :: struct { u: int, idx: int }
	stack := make([dynamic]Frame, 0, 64)
	defer delete(stack)

	visited[root] = true
	append(&stack, Frame{u = root, idx = 0})
	for len(stack) > 0 {
		top := &stack[len(stack) - 1]
		u := top.u
		if top.idx < len(adj[u]) {
			v := adj[u][top.idx]
			top.idx += 1
			if !visited[v] {
				visited[v] = true
				append(&stack, Frame{u = v, idx = 0})
			}
		} else {
			append(&post, u)
			pop(&stack)
		}
	}

	// rpo_num[u] = 0..m-1 (0 for root); -1 if unreachable.
	m := len(post)
	rpo := make([]int, m)
	defer delete(rpo)
	rpo_num := make([]int, n)
	defer delete(rpo_num)
	for i in 0 ..< n {
		rpo_num[i] = -1
		idom_out[i] = -1
	}
	for i in 0 ..< m {
		u := post[m - 1 - i]
		rpo[i] = u
		rpo_num[u] = i
	}

	// Build predecessor lists restricted to reachable nodes.
	preds := make([][dynamic]int, n)
	defer {
		for &p in preds { delete(p) }
		delete(preds)
	}
	for u in rpo {
		for v in adj[u] {
			if rpo_num[v] >= 0 {
				append(&preds[v], u)
			}
		}
	}

	// Cooper-Harvey-Kennedy iterative dominator fixed-point.
	idom_out[root] = root
	intersect :: proc(b1_in, b2_in: int, idom_out: []int, rpo_num: []int) -> int {
		f1 := b1_in
		f2 := b2_in
		for f1 != f2 {
			for rpo_num[f1] > rpo_num[f2] {
				f1 = idom_out[f1]
			}
			for rpo_num[f2] > rpo_num[f1] {
				f2 = idom_out[f2]
			}
		}
		return f1
	}

	changed := true
	for changed {
		changed = false
		for i in 1 ..< m {
			b := rpo[i]
			new_idom := -1
			for p in preds[b] {
				if idom_out[p] >= 0 {
					if new_idom < 0 {
						new_idom = p
					} else {
						new_idom = intersect(p, new_idom, idom_out, rpo_num)
					}
				}
			}
			if new_idom >= 0 && idom_out[b] != new_idom {
				idom_out[b] = new_idom
				changed = true
			}
		}
	}
}

@(private="file")
compute_bfs_parents :: proc(n: int, root: int, adj: [][dynamic]int, parent_out: []int) {
	for i in 0 ..< n { parent_out[i] = -1 }
	q := make([dynamic]int, 0, n)
	defer delete(q)
	parent_out[root] = root
	append(&q, root)
	head := 0
	for head < len(q) {
		u := q[head]
		head += 1
		for v in adj[u] {
			if parent_out[v] < 0 {
				parent_out[v] = u
				append(&q, v)
			}
		}
	}
}

@(private="file")
count_trimmable_data_zeros :: proc(m: ^Module) -> int {
	total := 0
	for d in m.datas {
		if d.flags != 0 && d.flags != 2 { continue }
		n := len(d.bytes)
		p := 0
		for p < n {
			if d.bytes[p] == 0 {
				z := p
				for p < n && d.bytes[p] == 0 { p += 1 }
				run := p - z
				if z == 0 || p == n || run >= 16 {
					total += run
				}
			} else {
				p += 1
			}
		}
	}
	return total
}

analyze_bloat :: proc(m: ^Module, opts: Bloat_Options) -> (Bloat_Report, Error) {
	rep: Bloat_Report
	rep.total_bytes = m.total_bytes
	for d in m.datas { rep.total_data_bytes += len(d.bytes) }
	rep.active_zero_bytes = count_trimmable_data_zeros(m)
	for st in m.section_stats {
		if st.id == SECTION_CUSTOM { rep.custom_bytes += st.bytes }
	}

	rc, err := analyze_reachability(m, opts.shake)
	if err != .None { return rep, err }
	defer reachability_destroy(&rc)

	n_funcs := int(total_func_count(m))
	n_tables := int(m.n_table_imports) + len(m.tables)

	// Export names map for labeling unnamed functions.
	export_names := make(map[u32]string)
	defer delete(export_names)
	for ex in m.exports {
		if ex.kind == .Func { export_names[ex.index] = ex.name }
	}

	// Canonical signature representative type index.
	canon_rep := make([]int, rc.n_canon_types)
	defer delete(canon_rep)
	for i in 0 ..< rc.n_canon_types { canon_rep[i] = -1 }
	for i in 0 ..< len(m.types) {
		c := rc.canon_type[i]
		if canon_rep[c] == -1 { canon_rep[c] = i }
	}

	// Node 0: virtual ROOT.
	append(&rep.nodes, Bloat_Node{kind = .Root, label = "<root>", idom = -1, bfs_parent = -1})

	// Allocate nodes for live functions.
	func_node := make([]int, n_funcs)
	defer delete(func_node)
	for i in 0 ..< n_funcs { func_node[i] = -1 }

	for fidx in 0 ..< n_funcs {
		if !rc.live_func[fidx] { continue }
		shallow := 0
		if u32(fidx) >= m.n_func_imports {
			shallow = len(m.codes[u32(fidx) - m.n_func_imports])
		}
		rep.live_code_bytes += shallow
		label := ""
		if nm, ok := m.func_names[u32(fidx)]; ok {
			label = nm
		} else if en, ok_ex := export_names[u32(fidx)]; ok_ex {
			label = fmt.tprintf("export:%s", en)
		} else if u32(fidx) < m.n_func_imports {
			label = fmt.tprintf("import#%d", fidx)
		} else {
			label = fmt.tprintf("func#%d", fidx)
		}
		func_node[fidx] = len(rep.nodes)
		append(&rep.nodes, Bloat_Node{
			kind          = .Func,
			label         = label,
			fidx          = u32(fidx),
			shallow_bytes = shallow,
			idom          = -1,
			bfs_parent    = -1,
		})
	}

	// Allocate nodes for kept function exports.
	export_nodes := make([dynamic][2]int) // {export_node_id, target_func_node_id}
	defer delete(export_nodes)
	for ex, i in m.exports {
		if !rc.kept_export[i] || ex.kind != .Func { continue }
		fn := func_node[ex.index]
		if fn < 0 { continue }
		en := len(rep.nodes)
		append(&rep.nodes, Bloat_Node{
			kind       = .Export,
			label      = fmt.tprintf("export %q", ex.name),
			fidx       = ex.index,
			idom       = -1,
			bfs_parent = -1,
		})
		append(&export_nodes, [2]int{en, fn})
	}

	// Allocate nodes for active (table, canon_sig) call_indirect groups.
	sig_node := make([][]int, n_tables)
	defer {
		for row in sig_node { delete(row) }
		delete(sig_node)
	}
	for t in 0 ..< n_tables {
		sig_node[t] = make([]int, rc.n_canon_types)
		for cs in 0 ..< rc.n_canon_types { sig_node[t][cs] = -1 }
	}
	for t in 0 ..< n_tables {
		if !rc.any_indirect_on_table[t] && !rc.table_open[t] { continue }
		for cs in 0 ..< rc.n_canon_types {
			if rc.called_sigs[t][cs] || rc.table_open[t] {
				sig_str := "?"
				if canon_rep[cs] >= 0 { sig_str = format_type_sig(m.types[canon_rep[cs]]) }
				sn := len(rep.nodes)
				sig_node[t][cs] = sn
				append(&rep.nodes, Bloat_Node{
					kind       = .Sig_Group,
					label      = fmt.tprintf("call_indirect sig %s (tbl %d)", sig_str, t),
					table_idx  = t,
					canon_sig  = cs,
					idom       = -1,
					bfs_parent = -1,
				})
			}
		}
	}

	// Build directed retainer graph edges.
	n_nodes := len(rep.nodes)
	rep.edges = make([][dynamic]int, n_nodes)
	add_edge :: proc(edges: [][dynamic]int, u, v: int) {
		if u < 0 || v < 0 || u == v { return }
		for existing in edges[u] {
			if existing == v { return }
		}
		append(&edges[u], v)
	}

	// ROOT -> Export -> Func
	for pair in export_nodes {
		add_edge(rep.edges, 0, pair[0])
		add_edge(rep.edges, pair[0], pair[1])
	}
	if m.has_start && int(m.start_func) < n_funcs && func_node[m.start_func] >= 0 {
		add_edge(rep.edges, 0, func_node[m.start_func])
	}

	// Func -> direct calls / ref.func / call_indirect sig groups.
	for di in 0 ..< len(m.codes) {
		fidx := m.n_func_imports + u32(di)
		u := func_node[fidx]
		if u < 0 { continue }
		refs := &rc.body_refs[di]
		for callee in refs.calls {
			if int(callee) < n_funcs { add_edge(rep.edges, u, func_node[callee]) }
		}
		for rf in refs.ref_funcs {
			if int(rf) < n_funcs { add_edge(rep.edges, u, func_node[rf]) }
		}
		for ic in refs.indirect_calls {
			if int(ic.table_idx) < n_tables && int(ic.type_idx) < len(rc.canon_type) {
				cs := rc.canon_type[ic.type_idx]
				add_edge(rep.edges, u, sig_node[ic.table_idx][cs])
			}
		}
	}

	// Table / Sig_Group -> target table functions.
	for seg, ei in m.elems {
		is_active := (seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6)
		if !is_active && !rc.live_elem[ei] { continue }
		for t in 0 ..< n_tables {
			if !rc.elem_targets_table[ei][t] { continue }
			if seg.flags <= 3 {
				for fi in seg.func_indices {
					if int(fi) >= n_funcs || func_node[fi] < 0 { continue }
					if t == 0 && rc.reloc_table_applied && !rc.table_open[0] && !rc.reloc_live_table_func[fi] {
						continue
					}
					ft, ok := func_type_index(m, fi)
					if !ok || int(ft) >= len(rc.canon_type) { continue }
					cs := rc.canon_type[ft]
					if rc.table_open[t] {
						// Open table is rooted directly at ROOT via its sig group (or root).
						if sig_node[t][cs] >= 0 {
							add_edge(rep.edges, 0, sig_node[t][cs])
							add_edge(rep.edges, sig_node[t][cs], func_node[fi])
							rep.nodes[sig_node[t][cs]].slot_count += 1
						} else {
							add_edge(rep.edges, 0, func_node[fi])
						}
					} else if rc.called_sigs[t][cs] && sig_node[t][cs] >= 0 {
						add_edge(rep.edges, sig_node[t][cs], func_node[fi])
						rep.nodes[sig_node[t][cs]].slot_count += 1
					} else if !opts.shake.prune_indirect_by_sig && !rc.reloc_table_applied && rc.any_indirect_on_table[t] {
						// Conservative mode: uncalled signatures are still held alive by any_indirect_on_table.
						add_edge(rep.edges, 0, func_node[fi])
					}
				}
			}
		}
	}

	// Compute exact dominator tree & shortest BFS retainer chains from ROOT (0).
	idom := make([]int, n_nodes)
	defer delete(idom)
	compute_dominators(n_nodes, 0, rep.edges, idom)

	bfs_parent := make([]int, n_nodes)
	defer delete(bfs_parent)
	compute_bfs_parents(n_nodes, 0, rep.edges, bfs_parent)

	for i in 0 ..< n_nodes {
		rep.nodes[i].idom = idom[i]
		rep.nodes[i].bfs_parent = bfs_parent[i]
		rep.nodes[i].retained_bytes = rep.nodes[i].shallow_bytes
	}

	// Compute retained size bottom-up over the dominator tree.
	dom_children := make([][dynamic]int, n_nodes)
	defer {
		for &c in dom_children { delete(c) }
		delete(dom_children)
	}
	for i in 1 ..< n_nodes {
		p := idom[i]
		if p >= 0 && p != i {
			append(&dom_children[p], i)
		}
	}

	// Post-order traversal of dominator tree starting from 0.
	Post_Frame :: struct { u: int, idx: int }
	st := make([dynamic]Post_Frame, 0, 64)
	defer delete(st)
	append(&st, Post_Frame{u = 0, idx = 0})
	for len(st) > 0 {
		top := &st[len(st) - 1]
		u := top.u
		if top.idx < len(dom_children[u]) {
			v := dom_children[u][top.idx]
			top.idx += 1
			append(&st, Post_Frame{u = v, idx = 0})
		} else {
			p := idom[u]
			if u != 0 && p >= 0 && p != u {
				rep.nodes[p].retained_bytes += rep.nodes[u].retained_bytes
			}
			pop(&st)
		}
	}

	return rep, .None
}

@(private="file")
format_retainer_chain :: proc(nodes: []Bloat_Node, target: int) -> string {
	chain := make([dynamic]int)
	defer delete(chain)
	cur := target
	guard := 0
	for cur > 0 && cur < len(nodes) && guard < 32 {
		append(&chain, cur)
		p := nodes[cur].bfs_parent
		if p <= 0 || p == cur { break }
		cur = p
		guard += 1
	}
	// Reverse into readable `export "foo" -> func#12 -> ...` (truncate middle if > 5 hops).
	buf: [dynamic]u8
	buf.allocator = context.temp_allocator
	n := len(chain)
	for i := n - 1; i >= 0; i -= 1 {
		if i < n - 1 {
			append(&buf, ..transmute([]u8)string(" -> "))
		}
		if n > 5 && i == n - 3 {
			dots := fmt.tprintf("...(%d hops)...", n - 4)
			append(&buf, ..transmute([]u8)dots)
			i = 2
			continue
		}
		lbl := nodes[chain[i]].label
		if len(lbl) > 36 { lbl = lbl[:36] }
		append(&buf, ..transmute([]u8)lbl)
	}
	return string(buf[:])
}

print_bloat_report :: proc(m: ^Module, path: string, opts: Bloat_Options) -> Error {
	rep, err := analyze_bloat(m, opts)
	if err != .None { return err }
	defer bloat_report_destroy(&rep)

	top_n := opts.top_n
	if top_n <= 0 { top_n = 20 }

	fmt.printf("=== wasmshake bloat: %s (%d B | live code=%d B | data=%d B) ===\n",
		path, rep.total_bytes, rep.live_code_bytes, rep.total_data_bytes)

	// 1. Top-N nodes (Functions & Sig Groups) by exact retained code bytes.
	Rank_Entry :: struct { idx: int, retained: int, shallow: int }
	ranked := make([dynamic]Rank_Entry)
	defer delete(ranked)
	for nd, idx in rep.nodes {
		if nd.kind == .Func || nd.kind == .Sig_Group {
			if nd.retained_bytes > 0 && nd.idom >= 0 {
				append(&ranked, Rank_Entry{idx = idx, retained = nd.retained_bytes, shallow = nd.shallow_bytes})
			}
		}
	}
	slice.sort_by(ranked[:], proc(a, b: Rank_Entry) -> bool {
		if a.retained != b.retained { return a.retained > b.retained }
		return a.shallow > b.shallow
	})
	nodes_slice := rep.nodes[:]

	show_n := min(top_n, len(ranked))
	fmt.printf("\nTop %d Retainers (exact dominator-tree retained code bytes):\n", show_n)
	fmt.printf("  %3s %10s %7s %9s  %-38s  %s\n", "#", "Retained", "Share", "Shallow", "Item", "Shortest Retainer Chain")
	fmt.printf("  %3s %10s %7s %9s  %-38s  %s\n", "---", "----------", "-------", "---------", "--------------------------------------", "-----------------------")
	for i in 0 ..< show_n {
		idx := ranked[i].idx
		nd := nodes_slice[idx]
		pct := 0.0
		if rep.live_code_bytes > 0 { pct = 100.0 * f64(nd.retained_bytes) / f64(rep.live_code_bytes) }
		lbl := nd.label
		if nd.kind == .Sig_Group {
			lbl = fmt.tprintf("%s [%d slots]", nd.label, nd.slot_count)
		}
		if len(lbl) > 38 { lbl = lbl[:38] }
		chain := format_retainer_chain(nodes_slice, idx)
		fmt.printf("  %3d %8d B %6.2f%% %7d B  %-38s  %s\n",
			i + 1, nd.retained_bytes, pct, nd.shallow_bytes, lbl, chain)
	}

	// 2. Indirect-Call Signature Groups summary.
	sig_groups := make([dynamic]Rank_Entry)
	defer delete(sig_groups)
	for nd, idx in rep.nodes {
		if nd.kind == .Sig_Group && nd.slot_count > 0 {
			append(&sig_groups, Rank_Entry{idx = idx, retained = nd.retained_bytes, shallow = nd.slot_count})
		}
	}
	slice.sort_by(sig_groups[:], proc(a, b: Rank_Entry) -> bool {
		if a.retained != b.retained { return a.retained > b.retained }
		return a.shallow > b.shallow
	})
	if len(sig_groups) > 0 {
		fmt.println("\nIndirect-Call Signature Groups:")
		show_s := min(10, len(sig_groups))
		for i in 0 ..< show_s {
			idx := sig_groups[i].idx
			nd := nodes_slice[idx]
			fmt.printf("  %-44s %4d slots  retained=%8d B  via %s\n",
				nd.label, nd.slot_count, nd.retained_bytes, format_retainer_chain(nodes_slice, idx))
		}
	}

	// 3. Actionable flag recommendations based on actual module measurements.
	fmt.println("\nActionable Recommendations:")
	any_rec := false
	rc_check, cerr := analyze_reachability(m, opts.shake)
	if cerr == .None {
		defer reachability_destroy(&rc_check)
		has_open_imp_exp := false
		for reasons in rc_check.table_open_reasons {
			if (.Imported in reasons || .Exported in reasons) && !(.Bytecode_Escape in reasons) {
				has_open_imp_exp = true
			}
		}
		if has_open_imp_exp && !opts.shake.closed_tables {
			fmt.println("  • --closed-tables         : table is imported/exported with no bytecode escape; opt-in enables table pruning")
			any_rec = true
		}
		if !opts.shake.prune_indirect_by_sig && len(m.elems) > 0 {
			fmt.println("  • --prune-indirect-by-sig : prune uncalled call_indirect signature slots on closed tables")
			any_rec = true
		}
		has_relocs := false
		for c in m.customs {
			if c.name == "linking" { has_relocs = true; break }
		}
		if has_relocs && !opts.shake.gc_data_relocs {
			fmt.println("  • --gc-relocs             : binary contains linking/reloc sections! Enables 3-way CODE<->DATA<->TABLE vtable & .rodata GC")
			any_rec = true
		} else if len(sig_groups) > 0 && nodes_slice[sig_groups[0].idx].slot_count >= 8 && !has_relocs {
			fmt.printf("  • --gc-relocs (relink)    : %s holds %d slots (%d B); relink with -Wl,--emit-relocs for exact vtable pruning\n",
				nodes_slice[sig_groups[0].idx].label, nodes_slice[sig_groups[0].idx].slot_count, nodes_slice[sig_groups[0].idx].retained_bytes)
			any_rec = true
		}
		icf_probe, ierr := compute_icf(m, &rc_check, .Safe)
		if ierr == .None {
			defer icf_result_destroy(&icf_probe)
			if icf_probe.folded_funcs > 0 {
				fmt.printf("  • --icf                   : %d identical live functions can be folded safely (~%d B code)\n",
					icf_probe.folded_funcs, icf_probe.saved_code_bytes)
				any_rec = true
			}
		}
	}
	if rep.active_zero_bytes >= 1024 {
		fmt.printf("  • --trim-data-zeros       : %d B of zero runs (>=16B) can be losslessly stripped from active data\n", rep.active_zero_bytes)
		any_rec = true
	}
	if rep.custom_bytes >= 1024 {
		fmt.printf("  • --strip-custom          : %d B in custom sections (name/producers/linking/reloc)\n", rep.custom_bytes)
		any_rec = true
	}
	if !any_rec {
		fmt.println("  • Binary is already well-shaken for the selected exports & flags.")
	}
	return .None
}
