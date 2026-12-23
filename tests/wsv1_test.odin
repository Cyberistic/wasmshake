package wasmshake_tests

import "core:bytes"
import "core:strings"
import "core:testing"
import wasm "../src/wasm"

// Helper: build a minimal valid Wasm module with given types, functions (type_idx + body),
// exports, optional funcref table + active elem entries.
@(private = "file")
Wsv1_Test_Func :: struct {
	type_idx: u32,
	body:     []u8,
}

@(private = "file")
Wsv1_Test_Export :: struct {
	name:  string,
	kind:  wasm.Export_Kind,
	index: u32,
}

@(private = "file")
build_wsv1_test_wasm :: proc(
	types: [][]u8,
	funcs: []Wsv1_Test_Func,
	exports: []Wsv1_Test_Export,
	table_min: u32 = 0,
	elem_offset: i32 = 0,
	elem_funcs: []u32 = nil,
	allocator := context.allocator,
) -> []u8 {
	out := make([dynamic]u8, 0, 128, allocator)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
	sec := make([dynamic]u8, 0, 64, context.temp_allocator)

	// 1. Type
	clear(&sec)
	wasm.write_uleb32(&sec, u32(len(types)))
	for ty in types { wasm.write_bytes(&sec, ty) }
	wasm.write_section(&out, wasm.SECTION_TYPE, sec[:])

	// 3. Function
	clear(&sec)
	wasm.write_uleb32(&sec, u32(len(funcs)))
	for f in funcs { wasm.write_uleb32(&sec, f.type_idx) }
	wasm.write_section(&out, wasm.SECTION_FUNCTION, sec[:])

	// 4. Table
	if table_min > 0 {
		clear(&sec)
		wasm.write_uleb32(&sec, 1)
		wasm.write_byte(&sec, 0x70) // funcref
		wasm.write_byte(&sec, 0x00) // min only
		wasm.write_uleb32(&sec, table_min)
		wasm.write_section(&out, wasm.SECTION_TABLE, sec[:])
	}

	// 7. Export
	if len(exports) > 0 {
		clear(&sec)
		wasm.write_uleb32(&sec, u32(len(exports)))
		for ex in exports {
			wasm.write_name(&sec, ex.name)
			wasm.write_byte(&sec, u8(ex.kind))
			wasm.write_uleb32(&sec, ex.index)
		}
		wasm.write_section(&out, wasm.SECTION_EXPORT, sec[:])
	}

	// 9. Element
	if len(elem_funcs) > 0 {
		clear(&sec)
		wasm.write_uleb32(&sec, 1)
		wasm.write_uleb32(&sec, 0) // flags=0 active table 0
		wasm.write_byte(&sec, 0x41)
		wasm.write_sleb32(&sec, elem_offset)
		wasm.write_byte(&sec, 0x0B)
		wasm.write_uleb32(&sec, u32(len(elem_funcs)))
		for fi in elem_funcs { wasm.write_uleb32(&sec, fi) }
		wasm.write_section(&out, wasm.SECTION_ELEMENT, sec[:])
	}

	// 10. Code
	clear(&sec)
	wasm.write_uleb32(&sec, u32(len(funcs)))
	for f in funcs {
		wasm.write_uleb32(&sec, u32(len(f.body)))
		wasm.write_bytes(&sec, f.body)
	}
	wasm.write_section(&out, wasm.SECTION_CODE, sec[:])

	return out[:]
}

// ============================================================================
// Test 1: WSV1 binary codec round-trip, custom section attach/extract, OOM/corrupt guards
// ============================================================================

