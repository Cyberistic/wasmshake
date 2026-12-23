package wasmshake_tests

import "core:bytes"
import "core:testing"
import wasm "../src/wasm"

// Helper: build a valid raw Wasm binary with custom sections placed at exact positions
// (including `dylink.0` BEFORE Section 1 so `parse_module` records `after_sec == 0`),
// plus optional imported Wasm-EH tag and custom function bodies.
@(private = "file")
dt_build_wasm :: proc(
	leading_customs: [][2]string, // [name, raw payload string] emitted BEFORE Section 1
	types: [][]u8,
	tag_imports: [][2]string,     // [module, field] of type 0 (attr 0)
	func_types: []u32,
	exports: []struct{name: string, kind: wasm.Export_Kind, idx: u32},
	bodies: [][]u8,
	trailing_customs: [][2]string,
	allocator := context.allocator,
) -> []u8 {
	out := make([dynamic]u8, 0, 512, allocator)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
	sec := make([dynamic]u8)
	defer delete(sec)

	for lc in leading_customs {
		clear(&sec)
		wasm.write_name(&sec, lc[0])
		wasm.write_bytes(&sec, transmute([]u8)lc[1])
		wasm.write_section(&out, wasm.SECTION_CUSTOM, sec[:])
	}

	// 1. Type
	clear(&sec)
	wasm.write_uleb32(&sec, u32(len(types)))
	for ty in types { wasm.write_bytes(&sec, ty) }
	wasm.write_section(&out, wasm.SECTION_TYPE, sec[:])

	// 2. Import (optional EH tags)
	if len(tag_imports) > 0 {
		clear(&sec)
		wasm.write_uleb32(&sec, u32(len(tag_imports)))
		for ti in tag_imports {
			wasm.write_name(&sec, ti[0])
			wasm.write_name(&sec, ti[1])
			wasm.write_byte(&sec, u8(wasm.Export_Kind.Tag))
			wasm.write_byte(&sec, 0x00) // exception attribute
			wasm.write_uleb32(&sec, 0)  // type 0
		}
		wasm.write_section(&out, wasm.SECTION_IMPORT, sec[:])
	}

	// 3. Function
	clear(&sec)
	wasm.write_uleb32(&sec, u32(len(func_types)))
	for ft in func_types { wasm.write_uleb32(&sec, ft) }
	wasm.write_section(&out, wasm.SECTION_FUNCTION, sec[:])

	// 7. Export
	if len(exports) > 0 {
		clear(&sec)
		wasm.write_uleb32(&sec, u32(len(exports)))
		for ex in exports {
			wasm.write_name(&sec, ex.name)
			wasm.write_byte(&sec, u8(ex.kind))
			wasm.write_uleb32(&sec, ex.idx)
		}
		wasm.write_section(&out, wasm.SECTION_EXPORT, sec[:])
	}

	// 10. Code
	clear(&sec)
	wasm.write_uleb32(&sec, u32(len(bodies)))
	for b in bodies {
		wasm.write_uleb32(&sec, u32(len(b)))
		wasm.write_bytes(&sec, b)
	}
	wasm.write_section(&out, wasm.SECTION_CODE, sec[:])

	for tc in trailing_customs {
		clear(&sec)
		wasm.write_name(&sec, tc[0])
		wasm.write_bytes(&sec, transmute([]u8)tc[1])
		wasm.write_section(&out, wasm.SECTION_CUSTOM, sec[:])
	}

	return out[:]
}

