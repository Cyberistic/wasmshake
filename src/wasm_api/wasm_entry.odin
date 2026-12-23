package wasmshake_wasm_api

import "base:runtime"
import "core:strings"
import wasm "../wasm"

// Self-hosted WebAssembly entrypoint for `wasmshake.wasm` (`packages/wasmshake-plugin`).
// Zero external dependencies, zero `core:fmt` bloat — exposes a tiny linear-memory ABI:
//   1. ptr = ws_alloc_in(in_len); copy input .wasm bytes there
//   2. eptr = ws_alloc_exports(exp_len); copy comma-separated export names (UTF-8) there
//   3. rc = ws_shake(in_len, exp_len, flags) -> 0 on success, <0 on error
//   4. read shaken .wasm from [ws_out_ptr(), ws_out_len())
//   5. read JSON report from [ws_report_ptr(), ws_report_len())
// ws_verify_shake: original in ws_alloc_in, shaken in ws_alloc_snapshot; 0 = fail-stop proven,
// 1 = rejected (reason in the report buffer), <0 = parse error.

FLAG_PRUNE_INDIRECT_BY_SIG :: u32(1 << 0)
FLAG_CLOSED_TABLES         :: u32(1 << 1)
FLAG_TRIM_DATA_ZEROS       :: u32(1 << 2)
FLAG_GC_DATA_RELOCS        :: u32(1 << 3)
FLAG_DEVIRT                :: u32(1 << 4)
FLAG_DEVIRT_UNCHECKED      :: u32(1 << 5)
FLAG_TRAP_STUB             :: u32(1 << 6)
FLAG_STRIP_CUSTOM          :: u32(1 << 7)
FLAG_KEEP_IMPORTS          :: u32(1 << 8)
FLAG_ICF_SAFE              :: u32(1 << 9)
FLAG_ICF_ALL               :: u32(1 << 10)
FLAG_STRICT_EXPORTS        :: u32(1 << 11)
FLAG_GC_DATA_PROFILE       :: u32(1 << 12)
FLAG_PRUNE_COLD_BLOCKS     :: u32(1 << 13)
FLAG_OPT                   :: u32(1 << 14)
FLAG_REORDER_FUNCS         :: u32(1 << 15)
FLAG_SUPEROPT              :: u32(1 << 16)
FLAG_INLINE_IMPORTS        :: u32(1 << 17)
FLAG_CF_TRAMPOLINES        :: u32(1 << 18)

PREINIT_FLAG_DROP_START    :: u32(1 << 0)

INST_FLAG_TRACE_DATA       :: u32(1 << 0)
INST_FLAG_TRACE_BLOCKS     :: u32(1 << 1)
INST_FLAG_TRACE_MEM_HWM    :: u32(1 << 2)

DEFRAG_FLAG_RELOCS         :: u32(1 << 0)
DEFRAG_FLAG_SHRINK_AUTO    :: u32(1 << 1)
DEFRAG_FLAG_PRUNE_SIG      :: u32(1 << 2)
DEFRAG_FLAG_CLOSED_TABLES  :: u32(1 << 3)
DEFRAG_FLAG_TRIM_ZEROS     :: u32(1 << 4)
DEFRAG_FLAG_OPT            :: u32(1 << 5)
DEFRAG_FLAG_STRIP_CUSTOM   :: u32(1 << 6)

g_in_buf:   []u8
g_exp_buf:  []u8
g_prof_buf: []u8
g_snap_buf: []u8
g_out_buf:  []u8
g_sec_buf:  []u8
g_rep_buf:  [dynamic]u8

@(export)
ws_alloc_in :: proc "c" (size: i32) -> ^u8 {
	context = runtime.default_context()
	if size <= 0 { return nil }
	if len(g_in_buf) < int(size) {
		if len(g_in_buf) > 0 { delete(g_in_buf) }
		g_in_buf = make([]u8, int(size))
	}
	return &g_in_buf[0]
}

@(export)
ws_alloc_exports :: proc "c" (size: i32) -> ^u8 {
	context = runtime.default_context()
	if size <= 0 { return nil }
	if len(g_exp_buf) < int(size) {
		if len(g_exp_buf) > 0 { delete(g_exp_buf) }
		g_exp_buf = make([]u8, int(size))
	}
	return &g_exp_buf[0]
}

@(export)
ws_alloc_profile :: proc "c" (size: i32) -> ^u8 {
	context = runtime.default_context()
	if size <= 0 { return nil }
	if len(g_prof_buf) < int(size) {
		if len(g_prof_buf) > 0 { delete(g_prof_buf) }
		g_prof_buf = make([]u8, int(size))
	}
	return &g_prof_buf[0]
}

@(export)
ws_alloc_snapshot :: proc "c" (size: i32) -> ^u8 {
	context = runtime.default_context()
	if size <= 0 { return nil }
	if len(g_snap_buf) < int(size) {
		if len(g_snap_buf) > 0 { delete(g_snap_buf) }
		g_snap_buf = make([]u8, int(size))
	}
	return &g_snap_buf[0]
}

@(export)
ws_out_ptr :: proc "c" () -> ^u8 {
	if len(g_out_buf) == 0 { return nil }
	return &g_out_buf[0]
}

@(export)
ws_out_len :: proc "c" () -> i32 {
	return i32(len(g_out_buf))
}

@(export)
ws_sec_ptr :: proc "c" () -> ^u8 {
	if len(g_sec_buf) == 0 { return nil }
	return &g_sec_buf[0]
}

@(export)
ws_sec_len :: proc "c" () -> i32 {
	return i32(len(g_sec_buf))
}

@(export)
ws_report_ptr :: proc "c" () -> ^u8 {
	if len(g_rep_buf) == 0 { return nil }
	return &g_rep_buf[0]
}

@(export)
ws_report_len :: proc "c" () -> i32 {
	return i32(len(g_rep_buf))
}

