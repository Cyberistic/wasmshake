package wasm

import "core:bytes"
import "core:fmt"
import "core:mem"
import "base:runtime"
import "core:strings"

// Translation validation for tree-shaking.
//
// verify_shake checks ONE shaken binary against its original. If it returns ok, the shaken
// module is fail-stop with respect to the original: on every input it produces exactly the
// original's observable behaviour, or it traps.
//
// It builds a renaming R from original to shaken indices, seeded from everything the host or
// the runtime can reach (exports, start, initial table slots) and closed under every index in
// kept code. Every function pair (f, f') in R must be one of:
//   KEPT  f' is f's body byte-for-byte after renaming every index through R
//   STUB  f' is the 3-byte `unreachable` body with f's signature
// Imports match by name and signature, globals by type and initialiser, and the initial
// memory and table images are identical, except that a table slot may become empty (a call
// through it traps). Shaken code outside R can never run, so it is irrelevant.
//
// Rejected by design, because the bodies or the memory image change: --opt, --superopt,
// --icf, --devirt, --prune-cold-blocks, preinit snapshots, and --gc-data-profile. The last
// one is not fail-stop: a kept function can read a zeroed .data block and silently compute a
// different answer (scripts/fuzz_wasmshake.mjs reproduces this).

VERIFY_UNSET :: max(u32)

Verify_Report :: struct {
	kept_funcs:     int,
	stub_funcs:     int,
	imported_funcs: int,
	globals:        int,
	table_slots:    int,
	emptied_slots:  int,
	memory_bytes:   int,
	pruned_bytes:   int, // guarded data pruning: bytes inside pruned blocks
	guard_sites:    int, // guarded data pruning: guarded memory reads in kept code
}

// A trap site in the shaken binary as V8 reports it: `wasm-function[func]:0x<offset>`, with the
// offset counted from the start of the module. verify_shake fills in the original instruction the
// shaken instruction at that site stands for (`wasmshake heal`, `auto --check`).
Verify_Probe :: struct {
	func:      u32, // shaken function index, imports included
	offset:    int, // byte offset in the shaken module
	found:     bool,
	orig_func: u32, // original function holding the aligned instruction
	orig_op:   u8,  // its opcode
	orig_off:  int, // its byte offset in the original body's instructions (after locals)
	imm0:      u32, // call/return_call: callee; call_indirect: type index
	imm1:      u32, // call_indirect: table index
	outlined:  bool, // the site is an outlined cold arm (split mode): orig_off is the arm's start
}

@(private = "file")
Verifier :: struct {
	a, b:     ^Module,
	remap:    Index_Remap, // original -> shaken, VERIFY_UNSET where not yet known
	func_rev: []u32,       // shaken -> original, for KEPT and imported functions
	glob_rev: []u32,
	tag_rev:  []u32,
	imps_a:   [Export_Kind][dynamic]^Import,
	imps_b:   [Export_Kind][dynamic]^Import,
	work:     [dynamic]u32, // original function indices whose pair is not yet checked
	emptied:  []bool,       // per table: some slot became empty or a stub
	escaped:  []bool,       // per table: kept code reads or writes it beyond call_indirect
	host_table_calls: bool, // assume the host only calls exported/imported table entries
	report:   Verify_Report,
	ident:    Index_Remap, // identity maps over the shaken module's index spaces
	probes:   []Verify_Probe,
	base:     uintptr, // start of the shaken module bytes (probe offsets are relative to it)
	cur_fa:   u32,
	cur_fb:   u32,
	guard:    Data_Guard_Spec, // --gc-data-profile=guarded: pruned blocks + guard helpers (verify_guard.odin)
	guarded:  bool,
}

// host_table_calls: assume the host only ever calls entries of exported or imported tables
// (Emscripten's `wasmTable.get(ptr)(...)`), so an emptied entry fails loudly there too.
// probes + shaken_bytes (the buffer b was parsed from) are optional: see Verify_Probe.
// pairs_out (optional) receives the proven original -> shaken function map (VERIFY_UNSET = not reached).
verify_shake :: proc(a, b: ^Module, host_table_calls := false, probes: []Verify_Probe = nil, shaken_bytes: []u8 = nil, pairs_out: ^[]u32 = nil, allocator := context.allocator) -> (rep: Verify_Report, reason: string) {
	// Long-lived state (maps, worklist, images) lives in an arena; per-function scratch lives in
	// the temp allocator and is freed after each function, so memory stays flat on huge binaries.
	arena: mem.Dynamic_Arena // portable (also builds for js_wasm32, unlike core:mem/virtual)
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	defer free_all(context.temp_allocator)

	v := Verifier{a = a, b = b, host_table_calls = host_table_calls, probes = probes, base = uintptr(raw_data(shaken_bytes))}
	unset :: proc(n: int) -> []u32 {
		m := make([]u32, n)
		for &x in m { x = VERIFY_UNSET }
		return m
	}
	v.remap.func_map = unset(int(total_func_count(a)))
	v.remap.type_map = unset(len(a.types))
	v.remap.global_map = unset(int(a.n_global_imports) + len(a.globals))
	v.remap.tag_map = unset(int(a.n_tag_imports) + len(a.tags))
	v.remap.data_map = unset(len(a.datas))
	v.remap.elem_map = unset(len(a.elems))
	ident :: proc(n: int) -> []u32 {
		m := make([]u32, n)
		for &x, i in m { x = u32(i) }
		return m
	}
	v.ident = Index_Remap{
		func_map = ident(int(total_func_count(b))), type_map = ident(len(b.types)),
		global_map = ident(int(b.n_global_imports) + len(b.globals)), tag_map = ident(int(b.n_tag_imports) + len(b.tags)),
		data_map = ident(len(b.datas)), elem_map = ident(len(b.elems)),
		// Memories and tables keep their indices (checked identical); identity maps make the
		// rewriter re-encode memargs and table immediates minimally on both sides.
		mem_map = ident(int(b.n_memory_imports) + (1 if b.has_memory else 0)),
		table_map = ident(int(b.n_table_imports) + len(b.tables)),
	}
	v.remap.mem_map = ident(int(a.n_memory_imports) + (1 if a.has_memory else 0))
	v.remap.table_map = ident(int(a.n_table_imports) + len(a.tables))
	v.func_rev = unset(int(total_func_count(b)))
	v.glob_rev = unset(int(b.n_global_imports) + len(b.globals))
	v.tag_rev = unset(int(b.n_tag_imports) + len(b.tags))
	for &imp in a.imports { append(&v.imps_a[imp.kind], &imp) }
	for &imp in b.imports { append(&v.imps_b[imp.kind], &imp) }
	v.emptied = make([]bool, int(a.n_table_imports) + len(a.tables))
	v.escaped = make([]bool, len(v.emptied))

	r := verify_all(&v)
	if r != "" { return v.report, fmt.aprint(r, allocator = allocator) }
	if pairs_out != nil {
		pairs_out^ = make([]u32, len(v.remap.func_map), allocator)
		copy(pairs_out^, v.remap.func_map)
	}
	return v.report, ""
}