@(test)
test_wsv1_codec_roundtrip_and_oom_guards :: proc(t: ^testing.T) {
	icf_members := [?]u32{3, 4}
	dag_nodes := [?]wasm.Wsv1_Egraph_Node{
		{op = .Local_Get, a = 0},
		{op = .I32_Const, val = 8},
		{op = .I32_Mul, a = 0, b = 1},
		{op = .I32_Const, val = 3},
		{op = .I32_Shl, a = 0, b = 3},
	}
	dag_steps := [?]wasm.Wsv1_Egraph_Step{
		{rule = .MulPow2ToShl, lhs = 2, rhs = 4},
	}

	orig_cert := wasm.Wsv1_Cert{
		version = wasm.WSV1_VERSION,
		flags   = 0x0007,
		icf_classes = []wasm.Wsv1_Icf_Class{
			{rep_orig_func = 2, members_orig_funcs = icf_members[:]},
		},
		devirt_guards = []wasm.Wsv1_Devirt_Guard{
			{orig_func = 5, orig_off = 12, table_idx = 0, type_idx = 1, slot = 2, target_orig_func = 7},
		},
		opt_peepholes = []wasm.Wsv1_Opt_Peephole{
			{orig_func = 5, orig_start = 0, orig_end = 3, shaken_start = 0, shaken_end = 2, rule_id = .Tee_Drop_To_Set},
		},
		egraph_dags = []wasm.Wsv1_Egraph_Dag{
			{
				orig_func    = 6,
				orig_start   = 0,
				orig_end     = 5,
				shaken_start = 0,
				shaken_end   = 5,
				nodes        = dag_nodes[:],
				orig_root    = 2,
				shaken_root  = 4,
				steps        = dag_steps[:],
			},
		},
	}

	encoded := wasm.encode_wsv1_certificate(&orig_cert)
	defer delete(encoded)

	decoded, derr := wasm.decode_wsv1_certificate(encoded)
	testing.expect_value(t, derr, wasm.Error.None)
	defer wasm.wsv1_cert_destroy(&decoded)

	testing.expect_value(t, decoded.version, wasm.WSV1_VERSION)
	testing.expect_value(t, decoded.flags, u16(0x0007))
	testing.expect_value(t, len(decoded.icf_classes), 1)
	testing.expect_value(t, decoded.icf_classes[0].rep_orig_func, u32(2))
	testing.expect_value(t, len(decoded.icf_classes[0].members_orig_funcs), 2)
	testing.expect_value(t, decoded.icf_classes[0].members_orig_funcs[0], u32(3))
	testing.expect_value(t, decoded.icf_classes[0].members_orig_funcs[1], u32(4))

	testing.expect_value(t, len(decoded.devirt_guards), 1)
	testing.expect_value(t, decoded.devirt_guards[0].slot, u32(2))
	testing.expect_value(t, decoded.devirt_guards[0].target_orig_func, u32(7))

	testing.expect_value(t, len(decoded.opt_peepholes), 1)
	testing.expect_value(t, decoded.opt_peepholes[0].rule_id, wasm.Wsv1_Peephole_Rule.Tee_Drop_To_Set)

	testing.expect_value(t, len(decoded.egraph_dags), 1)
	testing.expect_value(t, len(decoded.egraph_dags[0].nodes), 5)
	testing.expect_value(t, len(decoded.egraph_dags[0].steps), 1)
	testing.expect_value(t, decoded.egraph_dags[0].steps[0].rule, wasm.Wsv1_Egraph_Rule.MulPow2ToShl)

	// Re-encode must be byte-identical (canonical format).
	reencoded := wasm.encode_wsv1_certificate(&decoded)
	defer delete(reencoded)
	testing.expect(t, bytes.equal(encoded, reencoded), "WSV1 re-encoding must be byte-identical")

	// Attach as custom section "wasmshake/verify/v1" and extract back via parse_module.
	types := [][]u8{{0x60, 0, 1, 0x7F}}
	funcs := []Wsv1_Test_Func{{type_idx = 0, body = []u8{0x00, 0x41, 0x01, 0x0B}}}
	exports := []Wsv1_Test_Export{{name = "f", kind = .Func, index = 0}}
	base_wasm := build_wsv1_test_wasm(types, funcs, exports)
	defer delete(base_wasm)

	attached, aerr := wasm.attach_wsv1_section(base_wasm, &orig_cert)
	testing.expect_value(t, aerr, wasm.Error.None)
	defer delete(attached)

	pm, perr := wasm.parse_module(attached)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&pm)

	extracted, found, eerr := wasm.extract_wsv1_section(&pm)
	testing.expect_value(t, eerr, wasm.Error.None)
	testing.expect(t, found, "attached WSV1 custom section must be found")
	defer wasm.wsv1_cert_destroy(&extracted)
	testing.expect_value(t, len(extracted.icf_classes), 1)
	testing.expect_value(t, len(extracted.egraph_dags), 1)

	// Corrupt headers & OOM-bomb payloads must fail cleanly without allocating huge buffers.
	_, err_bad_magic := wasm.decode_wsv1_certificate([]u8{'B', 'A', 'D', '!', 1, 0, 0, 0, 0})
	testing.expect_value(t, err_bad_magic, wasm.Error.Invalid_Magic)

	_, err_bad_ver := wasm.decode_wsv1_certificate([]u8{'W', 'S', 'V', '1', 99, 0, 0, 0, 0})
	testing.expect_value(t, err_bad_ver, wasm.Error.Unsupported_Version)

	// OOM bomb 1: record_count = 0xFFFFFFFF with 0 remaining bytes.
	oom_recs := []u8{'W', 'S', 'V', '1', 1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F}
	_, err_oom1 := wasm.decode_wsv1_certificate(oom_recs)
	testing.expect(t, err_oom1 != .None, "OOM record_count must be rejected")

	// OOM bomb 2: ICF record with members_count = 0xFFFFFFFF.
	oom_icf := []u8{'W', 'S', 'V', '1', 1, 0, 0, 0, 1, wasm.WSV1_REC_ICF_CLASS, 6, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F}
	_, err_oom2 := wasm.decode_wsv1_certificate(oom_icf)
	testing.expect(t, err_oom2 != .None, "OOM ICF member count must be rejected")

	// OOM bomb 3: E-graph DAG with nodes_count = 0xFFFFFFFF.
	oom_dag := []u8{'W', 'S', 'V', '1', 1, 0, 0, 0, 1, wasm.WSV1_REC_EGRAPH_DAG, 10, 0, 0, 1, 0, 1, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F}
	_, err_oom3 := wasm.decode_wsv1_certificate(oom_dag)
	testing.expect(t, err_oom3 != .None, "OOM egraph node count must be rejected")

	// Unknown record tag must fail closed.
	unknown_tag := []u8{'W', 'S', 'V', '1', 1, 0, 0, 0, 1, 0x7F, 0}
	_, err_unk := wasm.decode_wsv1_certificate(unknown_tag)
	testing.expect_value(t, err_unk, wasm.Error.Unsupported_Section)
}

// ============================================================================
// Test 2: `--icf=safe` accepted, `--icf=all` (address-taken) & tampered ICF rejected
// ============================================================================