@(export)
ws_reset :: proc "c" () {
	context = runtime.default_context()
	if len(g_in_buf) > 0   { delete(g_in_buf);   g_in_buf   = nil }
	if len(g_exp_buf) > 0  { delete(g_exp_buf);  g_exp_buf  = nil }
	if len(g_prof_buf) > 0 { delete(g_prof_buf); g_prof_buf = nil }
	if len(g_snap_buf) > 0 { delete(g_snap_buf); g_snap_buf = nil }
	if len(g_out_buf) > 0  { delete(g_out_buf);  g_out_buf  = nil }
	if len(g_sec_buf) > 0  { delete(g_sec_buf);  g_sec_buf  = nil }
	delete(g_rep_buf)
	g_rep_buf = nil
	free_all(context.temp_allocator)
}

@(private="file")
append_str :: proc(b: ^[dynamic]u8, s: string) {
	append(b, ..transmute([]u8)s)
}

@(private="file")
append_int :: proc(b: ^[dynamic]u8, v: int) {
	if v == 0 {
		append(b, '0')
		return
	}
	n := v
	if n < 0 {
		append(b, '-')
		n = -n
	}
	tmp: [24]u8
	i := 0
	for n > 0 {
		tmp[i] = u8('0' + (n % 10))
		n /= 10
		i += 1
	}
	for j := i - 1; j >= 0; j -= 1 {
		append(b, tmp[j])
	}
}

@(private="file")
append_bool :: proc(b: ^[dynamic]u8, v: bool) {
	append_str(b, "true" if v else "false")
}

@(private="file")
append_json_str :: proc(b: ^[dynamic]u8, s: string) {
	append(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':  append_str(b, `\"`)
		case '\\': append_str(b, `\\`)
		case '\n': append_str(b, `\n`)
		case '\r': append_str(b, `\r`)
		case '\t': append_str(b, `\t`)
		case:
			if ch < 0x20 {
				hex := "0123456789abcdef"
				append_str(b, `\u00`)
				append(b, hex[ch >> 4])
				append(b, hex[ch & 0x0f])
			} else {
				append(b, ch)
			}
		}
	}
	append(b, '"')
}

@(private="file")
append_kv_int :: proc(b: ^[dynamic]u8, key: string, val: int, first := false) {
	if !first { append(b, ',') }
	append_json_str(b, key)
	append(b, ':')
	append_int(b, val)
}

@(private="file")
append_kv_bool :: proc(b: ^[dynamic]u8, key: string, val: bool) {
	append(b, ',')
	append_json_str(b, key)
	append(b, ':')
	append_bool(b, val)
}

