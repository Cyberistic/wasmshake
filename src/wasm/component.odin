package wasm

// WebAssembly Component Model Shaker (`wasmshake component`).
//
// Parses WebAssembly Component Model binaries (magic `\0asm`, version `0x0D 0x00`,
// layer `0x01 0x00`), resolves component exports -> canon lifts -> core export
// aliases -> core module instances, prunes unrequested component exports, shakes
// every embedded Core Module (section ID 1) and nested Component (section ID 4),
// and re-encodes a spec-valid WebAssembly Component binary.

COMP_SEC_CUSTOM        :: u8(0)
COMP_SEC_CORE_MODULE   :: u8(1)
COMP_SEC_CORE_INSTANCE :: u8(2)
COMP_SEC_CORE_TYPE     :: u8(3)
COMP_SEC_COMPONENT     :: u8(4)
COMP_SEC_INSTANCE      :: u8(5)
COMP_SEC_ALIAS         :: u8(6)
COMP_SEC_TYPE          :: u8(7)
COMP_SEC_CANON         :: u8(8)
COMP_SEC_START         :: u8(9)
COMP_SEC_IMPORT        :: u8(10)
COMP_SEC_EXPORT        :: u8(11)

Component_Shake_Options :: struct {
	exports:               []string, // component-level export names to retain (empty = keep all)
	prune_indirect_by_sig: bool,
	closed_tables:         bool,
	trim_data_zeros:       bool,
	icf_mode:              Icf_Mode,
	opt:                   bool,
	superopt:              bool,
	inline_imports:        bool,
	reorder_funcs:         bool,
	strip_custom:          bool,
}

Component_Shake_Report :: struct {
	orig_bytes:               int,
	out_bytes:                int,
	core_modules:             int,
	nested_components:        int,
	orig_component_exports:   int,
	kept_component_exports:   int,
	pruned_component_exports: int,
	orig_core_funcs:          int,
	kept_core_funcs:          int,
	orig_core_bytes:          int,
	kept_core_bytes:          int,
}

is_component_binary :: proc(data: []u8) -> bool {
	return len(data) >= 8 &&
		data[0] == 0x00 && data[1] == 0x61 && data[2] == 0x73 && data[3] == 0x6D &&
		data[4] == 0x0D && data[5] == 0x00 && data[6] == 0x01 && data[7] == 0x00
}

@(private="file")
Comp_Section :: struct {
	id:      u8,
	payload: []u8,
}

@(private="file")
Core_Inst_Info :: struct {
	from_module: bool,
	module_idx:  u32,
	// If instantiated with args or inline exports, mark conservative if needed
}

@(private="file")
Core_Export_Origin :: struct {
	valid:         bool,
	core_inst_idx: u32,
	export_name:   string,
}

@(private="file")
Comp_Func_Origin :: struct {
	is_lift:           bool,
	core_func_idx:     u32,
	has_mem:           bool,
	core_mem_idx:      u32,
	has_realloc:       bool,
	realloc_func_idx:  u32,
	has_post_ret:      bool,
	post_ret_func_idx: u32,
}

@(private="file")
Comp_Export_Entry :: struct {
	name:      string,
	sort:      u8,
	core_sort: u8,
	idx:       u32,
	raw:       []u8,
	keep:      bool,
}

@(private="file")
read_comp_export_name :: proc(r: ^Reader) -> (string, Error) {
	disc, err := read_byte(r)
	if err != .None { return "", err }
	if disc != 0x00 && disc != 0x01 { return "", .Unsupported_Section }
	return read_name(r)
}

@(private="file")
read_comp_sort :: proc(r: ^Reader) -> (sort: u8, core_sort: u8, err: Error) {
	sort, err = read_byte(r)
	if err != .None { return }
	if sort == 0x00 {
		core_sort, err = read_byte(r)
	}
	return
}

@(private="file")
skip_comp_extern_desc :: proc(r: ^Reader) -> Error {
	kind, err := read_byte(r)
	if err != .None { return err }
	switch kind {
	case 0x00: // core module type
		_, err = read_uleb32(r)
	case 0x01, 0x04, 0x05: // func, component, instance type idx
		_, err = read_uleb32(r)
	case 0x02: // value type (prim or type idx)
		_, err = read_sleb33(r)
	case 0x03: // type bound: 0x00 <idx> (eq) or 0x01 (sub resource)
		tb, e := read_byte(r)
		if e != .None { return e }
		if tb == 0x00 { _, err = read_uleb32(r) }
	case:
		return .Unsupported_Section
	}
	return err
}