@(test)
test_wsv1_icf_safe_accepted_and_all_or_tampered_rejected :: proc(t: ^testing.T) {
	// Module:
	//   t0 = () -> (i32)
	//   f0 (t0): identical body A (i32.const 42) — NOT address-taken
	//   f1 (t0): identical body A (i32.const 42) — NOT address-taken (will fold into f0 under --icf=safe!)
	//   f2 (t0): identical body B (i32.const 77) — IN TABLE slot 0 (address-taken!)
	//   f3 (t0): identical body B (i32.const 77) — IN TABLE slot 1 (address-taken! --icf=safe keeps distinct; --icf=all folds!)
	//   f4 (t0): different body C (i32.const 99) — NOT address-taken
	//   f5 (t0): exported "main": calls f0 + f1 + f4 + call_indirect(t0, table 0, slot 0) + call_indirect(t0, table 0, slot 1)
	types := [][]u8{{0x60, 0, 1, 0x7F}}
	body_a := []u8{0x00, 0x41, 42, 0x0B}
	body_b := []u8{0x00, 0x41, 77, 0x0B}
	body_c := []u8{0x00, 0x41, 99, 0x0B}
	body_main := []u8{
		0x00,
		0x10, 0, // call f0
		0x10, 1, // call f1
		0x6A,    // i32.add
		0x10, 4, // call f4
		0x6A,    // i32.add
		0x41, 0, 0x11, 0, 0, // call_indirect(t0, tbl 0) slot 0
		0x6A,
		0x41, 1, 0x11, 0, 0, // call_indirect(t0, tbl 0) slot 1
		0x6A,
		0x0B,
	}
	funcs := []Wsv1_Test_Func{
		{type_idx = 0, body = body_a},
		{type_idx = 0, body = body_a},
		{type_idx = 0, body = body_b},
		{type_idx = 0, body = body_b},
		{type_idx = 0, body = body_c},
		{type_idx = 0, body = body_main},
	}
	exports := []Wsv1_Test_Export{
		{name = "main", kind = .Func, index = 5},
	}
	orig_bytes := build_wsv1_test_wasm(types, funcs, exports, table_min = 2, elem_offset = 0, elem_funcs = []u32{2, 3})
	defer delete(orig_bytes)

	orig_mod, e1 := wasm.parse_module(orig_bytes)
	testing.expect_value(t, e1, wasm.Error.None)
	defer wasm.module_destroy(&orig_mod)

	// 2a. Real shake_module with icf_mode = .Safe
	safe_bytes, safe_rep, e2 := wasm.shake_module(&orig_mod, wasm.Shake_Options{icf_mode = .Safe})
	testing.expect_value(t, e2, wasm.Error.None)
	defer delete(safe_bytes)
	testing.expect(t, safe_rep.icf_folded_funcs >= 1, "expected --icf=safe to fold f1 into f0")

	safe_mod, e3 := wasm.parse_module(safe_bytes)
	testing.expect_value(t, e3, wasm.Error.None)
	defer wasm.module_destroy(&safe_mod)

	// Without cert -> must REJECT (non-injective function mapping).
	_, no_cert_reason := wasm.verify_shake_wsv1(&orig_mod, &safe_mod, nil)
	defer delete(no_cert_reason)
	testing.expect(t, no_cert_reason != "", "verify_shake_wsv1 without cert must reject ICF fold")

	// With build_icf_safe_cert -> must ACCEPT!
	safe_cert, ce := wasm.build_icf_safe_cert(&orig_mod, &safe_mod)
	testing.expect_value(t, ce, wasm.Error.None)
	defer wasm.wsv1_cert_destroy(&safe_cert)

	rep_ok, ok_reason := wasm.verify_shake_wsv1(&orig_mod, &safe_mod, &safe_cert)
	defer delete(ok_reason)
	testing.expect_value(t, ok_reason, "")
	testing.expect(t, rep_ok.icf_classes_verified >= 1, "expected >=1 verified ICF class")
	testing.expect(t, rep_ok.icf_members_verified >= 1, "expected >=1 verified ICF member")

	// 2b. Real shake_module with icf_mode = .All (folds address-taken f3 into f2!)
	all_bytes, all_rep, e4 := wasm.shake_module(&orig_mod, wasm.Shake_Options{icf_mode = .All})
	testing.expect_value(t, e4, wasm.Error.None)
	defer delete(all_bytes)
	testing.expect(t, all_rep.icf_folded_funcs >= 2, "expected --icf=all to fold both non-addr and addr-taken clones")

	all_mod, e5 := wasm.parse_module(all_bytes)
	testing.expect_value(t, e5, wasm.Error.None)
	defer wasm.module_destroy(&all_mod)

	// Forge a certificate claiming {rep=0, members=[1]} AND {rep=2, members=[3]}!
	forged_m1 := [?]u32{1}
	forged_m2 := [?]u32{3}
	forged_all_cert := wasm.Wsv1_Cert{
		version = wasm.WSV1_VERSION,
		icf_classes = []wasm.Wsv1_Icf_Class{
			{rep_orig_func = 0, members_orig_funcs = forged_m1[:]},
			{rep_orig_func = 2, members_orig_funcs = forged_m2[:]},
		},
	}
	_, all_reason := wasm.verify_shake_wsv1(&orig_mod, &all_mod, &forged_all_cert)
	defer delete(all_reason)
	testing.expect(t, all_reason != "", "verify_shake_wsv1 MUST REJECT --icf=all folding address-taken func")
	testing.expect(t, strings.contains(all_reason, "address-taken"), "rejection reason should cite address-taken")

	// 2c. Tampered ICF cert claiming f4 (different body: 99 vs 42) is a member of f0's class -> REJECT!
	tampered_m := [?]u32{1, 4}
	tampered_cert := wasm.Wsv1_Cert{
		version = wasm.WSV1_VERSION,
		icf_classes = []wasm.Wsv1_Icf_Class{
			{rep_orig_func = 0, members_orig_funcs = tampered_m[:]},
		},
	}
	_, tamp_reason := wasm.verify_shake_wsv1(&orig_mod, &safe_mod, &tampered_cert)
	defer delete(tamp_reason)
	testing.expect(t, tamp_reason != "", "verify_shake_wsv1 MUST REJECT tampered ICF member with different body")
}

// ============================================================================
// Test 3: Guarded `--devirt` accepted, `--devirt-unchecked` & wrong-slot rejected
// ============================================================================