@(export)
ws_shake :: proc "c" (in_len: i32, exports_len: i32, flags: u32) -> i32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	if len(g_out_buf) > 0 {
		delete(g_out_buf)
		g_out_buf = nil
	}
	clear(&g_rep_buf)

	if in_len <= 0 || int(in_len) > len(g_in_buf) {
		return -1
	}
	in_bytes := g_in_buf[:int(in_len)]

	m, perr := wasm.parse_module(in_bytes)
	if perr != .None {
		return -i32(perr) - 10
	}
	defer wasm.module_destroy(&m)

	exports_list := make([dynamic]string)
	defer delete(exports_list)
	if exports_len > 0 && int(exports_len) <= len(g_exp_buf) {
		raw := string(g_exp_buf[:int(exports_len)])
		for part in strings.split_iterator(&raw, ",") {
			t := strings.trim_space(part)
			if len(t) > 0 { append(&exports_list, t) }
		}
	}

	icf_mode := wasm.Icf_Mode.None
	if (flags & FLAG_ICF_ALL) != 0 {
		icf_mode = .All
	} else if (flags & FLAG_ICF_SAFE) != 0 {
		icf_mode = .Safe
	}

	opts := wasm.Shake_Options{
		exports               = exports_list[:],
		prune_indirect_by_sig = (flags & FLAG_PRUNE_INDIRECT_BY_SIG) != 0,
		closed_tables         = (flags & FLAG_CLOSED_TABLES) != 0,
		trim_data_zeros       = (flags & FLAG_TRIM_DATA_ZEROS) != 0,
		gc_data_relocs        = (flags & FLAG_GC_DATA_RELOCS) != 0,
		icf_mode              = icf_mode,
		devirt                = (flags & FLAG_DEVIRT) != 0,
		devirt_unchecked      = (flags & FLAG_DEVIRT_UNCHECKED) != 0,
		use_trap_stub         = (flags & FLAG_TRAP_STUB) != 0,
		strip_custom          = (flags & FLAG_STRIP_CUSTOM) != 0,
		keep_imports          = (flags & FLAG_KEEP_IMPORTS) != 0,
		keep_memory_export    = true,
		strict_exports        = (flags & FLAG_STRICT_EXPORTS) != 0,
		opt                   = (flags & FLAG_OPT) != 0,
		superopt              = (flags & FLAG_SUPEROPT) != 0,
		inline_imports        = (flags & FLAG_INLINE_IMPORTS) != 0,
		reorder_funcs         = (flags & FLAG_REORDER_FUNCS) != 0,
	}

	out_bytes, rep, serr := wasm.shake_module(&m, opts)
	if serr != .None {
		return -i32(serr) - 100
	}
	trep: wasm.Cf_Trampoline_Report
	defer wasm.cf_trampoline_report_destroy(&trep)
	if (flags & FLAG_CF_TRAMPOLINES) != 0 {
		tm, tmerr := wasm.parse_module(out_bytes)
		if tmerr != .None { delete(out_bytes); return -i32(tmerr) - 120 }
		tbytes, tr, terr := wasm.inject_cf_trampolines(&tm, wasm.Cf_Trampoline_Options{force_create_table = true})
		wasm.module_destroy(&tm)
		if terr != .None {
			wasm.cf_trampoline_report_destroy(&tr)
			delete(out_bytes)
			return -i32(terr) - 130
		}
		trep = tr
		if trep.applied {
			delete(out_bytes)
			out_bytes = tbytes
			rep.out_bytes = len(out_bytes)
		} else {
			delete(tbytes)
		}
	}
	g_out_buf = out_bytes

	// Build exact JSON report (matching CLI --report-json schema).
	m_out, oerr := wasm.parse_module(out_bytes)
	defer if oerr == .None { wasm.module_destroy(&m_out) }

	append(&g_rep_buf, '{')
	append_kv_int(&g_rep_buf, "origBytes", rep.orig_bytes, true)
	append_kv_int(&g_rep_buf, "outBytes", rep.out_bytes)
	append_kv_int(&g_rep_buf, "origFuncs", rep.orig_funcs)
	append_kv_int(&g_rep_buf, "keptFuncs", rep.kept_funcs)
	append_kv_int(&g_rep_buf, "origFuncImports", rep.orig_func_imports)
	append_kv_int(&g_rep_buf, "keptFuncImports", rep.kept_func_imports)
	append_kv_int(&g_rep_buf, "origTags", rep.orig_tags)
	append_kv_int(&g_rep_buf, "keptTags", rep.kept_tags)
	append_kv_int(&g_rep_buf, "origTypes", rep.orig_types)
	append_kv_int(&g_rep_buf, "keptTypes", rep.kept_types)
	append_kv_int(&g_rep_buf, "origGlobals", rep.orig_globals)
	append_kv_int(&g_rep_buf, "keptGlobals", rep.kept_globals)
	append_kv_int(&g_rep_buf, "origExports", rep.orig_exports)
	append_kv_int(&g_rep_buf, "keptExports", rep.kept_exports)
	append_kv_int(&g_rep_buf, "origTableSlots", rep.orig_table_slots)
	append_kv_int(&g_rep_buf, "liveTableSlots", rep.live_table_slots)
	append_kv_int(&g_rep_buf, "prunedTableSlots", rep.pruned_table_slots)
	append_kv_int(&g_rep_buf, "origDataBytes", rep.orig_data_bytes)
	append_kv_int(&g_rep_buf, "keptDataBytes", rep.kept_data_bytes)
	append_kv_int(&g_rep_buf, "dataZeroBytesTrimmed", rep.data_zero_bytes_trimmed)
	append_kv_bool(&g_rep_buf, "relocTableApplied", rep.reloc_table_applied)
	append_kv_int(&g_rep_buf, "relocDeadDataSyms", rep.reloc_dead_data_syms)
	append_kv_int(&g_rep_buf, "relocZeroedDataBytes", rep.reloc_zeroed_data_bytes)
	append_kv_int(&g_rep_buf, "icfFoldedFuncs", rep.icf_folded_funcs)
	append_kv_int(&g_rep_buf, "icfSavedCodeBytes", rep.icf_saved_code_bytes)
	append_kv_int(&g_rep_buf, "devirtSigs", rep.devirt_sigs)
	append_kv_int(&g_rep_buf, "devirtSites", rep.devirt_sites)
	append_kv_bool(&g_rep_buf, "profileApplied", rep.profile_applied)
	append_kv_int(&g_rep_buf, "profileHotFuncs", rep.profile_hot_funcs)
	append_kv_int(&g_rep_buf, "profileColdFuncs", rep.profile_cold_funcs)
	append_kv_int(&g_rep_buf, "profileColdStubs", rep.profile_cold_stubs)
	append_kv_int(&g_rep_buf, "optPeepholeEdits", rep.opt_peephole_edits)
	append_kv_int(&g_rep_buf, "optDaeFuncs", rep.opt_dae_funcs)
	append_kv_int(&g_rep_buf, "optDaeParams", rep.opt_dae_params)
	append_kv_int(&g_rep_buf, "optInlinedFuncs", rep.opt_inlined_funcs)
	append_kv_int(&g_rep_buf, "optInlinedSites", rep.opt_inlined_sites)
	append_kv_int(&g_rep_buf, "optBytesSaved", rep.opt_bytes_saved)
	append_kv_int(&g_rep_buf, "superoptRuns", rep.superopt_runs)
	append_kv_int(&g_rep_buf, "superoptBytesSaved", rep.superopt_bytes_saved)
	append_kv_int(&g_rep_buf, "inlinedMathImports", rep.inlined_math_imports)
	append_kv_bool(&g_rep_buf, "reorderedFuncs", rep.reordered_funcs)
	append_str(&g_rep_buf, `,"prunedImports":[`)

	first_imp := true
	for imp in m.imports {
		if imp.kind != .Func && imp.kind != .Tag { continue }
		kept := false
		if oerr == .None {
			for oimp in m_out.imports {
				if oimp.kind == imp.kind && oimp.module_name == imp.module_name && oimp.field_name == imp.field_name {
					kept = true
					break
				}
			}
		}
		if !kept {
			if !first_imp { append(&g_rep_buf, ',') }
			first_imp = false
			append_str(&g_rep_buf, `{"module":`)
			append_json_str(&g_rep_buf, imp.module_name)
			append_str(&g_rep_buf, `,"name":`)
			append_json_str(&g_rep_buf, imp.field_name)
			append(&g_rep_buf, '}')
		}
	}
	if trep.applied {
		append_str(&g_rep_buf, `],"trampolines":`)
		wasm.write_trampolines_json(&g_rep_buf, &trep)
		append(&g_rep_buf, '}')
	} else {
		append_str(&g_rep_buf, "]}")
	}
	return 0
}

@(export)
ws_instrument :: proc "c" (in_len: i32) -> i32 {
	return ws_instrument_ex(in_len, 0, wasm.DEFAULT_DATA_BLOCK_SIZE, wasm.DEFAULT_MIN_BLOCK_FUNC, wasm.DEFAULT_MIN_BLOCK_ARM)
}