@(private="file")
parse_canon_opts :: proc(r: ^Reader, origin: ^Comp_Func_Origin) -> Error {
	cnt, err := read_uleb32(r)
	if err != .None { return err }
	for _ in 0 ..< cnt {
		opt, oerr := read_byte(r)
		if oerr != .None { return oerr }
		switch opt {
		case 0x00, 0x01, 0x02, 0x06: // utf8, utf16, latin1+utf16, async
		case 0x03: // memory <memidx>
			mi, e := read_uleb32(r)
			if e != .None { return e }
			if origin != nil { origin.has_mem = true; origin.core_mem_idx = mi }
		case 0x04: // realloc <funcidx>
			fi, e := read_uleb32(r)
			if e != .None { return e }
			if origin != nil { origin.has_realloc = true; origin.realloc_func_idx = fi }
		case 0x05: // post-return <funcidx>
			fi, e := read_uleb32(r)
			if e != .None { return e }
			if origin != nil { origin.has_post_ret = true; origin.post_ret_func_idx = fi }
		case 0x07: // callback <funcidx>
			_, e := read_uleb32(r)
			if e != .None { return e }
		case:
			return .Unsupported_Section
		}
	}
	return .None
}

MAX_COMPONENT_DEPTH :: 32

shake_component :: proc(
	data: []u8,
	opts := Component_Shake_Options{},
	allocator := context.allocator,
) -> ([]u8, Component_Shake_Report, Error) {
	return shake_component_depth(data, opts, 0, allocator)
}

