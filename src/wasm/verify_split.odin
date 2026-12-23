package wasm

import "core:fmt"

// Verify an `--on-cold=split` pair by linking it back into one module and running verify_shake.
//
// The split runtime contract, checked here before linking:
//   primary   imports `__ws_split.load`, exports `__ws_cold_tbl` (a table only trampolines use) and
//             `__ws_loaded`; each cold entry point is a trampoline
//               call $ensure_loaded; local.get 0..n-1; i32.const k; call_indirect (type t) $cold_tbl
//             and $ensure_loaded is `global.get $loaded; i32.eqz; if; call $load; end`.
//   secondary imports only `__ws_prim.*` names the primary exports; has no globals of its own and
//             no active data; its start function is `i32.const 1; global.set $loaded`; its single
//             active element segment writes its cold functions into `__ws_cold_tbl` at offset 0.
// When the host's load() instantiates the secondary, slot k holds secondary function s_k, so a
// trampoline behaves as `call s_k`. The merge rewrites every trampoline to exactly that, resolves
// the secondary's imports to the primary objects they name, and drops the bridge table and exports.
// If load() fails it throws, which is a trap: still fail-stop.
//
// verify_shake on the merged module then proves the pair fail-stop. Anything the merge cannot
// represent faithfully (e.g. a passive segment copied into the secondary) makes verify_shake reject.

Split_Pair_Report :: struct {
	trampolines:      int,
	secondary_funcs:  int,
	alias:            []u32, // primary function index -> merged index (trampolines -> their cold target)
}