@(test)
test_wsv1_devirt_guarded_accepted_and_unchecked_or_wrong_slot_rejected :: proc(t: ^testing.T) {
	// Module:
	//   t0 = (i32) -> (i32)
	//   t1 = (i32, i32) -> (i32)
	//   f0 (t0): target at closed table slot 2 -> (x + 10)
	//   f1 (t1): exported "dispatch(val, idx)": calls call_indirect(t0, table 0) with (val, idx)
	types := [][]u8{
		{0x60, 1, 0x7F, 1, 0x7F},       // t0: (i32)->(i32)
		{0x60, 2, 0x7F, 0x7F, 1, 0x7F}, // t1: (i32, i32)->(i32)
	}
	body_f0 := []u8{0x00, 0x20, 0, 0x41, 10, 0x6A, 0x0B}
	body_f1 := []u8{0x00, 0x20, 0, 0x20, 1, 0x11, 0, 0, 0x0B} // local.get 0; local.get 1; call_indirect t0 tbl0; end
	funcs := []Wsv1_Test_Func{
		{type_idx = 0, body = body_f0},
		{type_idx = 1, body = body_f1},
	}
	exports := []Wsv1_Test_Export{
		{name = "dispatch", kind = .Func, index = 1},
	}
	orig_bytes := build_wsv1_test_wasm(types, funcs, exports, table_min = 4, elem_offset = 2, elem_funcs = []u32{0})
	defer delete(orig_bytes)

	orig_mod, e1 := wasm.parse_module(orig_bytes)
	testing.expect_value(t, e1, wasm.Error.None)
	defer wasm.module_destroy(&orig_mod)

	// 3a. Real shake_module with devirt = true (guarded)
	dv_bytes, dv_rep, e2 := wasm.shake_module(&orig_mod, wasm.Shake_Options{devirt = true})
	testing.expect_value(t, e2, wasm.Error.None)
	defer delete(dv_bytes)
	testing.expect_value(t, dv_rep.devirt_sites, 1)

	dv_mod, e3 := wasm.parse_module(dv_bytes)
	testing.expect_value(t, e3, wasm.Error.None)
	defer wasm.module_destroy(&dv_mod)

	// Without cert -> REJECT
	_, no_cert_r := wasm.verify_shake_wsv1(&orig_mod, &dv_mod, nil)
	defer delete(no_cert_r)
	testing.expect(t, no_cert_r != "", "devirt without cert must reject")

	// With build_devirt_guard_cert -> ACCEPT!
	dv_cert, ce := wasm.build_devirt_guard_cert(&orig_mod, &dv_mod)
	testing.expect_value(t, ce, wasm.Error.None)
	defer wasm.wsv1_cert_destroy(&dv_cert)
	testing.expect_value(t, len(dv_cert.devirt_guards), 1)

	rep_ok, ok_r := wasm.verify_shake_wsv1(&orig_mod, &dv_mod, &dv_cert)
	defer delete(ok_r)
	testing.expect_value(t, ok_r, "")
	testing.expect_value(t, rep_ok.devirt_guards_verified, 1)

	// 3b. Real shake_module with devirt_unchecked = true -> MUST REJECT even with valid guard cert!
	unc_bytes, unc_rep, e4 := wasm.shake_module(&orig_mod, wasm.Shake_Options{devirt_unchecked = true})
	testing.expect_value(t, e4, wasm.Error.None)
	defer delete(unc_bytes)
	testing.expect_value(t, unc_rep.devirt_sites, 1)

	unc_mod, e5 := wasm.parse_module(unc_bytes)
	testing.expect_value(t, e5, wasm.Error.None)
	defer wasm.module_destroy(&unc_mod)

	_, unc_r := wasm.verify_shake_wsv1(&orig_mod, &unc_mod, &dv_cert)
	defer delete(unc_r)
	testing.expect(t, unc_r != "", "verify_shake_wsv1 MUST REJECT --devirt-unchecked")

	// 3c. Forged wrong-slot cert (claims slot 3 instead of slot 2) -> MUST REJECT!
	wrong_slot_cert := wasm.Wsv1_Cert{
		version = wasm.WSV1_VERSION,
		devirt_guards = []wasm.Wsv1_Devirt_Guard{
			{orig_func = 1, orig_off = 4, table_idx = 0, type_idx = 0, slot = 3, target_orig_func = 0},
		},
	}
	_, ws_r := wasm.verify_shake_wsv1(&orig_mod, &dv_mod, &wrong_slot_cert)
	defer delete(ws_r)
	testing.expect(t, ws_r != "", "verify_shake_wsv1 MUST REJECT wrong-slot devirt cert")

	// 3d. Tampered shaken guard checking wrong slot (slot 3 instead of 2) with honest cert -> MUST REJECT!
	tampered_dv_mod := dv_mod
	tampered_codes := make([dynamic][]u8, len(dv_mod.codes))
	defer delete(tampered_codes)
	copy(tampered_codes[:], dv_mod.codes[:])
	// f1 in dv_mod is index 1 (same order); patch `0x41 0x02` -> `0x41 0x03` in its body.
	patched_body := make([]u8, len(dv_mod.codes[1]))
	defer delete(patched_body)
	copy(patched_body, dv_mod.codes[1])
	patched := false
	for i in 0 ..< len(patched_body) - 1 {
		if patched_body[i] == 0x41 && patched_body[i + 1] == 0x02 {
			patched_body[i + 1] = 0x03
			patched = true
			break
		}
	}
	testing.expect(t, patched, "expected to find slot const 2 in devirt guard")
	tampered_codes[1] = patched_body
	tampered_dv_mod.codes = tampered_codes

	_, tdv_r := wasm.verify_shake_wsv1(&orig_mod, &tampered_dv_mod, &dv_cert)
	defer delete(tdv_r)
	testing.expect(t, tdv_r != "", "verify_shake_wsv1 MUST REJECT tampered guard checking wrong slot")

	// 3e. Multi-slot table (2 slots of same signature t0) -> MUST REJECT forged devirt cert!
	multi_bytes := build_wsv1_test_wasm(types, funcs, exports, table_min = 4, elem_offset = 1, elem_funcs = []u32{0, 0})
	defer delete(multi_bytes)
	multi_mod, e6 := wasm.parse_module(multi_bytes)
	testing.expect_value(t, e6, wasm.Error.None)
	defer wasm.module_destroy(&multi_mod)

	multi_cert := wasm.Wsv1_Cert{
		version = wasm.WSV1_VERSION,
		devirt_guards = []wasm.Wsv1_Devirt_Guard{
			{orig_func = 1, orig_off = 4, table_idx = 0, type_idx = 0, slot = 1, target_orig_func = 0},
		},
	}
	_, ms_r := wasm.verify_shake_wsv1(&multi_mod, &dv_mod, &multi_cert)
	defer delete(ms_r)
	testing.expect(t, ms_r != "", "verify_shake_wsv1 MUST REJECT devirt on multi-slot table")
}

// ============================================================================
// Test 4: `--opt` peephole rules accepted + forged/unsound peepholes rejected
// ============================================================================