@(export)
ws_instrument_ex :: proc "c" (in_len: i32, inst_flags: u32, data_block_size: i32, min_block_func: i32, min_block_arm: i32) -> i32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	if len(g_out_buf) > 0 { delete(g_out_buf); g_out_buf = nil }
	clear(&g_rep_buf)
	if in_len <= 0 || int(in_len) > len(g_in_buf) { return -1 }

	m, perr := wasm.parse_module(g_in_buf[:int(in_len)])
	if perr != .None { return -i32(perr) - 10 }
	defer wasm.module_destroy(&m)

	iopts := wasm.Instrument_Options{
		trace_data      = (inst_flags & INST_FLAG_TRACE_DATA) != 0,
		data_block_size = int(data_block_size),
		trace_blocks    = (inst_flags & INST_FLAG_TRACE_BLOCKS) != 0,
		min_block_func  = int(min_block_func),
		min_block_arm   = int(min_block_arm),
		trace_mem_hwm   = (inst_flags & INST_FLAG_TRACE_MEM_HWM) != 0,
	}
	out_bytes, rep, ierr := wasm.instrument_module(&m, iopts)
	if ierr != .None { return -i32(ierr) - 100 }
	g_out_buf = out_bytes

	append(&g_rep_buf, '{')
	append_kv_int(&g_rep_buf, "origBytes", rep.orig_bytes, true)
	append_kv_int(&g_rep_buf, "outBytes", rep.out_bytes)
	append_kv_int(&g_rep_buf, "numFuncs", rep.num_funcs)
	append_kv_int(&g_rep_buf, "maskWords", rep.mask_words)
	append_kv_int(&g_rep_buf, "dataMin", int(rep.data_min))
	append_kv_int(&g_rep_buf, "dataMax", int(rep.data_max))
	append_kv_int(&g_rep_buf, "dataBlockSize", int(rep.data_block_size))
	append_kv_int(&g_rep_buf, "dataNumBlocks", rep.data_num_blocks)
	append_kv_int(&g_rep_buf, "dataMaskWords", rep.data_mask_words)
	append_kv_int(&g_rep_buf, "blockSites", rep.block_sites)
	append_kv_int(&g_rep_buf, "blockMaskWords", rep.block_mask_words)
	append_kv_bool(&g_rep_buf, "memHwmEnabled", rep.mem_hwm_enabled)
	append(&g_rep_buf, '}')
	return 0
}