@(private = "file")
verify_all :: proc(v: ^Verifier) -> string {
	a, b := v.a, v.b

	// Tables and memories keep their index spaces (identity), so they must be identical.
	if len(a.tables) != len(b.tables) { return "table count differs" }
	for t, i in a.tables {
		if string(t.raw) != string(b.tables[i].raw) { return fmt.tprintf("table %d definition differs", i) }
		if t.has_init { return "table initialiser expressions are not supported" } // may hold ref.func
	}
	if a.has_memory != b.has_memory || string(a.memory_raw) != string(b.memory_raw) { return "memory definition differs" }
	if r := verify_import_kind(v, .Table); r != "" { return r }
	if r := verify_import_kind(v, .Memory); r != "" { return r }

	// Seeds: everything the host can reach.
	a_exports := make(map[string]Export, len(a.exports))
	for ea in a.exports {
		if ea.name not_in a_exports { a_exports[ea.name] = ea }
	}
	for e in b.exports {
		ea, found := a_exports[e.name]
		if !found { return fmt.tprintf("export %q is not in the original", e.name) }
		if ea.kind != e.kind { return fmt.tprintf("export %q changed kind", e.name) }
		r := ""
		#partial switch e.kind {
		case .Func:   r = pair_func(v, ea.index, e.index)
		case .Global: r = pair_global(v, ea.index, e.index)
		case .Tag:    r = pair_tag(v, ea.index, e.index)
		case:         if ea.index != e.index { r = fmt.tprintf("export %q changed index", e.name) }
		}
		if r != "" { return r }
	}
	if a.has_start != b.has_start { return "start function added or removed" }
	if a.has_start {
		if r := pair_func(v, a.start_func, b.start_func); r != "" { return r }
	}
	if r := verify_tables(v); r != "" { return r }
	// Guarded data pruning: memory may differ only inside pruned blocks, and every memory read in
	// kept code must go through the guard that traps on them (verify_guard.odin).
	spec, found, greason := detect_data_guard(b)
	if greason != "" { return greason }
	if found {
		v.guard, v.guarded = spec, true
		mb, pb, mr := verify_guarded_memory(a, b, &v.guard)
		if mr != "" { return mr }
		v.report.memory_bytes, v.report.pruned_bytes = mb, pb
	} else if r := verify_memory(v); r != "" { return r }

	// Close R under every reference in kept code.
	for len(v.work) > 0 {
		fa := pop(&v.work)
		if r := check_func_scoped(v, fa, v.remap.func_map[fa]); r != "" { return r }
	}

	// An emptied slot is only fail-stop if the table is never observed except by calling
	// through it: table.get, an export or an import would see null or a stub instead.
	for t in 0 ..< len(v.emptied) {
		if !v.emptied[t] { continue }
		observed := v.escaped[t] || (!v.host_table_calls && t < int(a.n_table_imports))
		for e in b.exports { if e.kind == .Table && int(e.index) == t && !v.host_table_calls { observed = true } }
		if observed {
			return fmt.tprintf("table %d has emptied slots but its contents are observable%s", t,
				"" if v.escaped[t] else " by the host (pass --host-table-calls if it only calls entries)")
		}
	}
	return ""
}

@(private = "file")
verify_import_kind :: proc(v: ^Verifier, kind: Export_Kind) -> string {
	ia, ib := v.imps_a[kind][:], v.imps_b[kind][:]
	if len(ia) != len(ib) { return fmt.tprintf("%v import count differs", kind) }
	for x, i in ia {
		y := ib[i]
		if x.module_name != y.module_name || x.field_name != y.field_name || string(x.raw_desc) != string(y.raw_desc) {
			return fmt.tprintf("%v import %d differs", kind, i)
		}
	}
	return ""
}

@(private = "file")
v_nth_import :: proc(imps: ^[Export_Kind][dynamic]^Import, kind: Export_Kind, idx: u32) -> ^Import {
	list := imps[kind][:]
	if int(idx) >= len(list) { return nil }
	return list[idx]
}

nth_import :: proc(m: ^Module, kind: Export_Kind, idx: u32) -> ^Import {
	n: u32 = 0
	for &imp in m.imports {
		if imp.kind != kind { continue }
		if n == idx { return &imp }
		n += 1
	}
	return nil
}

@(private = "file")
same_type :: proc(v: ^Verifier, ta, tb: u32) -> string {
	if int(ta) >= len(v.a.types) || int(tb) >= len(v.b.types) { return "type index out of range" }
	if string(v.a.types[ta].raw) != string(v.b.types[tb].raw) {
		return fmt.tprintf("type %d and %d are different signatures", ta, tb)
	}
	return ""
}

@(private = "file")
set_map :: proc(m: []u32, x, y: u32, what: string) -> (fresh: bool, reason: string) {
	if int(x) >= len(m) { return false, fmt.tprintf("%s index %d out of range", what, x) }
	if m[x] == VERIFY_UNSET { m[x] = y; return true, "" }
	if m[x] != y { return false, fmt.tprintf("%s %d maps to both %d and %d", what, x, m[x], y) }
	return false, ""
}

@(private = "file")
pair_type :: proc(v: ^Verifier, ta, tb: u32) -> string {
	if _, r := set_map(v.remap.type_map, ta, tb, "type"); r != "" { return r }
	return same_type(v, ta, tb)
}

@(private = "file")
pair_func :: proc(v: ^Verifier, fa, fb: u32) -> string {
	if fb >= total_func_count(v.b) { return fmt.tprintf("shaken func %d out of range", fb) }
	fresh, r := set_map(v.remap.func_map, fa, fb, "func")
	if r != "" { return r }
	if fresh { append(&v.work, fa) }
	return ""
}

@(private = "file")
is_stub :: proc(body: []u8) -> bool {
	return len(body) == 3 && body[0] == 0x00 && body[1] == 0x00 && body[2] == 0x0B
}

@(private = "file")
check_func_scoped :: proc(v: ^Verifier, fa, fb: u32) -> string {
	persist := context.allocator
	context.allocator = context.temp_allocator
	r := check_func(v, fa, fb)
	if r != "" { r = strings.clone(r, persist) }
	free_all(context.temp_allocator)
	return r
}

@(private = "file")
check_func :: proc(v: ^Verifier, fa, fb: u32) -> string {
	a, b := v.a, v.b
	ta, oka := func_type_index(a, fa)
	tb, okb := func_type_index(b, fb)
	if !oka || !okb { return fmt.tprintf("func %d/%d has no type", fa, fb) }
	if r := same_type(v, ta, tb); r != "" { return fmt.tprintf("func %d -> %d: %s", fa, fb, r) }

	if fb >= b.n_func_imports && is_stub(b.codes[fb - b.n_func_imports]) {
		v.report.stub_funcs += 1
		return ""
	}
	// Not a stub: KEPT or imported, so the renaming must be injective here.
	if v.func_rev[fb] != VERIFY_UNSET && v.func_rev[fb] != fa {
		return fmt.tprintf("funcs %d and %d both became shaken func %d", v.func_rev[fb], fa, fb)
	}
	v.func_rev[fb] = fa

	if fb < b.n_func_imports {
		if fa >= a.n_func_imports { return fmt.tprintf("func %d became an import", fa) }
		x, y := v_nth_import(&v.imps_a, .Func, fa), v_nth_import(&v.imps_b, .Func, fb)
		if x == nil || y == nil || x.module_name != y.module_name || x.field_name != y.field_name {
			return fmt.tprintf("imported func %d -> %d changed name", fa, fb)
		}
		v.report.imported_funcs += 1
		return ""
	}
	if fa < a.n_func_imports { return fmt.tprintf("imported func %d became a body", fa) }
	body_a := a.codes[fa - a.n_func_imports]
	body_b := b.codes[fb - b.n_func_imports]

	v.cur_fa, v.cur_fb = fa, fb
	if v.guarded {
		same :: proc(user_data: rawptr, ia: []u8, opa: u8, ib: []u8) -> bool { return same_inst((^Verifier)(user_data), ia, opa, ib) }
		hit :: proc(user_data: rawptr, ia: []u8, opa: u8, ib: []u8, pa: int) {
			vv := (^Verifier)(user_data)
			if len(vv.probes) > 0 { probe_hit(vv, ia, opa, ib, pa) }
		}
		sites, r := verify_guarded_body(&v.guard, a.types[ta].params, body_a, body_b, v, same, hit)
		if r != "" { return fmt.tprintf("func %d -> %d: %s", fa, fb, r) }
		v.report.guard_sites += sites
	} else if r := check_body(v, a.types[ta].params, body_a, body_b); r != "" { return fmt.tprintf("func %d -> %d: %s", fa, fb, r) }
	v.report.kept_funcs += 1
	return ""
}