// Helper: build a branchy function `(flag: i32, x: i32) -> i32` with two large arms (>= 12 bytes)
// so `find_block_sites` with min_func=16, min_arm=8 detects both arms.
@(private = "file")
dt_make_branchy_body :: proc(k_then, k_else: u8, allocator := context.allocator) -> []u8 {
	// 0 locals; local.get 0; if (result i32) <then arm> else <else arm> end; end
	b := []u8{
		0x00,                   // 0 locals
		0x20, 0x00,             // local.get 0 (flag)
		0x04, 0x7F,             // if (result i32)
		0x20, 0x01,             //   local.get 1 (x)
		0x41, k_then, 0x6A,     //   + k_then
		0x41, 0x03, 0x6C,       //   * 3
		0x41, 0x05, 0x6B,       //   - 5
		0x41, 0x01, 0x6A,       //   + 1
		0x05,                   // else
		0x20, 0x01,             //   local.get 1 (x)
		0x41, k_else, 0x6A,     //   + k_else
		0x41, 0x02, 0x6C,       //   * 2
		0x41, 0x07, 0x6B,       //   - 7
		0x41, 0x04, 0x6A,       //   + 4
		0x0B,                   // end if
		0x0B,                   // end func
	}
	out := make([]u8, len(b), allocator)
	copy(out, b)
	return out
}

// =========================================================================
// Bug D1: `split_module` & `split_module_multi` must preserve `dylink.0`
// and non-stale custom sections on primary.wasm, while dropping stale
// `linking`, `reloc.*`, and `name` sections.
// =========================================================================
@(test)
test_duckdb_d1_split_preserves_dylink_custom_section :: proc(t: ^testing.T) {
	// Type 0: () -> i32
	t0 := []u8{0x60, 0x00, 0x01, 0x7F}
	// f0 (hot): call f1; i32.const 1; i32.add
	f0 := []u8{0x00, 0x10, 0x01, 0x41, 0x01, 0x6A, 0x0B}
	// f1 (cold): i32.const 41
	f1 := []u8{0x00, 0x41, 0x29, 0x0B}
	// f2 (cold2, for multi-split): i32.const 7
	f2 := []u8{0x00, 0x41, 0x07, 0x0B}

	dylink_payload := "\x01\x04\x00\x00\x00\x00"
	tf_payload := "\x01+\x04simd"
	raw := dt_build_wasm(
		[][2]string{{"dylink.0", dylink_payload}},
		[][]u8{t0},
		nil,
		[]u32{0, 0, 0},
		[]struct{name: string, kind: wasm.Export_Kind, idx: u32}{
			{"run", .Func, 0},
			{"cold2", .Func, 2},
		},
		[][]u8{f0, f1, f2},
		[][2]string{
			{"target_features", tf_payload},
			{"linking", "\x02"},
			{"reloc.CODE", "\x0a\x00"},
			{"name", "\x01\x03\x01\x00\x01a"},
		},
	)
	defer delete(raw)

	m, err := wasm.parse_module(raw)
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	// 1) split_module with strip_custom = false
	hot_defs := []bool{true, false, false}
	opts := wasm.Shake_Options{
		has_profile      = true,
		profile_hot_defs = hot_defs,
		cold_policy      = .Split,
	}
	sout, serr := wasm.split_module(&m, opts)
	testing.expect_value(t, serr, wasm.Error.None)
	defer wasm.split_output_destroy(&sout)

	pm, perr := wasm.parse_module(sout.primary_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&pm)

	has_dylink, has_tf, has_stale := false, false, false
	for c in pm.customs {
		if c.name == "dylink.0" {
			has_dylink = true
			testing.expect(t, bytes.equal(c.payload, transmute([]u8)dylink_payload), "dylink.0 payload must be preserved verbatim")
		} else if c.name == "target_features" {
			has_tf = true
			testing.expect(t, bytes.equal(c.payload, transmute([]u8)tf_payload), "target_features payload must be preserved")
		} else if c.name == "linking" || c.name == "reloc.CODE" || c.name == "name" {
			has_stale = true
		}
	}
	testing.expect(t, has_dylink, "split_module primary must preserve dylink.0")
	testing.expect(t, has_tf, "split_module primary must preserve non-stale target_features when !strip_custom")
	testing.expect(t, !has_stale, "split_module primary must strip stale linking/reloc.*/name sections")

	// 2) split_module with strip_custom = true STILL preserves dylink.0 (required for instantiation)
	opts_strip := opts
	opts_strip.strip_custom = true
	sout2, serr2 := wasm.split_module(&m, opts_strip)
	testing.expect_value(t, serr2, wasm.Error.None)
	defer wasm.split_output_destroy(&sout2)

	pm2, perr2 := wasm.parse_module(sout2.primary_bytes)
	testing.expect_value(t, perr2, wasm.Error.None)
	defer wasm.module_destroy(&pm2)

	has_dylink2, has_tf2 := false, false
	for c in pm2.customs {
		if c.name == "dylink.0" { has_dylink2 = true }
		if c.name == "target_features" { has_tf2 = true }
	}
	testing.expect(t, has_dylink2, "dylink.0 must be preserved even when strip_custom=true")
	testing.expect(t, !has_tf2, "target_features should be stripped when strip_custom=true")

	// 3) split_module_multi preserves dylink.0 and strips stale sections
	mopts := wasm.Multi_Split_Options{
		shake    = opts,
		clusters = 2,
	}
	mout, merr := wasm.split_module_multi(&m, mopts)
	testing.expect_value(t, merr, wasm.Error.None)
	defer wasm.multi_split_output_destroy(&mout)

	pm_multi, pm_err := wasm.parse_module(mout.primary_bytes)
	testing.expect_value(t, pm_err, wasm.Error.None)
	defer wasm.module_destroy(&pm_multi)

	multi_dylink, multi_stale := false, false
	for c in pm_multi.customs {
		if c.name == "dylink.0" { multi_dylink = true }
		if c.name == "linking" || c.name == "reloc.CODE" || c.name == "name" { multi_stale = true }
	}
	testing.expect(t, multi_dylink, "split_module_multi primary must preserve dylink.0")
	testing.expect(t, !multi_stale, "split_module_multi primary must strip stale linking/reloc.*/name sections")
}