@(export)
ws_shake_profile :: proc "c" (in_len: i32, exports_len: i32, profile_len: i32, flags: u32) -> i32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	if len(g_out_buf) > 0 { delete(g_out_buf); g_out_buf = nil }
	clear(&g_rep_buf)
	if in_len <= 0 || int(in_len) > len(g_in_buf) { return -1 }
	if profile_len <= 0 || int(profile_len) > len(g_prof_buf) { return -2 }

	m, perr := wasm.parse_module(g_in_buf[:int(in_len)])
	if perr != .None { return -i32(perr) - 10 }
	defer wasm.module_destroy(&m)

	prof, pserr := wasm.parse_profile_data(g_prof_buf[:int(profile_len)], len(m.codes))
	if pserr != .None { return -i32(pserr) - 50 }
	defer wasm.profile_data_destroy(&prof)

	exports_list := make([dynamic]string)
	defer delete(exports_list)
	if exports_len > 0 && int(exports_len) <= len(g_exp_buf) {
		raw := string(g_exp_buf[:int(exports_len)])
		for part in strings.split_iterator(&raw, ",") {
			t := strings.trim_space(part)
			if len(t) > 0 { append(&exports_list, t) }
		}
	}

	icf_mode := wasm.Icf_Mode.None
	if (flags & FLAG_ICF_ALL) != 0 {
		icf_mode = .All
	} else if (flags & FLAG_ICF_SAFE) != 0 {
		icf_mode = .Safe
	}

	opts := wasm.Shake_Options{
		exports               = exports_list[:],
		prune_indirect_by_sig = (flags & FLAG_PRUNE_INDIRECT_BY_SIG) != 0,
		closed_tables         = (flags & FLAG_CLOSED_TABLES) != 0,
		trim_data_zeros       = (flags & FLAG_TRIM_DATA_ZEROS) != 0,
		gc_data_relocs        = (flags & FLAG_GC_DATA_RELOCS) != 0,
		icf_mode              = icf_mode,
		devirt                = (flags & FLAG_DEVIRT) != 0,
		devirt_unchecked      = (flags & FLAG_DEVIRT_UNCHECKED) != 0,
		use_trap_stub         = (flags & FLAG_TRAP_STUB) != 0,
		strip_custom          = (flags & FLAG_STRIP_CUSTOM) != 0,
		keep_imports          = (flags & FLAG_KEEP_IMPORTS) != 0,
		keep_memory_export    = true,
		strict_exports        = (flags & FLAG_STRICT_EXPORTS) != 0,
		has_profile           = true,
		profile_hot_defs      = prof.hot_defs,
		cold_policy           = .Trap,
		gc_data_profile       = (flags & FLAG_GC_DATA_PROFILE) != 0,
		profile_data_min      = prof.data_min,
		profile_data_block    = prof.data_block_size,
		profile_hot_data      = prof.data_hot_blocks,
		prune_cold_blocks     = (flags & FLAG_PRUNE_COLD_BLOCKS) != 0,
		profile_min_blk_func  = prof.min_block_func,
		profile_min_blk_arm   = prof.min_block_arm,
		profile_hot_blocks    = prof.block_hot_sites,
		opt                   = (flags & FLAG_OPT) != 0,
		superopt              = (flags & FLAG_SUPEROPT) != 0,
		inline_imports        = (flags & FLAG_INLINE_IMPORTS) != 0,
		reorder_funcs         = (flags & FLAG_REORDER_FUNCS) != 0,
	}

	out_bytes, rep, serr := wasm.shake_module(&m, opts)
	if serr != .None { return -i32(serr) - 100 }
	trep: wasm.Cf_Trampoline_Report
	defer wasm.cf_trampoline_report_destroy(&trep)
	if (flags & FLAG_CF_TRAMPOLINES) != 0 {
		tm, tmerr := wasm.parse_module(out_bytes)
		if tmerr != .None { delete(out_bytes); return -i32(tmerr) - 120 }
		tbytes, tr, terr := wasm.inject_cf_trampolines(&tm, wasm.Cf_Trampoline_Options{force_create_table = true})
		wasm.module_destroy(&tm)
		if terr != .None {
			wasm.cf_trampoline_report_destroy(&tr)
			delete(out_bytes)
			return -i32(terr) - 130
		}
		trep = tr
		if trep.applied {
			delete(out_bytes)
			out_bytes = tbytes
			rep.out_bytes = len(out_bytes)
		} else {
			delete(tbytes)
		}
	}
	g_out_buf = out_bytes

	append(&g_rep_buf, '{')
	append_kv_int(&g_rep_buf, "origBytes", rep.orig_bytes, true)
	append_kv_int(&g_rep_buf, "outBytes", rep.out_bytes)
	append_kv_int(&g_rep_buf, "origFuncs", rep.orig_funcs)
	append_kv_int(&g_rep_buf, "keptFuncs", rep.kept_funcs)
	append_kv_bool(&g_rep_buf, "profileApplied", rep.profile_applied)
	append_kv_int(&g_rep_buf, "profileHotFuncs", rep.profile_hot_funcs)
	append_kv_int(&g_rep_buf, "profileColdFuncs", rep.profile_cold_funcs)
	append_kv_int(&g_rep_buf, "profileColdStubs", rep.profile_cold_stubs)
	append_kv_int(&g_rep_buf, "profileDataZeroedBytes", rep.profile_data_zeroed_bytes)
	append_kv_int(&g_rep_buf, "profilePrunedBlocks", rep.profile_pruned_blocks)
	append_kv_int(&g_rep_buf, "profileFoldedColdCalls", rep.profile_folded_cold_calls)
	append_kv_int(&g_rep_buf, "profileTruncatedTails", rep.profile_truncated_tails)
	append_kv_int(&g_rep_buf, "compactNopsStripped", rep.compact_nops_stripped)
	append_kv_int(&g_rep_buf, "compactLocalsRemoved", rep.compact_locals_removed)
	append_kv_int(&g_rep_buf, "optPeepholeEdits", rep.opt_peephole_edits)
	append_kv_int(&g_rep_buf, "optDaeFuncs", rep.opt_dae_funcs)
	append_kv_int(&g_rep_buf, "optDaeParams", rep.opt_dae_params)
	append_kv_int(&g_rep_buf, "optInlinedFuncs", rep.opt_inlined_funcs)
	append_kv_int(&g_rep_buf, "optInlinedSites", rep.opt_inlined_sites)
	append_kv_int(&g_rep_buf, "optBytesSaved", rep.opt_bytes_saved)
	append_kv_int(&g_rep_buf, "superoptRuns", rep.superopt_runs)
	append_kv_int(&g_rep_buf, "superoptBytesSaved", rep.superopt_bytes_saved)
	append_kv_int(&g_rep_buf, "inlinedMathImports", rep.inlined_math_imports)
	append_kv_bool(&g_rep_buf, "reorderedFuncs", rep.reordered_funcs)
	if trep.applied {
		append_str(&g_rep_buf, `,"trampolines":`)
		wasm.write_trampolines_json(&g_rep_buf, &trep)
	}
	append(&g_rep_buf, '}')
	return 0
}

@(export)
ws_expose_globals :: proc "c" (in_len: i32) -> i32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	if len(g_out_buf) > 0 { delete(g_out_buf); g_out_buf = nil }
	clear(&g_rep_buf)
	if in_len <= 0 || int(in_len) > len(g_in_buf) { return -1 }

	m, perr := wasm.parse_module(g_in_buf[:int(in_len)])
	if perr != .None { return -i32(perr) - 10 }
	defer wasm.module_destroy(&m)

	out_bytes, rep, eerr := wasm.expose_globals_module(&m)
	if eerr != .None { return -i32(eerr) - 100 }
	g_out_buf = out_bytes

	append(&g_rep_buf, '{')
	append_kv_int(&g_rep_buf, "origBytes", rep.orig_bytes, true)
	append_kv_int(&g_rep_buf, "outBytes", rep.out_bytes)
	append_kv_int(&g_rep_buf, "exposedGlobals", rep.exposed_globals)
	append_kv_bool(&g_rep_buf, "exposedMemory", rep.exposed_memory)
	append(&g_rep_buf, '}')
	return 0
}

@(export)
ws_preinit :: proc "c" (in_len: i32, snap_len: i32, noops_len: i32, preinit_flags: u32) -> i32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	if len(g_out_buf) > 0 { delete(g_out_buf); g_out_buf = nil }
	clear(&g_rep_buf)
	if in_len <= 0 || int(in_len) > len(g_in_buf) { return -1 }
	if snap_len <= 0 || int(snap_len) > len(g_snap_buf) { return -2 }

	m, perr := wasm.parse_module(g_in_buf[:int(in_len)])
	if perr != .None { return -i32(perr) - 10 }
	defer wasm.module_destroy(&m)

	noop_list := make([dynamic]string)
	defer delete(noop_list)
	if noops_len > 0 && int(noops_len) <= len(g_exp_buf) {
		raw := string(g_exp_buf[:int(noops_len)])
		for part in strings.split_iterator(&raw, ",") {
			t := strings.trim_space(part)
			if len(t) > 0 { append(&noop_list, t) }
		}
	}

	out_bytes, rep, prerr := wasm.preinit_module(&m, wasm.Preinit_Options{
		snapshot_bytes = g_snap_buf[:int(snap_len)],
		noop_funcs     = noop_list[:],
		drop_start     = (preinit_flags & PREINIT_FLAG_DROP_START) != 0,
	})
	if prerr != .None { return -i32(prerr) - 100 }
	g_out_buf = out_bytes

	append(&g_rep_buf, '{')
	append_kv_int(&g_rep_buf, "origBytes", rep.orig_bytes, true)
	append_kv_int(&g_rep_buf, "outBytes", rep.out_bytes)
	append_kv_int(&g_rep_buf, "memPages", int(rep.mem_pages))
	append_kv_int(&g_rep_buf, "patchedGlobals", rep.patched_globals)
	append_kv_int(&g_rep_buf, "noopedFuncs", rep.nooped_funcs)
	append_kv_bool(&g_rep_buf, "droppedStart", rep.dropped_start)
	append_kv_int(&g_rep_buf, "dataSegments", rep.data_segments)
	append_kv_int(&g_rep_buf, "dataBytes", rep.data_bytes)
	append(&g_rep_buf, '}')
	return 0
}