// Compare two bodies instruction by instruction, up to renaming. Where the shaken body has
// `unreachable` it traps, so it may stand in for anything; after it, or after any instruction
// that unconditionally leaves the block, the rest of that block arm is dead on both sides and
// both are skipped to the arm's closing else/catch/delegate/end. `nop`s are ignored. Locals
// may be renumbered (dead-local compaction): parameters keep their index, and other locals
// (zero-initialised) map injectively to locals of the same type. The rest of an arm may also
// have moved into an outlined function (split mode, outline.odin; see check_outlined). This
// accepts cold-call folding, cold-arm pruning and outlining, dead-tail truncation and local
// compaction, and nothing else.
@(private = "file")
check_body :: proc(v: ^Verifier, params, body_a, body_b: []u8) -> string {
	la, e1 := skip_locals(body_a)
	lb, e2 := skip_locals(body_b)
	if e1 != .None || e2 != .None { return "bad body" }
	ta, np, e3 := expand_locals(params, body_a)
	tb, _, e4 := expand_locals(params, body_b)
	if e3 != .None || e4 != .None { return "bad locals" }
	lm := Local_Map{ta = ta[:], tb = tb[:], np = np, lmap = make([]u32, len(ta)), lrev = make([]u32, len(tb))}
	for &x in lm.lmap { x = VERIFY_UNSET }
	for &x in lm.lrev { x = VERIFY_UNSET }

	ra, rb := reader_init(body_a[la:]), reader_init(body_b[lb:])
	depth := 1
	for depth > 0 {
		pa := ra.pos
		if site, is_site := parse_outline_site(v, &lm, &rb); is_site {
			if r := check_outlined(v, &lm, &site, &ra, depth); r != "" { return r }
			rb.pos = site.end
			continue
		}
		ia, opa, ea := next_inst(&ra)
		ib, opb, eb := next_inst(&rb)
		if ea != .None || eb != .None { return "truncated body" }
		if opa == opb && (opa == 0x20 || opa == 0x21 || opa == 0x22) { // local.get/set/tee
			x, y, ok := local_imms(ia, ib)
			if !ok { return "bad local index" }
			if r := pair_local(&lm, x, y); r != "" { return r }
			continue
		}
		if len(v.probes) > 0 { probe_hit(v, ia, opa, ib, pa) }
		if same_inst(v, ia, opa, ib) {
			if opa == 0x02 || opa == 0x03 || opa == 0x04 || opa == 0x06 || opa == 0x1F { depth += 1 }
			if opa == 0x0B || opa == 0x18 { depth -= 1 }
			if !is_terminator(opa) { continue }
		} else if opb == 0x00 {
			ra.pos = pa // inserted trap: the original instruction is not executed
		} else {
			return fmt.tprintf("instruction changed beyond renaming (% x -> % x)", ia, ib)
		}
		if skip_arm(&ra) != .None || skip_arm(&rb) != .None { return "truncated body" }
	}
	if ra.pos != len(ra.data) || rb.pos != len(rb.data) { return "trailing bytes after end" }
	return ""
}

// The local renaming of one function pair (original -> shaken), and the shaken locals an
// outlined call site uses as scratch (VERIFY_TEMP in lrev: never paired with an original local).
@(private = "file")
Local_Map :: struct {
	ta, tb:     []string,
	np:         int,
	lmap, lrev: []u32,
}

VERIFY_TEMP :: max(u32) - 1

@(private = "file")
local_imms :: proc(ia, ib: []u8) -> (x, y: u32, ok: bool) {
	r1, r2 := reader_init(ia[1:]), reader_init(ib[1:])
	e1, e2: Error
	x, e1 = read_uleb32(&r1)
	y, e2 = read_uleb32(&r2)
	return x, y, e1 == .None && e2 == .None
}

@(private = "file")
pair_local :: proc(lm: ^Local_Map, x, y: u32) -> string {
	if int(x) >= len(lm.ta) || int(y) >= len(lm.tb) { return "bad local index" }
	if lm.ta[x] != lm.tb[y] || (int(x) < lm.np) != (int(y) < lm.np) || (int(x) < lm.np && x != y) {
		return fmt.tprintf("local %d -> %d changes type or parameter", x, y)
	}
	if lm.lmap[x] == VERIFY_UNSET && lm.lrev[y] == VERIFY_UNSET { lm.lmap[x] = y; lm.lrev[y] = x }
	if lm.lmap[x] != y || lm.lrev[y] != x { return fmt.tprintf("local %d renamed inconsistently", x) }
	return ""
}

// An outlined call site (outline.odin) in a shaken body:
//   [block $ft]  local.get xs...  call F  local.set (xs[ws] reversed)
//   Vr empty:     br_table E
//   Vr non-empty: local.set $code  local.set $v (reversed)  block  local.get $code  br_table E  end
//                 local.get $v...  local.get $code  br_table V
//   [end]
// F returns (Vr, code, its params ws...). Exit code c leads, through the dispatch, to target[c]:
// a frame j outside the region (0 = the region's own frame), or -1 = off the end of $ft, which is
// where the region ends. carries[c]: the exit delivers Vr.
@(private = "file")
Outline_Site :: struct {
	f:        u32,
	has_ft:   bool,
	xs:       [dynamic]u32,
	n_ws:     int,
	sets:     [dynamic]u32, // the locals written back, in set order
	vr:       []u8,
	target:   [dynamic]int,
	carries:  [dynamic]bool,
	temps:    [dynamic]u32, // scratch locals ($code, then $v)
	end:      int,
}

