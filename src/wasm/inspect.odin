package wasm

import "core:fmt"
import "core:slice"

Inspect_Options :: struct {
	top_n:             int,
	show_per_export:   bool,
}

@(private="file")
Func_Size :: struct {
	fidx:  u32,
	bytes: int,
}

@(private="file")
Export_Cost :: struct {
	name:             string,
	cons_funcs:       int,
	cons_code_bytes:  int,
	sig_funcs:        int,
	sig_code_bytes:   int,
}

@(private="file")
format_type_sig :: proc(t: Func_Type) -> string {
	// Compact human-readable signature string (allocated via temp allocator).
	val_name :: proc(b: u8) -> string {
		switch b {
		case 0x7F: return "i32"
		case 0x7E: return "i64"
		case 0x7D: return "f32"
		case 0x7C: return "f64"
		case 0x7B: return "v128"
		case 0x70: return "funcref"
		case 0x6F: return "externref"
		}
		return "?"
	}
	b: [dynamic]u8
	b.allocator = context.temp_allocator
	append(&b, '(')
	for p, i in t.params {
		if i > 0 { append(&b, ',') }
		s := val_name(p)
		append(&b, ..transmute([]u8)s)
	}
	append(&b, ..transmute([]u8)string(")->("))
	for r, i in t.results {
		if i > 0 { append(&b, ',') }
		s := val_name(r)
		append(&b, ..transmute([]u8)s)
	}
	append(&b, ')')
	return string(b[:])
}