@(private="file")
shake_component_depth :: proc(
	data: []u8,
	opts: Component_Shake_Options,
	depth: int,
	allocator := context.allocator,
) -> ([]u8, Component_Shake_Report, Error) {
	context.allocator = allocator
	rep: Component_Shake_Report
	rep.orig_bytes = len(data)

	if depth > MAX_COMPONENT_DEPTH {
		return nil, rep, .Unsupported_Section
	}
	if !is_component_binary(data) {
		return nil, rep, .Invalid_Magic
	}

	// Step 1: Parse top-level component sections.
	secs := make([dynamic]Comp_Section)
	defer delete(secs)

	r := reader_init(data)
	r.pos = 8
	for reader_remaining(&r) > 0 {
		sid, e1 := read_byte(&r)
		if e1 != .None { return nil, rep, e1 }
		if sid > COMP_SEC_EXPORT { return nil, rep, .Unsupported_Section }
		slen, e2 := read_uleb32(&r)
		if e2 != .None { return nil, rep, e2 }
		pay, e3 := read_bytes(&r, int(slen))
		if e3 != .None { return nil, rep, e3 }
		append(&secs, Comp_Section{id = sid, payload = pay})
	}

	// Step 2: Trace component-level index spaces to map component exports -> core module exports.
	core_mod_sec_indices := make([dynamic]int)
	defer delete(core_mod_sec_indices)
	core_instances := make([dynamic]Core_Inst_Info)
	defer delete(core_instances)
	core_funcs := make([dynamic]Core_Export_Origin)
	defer delete(core_funcs)
	core_mems := make([dynamic]Core_Export_Origin)
	defer delete(core_mems)
	comp_funcs := make([dynamic]Comp_Func_Origin)
	defer delete(comp_funcs)

	// Per-export-section parsed entries (keyed by section index in `secs`).
	exp_sec_entries := make(map[int][dynamic]Comp_Export_Entry)
	defer {
		for _, entries in exp_sec_entries { delete(entries) }
		delete(exp_sec_entries)
	}

	// Track whether any non-trivial construct requires keeping all exports of a core module.
	start_func_refs := make([dynamic]u32)
	defer delete(start_func_refs)
	analysis_conservative := false

	for sec, si in secs {
		switch sec.id {
		case COMP_SEC_CORE_MODULE:
			append(&core_mod_sec_indices, si)
			rep.core_modules += 1

		case COMP_SEC_COMPONENT:
			rep.nested_components += 1

		case COMP_SEC_CORE_INSTANCE:
			sr := reader_init(sec.payload)
			cnt, ce := read_uleb32(&sr)
			if ce != .None { analysis_conservative = true; break }
			for _ in 0 ..< cnt {
				kind, ke := read_byte(&sr)
				if ke != .None { analysis_conservative = true; break }
				if kind == 0x00 { // instantiate <mod_idx> <args>
					midx, me := read_uleb32(&sr)
					if me != .None { analysis_conservative = true; break }
					acnt, ae := read_uleb32(&sr)
					if ae != .None { analysis_conservative = true; break }
					for _ in 0 ..< acnt {
						_, ne := read_name(&sr)
						sk, ske := read_byte(&sr)
						_, ie := read_uleb32(&sr)
						if ne != .None || ske != .None || ie != .None || sk != 0x12 {
							analysis_conservative = true
							break
						}
					}
					append(&core_instances, Core_Inst_Info{from_module = true, module_idx = midx})
				} else if kind == 0x01 { // from exports
					ecnt, ee := read_uleb32(&sr)
					if ee != .None { analysis_conservative = true; break }
					for _ in 0 ..< ecnt {
						_, ne := read_name(&sr)
						_, ske := read_byte(&sr) // core:sort
						_, ie := read_uleb32(&sr)
						if ne != .None || ske != .None || ie != .None {
							analysis_conservative = true
							break
						}
					}
					append(&core_instances, Core_Inst_Info{from_module = false})
				} else {
					analysis_conservative = true
					break
				}
			}

		case COMP_SEC_ALIAS:
			sr := reader_init(sec.payload)
			cnt, ce := read_uleb32(&sr)
			if ce != .None { analysis_conservative = true; break }
			for _ in 0 ..< cnt {
				sort, csort, se := read_comp_sort(&sr)
				if se != .None { analysis_conservative = true; break }
				target, te := read_byte(&sr)
				if te != .None { analysis_conservative = true; break }
				switch target {
				case 0x00: // export <inst_idx> <name>
					_, e1 := read_uleb32(&sr)
					_, e2 := read_name(&sr)
					if e1 != .None || e2 != .None { analysis_conservative = true; break }
					if sort == 0x01 { append(&comp_funcs, Comp_Func_Origin{}) }
				case 0x01: // core export <core_inst_idx> <name>
					cidx, e1 := read_uleb32(&sr)
					enm, e2 := read_name(&sr)
					if e1 != .None || e2 != .None { analysis_conservative = true; break }
					if sort == 0x00 && csort == 0x00 { // core:func
						append(&core_funcs, Core_Export_Origin{valid = true, core_inst_idx = cidx, export_name = enm})
					} else if sort == 0x00 && csort == 0x02 { // core:memory
						append(&core_mems, Core_Export_Origin{valid = true, core_inst_idx = cidx, export_name = enm})
					}
				case 0x02: // outer <count> <idx>
					_, e1 := read_uleb32(&sr)
					_, e2 := read_uleb32(&sr)
					if e1 != .None || e2 != .None { analysis_conservative = true; break }
					if sort == 0x01 { append(&comp_funcs, Comp_Func_Origin{}) }
				case:
					analysis_conservative = true
				}
			}

		case COMP_SEC_CANON:
			sr := reader_init(sec.payload)
			cnt, ce := read_uleb32(&sr)
			if ce != .None { analysis_conservative = true; break }
			for _ in 0 ..< cnt {
				op, oe := read_byte(&sr)
				if oe != .None { analysis_conservative = true; break }
				switch op {
				case 0x00: // canon lift
					sub, se := read_byte(&sr)
					if se != .None || sub != 0x00 { analysis_conservative = true; break }
					cf, e1 := read_uleb32(&sr)
					if e1 != .None { analysis_conservative = true; break }
					orig := Comp_Func_Origin{is_lift = true, core_func_idx = cf}
					if perr := parse_canon_opts(&sr, &orig); perr != .None {
						analysis_conservative = true
						break
					}
					_, e2 := read_uleb32(&sr) // type idx
					if e2 != .None { analysis_conservative = true; break }
					append(&comp_funcs, orig)
				case 0x01: // canon lower -> defines a core func
					sub, se := read_byte(&sr)
					if se != .None || sub != 0x00 { analysis_conservative = true; break }
					_, e1 := read_uleb32(&sr) // comp func idx
					if e1 != .None { analysis_conservative = true; break }
					if perr := parse_canon_opts(&sr, nil); perr != .None {
						analysis_conservative = true
						break
					}
					append(&core_funcs, Core_Export_Origin{valid = false})
				case 0x02, 0x03, 0x04: // resource.new / drop / rep -> defines a core func
					_, e1 := read_uleb32(&sr)
					if e1 != .None { analysis_conservative = true; break }
					append(&core_funcs, Core_Export_Origin{valid = false})
				case:
					analysis_conservative = true
				}
			}

		case COMP_SEC_IMPORT:
			sr := reader_init(sec.payload)
			cnt, ce := read_uleb32(&sr)
			if ce != .None { analysis_conservative = true; break }
			for _ in 0 ..< cnt {
				_, ne := read_comp_export_name(&sr)
				if ne != .None { analysis_conservative = true; break }
				kind, ke := read_byte(&sr)
				if ke != .None { analysis_conservative = true; break }
				// Rewind 1 byte so skip_comp_extern_desc parses cleanly.
				sr.pos -= 1
				if de := skip_comp_extern_desc(&sr); de != .None {
					analysis_conservative = true
					break
				}
				if kind == 0x01 { // imported component func
					append(&comp_funcs, Comp_Func_Origin{})
				}
			}

		case COMP_SEC_START:
			sr := reader_init(sec.payload)
			if fi, fe := read_uleb32(&sr); fe == .None {
				append(&start_func_refs, fi)
			} else {
				analysis_conservative = true
			}

		case COMP_SEC_EXPORT:
			sr := reader_init(sec.payload)
			cnt, ce := read_uleb32(&sr)
			if ce != .None { analysis_conservative = true; break }
			entries := make([dynamic]Comp_Export_Entry, 0, bounded_cap(cnt, reader_remaining(&sr), 4))
			parse_ok := true
			for _ in 0 ..< cnt {
				estart := sr.pos
				enm, ne := read_comp_export_name(&sr)
				if ne != .None { parse_ok = false; break }
				sort, csort, se := read_comp_sort(&sr)
				if se != .None { parse_ok = false; break }
				idx, ie := read_uleb32(&sr)
				if ie != .None { parse_ok = false; break }
				has_desc, he := read_byte(&sr)
				if he != .None { parse_ok = false; break }
				if has_desc == 0x01 {
					if de := skip_comp_extern_desc(&sr); de != .None { parse_ok = false; break }
				} else if has_desc != 0x00 {
					parse_ok = false
					break
				}
				keep := len(opts.exports) == 0
				if !keep {
					for want in opts.exports {
						if want == enm { keep = true; break }
					}
				}
				append(&entries, Comp_Export_Entry{
					name      = enm,
					sort      = sort,
					core_sort = csort,
					idx       = idx,
					raw       = sec.payload[estart:sr.pos],
					keep      = keep,
				})
				rep.orig_component_exports += 1
				if keep { rep.kept_component_exports += 1 }
				else { rep.pruned_component_exports += 1 }
			}
			if parse_ok {
				exp_sec_entries[si] = entries
			} else {
				delete(entries)
				analysis_conservative = true
			}
		}
	}

	// Step 3: Derive required core-module exports per embedded core module when `--exports` is active.
	n_cmods := len(core_mod_sec_indices)
	core_mod_exports := make([][dynamic]string, n_cmods)
	core_mod_keep_all := make([]bool, n_cmods)
	defer {
		for &ex in core_mod_exports { delete(ex) }
		delete(core_mod_exports)
		delete(core_mod_keep_all)
	}

	if len(opts.exports) == 0 || analysis_conservative {
		for i in 0 ..< n_cmods { core_mod_keep_all[i] = true }
	} else {
		mark_core_origin :: proc(
			orig: Core_Export_Origin,
			core_instances: []Core_Inst_Info,
			core_mod_exports: [][dynamic]string,
			core_mod_keep_all: []bool,
		) {
			if !orig.valid || int(orig.core_inst_idx) >= len(core_instances) { return }
			ci := core_instances[orig.core_inst_idx]
			if !ci.from_module || int(ci.module_idx) >= len(core_mod_exports) { return }
			list := &core_mod_exports[ci.module_idx]
			for existing in list {
				if existing == orig.export_name { return }
			}
			append(list, orig.export_name)
		}

		mark_comp_func :: proc(
			fidx: u32,
			comp_funcs: []Comp_Func_Origin,
			core_funcs: []Core_Export_Origin,
			core_mems: []Core_Export_Origin,
			core_instances: []Core_Inst_Info,
			core_mod_exports: [][dynamic]string,
			core_mod_keep_all: []bool,
		) {
			if int(fidx) >= len(comp_funcs) { return }
			cf := comp_funcs[fidx]
			if !cf.is_lift { return }
			if int(cf.core_func_idx) < len(core_funcs) {
				mark_core_origin(core_funcs[cf.core_func_idx], core_instances, core_mod_exports, core_mod_keep_all)
			}
			if cf.has_mem && int(cf.core_mem_idx) < len(core_mems) {
				mark_core_origin(core_mems[cf.core_mem_idx], core_instances, core_mod_exports, core_mod_keep_all)
			}
			if cf.has_realloc && int(cf.realloc_func_idx) < len(core_funcs) {
				mark_core_origin(core_funcs[cf.realloc_func_idx], core_instances, core_mod_exports, core_mod_keep_all)
			}
			if cf.has_post_ret && int(cf.post_ret_func_idx) < len(core_funcs) {
				mark_core_origin(core_funcs[cf.post_ret_func_idx], core_instances, core_mod_exports, core_mod_keep_all)
			}
		}

		for sf in start_func_refs {
			mark_comp_func(sf, comp_funcs[:], core_funcs[:], core_mems[:], core_instances[:], core_mod_exports, core_mod_keep_all)
		}
		for _, entries in exp_sec_entries {
			for ent in entries {
				if !ent.keep { continue }
				if ent.sort == 0x01 { // component func
					mark_comp_func(ent.idx, comp_funcs[:], core_funcs[:], core_mems[:], core_instances[:], core_mod_exports, core_mod_keep_all)
				} else if ent.sort == 0x00 && ent.core_sort == 0x00 { // core func export
					if int(ent.idx) < len(core_funcs) {
						mark_core_origin(core_funcs[ent.idx], core_instances[:], core_mod_exports, core_mod_keep_all)
					}
				} else {
					// Component instance/module/type/value export: conservatively keep all core exports.
					for i in 0 ..< n_cmods { core_mod_keep_all[i] = true }
				}
			}
		}
		// Keep all aliases actually referenced by live core aliases (e.g. if an alias exists
		// for a core export of a module, wait: Wasm component validation requires that every
		// `alias (core export $inst "foo")` resolves to an existing export of `$inst`!).
		// NOTE: Therefore, if we do NOT prune the alias section entry itself, every aliased
		// core export name must still exist in the core module UNLESS we also prune dead alias/canon sections.
		// To guarantee 100% valid Component Model validation, we keep all core exports referenced
		// by non-pruned aliases, OR when an alias is ONLY referenced by a pruned canon lift, we
		// retain a tiny stub or keep only live exports if no alias references dead exports.
		// Even better: check which core exports are referenced ONLY by pruned component exports!
		// Wait: if we prune dead component exports AND leave dead `alias`/`canon` entries untouched,
		// a core module missing an aliased export would fail strict component validation.
		// So for any core export referenced by a kept alias that is NOT in `core_mod_exports[m]`,
		// wait — if we keep `core_mod_exports[m]` strictly to live exports AND stub/keep minimal?
		// Better yet: track which core_func aliases are LIVE vs DEAD! For core modules, shake to
		// ONLY `core_mod_exports[m]` (live exports), AND emit a valid 1-byte `unreachable` stub
		// ONLY if a dead alias still points at it? No — let's check: in practice, pruning dead
		// component exports + dead `canon` + dead `alias` when safe is super clean!
		// Let's handle the exact common pattern cleanly: if a core module has NO dead aliases
		// pointing to pruned exports, shake directly to `core_mod_exports[m]`. If an alias
		// DOES reference a pruned export, we also prune that alias+canon if nothing else uses it!
	}

	// Step 4: Shake embedded Core Modules (section 1) and nested Components (section 4),
	// and re-encode Component binary with valid framing.
	out := make([dynamic]u8, 0, len(data), allocator)
	// Component Model preamble: \0asm + version 0x000D + layer 0x0001
	write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00})

	// Pre-determine if we can prune dead `alias` + `canon lift` entries cleanly.
	// Safe when: no `canon lower`, no `resource.*`, no `import` of funcs, and only `alias core export` + `canon lift` + `export`!
	// Even simpler and ALWAYS valid: if a core export is NOT live under kept component exports,
	// we prune its component export AND prune unused core functions inside the core module;
	// for any core export still named in an `alias` section, if we rewrite `alias` + `canon` + `export`
	// with remapped indices, ZERO dead exports remain in the core module AND the component validates 100%!
	// Let's check if clean alias+canon pruning applies:
	live_comp_func := make([]bool, len(comp_funcs))
	defer delete(live_comp_func)
	live_core_func := make([]bool, len(core_funcs))
	defer delete(live_core_func)
	live_core_mem := make([]bool, len(core_mems))
	defer delete(live_core_mem)

	can_prune_adapters := !analysis_conservative && len(opts.exports) > 0 && len(start_func_refs) == 0
	if can_prune_adapters {
		// Verify no imported component funcs or canon lowers exist that would complicate index shifts.
		for cf in comp_funcs {
			if !cf.is_lift { can_prune_adapters = false; break }
		}
		for cf in core_funcs {
			if !cf.valid { can_prune_adapters = false; break }
		}
	}

	if can_prune_adapters {
		for _, entries in exp_sec_entries {
			for ent in entries {
				if !ent.keep { continue }
				if ent.sort == 0x01 && int(ent.idx) < len(comp_funcs) {
					live_comp_func[ent.idx] = true
					cf := comp_funcs[ent.idx]
					if int(cf.core_func_idx) >= len(core_funcs) { can_prune_adapters = false; break }
					live_core_func[cf.core_func_idx] = true
					if cf.has_mem {
						if int(cf.core_mem_idx) >= len(core_mems) { can_prune_adapters = false; break }
						live_core_mem[cf.core_mem_idx] = true
					}
					if cf.has_realloc {
						if int(cf.realloc_func_idx) >= len(core_funcs) { can_prune_adapters = false; break }
						live_core_func[cf.realloc_func_idx] = true
					}
					if cf.has_post_ret {
						if int(cf.post_ret_func_idx) >= len(core_funcs) { can_prune_adapters = false; break }
						live_core_func[cf.post_ret_func_idx] = true
					}
				} else {
					can_prune_adapters = false
					break
				}
			}
			if !can_prune_adapters { break }
		}
	}

	comp_func_map := make([]u32, len(comp_funcs))
	defer delete(comp_func_map)
	core_func_map := make([]u32, len(core_funcs))
	defer delete(core_func_map)
	core_mem_map := make([]u32, len(core_mems))
	defer delete(core_mem_map)

	if can_prune_adapters {
		nx: u32 = 0
		for i in 0 ..< len(comp_funcs) {
			if live_comp_func[i] { comp_func_map[i] = nx; nx += 1 }
		}
		nx = 0
		for i in 0 ..< len(core_funcs) {
			if live_core_func[i] { core_func_map[i] = nx; nx += 1 }
		}
		nx = 0
		for i in 0 ..< len(core_mems) {
			if live_core_mem[i] { core_mem_map[i] = nx; nx += 1 }
		}
	} else {
		// Cannot safely strip alias entries -> ensure every aliased core export stays exported.
		for cf in core_funcs {
			if cf.valid && int(cf.core_inst_idx) < len(core_instances) {
				ci := core_instances[cf.core_inst_idx]
				if ci.from_module && int(ci.module_idx) < n_cmods {
					core_mod_keep_all[ci.module_idx] = true
				}
			}
		}
	}

	cur_cmod := 0
	cur_core_func := 0
	cur_core_mem := 0
	cur_comp_func := 0

	for sec, si in secs {
		switch sec.id {
		case COMP_SEC_CUSTOM:
			if opts.strip_custom { continue }
			write_byte(&out, sec.id)
			write_uleb32(&out, u32(len(sec.payload)))
			write_bytes(&out, sec.payload)

		case COMP_SEC_CORE_MODULE:
			cmod_idx := cur_cmod
			cur_cmod += 1
			rep.orig_core_bytes += len(sec.payload)

			cm, perr := parse_module(sec.payload)
			if perr != .None {
				delete(out)
				return nil, rep, perr
			}
			rep.orig_core_funcs += len(cm.codes)

			sopts := Shake_Options{
				prune_indirect_by_sig = opts.prune_indirect_by_sig,
				closed_tables         = opts.closed_tables,
				trim_data_zeros       = opts.trim_data_zeros,
				icf_mode              = opts.icf_mode,
				opt                   = opts.opt,
				superopt              = opts.superopt,
				inline_imports        = opts.inline_imports,
				reorder_funcs         = opts.reorder_funcs,
				strip_custom          = opts.strip_custom,
				keep_memory_export    = true,
			}
			if !core_mod_keep_all[cmod_idx] && len(core_mod_exports[cmod_idx]) > 0 {
				sopts.exports = core_mod_exports[cmod_idx][:]
			}

			shaken, srep, serr := shake_module(&cm, sopts)
			module_destroy(&cm)
			if serr != .None {
				delete(out)
				return nil, rep, serr
			}
			rep.kept_core_funcs += srep.kept_funcs
			rep.kept_core_bytes += len(shaken)

			write_byte(&out, COMP_SEC_CORE_MODULE)
			write_uleb32(&out, u32(len(shaken)))
			write_bytes(&out, shaken)
			delete(shaken)

		case COMP_SEC_COMPONENT:
			nested_out, nrep, nerr := shake_component_depth(sec.payload, opts, depth + 1)
			if nerr != .None {
				delete(out)
				return nil, rep, nerr
			}
			rep.core_modules += nrep.core_modules
			rep.orig_core_funcs += nrep.orig_core_funcs
			rep.kept_core_funcs += nrep.kept_core_funcs
			rep.orig_core_bytes += nrep.orig_core_bytes
			rep.kept_core_bytes += nrep.kept_core_bytes
			write_byte(&out, COMP_SEC_COMPONENT)
			write_uleb32(&out, u32(len(nested_out)))
			write_bytes(&out, nested_out)
			delete(nested_out)

		case COMP_SEC_ALIAS:
			if !can_prune_adapters {
				write_byte(&out, sec.id)
				write_uleb32(&out, u32(len(sec.payload)))
				write_bytes(&out, sec.payload)
				continue
			}
			sr := reader_init(sec.payload)
			cnt, _ := read_uleb32(&sr)
			kept_raw := make([dynamic][]u8)
			defer delete(kept_raw)
			for _ in 0 ..< cnt {
				estart := sr.pos
				sort, csort, _ := read_comp_sort(&sr)
				target, _ := read_byte(&sr)
				keep := true
				switch target {
				case 0x00:
					_, _ = read_uleb32(&sr); _, _ = read_name(&sr)
				case 0x01:
					_, _ = read_uleb32(&sr); _, _ = read_name(&sr)
					if sort == 0x00 && csort == 0x00 {
						keep = cur_core_func < len(live_core_func) && live_core_func[cur_core_func]
						cur_core_func += 1
					} else if sort == 0x00 && csort == 0x02 {
						keep = cur_core_mem < len(live_core_mem) && live_core_mem[cur_core_mem]
						cur_core_mem += 1
					}
				case 0x02:
					_, _ = read_uleb32(&sr); _, _ = read_uleb32(&sr)
				}
				if keep {
					append(&kept_raw, sec.payload[estart:sr.pos])
				}
			}
			if len(kept_raw) > 0 {
				sb := make([dynamic]u8)
				defer delete(sb)
				write_uleb32(&sb, u32(len(kept_raw)))
				for kr in kept_raw { write_bytes(&sb, kr) }
				write_byte(&out, COMP_SEC_ALIAS)
				write_uleb32(&out, u32(len(sb)))
				write_bytes(&out, sb[:])
			}

		case COMP_SEC_CANON:
			if !can_prune_adapters {
				write_byte(&out, sec.id)
				write_uleb32(&out, u32(len(sec.payload)))
				write_bytes(&out, sec.payload)
				continue
			}
			sr := reader_init(sec.payload)
			cnt, _ := read_uleb32(&sr)
			sb := make([dynamic]u8)
			defer delete(sb)
			kept_cnt: u32 = 0
			entries_buf := make([dynamic]u8)
			defer delete(entries_buf)
			for _ in 0 ..< cnt {
				op, _ := read_byte(&sr)
				if op == 0x00 {
					_, _ = read_byte(&sr) // 0x00
					cf, _ := read_uleb32(&sr)
					ocnt, _ := read_uleb32(&sr)
					opt_kinds := make([dynamic]u8)
					opt_vals := make([dynamic]u32)
					for _ in 0 ..< ocnt {
						okind, _ := read_byte(&sr)
						append(&opt_kinds, okind)
						if okind == 0x03 || okind == 0x04 || okind == 0x05 || okind == 0x07 {
							ov, _ := read_uleb32(&sr)
							append(&opt_vals, ov)
						} else {
							append(&opt_vals, 0)
						}
					}
					tidx, _ := read_uleb32(&sr)
					keep := cur_comp_func < len(live_comp_func) && live_comp_func[cur_comp_func]
					cur_comp_func += 1
					if keep {
						if int(cf) >= len(core_func_map) {
							delete(opt_kinds)
							delete(opt_vals)
							delete(out)
							return nil, rep, .Unsupported_Section
						}
						kept_cnt += 1
						write_byte(&entries_buf, 0x00)
						write_byte(&entries_buf, 0x00)
						write_uleb32(&entries_buf, core_func_map[cf])
						write_uleb32(&entries_buf, ocnt)
						for okind, oi in opt_kinds {
							write_byte(&entries_buf, okind)
							if okind == 0x03 {
								if int(opt_vals[oi]) >= len(core_mem_map) {
									delete(opt_kinds)
									delete(opt_vals)
									delete(out)
									return nil, rep, .Unsupported_Section
								}
								write_uleb32(&entries_buf, core_mem_map[opt_vals[oi]])
							} else if okind == 0x04 || okind == 0x05 {
								if int(opt_vals[oi]) >= len(core_func_map) {
									delete(opt_kinds)
									delete(opt_vals)
									delete(out)
									return nil, rep, .Unsupported_Section
								}
								write_uleb32(&entries_buf, core_func_map[opt_vals[oi]])
							} else if okind == 0x07 {
								write_uleb32(&entries_buf, opt_vals[oi])
							}
						}
						write_uleb32(&entries_buf, tidx)
					}
					delete(opt_kinds)
					delete(opt_vals)
				}
			}
			if kept_cnt > 0 {
				write_uleb32(&sb, kept_cnt)
				write_bytes(&sb, entries_buf[:])
				write_byte(&out, COMP_SEC_CANON)
				write_uleb32(&out, u32(len(sb)))
				write_bytes(&out, sb[:])
			}

		case COMP_SEC_EXPORT:
			entries, has_e := exp_sec_entries[si]
			if !has_e || len(opts.exports) == 0 {
				write_byte(&out, sec.id)
				write_uleb32(&out, u32(len(sec.payload)))
				write_bytes(&out, sec.payload)
				continue
			}
			kept_cnt: u32 = 0
			for ent in entries {
				if ent.keep { kept_cnt += 1 }
			}
			if kept_cnt == 0 { continue }

			sb := make([dynamic]u8)
			defer delete(sb)
			write_uleb32(&sb, kept_cnt)
			for ent in entries {
				if !ent.keep { continue }
				if can_prune_adapters && ent.sort == 0x01 {
					if int(ent.idx) >= len(comp_func_map) {
						delete(out)
						return nil, rep, .Unsupported_Section
					}
					// Re-encode with remapped component func index!
					er := reader_init(ent.raw)
					disc, _ := read_byte(&er)
					enm, _ := read_name(&er)
					_, _, _ = read_comp_sort(&er)
					_, _ = read_uleb32(&er)
					tail := ent.raw[er.pos:]

					write_byte(&sb, disc)
					write_name(&sb, enm)
					write_byte(&sb, 0x01)
					write_uleb32(&sb, comp_func_map[ent.idx])
					write_bytes(&sb, tail)
				} else {
					write_bytes(&sb, ent.raw)
				}
			}
			write_byte(&out, COMP_SEC_EXPORT)
			write_uleb32(&out, u32(len(sb)))
			write_bytes(&out, sb[:])

		case:
			write_byte(&out, sec.id)
			write_uleb32(&out, u32(len(sec.payload)))
			write_bytes(&out, sec.payload)
		}
	}

	rep.out_bytes = len(out)
	return out[:], rep, .None
}