// Parse an outlined call site at rb.pos without consuming anything. is_site = false when the
// bytes are not one (the caller then compares instructions as usual).
@(private = "file")
parse_outline_site :: proc(v: ^Verifier, lm: ^Local_Map, rb: ^Reader) -> (s: Outline_Site, is_site: bool) {
	b := v.b
	r := rb^
	if reader_remaining(&r) == 0 { return }
	first := r.data[r.pos]
	if first != 0x02 && first != 0x20 && first != 0x10 { return }
	inst :: proc(r: ^Reader) -> (op: u8, imm: Reader, ok: bool) {
		p := r.pos
		o, e := step_instruction(r)
		if e != .None { return }
		return o, reader_init(r.data[p + 1:r.pos]), true
	}
	idx :: proc(r: ^Reader, want: u8) -> (u32, bool) {
		op, imm, ok := inst(r)
		if !ok || op != want { return 0, false }
		x, e := read_uleb32(&imm)
		return x, e == .None
	}
	peek :: proc(r: ^Reader) -> u8 { return r.data[r.pos] if r.pos < len(r.data) else 0xFF }
	if first == 0x02 {
		if _, _, ok := inst(&r); !ok { return }
		s.has_ft = true
	}
	for peek(&r) == 0x20 {
		x, ok := idx(&r, 0x20)
		if !ok { return }
		append(&s.xs, x)
	}
	f, fok := idx(&r, 0x10)
	if !fok || f < b.n_func_imports || int(f - b.n_func_imports) >= len(b.codes) { return }
	s.f = f
	fbody := b.codes[f - b.n_func_imports]
	if len(fbody) < 3 || fbody[0] != 0x00 || fbody[1] != 0x02 { return }
	_, rout, bok := block_type_sig(b, fbody[1:])
	if !bok || len(rout) == 0 || rout[len(rout) - 1] != 0x7F { return }
	s.vr = rout[:len(rout) - 1]
	ft, tok := func_type_index(b, f)
	if !tok { return }
	fres := b.types[ft].results
	if len(fres) < len(rout) || string(fres[:len(rout)]) != string(rout) { return }
	ws_types, wok := valtype_list(fres[len(rout):])
	if !wok { return }
	s.n_ws = len(ws_types)
	for _ in 0 ..< s.n_ws {
		x, ok := idx(&r, 0x21)
		if !ok { return }
		append(&s.sets, x)
	}
	read_table :: proc(r: ^Reader) -> (labels: [dynamic]u32, ok: bool) {
		op, imm, iok := inst(r)
		if !iok || op != 0x0E { return }
		n, e := read_uleb32(&imm)
		if e != .None { return }
		for _ in 0 ..= n {
			l, le := read_uleb32(&imm)
			if le != .None { return }
			append(&labels, l)
		}
		return labels, true
	}
	ftw := 1 if s.has_ft else 0
	vr_list, vok := valtype_list(s.vr)
	if !vok { return }
	if len(s.vr) == 0 {
		e_map, eok := read_table(&r)
		if !eok || e_map[len(e_map) - 1] != e_map[0] { return } // default = entry 0 (never taken)
		for i in 0 ..< len(e_map) - 1 {
			l := int(e_map[i])
			append(&s.target, -1 if s.has_ft && l == 0 else l - ftw)
			append(&s.carries, false)
		}
	} else {
		code, cok := idx(&r, 0x21)
		if !cok { return }
		temps := make([dynamic]u32, context.temp_allocator)
		append(&temps, code)
		vals := make([]u32, len(vr_list), context.temp_allocator)
		for i := len(vr_list) - 1; i >= 0; i -= 1 {
			t, ok := idx(&r, 0x21)
			if !ok { return }
			vals[i] = t
			append(&temps, t)
		}
		if op, imm, ok := inst(&r); !ok || op != 0x02 || imm.data[0] != 0x40 { return }
		if c2, ok := idx(&r, 0x20); !ok || c2 != code { return }
		e_map, eok := read_table(&r)
		if !eok { return }
		if op, _, ok := inst(&r); !ok || op != 0x0B { return }
		for t in vals {
			if x, ok := idx(&r, 0x20); !ok || x != t { return }
		}
		if c3, ok := idx(&r, 0x20); !ok || c3 != code { return }
		v_map, vmok := read_table(&r)
		if !vmok || len(v_map) != len(e_map) || e_map[len(e_map) - 1] != e_map[0] { return }
		// Entries the second table never takes (value-less codes, the default) all name the first
		// value-carrying exit's label, as outline.odin emits them.
		first_v := -1
		for l, i in e_map[:len(e_map) - 1] { if l == 0 { first_v = i; break } }
		if first_v < 0 { return }
		for l, i in e_map[:len(e_map) - 1] { if l != 0 && v_map[i] != v_map[first_v] { return } }
		if v_map[len(v_map) - 1] != v_map[first_v] { return }
		for i in 0 ..< len(e_map) - 1 {
			l := int(e_map[i])
			if l == 0 { // value-carrying exit: dispatched by the second table
				l2 := int(v_map[i])
				append(&s.target, -1 if s.has_ft && l2 == 0 else l2 - ftw)
				append(&s.carries, true)
			} else {
				append(&s.target, -1 if s.has_ft && l == 1 else l - 1 - ftw)
				append(&s.carries, false)
			}
		}
		// Scratch locals: fresh, typed for their job, never an original local.
		for t, i in temps {
			want := "\x7f" if i == 0 else string(vr_list[len(vr_list) - i])
			if int(t) >= len(lm.tb) || int(t) < lm.np || lm.tb[t] != want { return }
			if lm.lrev[t] != VERIFY_UNSET && lm.lrev[t] != VERIFY_TEMP { return }
			for u in temps[:i] { if u == t { return } }
		}
		s.temps = temps
	}
	if s.has_ft {
		if op, _, ok := inst(&r); !ok || op != 0x0B { return }
	}
	for t in s.target { if t < -1 { return } }
	for t in s.temps { lm.lrev[t] = VERIFY_TEMP } // parsed: reserve the scratch locals
	s.end = r.pos
	return s, true
}

// The original's rest-of-arm at ra (in a frame `depth` deep, counting the function body as 1)
// must be what the outlined function runs, with F's parameter p standing for shaken local
// xs[p] and each branch out of the region taking an exit whose dispatch reaches the same frame.
// On success ra is left at the arm's closing delimiter, as the shaken reader is after the site.
@(private = "file")
check_outlined :: proc(v: ^Verifier, lm: ^Local_Map, s: ^Outline_Site, ra: ^Reader, depth: int) -> string {
	b := v.b
	if v.func_rev[s.f] != VERIFY_UNSET { return fmt.tprintf("outlined func %d is used more than once", s.f) }
	v.func_rev[s.f] = VERIFY_TEMP
	k := len(s.xs)
	ft, _ := func_type_index(b, s.f)
	fparams, pok := valtype_list(b.types[ft].params)
	if !pok || len(fparams) != k { return fmt.tprintf("outlined func %d: %d params for %d locals", s.f, len(fparams), k) }
	for x, p in s.xs {
		if int(x) >= len(lm.tb) || lm.lrev[x] == VERIFY_TEMP || lm.tb[x] != string(fparams[p]) {
			return fmt.tprintf("outlined func %d: param %d does not match local %d", s.f, p, x)
		}
		for y in s.xs[:p] { if y == x { return fmt.tprintf("outlined func %d: local %d passed twice", s.f, x) } }
	}
	n := len(s.target)
	if n == 0 { return "outlined call site has no exits" }
	region_start := ra.pos
	defer if len(v.probes) > 0 { outlined_probe_hits(v, s.f, region_start, ra) }
	fbody := b.codes[s.f - b.n_func_imports]
	fr := reader_init(fbody[1:]) // after the empty locals vector
	if _, _, e := next_inst(&fr); e != .None { return "bad outlined body" } // $out
	for i := n - 1; i >= 0; i -= 1 { // wrappers, outermost first; wrapper i is exit code i
		ins, op, e := next_inst(&fr)
		if e != .None || op != 0x02 { return "bad outlined wrapper" }
		_, res, ok := block_type_sig(b, ins)
		want := s.vr if s.carries[i] else nil
		if !ok || string(res) != string(want) { return fmt.tprintf("outlined func %d: exit %d has the wrong type", s.f, i) }
	}
	// The tail tells which params are written back; read it first so writes can be checked.
	vr_list, _ := valtype_list(s.vr)
	ws, tail_ok := outline_tail(fbody, n, vr_list[:], s.n_ws, s.carries[:])
	if !tail_ok { return fmt.tprintf("outlined func %d: bad exit epilogue", s.f) }
	if len(ws) != s.n_ws { return "bad outlined tail" }
	written := make([]bool, k, context.temp_allocator)
	for p, i in ws {
		if int(p) >= k { return "bad outlined tail" }
		if s.sets[s.n_ws - 1 - i] != s.xs[p] { return fmt.tprintf("outlined func %d: write-back %d goes to the wrong local", s.f, i) }
		written[p] = true
	}

	// Lock-step over the region.
	saved_fa, saved_fb := v.cur_fa, v.cur_fb
	v.cur_fb = s.f
	defer v.cur_fb = saved_fb
	_ = saved_fa
	exit_ok :: proc(s: ^Outline_Site, lb, d, j: int) -> bool {
		c := lb - d
		return lb >= d && c < len(s.target) && s.target[c] == j
	}
	label_ok :: proc(s: ^Outline_Site, la, lb, d: int) -> bool {
		return lb == la if la < d else exit_ok(s, lb, d, la - d)
	}
	d := 0
	dead := false
	for {
		pa := ra.pos
		pf := fr.pos
		ia, opa, ea := next_inst(ra)
		ib, opb, eb := next_inst(&fr)
		if ea != .None || eb != .None { return "truncated outlined region" }
		if d == 0 && (opa == 0x05 || opa == 0x07 || opa == 0x19 || opa == 0x18 || opa == 0x0B) {
			if opb != 0x0B { return fmt.tprintf("outlined func %d: region ends differently", s.f) }
			ra.pos = pa
			// Falling off the region must fall off the call site too.
			if !dead && !(s.has_ft && s.target[0] == -1) { return fmt.tprintf("outlined func %d: fall-through exit lost", s.f) }
			return ""
		}
		_ = pf
		if opa == opb && (opa == 0x20 || opa == 0x21 || opa == 0x22) {
			x, p, ok := local_imms(ia, ib)
			if !ok || int(p) >= k { return "bad outlined local" }
			if opa != 0x20 && !written[p] { return fmt.tprintf("outlined func %d: write to local %d is not returned", s.f, x) }
			if r := pair_local(lm, x, s.xs[p]); r != "" { return r }
			continue
		}
		branch := true
		switch opa {
		case 0x0C, 0x0D:
			la_, lb_, ok := local_imms(ia, ib)
			if opb != opa || !ok || !label_ok(s, int(la_), int(lb_), d) { return fmt.tprintf("outlined func %d: branch target changed", s.f) }
		case 0x0E:
			if opb != 0x0E { return fmt.tprintf("outlined func %d: br_table changed", s.f) }
			r1, r2 := reader_init(ia[1:]), reader_init(ib[1:])
			n1, _ := read_uleb32(&r1)
			n2, _ := read_uleb32(&r2)
			if n1 != n2 { return fmt.tprintf("outlined func %d: br_table changed", s.f) }
			for _ in 0 ..= n1 {
				l1, e1 := read_uleb32(&r1)
				l2, e2 := read_uleb32(&r2)
				if e1 != .None || e2 != .None || !label_ok(s, int(l1), int(l2), d) { return fmt.tprintf("outlined func %d: br_table target changed", s.f) }
			}
		case 0x0F:
			rr := reader_init(ib[1:])
			lb_, e := read_uleb32(&rr)
			if opb != 0x0C || e != .None || !exit_ok(s, int(lb_), d, depth - 1) { return fmt.tprintf("outlined func %d: return changed", s.f) }
		case 0x09:
			rr := reader_init(ia[1:])
			l, _ := read_uleb32(&rr)
			if int(l) >= d { return "outlined region rethrows outside itself" }
			branch = false
		case 0x18:
			rr := reader_init(ia[1:])
			l, _ := read_uleb32(&rr)
			if int(l) >= d - 1 { return "outlined region delegates outside itself" }
			branch = false
		case 0x1F, 0x12, 0x13, 0x15, 0xD5, 0xD6:
			return fmt.tprintf("outlined region holds unsupported instruction %02x", opa)
		case:
			branch = false
		}
		if len(v.probes) > 0 { probe_hit(v, ia, opa, ib, pa) }
		if branch {
			if !is_terminator(opa) { continue }
		} else if same_inst(v, ia, opa, ib) {
			if opa == 0x02 || opa == 0x03 || opa == 0x04 || opa == 0x06 { d += 1 }
			if opa == 0x0B || opa == 0x18 { d -= 1 }
			if !is_terminator(opa) { continue }
		} else if opb == 0x00 {
			ra.pos = pa
		} else {
			return fmt.tprintf("outlined func %d: instruction changed beyond renaming (% x -> % x)", s.f, ia, ib)
		}
		if d == 0 { dead = true }
		if skip_arm(ra) != .None || skip_arm(&fr) != .None { return "truncated outlined region" }
	}
}