@(export)
ws_split :: proc "c" (in_len: i32, exports_len: i32, profile_len: i32, flags: u32) -> i32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	if len(g_out_buf) > 0 { delete(g_out_buf); g_out_buf = nil }
	if len(g_sec_buf) > 0 { delete(g_sec_buf); g_sec_buf = nil }
	clear(&g_rep_buf)
	if in_len <= 0 || int(in_len) > len(g_in_buf) { return -1 }
	if profile_len <= 0 || int(profile_len) > len(g_prof_buf) { return -2 }

	m, perr := wasm.parse_module(g_in_buf[:int(in_len)])
	if perr != .None { return -i32(perr) - 10 }
	defer wasm.module_destroy(&m)

	prof, pserr := wasm.parse_profile_data(g_prof_buf[:int(profile_len)], len(m.codes))
	if pserr != .None { return -i32(pserr) - 50 }
	defer wasm.profile_data_destroy(&prof)

	exports_list := make([dynamic]string)
	defer delete(exports_list)
	if exports_len > 0 && int(exports_len) <= len(g_exp_buf) {
		raw := string(g_exp_buf[:int(exports_len)])
		for part in strings.split_iterator(&raw, ",") {
			t := strings.trim_space(part)
			if len(t) > 0 { append(&exports_list, t) }
		}
	}

	opts := wasm.Shake_Options{
		exports               = exports_list[:],
		prune_indirect_by_sig = (flags & FLAG_PRUNE_INDIRECT_BY_SIG) != 0,
		closed_tables         = (flags & FLAG_CLOSED_TABLES) != 0,
		trim_data_zeros       = (flags & FLAG_TRIM_DATA_ZEROS) != 0,
		gc_data_relocs        = (flags & FLAG_GC_DATA_RELOCS) != 0,
		strip_custom          = (flags & FLAG_STRIP_CUSTOM) != 0,
		keep_imports          = (flags & FLAG_KEEP_IMPORTS) != 0,
		keep_memory_export    = true,
		strict_exports        = (flags & FLAG_STRICT_EXPORTS) != 0,
		has_profile           = true,
		profile_hot_defs      = prof.hot_defs,
		cold_policy           = .Split,
		gc_data_profile       = (flags & FLAG_GC_DATA_PROFILE) != 0,
		profile_data_min      = prof.data_min,
		profile_data_block    = prof.data_block_size,
		profile_hot_data      = prof.data_hot_blocks,
	}

	sout, serr := wasm.split_module(&m, opts)
	if serr != .None { return -i32(serr) - 100 }
	g_out_buf = sout.primary_bytes
	g_sec_buf = sout.secondary_bytes

	srep := sout.report
	append(&g_rep_buf, '{')
	append_kv_int(&g_rep_buf, "origBytes", srep.orig_bytes, true)
	append_kv_int(&g_rep_buf, "primaryBytes", srep.primary_bytes)
	append_kv_int(&g_rep_buf, "secondaryBytes", srep.secondary_bytes)
	append_kv_int(&g_rep_buf, "origFuncs", srep.orig_funcs)
	append_kv_int(&g_rep_buf, "hotFuncs", srep.hot_funcs)
	append_kv_int(&g_rep_buf, "entryColdFuncs", srep.entry_cold_funcs)
	append_kv_int(&g_rep_buf, "secColdFuncs", srep.sec_cold_funcs)
	append_kv_int(&g_rep_buf, "deadFuncs", srep.dead_funcs)
	append_kv_int(&g_rep_buf, "hotExportsForSecondary", srep.hot_exports_sec)
	append_kv_int(&g_rep_buf, "coldDataMovedBytes", srep.cold_data_moved_bytes)
	append_kv_int(&g_rep_buf, "outlinedRegions", srep.outlined_regions)
	append_kv_int(&g_rep_buf, "outlinedBytes", srep.outlined_bytes)
	append(&g_rep_buf, '}')
	return 0
}

@(export)
ws_dts :: proc "c" (in_len: i32, mod_name_len: i32, manifest_len: i32) -> i32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	if len(g_out_buf) > 0 { delete(g_out_buf); g_out_buf = nil }
	clear(&g_rep_buf)
	if in_len <= 0 || int(in_len) > len(g_in_buf) { return -1 }

	m, perr := wasm.parse_module(g_in_buf[:int(in_len)])
	if perr != .None { return -i32(perr) - 10 }
	defer wasm.module_destroy(&m)

	opts: wasm.Dts_Options
	if mod_name_len > 0 && int(mod_name_len) <= len(g_exp_buf) {
		opts.module_name = string(g_exp_buf[:int(mod_name_len)])
	}
	if manifest_len > 0 && int(manifest_len) <= len(g_prof_buf) {
		opts.split_manifest_json = g_prof_buf[:int(manifest_len)]
	}

	dts_str, derr := wasm.generate_dts(&m, opts)
	if derr != .None { return -i32(derr) - 100 }
	g_out_buf = transmute([]u8)dts_str
	return 0
}