// =========================================================================
// Bug D2: `verify_split` (`merge_split_pair`) must accept split modules
// importing Wasm-EH `Tag`s (DuckDB pattern) and reject secondary-defined tags.
// =========================================================================
@(test)
test_duckdb_d2_verify_split_imported_eh_tag :: proc(t: ^testing.T) {
	// Type 0: (i32) -> ()  (exception tag signature)
	// Type 1: () -> i32
	t0 := []u8{0x60, 0x01, 0x7F, 0x00}
	t1 := []u8{0x60, 0x00, 0x01, 0x7F}

	// f0 (hot, type 1): call f1
	f0 := []u8{0x00, 0x10, 0x01, 0x0B}
	// f1 (cold, type 1): i32.const 42; throw 0 (uses imported EH tag 0!)
	f1 := []u8{0x00, 0x41, 0x2A, 0x08, 0x00, 0x0B}

	raw := dt_build_wasm(
		nil,
		[][]u8{t0, t1},
		[][2]string{{"env", "__cpp_exception"}},
		[]u32{1, 1},
		[]struct{name: string, kind: wasm.Export_Kind, idx: u32}{
			{"run", .Func, 0},
		},
		[][]u8{f0, f1},
		nil,
	)
	defer delete(raw)

	orig, oerr := wasm.parse_module(raw)
	testing.expect_value(t, oerr, wasm.Error.None)
	defer wasm.module_destroy(&orig)

	hot_defs := []bool{true, false}
	sout, serr := wasm.split_module(&orig, wasm.Shake_Options{
		has_profile      = true,
		profile_hot_defs = hot_defs,
		cold_policy      = .Split,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer wasm.split_output_destroy(&sout)

	pm, perr := wasm.parse_module(sout.primary_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&pm)
	sm, smerr := wasm.parse_module(sout.secondary_bytes)
	testing.expect_value(t, smerr, wasm.Error.None)
	defer wasm.module_destroy(&sm)

	testing.expect_value(t, sm.n_tag_imports, u32(1))

	// Positive: merge_split_pair + verify_shake must succeed with imported EH tag!
	merged, srep, mreason := wasm.merge_split_pair(&pm, &sm)
	defer delete(merged)
	defer delete(srep.alias)
	defer delete(mreason)
	testing.expect_value(t, mreason, "")
	testing.expect(t, len(merged) > 0, "merged module bytes must be non-empty")

	mm, mmerr := wasm.parse_module(merged)
	testing.expect_value(t, mmerr, wasm.Error.None)
	defer wasm.module_destroy(&mm)

	_, vreason := wasm.verify_shake(&orig, &mm)
	defer delete(vreason)
	testing.expect_value(t, vreason, "")

	// Negative: if secondary defines its own tag (len(s.tags) > 0), merge_split_pair MUST reject!
	append(&sm.tags, wasm.Tag_Def{attribute = 0, type_idx = 0})
	bad_merged, bad_rep, bad_reason := wasm.merge_split_pair(&pm, &sm)
	defer delete(bad_merged)
	defer delete(bad_rep.alias)
	defer delete(bad_reason)
	testing.expect(t, bad_reason != "", "merge_split_pair must reject secondary defining its own tags")
}

// =========================================================================
// Bug T1 & T2:
//   T1: `shake_module` with `keep_funcs` + `prune_cold_blocks` MUST NOT prune
//       blocks inside pinned functions, AND `outline_cold_regions` MUST NOT
//       outline pinned functions.
//   T2: `split_module` & `split_module_multi` MUST keep `keep_funcs` in
//       primary even when absent from `profile_hot_defs`, and NEVER outline them.
// =========================================================================
@(test)
test_tsgo_t1_t2_keep_funcs_pinning_blocks_and_split :: proc(t: ^testing.T) {
	// Type 0: (i32, i32) -> i32
	t0 := []u8{0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F}

	// def 0: pinned runtime func (branchy, NOT in profile_hot_defs, pinned via keep_funcs={0})
	b_pinned := dt_make_branchy_body(11, 13)
	defer delete(b_pinned)
	// def 1: hot user func (branchy, IN profile_hot_defs, NOT pinned -> arm 1 should be pruned/outlined)
	b_hot := dt_make_branchy_body(17, 19)
	defer delete(b_hot)
	// def 2: cold user func (not hot, not pinned -> moves to secondary)
	b_cold := []u8{0x00, 0x20, 0x01, 0x41, 0x2A, 0x6A, 0x0B}
	// def 3: second cold user func (for multi-split 2 clusters)
	b_cold2 := []u8{0x00, 0x20, 0x01, 0x41, 0x09, 0x6A, 0x0B}

	raw := dt_build_wasm(
		nil,
		[][]u8{t0},
		nil,
		[]u32{0, 0, 0, 0},
		[]struct{name: string, kind: wasm.Export_Kind, idx: u32}{
			{"rt_pinned", .Func, 0},
			{"user_hot", .Func, 1},
			{"user_cold", .Func, 2},
			{"user_cold2", .Func, 3},
		},
		[][]u8{b_pinned, b_hot, b_cold, b_cold2},
		nil,
	)
	defer delete(raw)

	orig, oerr := wasm.parse_module(raw)
	testing.expect_value(t, oerr, wasm.Error.None)
	defer wasm.module_destroy(&orig)

	// Enumerate block sites (min_func=16, min_arm=8): def 0 has 2 sites, def 1 has 2 sites.
	tbl, tok := wasm.block_site_table(&orig, 16, 8)
	testing.expect(t, tok, "block_site_table must succeed")
	defer wasm.block_site_table_destroy(&tbl)
	testing.expect_value(t, len(tbl.sites[0]), 2)
	testing.expect_value(t, len(tbl.sites[1]), 2)

	total_sites := 0
	for s in tbl.sites { total_sites += len(s) }
	hot_blocks := make([]bool, total_sites)
	defer delete(hot_blocks)
	// Mark ONLY arm 0 of def 1 (user_hot) hot. BOTH arms of def 0 (pinned_rt) and arm 1 of def 1 are cold!
	hot_blocks[tbl.base[1] + 0] = true

	// --- Part 1 (T1): shake_module with keep_funcs={0} + prune_cold_blocks ---
	hot_defs := []bool{false, true, false, false}
	keep_f := []u32{0}
	shaken_bytes, srep, serr := wasm.shake_module(&orig, wasm.Shake_Options{
		has_profile          = true,
		profile_hot_defs     = hot_defs,
		keep_funcs           = keep_f,
		cold_policy          = .Trap,
		prune_cold_blocks    = true,
		profile_hot_blocks   = hot_blocks,
		profile_min_blk_func = 16,
		profile_min_blk_arm  = 8,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken_bytes)

	// Only 1 block arm pruned (def 1's cold arm), NEVER def 0's arms!
	testing.expect_value(t, srep.profile_pruned_blocks, 1)

	ms, mserr := wasm.parse_module(shaken_bytes)
	testing.expect_value(t, mserr, wasm.Error.None)
	defer wasm.module_destroy(&ms)

	// Find exported "rt_pinned" and verify its body is byte-identical to original (no 0x00 trap injected!)
	rt_idx := u32(999)
	for ex in ms.exports {
		if ex.name == "rt_pinned" { rt_idx = ex.index }
	}
	testing.expect(t, rt_idx < u32(len(ms.codes)), "rt_pinned export must exist")
	testing.expect(t, bytes.equal(ms.codes[rt_idx], b_pinned), "pinned runtime function body must NOT be block-pruned")

	_, vreason1 := wasm.verify_shake(&orig, &ms)
	defer delete(vreason1)
	testing.expect_value(t, vreason1, "")

	// --- Part 2 (T1+T2): split_module with keep_funcs={0} + prune_cold_blocks ---
	sout, sperr := wasm.split_module(&orig, wasm.Shake_Options{
		has_profile          = true,
		profile_hot_defs     = hot_defs,
		keep_funcs           = keep_f,
		cold_policy          = .Split,
		prune_cold_blocks    = true,
		profile_hot_blocks   = hot_blocks,
		profile_min_blk_func = 16,
		profile_min_blk_arm  = 8,
	})
	testing.expect_value(t, sperr, wasm.Error.None)
	defer wasm.split_output_destroy(&sout)

	// Both def 0 (pinned) and def 1 (hot) MUST stay in primary; ONLY def 1's 1 cold arm is outlined!
	testing.expect_value(t, sout.report.hot_funcs, 2)
	testing.expect_value(t, sout.report.outlined_regions, 1)

	pm, pmerr := wasm.parse_module(sout.primary_bytes)
	testing.expect_value(t, pmerr, wasm.Error.None)
	defer wasm.module_destroy(&pm)
	sm, smerr := wasm.parse_module(sout.secondary_bytes)
	testing.expect_value(t, smerr, wasm.Error.None)
	defer wasm.module_destroy(&sm)

	// Verify rt_pinned in primary is NOT a trampoline and its body is intact (not outlined!)
	prim_rt_idx := u32(999)
	for ex in pm.exports {
		if ex.name == "rt_pinned" { prim_rt_idx = ex.index }
	}
	testing.expect(t, prim_rt_idx >= pm.n_func_imports && int(prim_rt_idx - pm.n_func_imports) < len(pm.codes), "rt_pinned must be a defined func exported in primary")
	testing.expect(t, bytes.equal(pm.codes[prim_rt_idx - pm.n_func_imports], b_pinned), "rt_pinned must stay verbatim in primary (not trampoline, not outlined)")

	// Verify split pair merges and verifies fail-stop!
	merged, pair_rep, mreason := wasm.merge_split_pair(&pm, &sm)
	defer delete(merged)
	defer delete(pair_rep.alias)
	defer delete(mreason)
	testing.expect_value(t, mreason, "")

	mm, mmerr := wasm.parse_module(merged)
	testing.expect_value(t, mmerr, wasm.Error.None)
	defer wasm.module_destroy(&mm)
	_, vreason2 := wasm.verify_shake(&orig, &mm)
	defer delete(vreason2)
	testing.expect_value(t, vreason2, "")

	// --- Part 3 (T2): split_module_multi respects keep_funcs={0} ---
	mout, merr := wasm.split_module_multi(&orig, wasm.Multi_Split_Options{
		shake = wasm.Shake_Options{
			has_profile          = true,
			profile_hot_defs     = hot_defs,
			keep_funcs           = keep_f,
			cold_policy          = .Split,
			prune_cold_blocks    = true,
			profile_hot_blocks   = hot_blocks,
			profile_min_blk_func = 16,
			profile_min_blk_arm  = 8,
		},
		clusters = 2,
	})
	testing.expect_value(t, merr, wasm.Error.None)
	defer wasm.multi_split_output_destroy(&mout)

	// def 0 (pinned) + def 1 (hot) MUST both be hot in primary!
	testing.expect_value(t, mout.hot_funcs, 2)
}

// =========================================================================
// Bug T3 (core probe invariant):
//   In a Go `tsgo`-style module where `wasm_pc_f_loop` uses `call_indirect`
//   over many same-signature `(i32) -> i32` table slots, probing ONLY the
//   innermost trapping frame (`consumeValue` calling `cold_target`) yields
//   1 heal candidate, whereas probing the ancestor `wasm_pc_f_loop` frame
//   explodes to every cold function of that signature.
// =========================================================================
@(test)
test_tsgo_t3_innermost_probe_vs_ancestor_call_indirect :: proc(t: ^testing.T) {
	// Type 0: (i32) -> i32
	out := make([dynamic]u8)
	defer delete(out)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
	sec := make([dynamic]u8)
	defer delete(sec)

	// 1. Type: 1 type (i32)->(i32)
	wasm.write_uleb32(&sec, 1)
	wasm.write_bytes(&sec, []u8{0x60, 0x01, 0x7F, 0x01, 0x7F})
	wasm.write_section(&out, wasm.SECTION_TYPE, sec[:])

	// 3. Function:
	//   f0: wasm_pc_f_loop (hot) -> call_indirect (type 0) table 0
	//   f1: consumeValue   (hot) -> if param0 != 0 { call f2 } else { 1 }
	//   f2..f7: 6 cold functions all with signature (i32)->(i32) in table[0]
	clear(&sec)
	wasm.write_uleb32(&sec, 8)
	for _ in 0 ..< 8 { wasm.write_uleb32(&sec, 0) }
	wasm.write_section(&out, wasm.SECTION_FUNCTION, sec[:])

	// 4. Table: funcref min 8
	clear(&sec)
	wasm.write_bytes(&sec, []u8{0x01, 0x70, 0x00, 0x08})
	wasm.write_section(&out, wasm.SECTION_TABLE, sec[:])

	// 7. Export: "loop" -> f0
	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_name(&sec, "loop")
	wasm.write_byte(&sec, u8(wasm.Export_Kind.Func))
	wasm.write_uleb32(&sec, 0)
	wasm.write_section(&out, wasm.SECTION_EXPORT, sec[:])

	// 9. Element: active table 0 offset 0 -> [f0, f1, f2, f3, f4, f5, f6, f7]
	clear(&sec)
	wasm.write_bytes(&sec, []u8{0x01, 0x00, 0x41, 0x00, 0x0B, 0x08, 0, 1, 2, 3, 4, 5, 6, 7})
	wasm.write_section(&out, wasm.SECTION_ELEMENT, sec[:])

	// 10. Code
	clear(&sec)
	wasm.write_uleb32(&sec, 8)
	// f0: local.get 0; local.get 0; call_indirect (type 0, table 0)
	b0 := []u8{0x00, 0x20, 0x00, 0x20, 0x00, 0x11, 0x00, 0x00, 0x0B}
	// f1: local.get 0; if (result i32) local.get 0; call f2 else i32.const 1 end
	b1 := []u8{0x00, 0x20, 0x00, 0x04, 0x7F, 0x20, 0x00, 0x10, 0x02, 0x05, 0x41, 0x01, 0x0B, 0x0B}
	wasm.write_uleb32(&sec, u32(len(b0))); wasm.write_bytes(&sec, b0)
	wasm.write_uleb32(&sec, u32(len(b1))); wasm.write_bytes(&sec, b1)
	for i in 2 ..< 8 {
		bc := []u8{0x00, 0x20, 0x00, 0x41, u8(i + 10), 0x6A, 0x0B}
		wasm.write_uleb32(&sec, u32(len(bc))); wasm.write_bytes(&sec, bc)
	}
	wasm.write_section(&out, wasm.SECTION_CODE, sec[:])

	orig, oerr := wasm.parse_module(out[:])
	testing.expect_value(t, oerr, wasm.Error.None)
	defer wasm.module_destroy(&orig)

	hot := []bool{true, true, false, false, false, false, false, false}
	shaken_bytes, _, serr := wasm.shake_module(&orig, wasm.Shake_Options{
		has_profile      = true,
		profile_hot_defs = hot,
		cold_policy      = .Trap,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken_bytes)

	ms, mserr := wasm.parse_module(shaken_bytes)
	testing.expect_value(t, mserr, wasm.Error.None)
	defer wasm.module_destroy(&ms)

	// Locate the exact byte offset of the folded `unreachable` (0x00) opcode inside f1 (innermost frame)
	// and the `call_indirect` (0x11) opcode inside f0 (ancestor loop frame).
	find_opcode_off :: proc(body: []u8, base_bytes: []u8, target_op: u8) -> int {
		eoff, err := wasm.skip_locals(body)
		if err != .None { return -1 }
		r := wasm.reader_init(body[eoff:])
		for r.pos < len(r.data) {
			p := r.pos
			op, serr := wasm.step_instruction(&r)
			if serr != .None { return -1 }
			if op == target_op {
				return int(uintptr(raw_data(body)) - uintptr(raw_data(base_bytes))) + eoff + p
			}
		}
		return -1
	}
	f1_trap_off := find_opcode_off(ms.codes[1], shaken_bytes, 0x00)
	testing.expect(t, f1_trap_off > 0, "f1 must contain folded unreachable for cold call f2")

	f0_ci_off := find_opcode_off(ms.codes[0], shaken_bytes, 0x11)
	testing.expect(t, f0_ci_off > 0, "f0 must contain call_indirect")

	probes := []wasm.Verify_Probe{
		{func = 1, offset = f1_trap_off}, // innermost frame (what cmd_heal now probes)
		{func = 0, offset = f0_ci_off},   // ancestor frame (what cmd_heal now skips)
	}
	_, vreason := wasm.verify_shake(&orig, &ms, false, probes, shaken_bytes)
	defer delete(vreason)
	testing.expect_value(t, vreason, "")
	testing.expect(t, probes[0].found, "innermost probe must resolve")
	testing.expect(t, probes[1].found, "ancestor probe must resolve")

	inner_cands := wasm.heal_candidates(&orig, probes[0])
	defer delete(inner_cands)
	ancestor_cands := wasm.heal_candidates(&orig, probes[1])
	defer delete(ancestor_cands)

	// Innermost frame pinpoints ONLY f2 (1 candidate); ancestor call_indirect explodes to all 8!
	testing.expect_value(t, len(inner_cands), 1)
	testing.expect_value(t, inner_cands[0], u32(2))
	testing.expect(t, len(ancestor_cands) >= 6, "ancestor call_indirect would have exploded candidates")
}