merge_split_pair :: proc(p, s: ^Module, allocator := context.allocator) -> (merged: []u8, rep: Split_Pair_Report, reason: string) {
	context.allocator = allocator
	fail :: proc(msg: string, args: ..any) -> ([]u8, Split_Pair_Report, string) {
		return nil, {}, fmt.aprintf(msg, ..args)
	}

	// --- primary bridge objects ---
	t_cold, g_loaded, load_fn := VERIFY_UNSET, VERIFY_UNSET, VERIFY_UNSET
	for e in p.exports {
		if e.name == "__ws_cold_tbl" && e.kind == .Table { t_cold = e.index }
		if e.name == "__ws_loaded" && e.kind == .Global { g_loaded = e.index }
	}
	{
		fi: u32 = 0
		for imp in p.imports {
			if imp.kind != .Func { continue }
			if imp.module_name == "__ws_split" && imp.field_name == "load" { load_fn = fi }
			fi += 1
		}
	}
	// Nothing was cold: the splitter emits a plain module and an empty secondary. Verify the primary
	// alone (merged = nil).
	if t_cold == VERIFY_UNSET && g_loaded == VERIFY_UNSET && load_fn == VERIFY_UNSET && len(s.codes) == 0 && len(s.datas) == 0 {
		return nil, {}, ""
	}
	if t_cold == VERIFY_UNSET || g_loaded == VERIFY_UNSET || load_fn == VERIFY_UNSET {
		return fail("primary is not a wasmshake split primary (missing __ws_cold_tbl/__ws_loaded/__ws_split.load)")
	}
	if int(t_cold) != int(p.n_table_imports) + len(p.tables) - 1 {
		return fail("__ws_cold_tbl must be the primary's last table")
	}

	// --- resolve the secondary's imports: `__ws_prim.*` against the primary's exports; any other
	// (host) function import against the primary's import of the same name, or, if the primary has
	// none (only cold code uses it), as a new import of the merged module.
	n_fi := p.n_func_imports
	extra: [dynamic]Import // host imports only the secondary has
	defer delete(extra)
	sec_host_target := make([]u32, int(s.n_func_imports)) // secondary func import -> merged import idx
	defer delete(sec_host_target)
	{
		fi: u32 = 0
		for imp in s.imports {
			if imp.kind != .Func { continue }
			defer fi += 1
			if imp.module_name == "__ws_prim" { continue }
			found := VERIFY_UNSET
			pi: u32 = 0
			for pimp in p.imports {
				if pimp.kind != .Func { continue }
				if pimp.module_name == imp.module_name && pimp.field_name == imp.field_name { found = pi }
				pi += 1
			}
			if found == VERIFY_UNSET {
				found = n_fi + u32(len(extra))
				append(&extra, imp)
			}
			sec_host_target[fi] = found
		}
	}
	k := u32(len(extra))
	shift :: proc(x, n_fi, k: u32) -> u32 { return x if x < n_fi else x + k }
	sec_func_map := make([]u32, int(total_func_count(s)))
	defer delete(sec_func_map)
	sec_global_map := make([]u32, int(s.n_global_imports) + len(s.globals))
	defer delete(sec_global_map)
	sec_table_map := make([]u32, int(s.n_table_imports) + len(s.tables))
	defer delete(sec_table_map)
	sec_mem_map := make([]u32, int(s.n_memory_imports) + (1 if s.has_memory else 0))
	defer delete(sec_mem_map)
	sec_tag_map := make([]u32, int(s.n_tag_imports) + len(s.tags))
	defer delete(sec_tag_map)
	if len(s.globals) > 0 || len(s.tables) > 0 || s.has_memory || len(s.tags) > 0 { return fail("secondary defines its own globals, tables, memory or tags") }
	{
		counts: [5]u32
		for imp in s.imports {
			if imp.module_name != "__ws_prim" {
				if imp.kind != .Func { return fail("secondary imports %s.%s (%v) from the host", imp.module_name, imp.field_name, imp.kind) }
				sec_func_map[counts[0]] = sec_host_target[counts[0]]
				counts[0] += 1
				continue
			}
			found := false
			for e in p.exports {
				if e.name != imp.field_name || e.kind != imp.kind { continue }
				found = true
				#partial switch imp.kind {
				case .Func:   sec_func_map[counts[0]] = shift(e.index, n_fi, k); counts[0] += 1
				case .Global: sec_global_map[counts[1]] = e.index; counts[1] += 1
				case .Table:  sec_table_map[counts[2]] = e.index; counts[2] += 1
				case .Memory: sec_mem_map[counts[3]] = e.index; counts[3] += 1
				case .Tag:    sec_tag_map[counts[4]] = e.index; counts[4] += 1
				case:         return fail("secondary imports an unsupported kind (%v)", imp.kind)
				}
				break
			}
			if !found { return fail("secondary import __ws_prim.%s has no matching primary export", imp.field_name) }
		}
	}
	p_total := total_func_count(p) + k // merged: primary imports, extra imports, primary defs, secondary defs
	for j in 0 ..< len(s.codes) { sec_func_map[int(s.n_func_imports) + j] = p_total + u32(j) }

	// --- runtime contract on the secondary ---
	if !s.has_start || s.start_func < s.n_func_imports { return fail("secondary has no start function") }
	{
		body := s.codes[s.start_func - s.n_func_imports]
		r := reader_init(body)
		ok := len(body) >= 6 && body[0] == 0x00 && body[1] == 0x41 && body[2] == 0x01 && body[3] == 0x24
		if ok {
			r.pos = 4
			gi, err := read_uleb32(&r)
			ok = err == .None && int(gi) < len(sec_global_map) && gi < s.n_global_imports && sec_global_map[gi] == g_loaded && r.pos == len(body) - 1 && body[len(body) - 1] == 0x0B
		}
		if !ok { return fail("secondary start function is not `i32.const 1; global.set $__ws_loaded`") }
	}
	slot_func: [dynamic]u32 // cold table slot -> merged function index
	defer delete(slot_func)
	cold_seg := -1
	for &e, i in s.elems {
		if e.flags & 1 != 0 { continue }
		if cold_seg >= 0 { return fail("secondary has more than one active element segment") }
		if int(e.table_idx) >= len(sec_table_map) || sec_table_map[e.table_idx] != t_cold { return fail("secondary active element segment does not target __ws_cold_tbl") }
		off, ok := eval_const_i32_expr(e.offset_expr)
		if !ok || off != 0 || e.flags > 3 { return fail("secondary cold table segment must be func indices at offset 0") }
		for f in e.func_indices { append(&slot_func, sec_func_map[f]) }
		cold_seg = i
	}
	for d in s.datas { if d.flags != 1 { return fail("secondary has active data (data pruning is not supported in verified splits)") } }

	// --- trampolines and ensure_loaded in the primary ---
	ensure := VERIFY_UNSET
	for body, j in p.codes {
		r := reader_init(body)
		if len(body) < 2 || body[0] != 0x00 || body[1] != 0x23 { continue }
		r.pos = 2
		g, e1 := read_uleb32(&r)
		if e1 != .None || g != g_loaded || r.pos + 3 > len(body) || body[r.pos] != 0x45 || body[r.pos + 1] != 0x04 || body[r.pos + 2] != 0x40 { continue }
		r.pos += 3
		if r.pos >= len(body) || body[r.pos] != 0x10 { continue }
		r.pos += 1
		l, e2 := read_uleb32(&r)
		if e2 == .None && l == load_fn && r.pos + 2 == len(body) && body[r.pos] == 0x0B && body[r.pos + 1] == 0x0B {
			ensure = p.n_func_imports + u32(j)
		}
	}
	if ensure == VERIFY_UNSET { return fail("primary has no __ws_ensure_loaded function") }

	// Trampoline -> the secondary function its slot holds. Every reference to a trampoline becomes a
	// reference to that function (calls, ref.func, exports, table slots, start).
	prim_map := make([]u32, int(total_func_count(p)))
	ok_ret := false
	defer if !ok_ret { delete(prim_map) }
	for &x, i in prim_map { x = shift(u32(i), n_fi, k) }
	for body, j in p.codes {
		r := reader_init(body)
		if len(body) > 3 && body[0] == 0x00 && body[1] == 0x10 {
			r.pos = 2
			callee, e1 := read_uleb32(&r)
			if e1 == .None && callee == ensure {
				ti := p.func_types[j]
				np := u32(0)
				pr := reader_init(p.types[ti].params)
				for pr.pos < len(pr.data) { if skip_valtype(&pr) != .None { break }; np += 1 }
				ok := true
				for pi in 0 ..< np {
					if r.pos >= len(body) || body[r.pos] != 0x20 { ok = false; break }
					r.pos += 1
					li, e := read_uleb32(&r)
					if e != .None || li != pi { ok = false; break }
				}
				slot: i32
				t, tbl: u32
				if ok && r.pos < len(body) && body[r.pos] == 0x41 {
					r.pos += 1
					sv, e3 := read_sleb32(&r)
					slot = sv
					ok = e3 == .None && r.pos < len(body) && body[r.pos] == 0x11
					if ok {
						r.pos += 1
						t, _ = read_uleb32(&r)
						tbl, _ = read_uleb32(&r)
						ok = tbl == t_cold && r.pos == len(body) - 1 && body[r.pos] == 0x0B
					}
				} else { ok = false }
				if !ok { return fail("primary function %d calls __ws_ensure_loaded but is not a trampoline", int(p.n_func_imports) + j) }
				if slot < 0 || int(slot) >= len(slot_func) { return fail("trampoline %d uses empty cold slot %d", int(p.n_func_imports) + j, slot) }
				if string(p.types[t].raw) != string(p.types[ti].raw) { return fail("trampoline %d call_indirect type differs from its own signature", int(p.n_func_imports) + j) }
				// The slot's secondary function must have the trampoline's signature too.
				sf := slot_func[slot] - p_total
				st := s.func_types[sf]
				if string(s.types[st].raw) != string(p.types[ti].raw) { return fail("cold slot %d holds a function of a different signature", slot) }
				prim_map[int(p.n_func_imports) + j] = slot_func[slot]
				rep.trampolines += 1
			}
		}
	}
	rep.alias = prim_map
	prim_remap := Index_Remap{func_map = prim_map}
	owned_bufs := make([dynamic][]u8)
	defer {
		for b in owned_bufs { delete(b) }
		delete(owned_bufs)
	}
	codes := make([dynamic][]u8, 0, len(p.codes) + len(s.codes))
	defer delete(codes)
	for body in p.codes {
		rw, err := rewrite_code_body(body, &prim_remap)
		if err != .None { return fail("cannot rename a primary function body") }
		append(&owned_bufs, rw)
		append(&codes, rw)
	}

	// --- append the secondary: types, functions (bodies renamed into the merged index space), and
	// copies of its passive/declarative segments; drop its cold-table segment and start function.
	m: Module = p^
	// Types: reuse the primary's identical signature when there is one (the secondary repeats the
	// signatures it uses), so every signature has one index in the merged module.
	m.types = make([dynamic]Func_Type, 0, len(p.types) + len(s.types))
	defer delete(m.types)
	append(&m.types, ..p.types[:])
	sec_type_map := make([]u32, len(s.types))
	defer delete(sec_type_map)
	for st, i in s.types {
		sec_type_map[i] = VERIFY_UNSET
		for mt, j in m.types { if string(mt.raw) == string(st.raw) { sec_type_map[i] = u32(j); break } }
		if sec_type_map[i] == VERIFY_UNSET { sec_type_map[i] = u32(len(m.types)); append(&m.types, st) }
	}
	if k > 0 {
		m.imports = make([dynamic]Import, 0, len(p.imports) + int(k))
		append(&m.imports, ..p.imports[:])
		m.imp_func_types = make([dynamic]u32, 0, len(p.imp_func_types) + int(k))
		append(&m.imp_func_types, ..p.imp_func_types[:])
		for imp in extra {
			ni := imp
			ni.type_idx = sec_type_map[imp.type_idx]
			append(&m.imports, ni)
			append(&m.imp_func_types, ni.type_idx)
		}
		m.n_func_imports = n_fi + k
	}
	defer if k > 0 {
		delete(m.imports)
		delete(m.imp_func_types)
	}
	m.func_types = make([dynamic]u32, 0, len(p.func_types) + len(s.func_types))
	defer delete(m.func_types)
	append(&m.func_types, ..p.func_types[:])
	for t in s.func_types { append(&m.func_types, sec_type_map[t]) }

	sec_data_map := make([]u32, len(s.datas))
	defer delete(sec_data_map)
	m.datas = make([dynamic]Data_Segment, 0, len(p.datas) + len(s.datas))
	defer delete(m.datas)
	append(&m.datas, ..p.datas[:])
	for d, i in s.datas { sec_data_map[i] = u32(len(m.datas)); append(&m.datas, d) }
	if m.has_data_count || len(s.datas) > 0 { m.has_data_count = true; m.data_count = u32(len(m.datas)) }

	sec_elem_map := make([]u32, len(s.elems))
	defer delete(sec_elem_map)
	m.elems = make([dynamic]Elem_Segment, 0, len(p.elems) + len(s.elems))
	defer {
		for &ne in m.elems {
			delete(ne.func_indices)
			delete(ne.exprs)
		}
		delete(m.elems)
	}
	for e in p.elems {
		ne := e
		ne.func_indices = make([dynamic]u32, 0, len(e.func_indices))
		for f in e.func_indices { append(&ne.func_indices, prim_map[f]) }
		ne.exprs = make([dynamic][]u8, 0, len(e.exprs))
		for x in e.exprs {
			rx, err := rewrite_const_expr(x, &prim_remap)
			if err != .None { return fail("cannot rename a primary element expression") }
			append(&owned_bufs, rx)
			append(&ne.exprs, rx)
		}
		append(&m.elems, ne)
	}
	m.globals = make([dynamic]Global_Def, 0, len(p.globals))
	defer delete(m.globals)
	for g in p.globals {
		ng := g
		rx, err := rewrite_const_expr(g.init_expr, &prim_remap)
		if err != .None { return fail("cannot rename a primary global initializer") }
		append(&owned_bufs, rx)
		ng.init_expr = rx
		append(&m.globals, ng)
	}
	if m.has_start { m.start_func = prim_map[m.start_func] }
	remap := Index_Remap{func_map = sec_func_map, type_map = sec_type_map, global_map = sec_global_map,
		table_map = sec_table_map, mem_map = sec_mem_map, tag_map = sec_tag_map, data_map = sec_data_map, elem_map = sec_elem_map}
	for e, i in s.elems {
		if i == cold_seg { continue }
		ne := e
		ne.func_indices = make([dynamic]u32, 0, len(e.func_indices))
		for f in e.func_indices { append(&ne.func_indices, sec_func_map[f]) }
		ne.exprs = make([dynamic][]u8, 0, len(e.exprs))
		for x in e.exprs {
			rx, err := rewrite_const_expr(x, &remap)
			if err != .None { return fail("cannot rename a secondary element expression") }
			append(&owned_bufs, rx)
			append(&ne.exprs, rx)
		}
		sec_elem_map[i] = u32(len(m.elems))
		append(&m.elems, ne)
	}
	for body, j in s.codes {
		if s.has_start && u32(j) + s.n_func_imports == s.start_func {
			append(&codes, []u8{0x00, 0x00, 0x0B}) // start: no longer called once merged
			continue
		}
		rw, err := rewrite_code_body(body, &remap)
		if err != .None { return fail("cannot rename secondary function %d", j) }
		append(&owned_bufs, rw)
		append(&codes, rw)
		rep.secondary_funcs += 1
	}
	m.codes = codes

	// Drop the bridge table (now unused) and the __ws_* exports.
	m.tables = make([dynamic]Table_Def, 0, len(p.tables))
	defer delete(m.tables)
	append(&m.tables, ..p.tables[:len(p.tables) - 1])
	m.exports = make([dynamic]Export, 0, len(p.exports))
	defer delete(m.exports)
	for e in p.exports {
		if len(e.name) >= 5 && e.name[:5] == "__ws_" { continue }
		ne := e
		if e.kind == .Func { ne.index = prim_map[e.index] }
		append(&m.exports, ne)
	}
	m.customs = {}

	ok_ret = true
	return encode_module(&m), rep, ""
}