// A probe anywhere in an outlined function (a split cold load names its trampoline's target, not an
// instruction) stands for the region's start in the original: the block site `heal` marks executed.
@(private = "file")
outlined_probe_hits :: proc(v: ^Verifier, f: u32, region_start: int, ra: ^Reader) {
	body := v.b.codes[f - v.b.n_func_imports]
	lo := int(uintptr(raw_data(body)) - v.base)
	for &p in v.probes {
		if p.found || p.func != f || p.offset < lo || p.offset >= lo + len(body) { continue }
		p.found, p.orig_func, p.orig_off = true, v.cur_fa, region_start
		p.orig_op = ra.data[region_start] if region_start < len(ra.data) else 0
		p.outlined = true
	}
}

// After the region: for each exit c, `end` [zeros of Vr if c carries nothing] `i32.const c`
// `br n-1-c`; then `end` of $out, `local.get ws...`, `end`. Returns ws (F param indices).
@(private = "file")
outline_tail :: proc(fbody: []u8, n: int, vr: [][]u8, n_ws: int, carries: []bool) -> (ws: [dynamic]u32, ok: bool) {
	n_vr := len(vr)
	ws = make([dynamic]u32, context.temp_allocator)
	// Walk back from the end: `end`, n_ws local.gets, `end` of $out, then n epilogues backwards is
	// ambiguous with variable-length consts, so find the region end by skipping its arm instead.
	r := reader_init(fbody[1:])
	if _, e := step_instruction(&r); e != .None { return }
	for _ in 0 ..< n { if _, e := step_instruction(&r); e != .None { return } }
	if skip_arm(&r) != .None { return }
	for c in 0 ..< n {
		op, e := step_instruction(&r)
		if e != .None || op != 0x0B { return }
		if n_vr > 0 && !carries[c] {
			zeros := make([dynamic]u8, context.temp_allocator)
			if !emit_zeros(&zeros, vr) { return }
			if r.pos + len(zeros) > len(r.data) || string(r.data[r.pos:r.pos + len(zeros)]) != string(zeros[:]) { return }
			r.pos += len(zeros)
		}
		p := r.pos
		if op2, e2 := step_instruction(&r); e2 != .None || op2 != 0x41 { return }
		cr := reader_init(r.data[p + 1:r.pos])
		cv, ce := read_sleb32(&cr)
		if ce != .None || int(cv) != c { return }
		p = r.pos
		if op3, e3 := step_instruction(&r); e3 != .None || op3 != 0x0C { return }
		br := reader_init(r.data[p + 1:r.pos])
		bl, be := read_uleb32(&br)
		if be != .None || int(bl) != n - 1 - c { return }
	}
	if op, e := step_instruction(&r); e != .None || op != 0x0B { return }
	for _ in 0 ..< n_ws {
		p := r.pos
		if op, e := step_instruction(&r); e != .None || op != 0x20 { return }
		lr := reader_init(r.data[p + 1:r.pos])
		x, xe := read_uleb32(&lr)
		if xe != .None { return }
		append(&ws, x)
	}
	if op, e := step_instruction(&r); e != .None || op != 0x0B || r.pos != len(r.data) { return }
	return ws, true
}

// Parameter and local types in index order, plus the parameter count.
expand_locals :: proc(params, body: []u8) -> (types: [dynamic]string, n_params: int, err: Error) {
	pr := reader_init(params)
	for pr.pos < len(params) {
		start := pr.pos
		skip_valtype(&pr) or_return
		append(&types, string(params[start:pr.pos]))
	}
	n_params = len(types)
	r := reader_init(body)
	groups := read_uleb32(&r) or_return
	for _ in 0 ..< groups {
		n := read_uleb32(&r) or_return
		start := r.pos
		skip_valtype(&r) or_return
		t := body[start:r.pos]
		if len(types) + int(n) > 1 << 20 { return types, 0, .Invalid_Type }
		for _ in 0 ..< n { append(&types, string(t)) }
	}
	return types, n_params, .None
}