@(export)
ws_defrag :: proc "c" (in_len: i32, exports_len: i32, profile_len: i32, shrink_pages: i32, stack_size: i32, flags: u32) -> i32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	if len(g_out_buf) > 0 { delete(g_out_buf); g_out_buf = nil }
	clear(&g_rep_buf)
	if in_len <= 0 || int(in_len) > len(g_in_buf) { return -1 }

	m, perr := wasm.parse_module(g_in_buf[:int(in_len)])
	if perr != .None { return -i32(perr) - 10 }
	defer wasm.module_destroy(&m)

	exports_list := make([dynamic]string)
	defer delete(exports_list)
	if exports_len > 0 && int(exports_len) <= len(g_exp_buf) {
		raw := string(g_exp_buf[:int(exports_len)])
		for part in strings.split_iterator(&raw, ",") {
			t := strings.trim_space(part)
			if len(t) > 0 { append(&exports_list, t) }
		}
	}

	opts := wasm.Defrag_Options{
		defrag_relocs         = (flags & DEFRAG_FLAG_RELOCS) != 0,
		shrink_memory_min     = int(shrink_pages) if shrink_pages > 0 else (0 if (flags & DEFRAG_FLAG_SHRINK_AUTO) != 0 else -1),
		stack_size            = int(stack_size),
		exports               = exports_list[:],
		prune_indirect_by_sig = (flags & DEFRAG_FLAG_PRUNE_SIG) != 0,
		closed_tables         = (flags & DEFRAG_FLAG_CLOSED_TABLES) != 0,
		trim_data_zeros       = (flags & DEFRAG_FLAG_TRIM_ZEROS) != 0,
		opt                   = (flags & DEFRAG_FLAG_OPT) != 0,
		strip_custom          = (flags & DEFRAG_FLAG_STRIP_CUSTOM) != 0,
	}

	prof: wasm.Profile_Data
	defer wasm.profile_data_destroy(&prof)
	if profile_len > 0 && int(profile_len) <= len(g_prof_buf) {
		pserr: wasm.Error
		prof, pserr = wasm.parse_profile_data(g_prof_buf[:int(profile_len)], len(m.codes))
		if pserr != .None { return -i32(pserr) - 50 }
		if prof.has_mem_hwm {
			opts.has_profile = true
			opts.profile_mem_hwm = prof.mem_hwm_max_addr
		}
	}

	out_bytes, rep, derr := wasm.defrag_module(&m, opts)
	if derr != .None { return -i32(derr) - 100 }
	g_out_buf = out_bytes

	append(&g_rep_buf, '{')
	append_kv_int(&g_rep_buf, "origBytes", rep.orig_bytes, true)
	append_kv_int(&g_rep_buf, "outBytes", rep.out_bytes)
	append_kv_int(&g_rep_buf, "origMemMin", int(rep.orig_mem_min))
	append_kv_int(&g_rep_buf, "outMemMin", int(rep.out_mem_min))
	append_kv_int(&g_rep_buf, "origMemBytes", int(rep.orig_mem_bytes))
	append_kv_int(&g_rep_buf, "outMemBytes", int(rep.out_mem_bytes))
	append_kv_int(&g_rep_buf, "origDataSpan", int(rep.orig_data_span))
	append_kv_int(&g_rep_buf, "outDataSpan", int(rep.out_data_span))
	append_kv_int(&g_rep_buf, "liveDataSyms", rep.live_data_syms)
	append_kv_int(&g_rep_buf, "deadDataSyms", rep.dead_data_syms)
	append_kv_int(&g_rep_buf, "clustersPacked", rep.clusters_packed)
	append_kv_int(&g_rep_buf, "codeRelocsFixed", rep.code_relocs_fixed)
	append_kv_int(&g_rep_buf, "dataRelocsFixed", rep.data_relocs_fixed)
	append_kv_int(&g_rep_buf, "globalRelocsFixed", rep.global_relocs_fixed)
	append_kv_int(&g_rep_buf, "globalsUpdated", rep.globals_updated)
	append_kv_bool(&g_rep_buf, "relocsDefragged", rep.relocs_defragged)
	append_kv_bool(&g_rep_buf, "memMinShrunk", rep.mem_min_shrunk)
	append(&g_rep_buf, '}')
	return 0
}

@(export)
ws_to_js :: proc "c" (in_len: i32, tight_memory: i32) -> i32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	if len(g_out_buf) > 0 { delete(g_out_buf); g_out_buf = nil }
	if len(g_sec_buf) > 0 { delete(g_sec_buf); g_sec_buf = nil }
	clear(&g_rep_buf)
	if in_len <= 0 || int(in_len) > len(g_in_buf) { return -1 }

	m, perr := wasm.parse_module(g_in_buf[:int(in_len)])
	if perr != .None { return -i32(perr) - 10 }
	defer wasm.module_destroy(&m)

	js_str, rep, cerr := wasm.compile_module_to_js(&m, wasm.To_Js_Options{tight_memory = tight_memory != 0})
	defer wasm.to_js_report_destroy(&rep)
	if cerr != .None { return -i32(cerr) - 100 }
	g_out_buf = transmute([]u8)js_str

	dts_str, derr := wasm.generate_to_js_dts(&m)
	if derr == .None {
		g_sec_buf = transmute([]u8)dts_str
	}

	append(&g_rep_buf, '{')
	append_kv_int(&g_rep_buf, "origBytes", rep.orig_bytes, true)
	append_kv_int(&g_rep_buf, "outJsBytes", rep.out_js_bytes)
	append_kv_int(&g_rep_buf, "outDtsBytes", len(g_sec_buf))
	append_kv_int(&g_rep_buf, "funcCount", rep.func_count)
	append_kv_int(&g_rep_buf, "importCount", rep.import_count)
	append_kv_int(&g_rep_buf, "exportCount", rep.export_count)
	append_kv_int(&g_rep_buf, "wasmMinBytes", int(rep.wasm_min_bytes))
	append_kv_int(&g_rep_buf, "jsInitialBytes", int(rep.js_initial_bytes))
	append_kv_bool(&g_rep_buf, "usesMemPages", rep.uses_mem_pages)
	append(&g_rep_buf, '}')
	return 0
}