@(test)
test_wsv1_opt_peepholes_accepted_and_forged_rejected :: proc(t: ^testing.T) {
	types := [][]u8{
		{0x60, 1, 0x7F, 1, 0x7F}, // t0: (i32) -> (i32)
	}
	exports := []Wsv1_Test_Export{
		{name = "f", kind = .Func, index = 0},
	}

	check_pair :: proc(
		types: [][]u8,
		exports: []Wsv1_Test_Export,
		orig_body: []u8,
		shaken_body: []u8,
		pp: wasm.Wsv1_Opt_Peephole,
	) -> (wasm.Wsv1_Verify_Report, string) {
		a_bytes := build_wsv1_test_wasm(types, []Wsv1_Test_Func{{type_idx = 0, body = orig_body}}, exports)
		defer delete(a_bytes)
		b_bytes := build_wsv1_test_wasm(types, []Wsv1_Test_Func{{type_idx = 0, body = shaken_body}}, exports)
		defer delete(b_bytes)
		am, _ := wasm.parse_module(a_bytes)
		defer wasm.module_destroy(&am)
		bm, _ := wasm.parse_module(b_bytes)
		defer wasm.module_destroy(&bm)
		cert := wasm.Wsv1_Cert{
			version       = wasm.WSV1_VERSION,
			opt_peepholes = []wasm.Wsv1_Opt_Peephole{pp},
		}
		return wasm.verify_shake_wsv1(&am, &bm, &cert)
	}

	// 4a. Tee_Drop_To_Set: `local.get 0; local.tee 0; drop; local.get 0; end` -> `local.get 0; local.set 0; local.get 0; end`
	{
		orig_b := []u8{0x00, 0x20, 0, 0x22, 0, 0x1A, 0x20, 0, 0x0B}
		shak_b := []u8{0x00, 0x20, 0, 0x21, 0, 0x20, 0, 0x0B}
		rep, r := check_pair(types, exports, orig_b, shak_b, wasm.Wsv1_Opt_Peephole{
			orig_func = 0, orig_start = 2, orig_end = 5, shaken_start = 2, shaken_end = 4, rule_id = .Tee_Drop_To_Set,
		})
		defer delete(r)
		testing.expect_value(t, r, "")
		testing.expect_value(t, rep.peepholes_verified, 1)
	}

	// 4b. Identity_Add0_Or0_Xor0_Sub0_Shl0_Shr0: `local.get 0; i32.const 0; i32.add; end` -> `local.get 0; end`
	{
		orig_b := []u8{0x00, 0x20, 0, 0x41, 0, 0x6A, 0x0B}
		shak_b := []u8{0x00, 0x20, 0, 0x0B}
		rep, r := check_pair(types, exports, orig_b, shak_b, wasm.Wsv1_Opt_Peephole{
			orig_func = 0, orig_start = 2, orig_end = 5, shaken_start = 2, shaken_end = 2, rule_id = .Identity_Add0_Or0_Xor0_Sub0_Shl0_Shr0,
		})
		defer delete(r)
		testing.expect_value(t, r, "")
		testing.expect_value(t, rep.peepholes_verified, 1)

		// Forged left-0 over stack-consuming op: `i32.const 0; i32.sub; i32.add -> i32.sub` MUST REJECT!
		bad_orig := []u8{0x00, 0x20, 0, 0x20, 0, 0x41, 0, 0x6B, 0x6A, 0x0B}
		bad_shak := []u8{0x00, 0x20, 0, 0x20, 0, 0x6B, 0x0B}
		_, r_bad := check_pair(types, exports, bad_orig, bad_shak, wasm.Wsv1_Opt_Peephole{
			orig_func = 0, orig_start = 4, orig_end = 8, shaken_start = 4, shaken_end = 5, rule_id = .Identity_Add0_Or0_Xor0_Sub0_Shl0_Shr0,
		})
		defer delete(r_bad)
		testing.expect(t, r_bad != "", "forged left-0 identity over stack-consuming i32.sub MUST be rejected")
	}

	// 4c. Drop_Const valid: `i32.const 7; drop; local.get 0; end` -> `local.get 0; end`
	{
		orig_b := []u8{0x00, 0x41, 7, 0x1A, 0x20, 0, 0x0B}
		shak_b := []u8{0x00, 0x20, 0, 0x0B}
		rep, r := check_pair(types, exports, orig_b, shak_b, wasm.Wsv1_Opt_Peephole{
			orig_func = 0, orig_start = 0, orig_end = 3, shaken_start = 0, shaken_end = 0, rule_id = .Drop_Const,
		})
		defer delete(r)
		testing.expect_value(t, r, "")
		testing.expect_value(t, rep.peepholes_verified, 1)
	}

	// 4d. Forged Drop_Const over trapping `i32.div_s; drop` -> MUST REJECT!
	{
		orig_b := []u8{0x00, 0x20, 0, 0x20, 0, 0x6D, 0x1A, 0x20, 0, 0x0B}
		shak_b := []u8{0x00, 0x20, 0, 0x20, 0, 0x20, 0, 0x0B}
		_, r := check_pair(types, exports, orig_b, shak_b, wasm.Wsv1_Opt_Peephole{
			orig_func = 0, orig_start = 4, orig_end = 6, shaken_start = 4, shaken_end = 4, rule_id = .Drop_Const,
		})
		defer delete(r)
		testing.expect(t, r != "", "forged Drop_Const over trapping i32.div_s MUST be rejected")
	}

	// 4e. Identity_Mul1 valid & forged (x * 2 -> x) rejected
	{
		orig_b := []u8{0x00, 0x20, 0, 0x41, 1, 0x6C, 0x0B}
		shak_b := []u8{0x00, 0x20, 0, 0x0B}
		rep, r := check_pair(types, exports, orig_b, shak_b, wasm.Wsv1_Opt_Peephole{
			orig_func = 0, orig_start = 2, orig_end = 5, shaken_start = 2, shaken_end = 2, rule_id = .Identity_Mul1,
		})
		defer delete(r)
		testing.expect_value(t, r, "")
		testing.expect_value(t, rep.peepholes_verified, 1)

		bad_orig := []u8{0x00, 0x20, 0, 0x41, 2, 0x6C, 0x0B}
		_, r_bad := check_pair(types, exports, bad_orig, shak_b, wasm.Wsv1_Opt_Peephole{
			orig_func = 0, orig_start = 2, orig_end = 5, shaken_start = 2, shaken_end = 2, rule_id = .Identity_Mul1,
		})
		defer delete(r_bad)
		testing.expect(t, r_bad != "", "forged Identity_Mul1 on x * 2 MUST be rejected")
	}

	// 4f. Void_Untargeted_Block_Collapse valid (with outer branch depth adjustment) & targeted block rejected!
	{
		// block (void)  block (void)  local.get 0; br_if 1  end  end; local.get 0; end
		// Collapsing inner untargeted void block turns `br_if 1` -> `br_if 0`!
		orig_b := []u8{0x00, 0x02, 0x40, 0x02, 0x40, 0x20, 0, 0x0D, 1, 0x0B, 0x0B, 0x20, 0, 0x0B}
		shak_b := []u8{0x00, 0x02, 0x40, 0x20, 0, 0x0D, 0, 0x0B, 0x20, 0, 0x0B}
		rep, r := check_pair(types, exports, orig_b, shak_b, wasm.Wsv1_Opt_Peephole{
			orig_func = 0, orig_start = 2, orig_end = 9, shaken_start = 2, shaken_end = 6, rule_id = .Void_Untargeted_Block_Collapse,
		})
		defer delete(r)
		testing.expect_value(t, r, "")
		testing.expect_value(t, rep.peepholes_verified, 1)

		// Targeted block: `block (void) local.get 0; br_if 0 end` -> MUST REJECT!
		tgt_orig := []u8{0x00, 0x02, 0x40, 0x20, 0, 0x0D, 0, 0x0B, 0x20, 0, 0x0B}
		tgt_shak := []u8{0x00, 0x20, 0, 0x0D, 0, 0x20, 0, 0x0B}
		_, r_tgt := check_pair(types, exports, tgt_orig, tgt_shak, wasm.Wsv1_Opt_Peephole{
			orig_func = 0, orig_start = 0, orig_end = 7, shaken_start = 0, shaken_end = 4, rule_id = .Void_Untargeted_Block_Collapse,
		})
		defer delete(r_tgt)
		testing.expect(t, r_tgt != "", "forged Void_Untargeted_Block_Collapse on targeted block MUST be rejected")
	}

	// 4g. Double_Eqz_Bool valid (on bool producer `i32.eq`) & forged on non-bool (`local.get 0`) rejected!
	{
		orig_b := []u8{0x00, 0x20, 0, 0x41, 5, 0x46, 0x45, 0x45, 0x0B}
		shak_b := []u8{0x00, 0x20, 0, 0x41, 5, 0x46, 0x0B}
		rep, r := check_pair(types, exports, orig_b, shak_b, wasm.Wsv1_Opt_Peephole{
			orig_func = 0, orig_start = 4, orig_end = 7, shaken_start = 4, shaken_end = 5, rule_id = .Double_Eqz_Bool,
		})
		defer delete(r)
		testing.expect_value(t, r, "")
		testing.expect_value(t, rep.peepholes_verified, 1)

		// Forged on arbitrary i32 local.get 0 -> MUST REJECT! (eqz(eqz(5)) == 1 != 5)
		bad_orig := []u8{0x00, 0x20, 0, 0x45, 0x45, 0x0B}
		bad_shak := []u8{0x00, 0x20, 0, 0x0B}
		_, r_bad := check_pair(types, exports, bad_orig, bad_shak, wasm.Wsv1_Opt_Peephole{
			orig_func = 0, orig_start = 0, orig_end = 4, shaken_start = 0, shaken_end = 2, rule_id = .Double_Eqz_Bool,
		})
		defer delete(r_bad)
		testing.expect(t, r_bad != "", "forged Double_Eqz_Bool on non-boolean local.get MUST be rejected")
	}

	// 4h. Local_Set_Get_To_Tee valid & forged mismatched local rejected
	{
		orig_b := []u8{0x00, 0x20, 0, 0x21, 0, 0x20, 0, 0x0B}
		shak_b := []u8{0x00, 0x20, 0, 0x22, 0, 0x0B}
		rep, r := check_pair(types, exports, orig_b, shak_b, wasm.Wsv1_Opt_Peephole{
			orig_func = 0, orig_start = 2, orig_end = 6, shaken_start = 2, shaken_end = 4, rule_id = .Local_Set_Get_To_Tee,
		})
		defer delete(r)
		testing.expect_value(t, r, "")
		testing.expect_value(t, rep.peepholes_verified, 1)
	}
}