@(private = "file")
probe_hit :: proc(v: ^Verifier, ia: []u8, opa: u8, ib: []u8, pa: int) {
	off := int(uintptr(raw_data(ib)) - v.base)
	for &p in v.probes {
		if p.found || p.func != v.cur_fb || p.offset < off || p.offset >= off + len(ib) { continue }
		p.found, p.orig_func, p.orig_op, p.orig_off = true, v.cur_fa, opa, pa
		r := reader_init(ia[1:])
		switch opa {
		case 0x10, 0x12: p.imm0, _ = read_uleb32(&r)
		case 0x11, 0x13: p.imm0, _ = read_uleb32(&r); p.imm1, _ = read_uleb32(&r)
		}
	}
}

// Original defined-function indices to keep so that a found probe no longer traps. A direct call
// names its callee. An indirect call's target depends on run-time data, so every function of that
// signature in that table is returned (keeping extra code is always safe). Empty when the site is
// not a call (for example a pruned branch): keeping functions cannot fix that.
heal_candidates :: proc(a: ^Module, p: Verify_Probe, allocator := context.allocator) -> [dynamic]u32 {
	out := make([dynamic]u32, allocator)
	if !p.found { return out }
	switch p.orig_op {
	case 0x10, 0x12:
		if p.imm0 >= a.n_func_imports { append(&out, p.imm0 - a.n_func_imports) }
	case 0x11, 0x13:
		if int(p.imm0) >= len(a.types) { return out }
		img, r, _ := table_image(a, p.imm1)
		defer delete(img)
		if r != "" { return out }
		for f in img {
			if f == VERIFY_UNSET || f < a.n_func_imports { continue }
			t, ok := func_type_index(a, f)
			if ok && string(a.types[t].raw) == string(a.types[p.imm0].raw) { append(&out, f - a.n_func_imports) }
		}
	}
	return out
}

// Block-trace sites of every defined function, enumerated exactly as `instrument --trace-blocks`
// and `shake --prune-cold-blocks` do (same order, same thresholds, same skipped start function),
// so `base[d] + k` is the trace's id for site k of defined function d.
Block_Site_Table :: struct {
	base:  []int,
	sites: [][dynamic]Block_Site,
}

block_site_table :: proc(a: ^Module, min_func, min_arm: int, allocator := context.allocator) -> (t: Block_Site_Table, ok: bool) {
	t.base = make([]int, len(a.codes), allocator)
	t.sites = make([][dynamic]Block_Site, len(a.codes), allocator)
	dl := analyze_data_layout(a)
	defer data_layout_destroy(&dl)
	total := 0
	for di in 0 ..< len(a.codes) {
		t.base[di] = total
		if di == dl.start_def_idx || len(a.codes[di]) < min_func { continue }
		eoff, eerr := skip_locals(a.codes[di])
		if eerr != .None { return t, false }
		sites, serr := find_block_sites(a.codes[di][eoff:], min_arm, allocator)
		if serr != .None { return t, false }
		t.sites[di] = sites
		total += len(sites)
	}
	return t, true
}

block_site_table_destroy :: proc(t: ^Block_Site_Table) {
	for &s in t.sites { delete(s) }
	delete(t.sites)
	delete(t.base)
}

// The innermost arm of defined function `def` that starts at or before byte `off` (after locals):
// where a pruned branch's inserted trap sits. Returns the arm's index within the function.
innermost_arm :: proc(t: ^Block_Site_Table, def: int, off: int) -> (k: int, ok: bool) {
	if def < 0 || def >= len(t.sites) { return 0, false }
	best := -1
	for s, i in t.sites[def] {
		if s.arm_start <= off && off < s.arm_end && (best < 0 || s.arm_start >= t.sites[def][best].arm_start) { best = i }
	}
	return best, best >= 0
}

@(private = "file")
next_inst :: proc(r: ^Reader) -> (inst: []u8, op: u8, err: Error) {
	for {
		start := r.pos
		op, err = step_instruction(r)
		if err != .None { return nil, 0, err }
		if op != 0x01 { return r.data[start:r.pos], op, .None }
	}
}

// unreachable, throw, rethrow, throw_ref, br, br_table, return, return_call(_indirect|_ref)
is_terminator :: proc(op: u8) -> bool {
	switch op {
	case 0x00, 0x08, 0x09, 0x0A, 0x0C, 0x0E, 0x0F, 0x12, 0x13, 0x15: return true
	}
	return false
}

// Advance to (not past) the else/catch/catch_all/delegate/end that closes the current arm.
@(private = "file")
skip_arm :: proc(r: ^Reader) -> Error {
	depth := 0
	for {
		start := r.pos
		op, err := step_instruction(r)
		if err != .None { return err }
		if depth == 0 && (op == 0x05 || op == 0x07 || op == 0x19 || op == 0x18 || op == 0x0B) {
			r.pos = start
			return .None
		}
		if op == 0x02 || op == 0x03 || op == 0x04 || op == 0x06 || op == 0x1F { depth += 1 }
		if op == 0x0B || op == 0x18 { depth -= 1 }
	}
}