@(export)
ws_bridge :: proc "c" (in_len: i32, wasm_path_len: i32) -> i32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	if len(g_out_buf) > 0 { delete(g_out_buf); g_out_buf = nil }
	if len(g_sec_buf) > 0 { delete(g_sec_buf); g_sec_buf = nil }
	clear(&g_rep_buf)
	if in_len <= 0 || int(in_len) > len(g_in_buf) { return -1 }

	m, perr := wasm.parse_module(g_in_buf[:int(in_len)])
	if perr != .None { return -i32(perr) - 10 }
	defer wasm.module_destroy(&m)

	wpath := ""
	if wasm_path_len > 0 && int(wasm_path_len) <= len(g_exp_buf) {
		wpath = string(g_exp_buf[:int(wasm_path_len)])
	}

	mjs_str, dts_str, rep, berr := wasm.generate_bridge(&m, wasm.Bridge_Options{wasm_path = wpath})
	if berr != .None { return -i32(berr) - 100 }
	g_out_buf = transmute([]u8)mjs_str
	g_sec_buf = transmute([]u8)dts_str

	append(&g_rep_buf, '{')
	append_kv_int(&g_rep_buf, "origBytes", rep.orig_bytes, true)
	append_kv_int(&g_rep_buf, "outMjsBytes", rep.out_mjs_bytes)
	append_kv_int(&g_rep_buf, "outDtsBytes", rep.out_dts_bytes)
	append_kv_bool(&g_rep_buf, "hasMemory", rep.has_memory)
	append_str(&g_rep_buf, `,"memoryExport":`); append_json_str(&g_rep_buf, rep.memory_export)
	append_str(&g_rep_buf, `,"allocExport":`); append_json_str(&g_rep_buf, rep.alloc_export)
	append_str(&g_rep_buf, `,"freeExport":`); append_json_str(&g_rep_buf, rep.free_export)
	append_kv_int(&g_rep_buf, "ptrExports", rep.ptr_exports)
	append_kv_int(&g_rep_buf, "funcPassthroughs", rep.func_passthroughs)
	append(&g_rep_buf, '}')
	return 0
}

@(export)
ws_gpu_lift :: proc "c" (in_len: i32, func_name_len: i32) -> i32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	if len(g_out_buf) > 0 { delete(g_out_buf); g_out_buf = nil }
	if len(g_sec_buf) > 0 { delete(g_sec_buf); g_sec_buf = nil }
	clear(&g_rep_buf)
	if in_len <= 0 || int(in_len) > len(g_in_buf) { return -1 }
	if func_name_len <= 0 || int(func_name_len) > len(g_exp_buf) { return -2 }

	m, perr := wasm.parse_module(g_in_buf[:int(in_len)])
	if perr != .None { return -i32(perr) - 10 }
	defer wasm.module_destroy(&m)

	fname := string(g_exp_buf[:int(func_name_len)])
	wgsl_str, ts_str, rep, lerr := wasm.lift_func_to_wgsl(&m, fname)
	defer wasm.gpu_lift_report_destroy(&rep)
	if lerr != .None { return -i32(lerr) - 100 }
	g_out_buf = transmute([]u8)wgsl_str
	g_sec_buf = transmute([]u8)ts_str

	append(&g_rep_buf, '{')
	append_str(&g_rep_buf, `"funcName":`); append_json_str(&g_rep_buf, rep.func_name)
	append_kv_int(&g_rep_buf, "funcIdx", int(rep.func_idx))
	append_kv_bool(&g_rep_buf, "isSimd", rep.is_simd)
	append_kv_int(&g_rep_buf, "elemStride", int(rep.elem_stride))
	append_kv_int(&g_rep_buf, "workgroupSize", rep.workgroup_size)
	append_kv_int(&g_rep_buf, "bufferCount", rep.buffer_count)
	append_kv_int(&g_rep_buf, "uniformCount", rep.uniform_count)
	append_kv_int(&g_rep_buf, "lenParamIdx", rep.len_param_idx)
	append_kv_int(&g_rep_buf, "lenDivFactor", int(rep.len_div_factor))
	append_kv_int(&g_rep_buf, "outWgslBytes", rep.out_wgsl_bytes)
	append_kv_int(&g_rep_buf, "outTsBytes", rep.out_ts_bytes)
	append(&g_rep_buf, '}')
	return 0
}

VERIFY_FLAG_HOST_TABLE_CALLS :: u32(1 << 0)

@(export)
ws_verify_shake :: proc "c" (orig_len: i32, shaken_len: i32, flags: u32) -> i32 {
	context = runtime.default_context()
	defer free_all(context.temp_allocator)

	clear(&g_rep_buf)
	if orig_len <= 0 || int(orig_len) > len(g_in_buf) || shaken_len <= 0 || int(shaken_len) > len(g_snap_buf) { return -1 }
	a, aerr := wasm.parse_module(g_in_buf[:int(orig_len)])
	if aerr != .None { return -2 }
	defer wasm.module_destroy(&a)
	b, berr := wasm.parse_module(g_snap_buf[:int(shaken_len)])
	if berr != .None { return -3 }
	defer wasm.module_destroy(&b)

	_, reason := wasm.verify_shake(&a, &b, flags & VERIFY_FLAG_HOST_TABLE_CALLS != 0)
	if reason == "" { return 0 }
	append(&g_rep_buf, reason)
	delete(reason)
	return 1
}