inspect_module :: proc(m: ^Module, path: string, opts: Inspect_Options) -> Error {
	fmt.printf("=== wasmshake inspect: %s (%d bytes / %.2f KiB) ===\n", path, m.total_bytes, f64(m.total_bytes) / 1024.0)

	// 1. Section breakdown.
	fmt.println("\nSections:")
	fmt.printf("  %-14s %10s %7s\n", "Section", "Bytes", "Share")
	fmt.printf("  %-14s %10s %7s\n", "--------------", "----------", "-------")
	for st in m.section_stats {
		pct := 0.0
		if m.total_bytes > 0 { pct = 100.0 * f64(st.bytes) / f64(m.total_bytes) }
		if st.id == SECTION_CUSTOM {
			fmt.printf("  Custom(%s) %10d %6.2f%%\n", st.name, st.bytes, pct)
		} else {
			fmt.printf("  [%2d] %-9s %10d %6.2f%%\n", st.id, section_name(st.id), st.bytes, pct)
		}
	}

	// 2. Entity counts.
	total_code := 0
	for c in m.codes { total_code += len(c) }
	total_data := 0
	active_datas := 0
	passive_datas := 0
	for d in m.datas {
		total_data += len(d.bytes)
		if d.flags == 1 { passive_datas += 1 } else { active_datas += 1 }
	}
	total_slots := 0
	for e in m.elems {
		if e.flags <= 3 { total_slots += len(e.func_indices) } else { total_slots += len(e.exprs) }
	}

	fmt.println("\nEntities:")
	fmt.printf("  Types:     %d\n", len(m.types))
	fmt.printf("  Imports:   %d (func=%d, table=%d, mem=%d, global=%d, tag=%d)\n",
		len(m.imports), m.n_func_imports, m.n_table_imports, m.n_memory_imports, m.n_global_imports, m.n_tag_imports)
	fmt.printf("  Functions: %d defined (%d code bytes)\n", len(m.codes), total_code)
	fmt.printf("  Tables:    %d imported, %d defined (%d elem segments, %d table slots)\n",
		m.n_table_imports, len(m.tables), len(m.elems), total_slots)
	fmt.printf("  Tags:      %d defined\n", len(m.tags))
	fmt.printf("  Globals:   %d defined\n", len(m.globals))
	fmt.printf("  Exports:   %d\n", len(m.exports))
	fmt.printf("  Start:     %s\n", "yes" if m.has_start else "no")
	fmt.printf("  Data:      %d segments (active=%d, passive=%d, payload=%d B, DataCount=%s)\n",
		len(m.datas), active_datas, passive_datas, total_data, "yes" if m.has_data_count else "no")
	fmt.printf("  Custom:    %d sections (func names parsed: %d)\n", len(m.customs), len(m.func_names))

	// Build export name map for labeling top functions when `name` section is stripped.
	export_names := make(map[u32]string)
	defer delete(export_names)
	for ex in m.exports {
		if ex.kind == .Func {
			export_names[ex.index] = ex.name
		}
	}

	// 3. Top-N largest functions.
	top_n := opts.top_n
	if top_n <= 0 { top_n = 15 }
	sizes := make([]Func_Size, len(m.codes))
	defer delete(sizes)
	for c, i in m.codes {
		sizes[i] = Func_Size{fidx = m.n_func_imports + u32(i), bytes = len(c)}
	}
	slice.sort_by(sizes, proc(a, b: Func_Size) -> bool { return a.bytes > b.bytes })
	show_n := min(top_n, len(sizes))
	fmt.printf("\nTop %d Largest Functions (shallow code bytes):\n", show_n)
	for i in 0 ..< show_n {
		fs := sizes[i]
		label := ""
		if nm, ok := m.func_names[fs.fidx]; ok {
			label = nm
		} else if en, ok_ex := export_names[fs.fidx]; ok_ex {
			label = fmt.tprintf("export:%s", en)
		} else {
			label = fmt.tprintf("func[%d]", fs.fidx)
		}
		pct := 0.0
		if total_code > 0 { pct = 100.0 * f64(fs.bytes) / f64(total_code) }
		fmt.printf("  %2d. %-36s %8d B (%5.2f%%)\n", i + 1, label, fs.bytes, pct)
	}

	// 4. call_indirect & funcref table summary.
	rc_all, err := analyze_reachability(m, Shake_Options{prune_indirect_by_sig = true, keep_memory_export = true})
	if err != .None { return err }
	defer reachability_destroy(&rc_all)

	sig_table_counts := make([]int, rc_all.n_canon_types)
	defer delete(sig_table_counts)
	sig_called := make([]bool, rc_all.n_canon_types)
	defer delete(sig_called)
	total_call_indirect_sites := 0
	for br in rc_all.body_refs {
		total_call_indirect_sites += len(br.indirect_calls)
		for ic in br.indirect_calls {
			if int(ic.type_idx) < len(rc_all.canon_type) {
				sig_called[rc_all.canon_type[ic.type_idx]] = true
			}
		}
	}
	unique_table_funcs := make(map[u32]bool)
	defer delete(unique_table_funcs)
	for e in m.elems {
		if e.flags <= 3 {
			for fi in e.func_indices {
				unique_table_funcs[fi] = true
				if ft, ok := func_type_index(m, fi); ok && int(ft) < len(rc_all.canon_type) {
					sig_table_counts[rc_all.canon_type[ft]] += 1
				}
			}
		}
	}
	distinct_table_sigs := 0
	distinct_called_sigs := 0
	for c in 0 ..< rc_all.n_canon_types {
		if sig_table_counts[c] > 0 { distinct_table_sigs += 1 }
		if sig_called[c] { distinct_called_sigs += 1 }
	}
	fmt.println("\nIndirect Call / Table Summary:")
	fmt.printf("  call_indirect sites:     %d\n", total_call_indirect_sites)
	fmt.printf("  Table slots / uniq fn:   %d slots / %d unique functions\n", total_slots, len(unique_table_funcs))
	fmt.printf("  Distinct table sigs:     %d (called via call_indirect: %d)\n", distinct_table_sigs, distinct_called_sigs)

	// Print per-table open vs closed status and exact reasons.
	n_tables := int(m.n_table_imports) + len(m.tables)
	for t in 0 ..< n_tables {
		status := "OPEN" if rc_all.table_open[t] else "CLOSED"
		reasons := rc_all.table_open_reasons[t]
		reason_parts := make([dynamic]string)
		defer delete(reason_parts)
		if .Imported in reasons { append(&reason_parts, "imported") }
		if .Exported in reasons {
			exp_name := ""
			for ex in m.exports {
				if ex.kind == .Table && int(ex.index) == t { exp_name = ex.name; break }
			}
			if exp_name != "" {
				append(&reason_parts, fmt.tprintf("exported as %q", exp_name))
			} else {
				append(&reason_parts, "exported")
			}
		}
		if .Bytecode_Escape in reasons { append(&reason_parts, "bytecode table.get/set/grow/fill/copy") }
		if len(reason_parts) == 0 {
			fmt.printf("  table[%d]: %s (internal, no escaping table ops)\n", t, status)
		} else {
			fmt.printf("  table[%d]: %s (", t, status)
			for p, pi in reason_parts {
				if pi > 0 { fmt.print(", ") }
				fmt.print(p)
			}
			fmt.println(") — pass --closed-tables to override import/export openness")
		}
	}

	// Print top table signatures.
	canon_rep := make([]int, rc_all.n_canon_types)
	defer delete(canon_rep)
	for i in 0 ..< rc_all.n_canon_types { canon_rep[i] = -1 }
	for i in 0 ..< len(m.types) {
		c := rc_all.canon_type[i]
		if canon_rep[c] == -1 { canon_rep[c] = i }
	}
	for c in 0 ..< rc_all.n_canon_types {
		if sig_table_counts[c] > 0 && canon_rep[c] >= 0 {
			fmt.printf("    sig %-32s : %3d slots  called=%v\n",
				format_type_sig(m.types[canon_rep[c]]), sig_table_counts[c], sig_called[c])
		}
	}

	// 5. Per-export reachability breakdown.
	if opts.show_per_export {
		fmt.println("\nPer-Export Reachability (single export alone — Conservative vs Sig-Filtered):")
		fmt.printf("  %-26s %16s %16s\n", "Export", "Conservative", "Sig-Filtered")
		fmt.printf("  %-26s %16s %16s\n", "--------------------------", "----------------", "----------------")
		for ex in m.exports {
			if ex.kind != .Func { continue }
			one := []string{ex.name}
			rc_c, e1 := analyze_reachability(m, Shake_Options{exports = one, prune_indirect_by_sig = false, keep_memory_export = true})
			if e1 != .None { return e1 }
			cf, cb := 0, 0
			for i in 0 ..< len(m.codes) {
				if rc_c.live_func[m.n_func_imports + u32(i)] {
					cf += 1
					cb += len(m.codes[i])
				}
			}
			reachability_destroy(&rc_c)

			rc_s, e2 := analyze_reachability(m, Shake_Options{exports = one, prune_indirect_by_sig = true, keep_memory_export = true})
			if e2 != .None { return e2 }
			sf, sb := 0, 0
			for i in 0 ..< len(m.codes) {
				if rc_s.live_func[m.n_func_imports + u32(i)] {
					sf += 1
					sb += len(m.codes[i])
				}
			}
			reachability_destroy(&rc_s)

			fmt.printf("  %-26s %4d fn %7.1fK %4d fn %7.1fK\n",
				ex.name, cf, f64(cb) / 1024.0, sf, f64(sb) / 1024.0)
		}
	}

	return .None
}