// One instruction equal up to renaming: pair its index immediates, then rewrite the original
// through R and require identical bytes. Closing ends are appended so walk_expr terminates.
@(private = "file")
same_inst :: proc(v: ^Verifier, ia: []u8, opa: u8, ib: []u8) -> bool {
	// Zero-allocation fast path for instructions with no remapped index-space references
	// (no func/type/global/tag/data/elem/table operands). `mem_map` is always identity, so
	// identical bytes on memory/SIMD/atomic ops are guaranteed equal without allocating;
	// non-identical bytes on memory ops still fall through to normalize padded LEB128 memargs.
	switch opa {
	case 0x00, 0x01, 0x05, 0x0A, 0x0B, 0x0F, 0x19, 0x1A, 0x1B, 0xD1, 0xD3, 0xD4, 0x45 ..= 0xC4:
		return len(ia) == 1 && len(ib) == 1 && ia[0] == ib[0]
	case 0x09, 0x0C, 0x0D, 0x0E, 0x18, 0x41, 0x42, 0x43, 0x44, 0xD5, 0xD6:
		return bytes.equal(ia, ib)
	case 0x02, 0x03, 0x04, 0x06:
		// Negative 1-byte sleb33 blocktype (0x40 empty or valtype 0x6F..0x7F): no type_idx ref.
		if len(ia) == 2 && (ia[1] & 0xC0) == 0x40 {
			return bytes.equal(ia, ib)
		}
	case 0x28 ..= 0x40, 0xFD, 0xFE:
		if bytes.equal(ia, ib) { return true }
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // per-instruction scratch is freed on return
	ends := 1
	if opa == 0x02 || opa == 0x03 || opa == 0x04 || opa == 0x06 || opa == 0x1F { ends = 2 }
	if opa == 0x0B || opa == 0x18 { ends = 0 }
	xa := make([dynamic]u8, 0, len(ia) + 2)
	xb := make([dynamic]u8, 0, len(ib) + 2)
	append(&xa, ..ia)
	append(&xb, ..ib)
	for _ in 0 ..< ends { append(&xa, 0x0B); append(&xb, 0x0B) }
	return pair_const_expr(v, xa[:], xb[:]) == ""
}

// Pair every index immediate positionally. If the bodies are equal up to renaming this
// recovers the renaming; if not, the byte comparison after rewriting fails. Soundness rests
// on that comparison, not on this inference.
@(private = "file")
pair_refs :: proc(v: ^Verifier, ra, rb: ^Expr_Refs) -> string {
	if len(ra.calls) != len(rb.calls) || len(ra.ref_funcs) != len(rb.ref_funcs) ||
	   len(ra.indirect_calls) != len(rb.indirect_calls) || len(ra.type_refs) != len(rb.type_refs) ||
	   len(ra.globals) != len(rb.globals) || len(ra.tags) != len(rb.tags) ||
	   len(ra.data_refs) != len(rb.data_refs) || len(ra.elem_refs) != len(rb.elem_refs) ||
	   len(ra.table_escapes) != len(rb.table_escapes) {
		return "different instruction shape"
	}
	for x, i in ra.calls { if r := pair_func(v, x, rb.calls[i]); r != "" { return r } }
	for x, i in ra.ref_funcs { if r := pair_func(v, x, rb.ref_funcs[i]); r != "" { return r } }
	for x, i in ra.indirect_calls {
		y := rb.indirect_calls[i]
		if x.table_idx != y.table_idx { return "call_indirect table changed" }
		if r := pair_type(v, x.type_idx, y.type_idx); r != "" { return r }
	}
	for x, i in ra.type_refs { if r := pair_type(v, x, rb.type_refs[i]); r != "" { return r } }
	for x, i in ra.globals { if r := pair_global(v, x, rb.globals[i]); r != "" { return r } }
	for x, i in ra.tags { if r := pair_tag(v, x, rb.tags[i]); r != "" { return r } }
	for x, i in ra.data_refs { if r := pair_data(v, x, rb.data_refs[i]); r != "" { return r } }
	for x, i in ra.elem_refs { if r := pair_elem(v, x, rb.elem_refs[i]); r != "" { return r } }
	for x, i in ra.table_escapes {
		if x != rb.table_escapes[i] { return "table operand changed" }
		if int(x) < len(v.escaped) { v.escaped[x] = true }
	}
	return ""
}

@(private = "file")
pair_const_expr :: proc(v: ^Verifier, ea, eb: []u8) -> string {
	ra, rb: Expr_Refs
	r1, r2 := reader_init(ea), reader_init(eb)
	if walk_expr(&r1, &ra) != .None || walk_expr(&r2, &rb) != .None { return "bad constant expression" }
	if r := pair_refs(v, &ra, &rb); r != "" { return r }
	renamed, err := rewrite_const_expr(ea, &v.remap)
	// Normalize the shaken side through identity maps too, so index immediates compare by value
	// (padded LEB128 from relocatable builds re-encodes minimally on both sides).
	normal, err2 := rewrite_const_expr(eb, &v.ident)
	if err != .None || err2 != .None || string(renamed) != string(normal) { return "constant expression changed" }
	return ""
}

@(private = "file")
pair_global :: proc(v: ^Verifier, ga, gb: u32) -> string {
	if int(gb) >= len(v.glob_rev) { return fmt.tprintf("shaken global %d out of range", gb) }
	fresh, r := set_map(v.remap.global_map, ga, gb, "global")
	if r != "" || !fresh { return r }
	if v.glob_rev[gb] != VERIFY_UNSET { return fmt.tprintf("two globals became shaken global %d", gb) }
	v.glob_rev[gb] = ga
	v.report.globals += 1

	a, b := v.a, v.b
	imp_a, imp_b := ga < a.n_global_imports, gb < b.n_global_imports
	if imp_a != imp_b { return fmt.tprintf("global %d -> %d changed between import and definition", ga, gb) }
	if imp_a {
		x, y := v_nth_import(&v.imps_a, .Global, ga), v_nth_import(&v.imps_b, .Global, gb)
		if x == nil || y == nil || x.module_name != y.module_name || x.field_name != y.field_name ||
		   string(x.raw_desc) != string(y.raw_desc) {
			return fmt.tprintf("imported global %d -> %d differs", ga, gb)
		}
		return ""
	}
	x := a.globals[ga - a.n_global_imports]
	y := b.globals[gb - b.n_global_imports]
	if string(x.valtype) != string(y.valtype) || x.mutable != y.mutable {
		return fmt.tprintf("global %d -> %d changed type", ga, gb)
	}
	if e := pair_const_expr(v, x.init_expr, y.init_expr); e != "" { return fmt.tprintf("global %d: %s", ga, e) }
	return ""
}

@(private = "file")
pair_tag :: proc(v: ^Verifier, xa, xb: u32) -> string {
	if int(xb) >= len(v.tag_rev) { return fmt.tprintf("shaken tag %d out of range", xb) }
	fresh, r := set_map(v.remap.tag_map, xa, xb, "tag")
	if r != "" || !fresh { return r }
	if v.tag_rev[xb] != VERIFY_UNSET { return fmt.tprintf("two tags became shaken tag %d", xb) }
	v.tag_rev[xb] = xa

	a, b := v.a, v.b
	imp_a, imp_b := xa < a.n_tag_imports, xb < b.n_tag_imports
	if imp_a != imp_b { return fmt.tprintf("tag %d -> %d changed between import and definition", xa, xb) }
	if imp_a {
		x, y := v_nth_import(&v.imps_a, .Tag, xa), v_nth_import(&v.imps_b, .Tag, xb)
		if x == nil || y == nil || x.module_name != y.module_name || x.field_name != y.field_name || x.tag_attr != y.tag_attr {
			return fmt.tprintf("imported tag %d -> %d differs", xa, xb)
		}
		return same_type(v, x.type_idx, y.type_idx)
	}
	ja, jb := int(xa - a.n_tag_imports), int(xb - b.n_tag_imports)
	if ja >= len(a.tags) || jb >= len(b.tags) { return "tag out of range" }
	if a.tags[ja].attribute != b.tags[jb].attribute {
		return fmt.tprintf("tag %d -> %d changed attribute", xa, xb)
	}
	return same_type(v, a.tags[ja].type_idx, b.tags[jb].type_idx)
}

@(private = "file")
pair_data :: proc(v: ^Verifier, da, db: u32) -> string {
	fresh, r := set_map(v.remap.data_map, da, db, "data segment")
	if r != "" || !fresh { return r }
	if int(db) >= len(v.b.datas) { return "shaken data segment out of range" }
	x, y := v.a.datas[da], v.b.datas[db]
	if (x.flags == 1) != (y.flags == 1) { return fmt.tprintf("data segment %d changed mode", da) }
	if x.flags == 1 && string(x.bytes) != string(y.bytes) { return fmt.tprintf("passive data segment %d changed", da) }
	return "" // active segments are dropped after instantiation; their bytes are in the memory image
}

@(private = "file")
elem_len :: proc(e: ^Elem_Segment) -> int {
	return len(e.func_indices) if e.flags <= 3 else len(e.exprs)
}

@(private = "file")
pair_elem :: proc(v: ^Verifier, ea, eb: u32) -> string {
	fresh, r := set_map(v.remap.elem_map, ea, eb, "elem segment")
	if r != "" || !fresh { return r }
	if int(eb) >= len(v.b.elems) { return "shaken elem segment out of range" }
	x, y := &v.a.elems[ea], &v.b.elems[eb]
	if x.flags != y.flags || elem_len(x) != elem_len(y) { return fmt.tprintf("elem segment %d changed shape", ea) }
	if x.flags & 1 == 0 { return "" } // active: dropped after instantiation, checked via the table image
	for f, i in x.func_indices { if e := pair_func(v, f, y.func_indices[i]); e != "" { return e } }
	for x_e, i in x.exprs { if e := pair_const_expr(v, x_e, y.exprs[i]); e != "" { return e } }
	return ""
}

// Original defined functions a trap stub stands in for when the host reached it directly, so no
// wasm caller names the target: every export of the stub (by export name) and every table slot
// holding it (a function pointer, e.g. Emscripten's JS invoke_* wrappers). Signatures are not
// filtered: calls from JS into wasm do not check them, so any slot holding the stub may be the one.
stub_table_candidates :: proc(a, b: ^Module, stub: u32, allocator := context.allocator) -> [dynamic]u32 {
	out := make([dynamic]u32, allocator)
	for e in b.exports {
		if e.kind != .Func || e.index != stub { continue }
		for ea in a.exports {
			if ea.kind != .Func || ea.name != e.name || ea.index < a.n_func_imports { continue }
			d := ea.index - a.n_func_imports
			dup := false
			for x in out { if x == d { dup = true; break } }
			if !dup { append(&out, d) }
		}
	}
	n_tables := a.n_table_imports + u32(len(a.tables))
	for t in 0 ..< n_tables {
		ia, r1, _ := table_image(a, t)
		defer delete(ia)
		ib, r2, _ := table_image(b, t)
		defer delete(ib)
		if r1 != "" || r2 != "" { continue }
		for i in 0 ..< min(len(ia), len(ib)) {
			if ib[i] != stub || ia[i] == VERIFY_UNSET || ia[i] < a.n_func_imports { continue }
			d := ia[i] - a.n_func_imports
			dup := false
			for x in out { if x == d { dup = true; break } }
			if !dup { append(&out, d) }
		}
	}
	return out
}

// A segment offset relative to a base: `i32.const k`, `global.get g`, or `global.get g; i32.const k;
// i32.add` where g is an imported immutable i32 global (position-independent code: Emscripten's
// __memory_base / __table_base). base is -1 for a constant offset. An image whose segments share one
// base is the same function of that base in both modules, so images compare base-relative as long
// as the two bases are the same import (`same_base`).
Seg_Offset :: struct { base: i64, off: i64 }

seg_offset :: proc(m: ^Module, expr: []u8) -> (so: Seg_Offset, ok: bool) {
	if k, kok := eval_const_i32_expr(expr); kok { return Seg_Offset{-1, i64(k)}, true }
	if len(expr) < 3 || expr[0] != 0x23 { return {}, false }
	r := reader_init(expr[1:])
	g, gerr := read_uleb32(&r)
	if gerr != .None || g >= m.n_global_imports { return {}, false }
	imp := nth_import(m, .Global, g)
	if imp == nil || len(imp.raw_desc) != 2 || imp.raw_desc[0] != 0x7F || imp.raw_desc[1] != 0 { return {}, false }
	rest := expr[1 + r.pos:]
	if len(rest) == 1 && rest[0] == 0x0B { return Seg_Offset{i64(g), 0}, true }
	if len(rest) >= 3 && rest[0] == 0x41 {
		kr := reader_init(rest[1:])
		k, kerr := read_sleb32(&kr)
		tail := rest[1 + kr.pos:]
		if kerr == .None && len(tail) == 2 && tail[0] == 0x6A && tail[1] == 0x0B && k >= 0 { return Seg_Offset{i64(g), i64(k)}, true }
	}
	return {}, false
}

// Two base globals name the same import (or both offsets are constant).
same_base :: proc(a, b: ^Module, ba, bb: i64) -> bool {
	if ba < 0 || bb < 0 { return ba == bb }
	ia, ib := nth_import(a, .Global, u32(ba)), nth_import(b, .Global, u32(bb))
	return ia != nil && ib != nil && ia.module_name == ib.module_name && ia.field_name == ib.field_name
}

// Initial table images: slot -> function index, VERIFY_UNSET for empty. base is the shared
// segment base (-1 for constant offsets).
@(private = "file")
table_image :: proc(m: ^Module, table: u32) -> (img: [dynamic]u32, reason: string, base: i64) {
	img_base: i64 = -2
	for &e in m.elems {
		if e.flags & 1 != 0 || e.table_idx != table { continue } // passive or declarative
		so, sok := seg_offset(m, e.offset_expr)
		if !sok || so.off < 0 { return img, "element segment offset is not a constant", img_base }
		if img_base == -2 { img_base = so.base } else if img_base != so.base { return img, "element segments of one table use different bases", img_base }
		off := so.off
		n := elem_len(&e)
		for len(img) < int(off) + n { append(&img, VERIFY_UNSET) }
		for i in 0 ..< n {
			f := VERIFY_UNSET
			if e.flags <= 3 {
				f = e.func_indices[i]
			} else {
				x := e.exprs[i]
				if len(x) >= 2 && x[0] == 0xD2 { // ref.func idx end
					r := reader_init(x[1:])
					idx, err := read_uleb32(&r)
					if err != .None { return img, "bad ref.func in element expression", img_base }
					f = idx
				} else if len(x) == 0 || x[0] != 0xD0 { // anything but ref.null
					return img, "unsupported element expression", img_base
				}
			}
			img[int(off) + i] = f
		}
	}
	return img, "", (img_base if img_base != -2 else -1)
}

@(private = "file")
verify_tables :: proc(v: ^Verifier) -> string {
	n_tables := v.a.n_table_imports + u32(len(v.a.tables))
	for t in 0 ..< n_tables {
		ia, r1, base_a := table_image(v.a, t)
		if r1 != "" { return r1 }
		ib, r2, base_b := table_image(v.b, t)
		if r2 != "" { return r2 }
		if len(ia) > 0 && len(ib) > 0 && !same_base(v.a, v.b, base_a, base_b) { return fmt.tprintf("table %d segments are placed relative to different bases", t) }
		for i in 0 ..< max(len(ia), len(ib)) {
			fa := ia[i] if i < len(ia) else VERIFY_UNSET
			fb := ib[i] if i < len(ib) else VERIFY_UNSET
			// An empty slot or a stub of ANY signature traps on every call_indirect, so it
			// stands in for any original slot.
			if fb == VERIFY_UNSET || (fb >= v.b.n_func_imports && fb < total_func_count(v.b) && is_stub(v.b.codes[fb - v.b.n_func_imports])) {
				if fa != VERIFY_UNSET { v.report.emptied_slots += 1; v.emptied[t] = true }
				continue
			}
			if fa == VERIFY_UNSET { return fmt.tprintf("table %d slot %d was empty and now holds func %d", t, i, fb) }
			if r := pair_func(v, fa, fb); r != "" { return fmt.tprintf("table %d slot %d: %s", t, i, r) }
			v.report.table_slots += 1
		}
	}
	return ""
}

// Initial memory image from active data segments with constant offsets.
@(private = "file")
memory_image :: proc(m: ^Module) -> (img: []u8, reason: string, base: i64) {
	size := 0 // size first: Go emits ~100k segments, growing per segment would copy quadratically
	base = -2
	for d in m.datas {
		if d.flags == 1 { continue }
		if d.mem_idx != 0 { return nil, "multi-memory data is not supported", -1 }
		so, ok := seg_offset(m, d.offset_expr)
		if !ok || so.off < 0 { return nil, "data segment offset is not a constant", -1 }
		if base == -2 { base = so.base } else if base != so.base { return nil, "data segments use different bases", -1 }
		size = max(size, int(so.off) + len(d.bytes))
	}
	if base == -2 { base = -1 }
	img = make([]u8, size)
	for d in m.datas {
		if d.flags == 1 { continue }
		so, _ := seg_offset(m, d.offset_expr)
		copy(img[int(so.off):], d.bytes)
	}
	return img, "", base
}

@(private = "file")
verify_memory :: proc(v: ^Verifier) -> string {
	ia, r1, base_a := memory_image(v.a)
	if r1 != "" { return r1 }
	ib, r2, base_b := memory_image(v.b)
	if r2 != "" { return r2 }
	if len(ia) > 0 && len(ib) > 0 && !same_base(v.a, v.b, base_a, base_b) { return "data segments are placed relative to different bases" }
	diff, first := 0, -1
	for i in 0 ..< max(len(ia), len(ib)) {
		x := ia[i] if i < len(ia) else 0
		y := ib[i] if i < len(ib) else 0
		if x != y {
			if first < 0 { first = i }
			diff += 1
		}
	}
	if diff > 0 {
		return fmt.tprintf("initial memory differs in %d bytes from address %d (data pruning is not fail-stop)", diff, first)
	}
	v.report.memory_bytes = max(len(ia), len(ib))
	return ""
}