// ============================================================================
// Test 5: `--superopt` FMCAD '22 proof DAGs accepted + forged/unsound DAGs rejected
// ============================================================================

@(test)
test_wsv1_egraph_dag_accepted_and_forged_rejected :: proc(t: ^testing.T) {
	types := [][]u8{
		{0x60, 2, 0x7F, 0x7F, 1, 0x7F}, // t0: (i32, i32) -> (i32)
	}
	exports := []Wsv1_Test_Export{
		{name = "f", kind = .Func, index = 0},
	}

	check_dag :: proc(
		types: [][]u8,
		exports: []Wsv1_Test_Export,
		orig_body: []u8,
		shaken_body: []u8,
		dag: wasm.Wsv1_Egraph_Dag,
	) -> (wasm.Wsv1_Verify_Report, string) {
		a_bytes := build_wsv1_test_wasm(types, []Wsv1_Test_Func{{type_idx = 0, body = orig_body}}, exports)
		defer delete(a_bytes)
		b_bytes := build_wsv1_test_wasm(types, []Wsv1_Test_Func{{type_idx = 0, body = shaken_body}}, exports)
		defer delete(b_bytes)
		am, _ := wasm.parse_module(a_bytes)
		defer wasm.module_destroy(&am)
		bm, _ := wasm.parse_module(b_bytes)
		defer wasm.module_destroy(&bm)
		cert := wasm.Wsv1_Cert{
			version     = wasm.WSV1_VERSION,
			egraph_dags = []wasm.Wsv1_Egraph_Dag{dag},
		}
		return wasm.verify_shake_wsv1(&am, &bm, &cert)
	}

	// 5a. Valid: `x * 8 -> x << 3` (MulPow2ToShl)
	{
		orig_b := []u8{0x00, 0x20, 0, 0x41, 8, 0x6C, 0x0B}
		shak_b := []u8{0x00, 0x20, 0, 0x41, 3, 0x74, 0x0B}
		nodes := [?]wasm.Wsv1_Egraph_Node{
			{op = .Local_Get, a = 0},
			{op = .I32_Const, val = 8},
			{op = .I32_Mul, a = 0, b = 1},
			{op = .I32_Const, val = 3},
			{op = .I32_Shl, a = 0, b = 3},
		}
		steps := [?]wasm.Wsv1_Egraph_Step{
			{rule = .MulPow2ToShl, lhs = 2, rhs = 4},
		}
		rep, r := check_dag(types, exports, orig_b, shak_b, wasm.Wsv1_Egraph_Dag{
			orig_func = 0, orig_start = 0, orig_end = 5, shaken_start = 0, shaken_end = 5,
			nodes = nodes[:], orig_root = 2, shaken_root = 4, steps = steps[:],
		})
		defer delete(r)
		testing.expect_value(t, r, "")
		testing.expect_value(t, rep.egraph_dags_verified, 1)
		testing.expect_value(t, rep.egraph_steps_verified, 1)
	}

	// 5b. Valid: `(x ^ x) -> 0` (XorSelf)
	{
		orig_b := []u8{0x00, 0x20, 0, 0x20, 0, 0x73, 0x0B}
		shak_b := []u8{0x00, 0x41, 0, 0x0B}
		nodes := [?]wasm.Wsv1_Egraph_Node{
			{op = .Local_Get, a = 0},
			{op = .I32_Xor, a = 0, b = 0},
			{op = .I32_Const, val = 0},
		}
		steps := [?]wasm.Wsv1_Egraph_Step{
			{rule = .XorSelf, lhs = 1, rhs = 2},
		}
		rep, r := check_dag(types, exports, orig_b, shak_b, wasm.Wsv1_Egraph_Dag{
			orig_func = 0, orig_start = 0, orig_end = 5, shaken_start = 0, shaken_end = 2,
			nodes = nodes[:], orig_root = 1, shaken_root = 2, steps = steps[:],
		})
		defer delete(r)
		testing.expect_value(t, r, "")
		testing.expect_value(t, rep.egraph_dags_verified, 1)
	}

	// 5c. Valid multi-step DAG: `(x + 0) * 8 -> x << 3` (AddZero + Congruence + MulPow2ToShl)
	{
		orig_b := []u8{0x00, 0x20, 0, 0x41, 0, 0x6A, 0x41, 8, 0x6C, 0x0B}
		shak_b := []u8{0x00, 0x20, 0, 0x41, 3, 0x74, 0x0B}
		nodes := [?]wasm.Wsv1_Egraph_Node{
			{op = .Local_Get, a = 0},       // 0: x
			{op = .I32_Const, val = 0},     // 1: 0
			{op = .I32_Add, a = 0, b = 1},  // 2: x + 0
			{op = .I32_Const, val = 8},     // 3: 8
			{op = .I32_Mul, a = 2, b = 3},  // 4: (x + 0) * 8
			{op = .I32_Mul, a = 0, b = 3},  // 5: x * 8
			{op = .I32_Const, val = 3},     // 6: 3
			{op = .I32_Shl, a = 0, b = 6},  // 7: x << 3
		}
		steps := [?]wasm.Wsv1_Egraph_Step{
			{rule = .AddZero, lhs = 2, rhs = 0},
			{rule = .Congruence, lhs = 4, rhs = 5},
			{rule = .MulPow2ToShl, lhs = 5, rhs = 7},
		}
		rep, r := check_dag(types, exports, orig_b, shak_b, wasm.Wsv1_Egraph_Dag{
			orig_func = 0, orig_start = 0, orig_end = 8, shaken_start = 0, shaken_end = 5,
			nodes = nodes[:], orig_root = 4, shaken_root = 7, steps = steps[:],
		})
		defer delete(r)
		testing.expect_value(t, r, "")
		testing.expect_value(t, rep.egraph_steps_verified, 3)
	}

	// 5d. Valid wrapping two's-complement ConstFold: `10 + 20 -> 30`
	{
		orig_b := []u8{0x00, 0x41, 10, 0x41, 20, 0x6A, 0x0B}
		shak_b := []u8{0x00, 0x41, 30, 0x0B}
		nodes := [?]wasm.Wsv1_Egraph_Node{
			{op = .I32_Const, val = 10},
			{op = .I32_Const, val = 20},
			{op = .I32_Add, a = 0, b = 1},
			{op = .I32_Const, val = 30},
		}
		steps := [?]wasm.Wsv1_Egraph_Step{
			{rule = .ConstFold, lhs = 2, rhs = 3},
		}
		rep, r := check_dag(types, exports, orig_b, shak_b, wasm.Wsv1_Egraph_Dag{
			orig_func = 0, orig_start = 0, orig_end = 5, shaken_start = 0, shaken_end = 2,
			nodes = nodes[:], orig_root = 2, shaken_root = 3, steps = steps[:],
		})
		defer delete(r)
		testing.expect_value(t, r, "")
		testing.expect_value(t, rep.egraph_dags_verified, 1)
	}

	// 5e. FORGED: `x * 3 -> x << 1` claimed via MulPow2ToShl -> MUST REJECT!
	{
		orig_b := []u8{0x00, 0x20, 0, 0x41, 3, 0x6C, 0x0B}
		shak_b := []u8{0x00, 0x20, 0, 0x41, 1, 0x74, 0x0B}
		nodes := [?]wasm.Wsv1_Egraph_Node{
			{op = .Local_Get, a = 0},
			{op = .I32_Const, val = 3},
			{op = .I32_Mul, a = 0, b = 1},
			{op = .I32_Const, val = 1},
			{op = .I32_Shl, a = 0, b = 3},
		}
		steps := [?]wasm.Wsv1_Egraph_Step{
			{rule = .MulPow2ToShl, lhs = 2, rhs = 4},
		}
		_, r := check_dag(types, exports, orig_b, shak_b, wasm.Wsv1_Egraph_Dag{
			orig_func = 0, orig_start = 0, orig_end = 5, shaken_start = 0, shaken_end = 5,
			nodes = nodes[:], orig_root = 2, shaken_root = 4, steps = steps[:],
		})
		defer delete(r)
		testing.expect(t, r != "", "forged `x * 3 -> x << 1` MUST be rejected")
	}

	// 5f. FORGED: `x - y -> y - x` claimed via Comm -> MUST REJECT!
	{
		orig_b := []u8{0x00, 0x20, 0, 0x20, 1, 0x6B, 0x0B}
		shak_b := []u8{0x00, 0x20, 1, 0x20, 0, 0x6B, 0x0B}
		nodes := [?]wasm.Wsv1_Egraph_Node{
			{op = .Local_Get, a = 0},
			{op = .Local_Get, a = 1},
			{op = .I32_Sub, a = 0, b = 1},
			{op = .I32_Sub, a = 1, b = 0},
		}
		steps := [?]wasm.Wsv1_Egraph_Step{
			{rule = .Comm, lhs = 2, rhs = 3},
		}
		_, r := check_dag(types, exports, orig_b, shak_b, wasm.Wsv1_Egraph_Dag{
			orig_func = 0, orig_start = 0, orig_end = 5, shaken_start = 0, shaken_end = 5,
			nodes = nodes[:], orig_root = 2, shaken_root = 3, steps = steps[:],
		})
		defer delete(r)
		testing.expect(t, r != "", "forged `x - y -> y - x` via Comm MUST be rejected")
	}

	// 5g. FORGED: `0 - x -> x` claimed via SubZero -> MUST REJECT!
	{
		orig_b := []u8{0x00, 0x41, 0, 0x20, 0, 0x6B, 0x0B}
		shak_b := []u8{0x00, 0x20, 0, 0x0B}
		nodes := [?]wasm.Wsv1_Egraph_Node{
			{op = .I32_Const, val = 0},
			{op = .Local_Get, a = 0},
			{op = .I32_Sub, a = 0, b = 1},
		}
		steps := [?]wasm.Wsv1_Egraph_Step{
			{rule = .SubZero, lhs = 2, rhs = 1},
		}
		_, r := check_dag(types, exports, orig_b, shak_b, wasm.Wsv1_Egraph_Dag{
			orig_func = 0, orig_start = 0, orig_end = 5, shaken_start = 0, shaken_end = 2,
			nodes = nodes[:], orig_root = 2, shaken_root = 1, steps = steps[:],
		})
		defer delete(r)
		testing.expect(t, r != "", "forged `0 - x -> x` via SubZero MUST be rejected")
	}

	// 5h. FORGED: wrong ConstFold (`10 + 20 -> 31`) -> MUST REJECT!
	{
		orig_b := []u8{0x00, 0x41, 10, 0x41, 20, 0x6A, 0x0B}
		shak_b := []u8{0x00, 0x41, 31, 0x0B}
		nodes := [?]wasm.Wsv1_Egraph_Node{
			{op = .I32_Const, val = 10},
			{op = .I32_Const, val = 20},
			{op = .I32_Add, a = 0, b = 1},
			{op = .I32_Const, val = 31},
		}
		steps := [?]wasm.Wsv1_Egraph_Step{
			{rule = .ConstFold, lhs = 2, rhs = 3},
		}
		_, r := check_dag(types, exports, orig_b, shak_b, wasm.Wsv1_Egraph_Dag{
			orig_func = 0, orig_start = 0, orig_end = 5, shaken_start = 0, shaken_end = 2,
			nodes = nodes[:], orig_root = 2, shaken_root = 3, steps = steps[:],
		})
		defer delete(r)
		testing.expect(t, r != "", "forged wrong ConstFold (10 + 20 -> 31) MUST be rejected")
	}

	// 5i. Valid Stack_Slot leftmost rewrite (`<slot> * 8 -> <slot> << 3`) AND drop-eliminated Stack_Slot (`<slot> * 0 -> drop; 0`)!
	{
		// body: local.get 0; [i32.const 8; i32.mul] -> local.get 0; [i32.const 3; i32.shl]
		orig_b := []u8{0x00, 0x20, 0, 0x41, 8, 0x6C, 0x0B}
		shak_b := []u8{0x00, 0x20, 0, 0x41, 3, 0x74, 0x0B}
		nodes := [?]wasm.Wsv1_Egraph_Node{
			{op = .Stack_Slot},
			{op = .I32_Const, val = 8},
			{op = .I32_Mul, a = 0, b = 1},
			{op = .I32_Const, val = 3},
			{op = .I32_Shl, a = 0, b = 3},
		}
		steps := [?]wasm.Wsv1_Egraph_Step{
			{rule = .MulPow2ToShl, lhs = 2, rhs = 4},
		}
		rep, r := check_dag(types, exports, orig_b, shak_b, wasm.Wsv1_Egraph_Dag{
			orig_func = 0, orig_start = 2, orig_end = 5, shaken_start = 2, shaken_end = 5,
			nodes = nodes[:], orig_root = 2, shaken_root = 4, steps = steps[:],
		})
		defer delete(r)
		testing.expect_value(t, r, "")
		testing.expect_value(t, rep.egraph_dags_verified, 1)

		// body: local.get 0; [i32.const 0; i32.mul] -> local.get 0; [drop; i32.const 0]
		orig_z := []u8{0x00, 0x20, 0, 0x41, 0, 0x6C, 0x0B}
		shak_z := []u8{0x00, 0x20, 0, 0x1A, 0x41, 0, 0x0B}
		nodes_z := [?]wasm.Wsv1_Egraph_Node{
			{op = .Stack_Slot},
			{op = .I32_Const, val = 0},
			{op = .I32_Mul, a = 0, b = 1},
		}
		steps_z := [?]wasm.Wsv1_Egraph_Step{
			{rule = .MulZero, lhs = 2, rhs = 1},
		}
		rep_z, rz := check_dag(types, exports, orig_z, shak_z, wasm.Wsv1_Egraph_Dag{
			orig_func = 0, orig_start = 2, orig_end = 5, shaken_start = 2, shaken_end = 5,
			nodes = nodes_z[:], orig_root = 2, shaken_root = 1, steps = steps_z[:],
		})
		defer delete(rz)
		testing.expect_value(t, rz, "")
		testing.expect_value(t, rep_z.egraph_dags_verified, 1)
	}
}
