package wasmshake_tests

import "core:bytes"
import "core:os"
import "core:testing"
import wasm "../src/wasm"

@(test)
test_leb128_codecs :: proc(t: ^testing.T) {
	// u32 round-trip boundaries
	u32_cases := [?]u32{0, 1, 63, 64, 127, 128, 16383, 16384, 0x0fffffff, 0xffffffff}
	for v in u32_cases {
		buf := make([dynamic]u8)
		defer delete(buf)
		wasm.write_uleb32(&buf, v)
		r := wasm.reader_init(buf[:])
		got, err := wasm.read_uleb32(&r)
		testing.expect_value(t, err, wasm.Error.None)
		testing.expect_value(t, got, v)
		testing.expect_value(t, r.pos, len(buf))
	}

	// s33 blocktype exact encodings:
	// -64 => 0x40 (empty), -1 => 0x7F (i32), 64 => 0xC0 0x00, 127 => 0xFF 0x00
	s33_check :: proc(t: ^testing.T, val: i64, expected: []u8) {
		buf := make([dynamic]u8)
		defer delete(buf)
		wasm.write_sleb33(&buf, val)
		testing.expect(t, bytes.equal(buf[:], expected), "s33 encoding mismatch")
		r := wasm.reader_init(buf[:])
		got, err := wasm.read_sleb33(&r)
		testing.expect_value(t, err, wasm.Error.None)
		testing.expect_value(t, got, val)
	}
	s33_check(t, -64, []u8{0x40})
	s33_check(t, -1,  []u8{0x7F})
	s33_check(t, 0,   []u8{0x00})
	s33_check(t, 63,  []u8{0x3F})
	s33_check(t, 64,  []u8{0xC0, 0x00})
	s33_check(t, 127, []u8{0xFF, 0x00})
	s33_check(t, 128, []u8{0x80, 0x01})

	// Reject overlong / overflow LEB128
	overlong := []u8{0x80, 0x80, 0x80, 0x80, 0x10} // bit 32 set -> overflow for u32
	r_ov := wasm.reader_init(overlong)
	_, err_ov := wasm.read_uleb32(&r_ov)
	testing.expect_value(t, err_ov, wasm.Error.LEB_Overflow)

	// Reject truncated LEB128
	trunc := []u8{0x80}
	r_tr := wasm.reader_init(trunc)
	_, err_tr := wasm.read_uleb32(&r_tr)
	testing.expect_value(t, err_tr, wasm.Error.Unexpected_EOF)
}

@(test)
test_malformed_modules :: proc(t: ^testing.T) {
	// Bad magic
	_, e1 := wasm.parse_module([]u8{0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00})
	testing.expect_value(t, e1, wasm.Error.Invalid_Magic)

	// Component model version header rejected
	_, e2 := wasm.parse_module([]u8{0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00})
	testing.expect_value(t, e2, wasm.Error.Unsupported_Version)

	// Truncated header
	_, e3 := wasm.parse_module([]u8{0x00, 0x61, 0x73})
	testing.expect_value(t, e3, wasm.Error.Unexpected_EOF)

	// Out-of-order sections (Function 3 before Type 1)
	bad_order := []u8{
		0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
		3, 1, 0, // Function (0)
		1, 1, 0, // Type (0)
	}
	_, e4 := wasm.parse_module(bad_order)
	testing.expect_value(t, e4, wasm.Error.Invalid_Section_Order)

	// Func/Code count mismatch (1 func, 0 code bodies)
	mismatch := []u8{
		0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
		1, 4, 1, 0x60, 0, 0, // 1 type ()->()
		3, 2, 1, 0,          // 1 func of type 0
		10, 1, 0,            // 0 code bodies
	}
	_, e5 := wasm.parse_module(mismatch)
	testing.expect_value(t, e5, wasm.Error.Func_Code_Count_Mismatch)

	// DataCount mismatch (DataCount=2, Data=0)
	dc_mismatch := []u8{
		0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
		12, 1, 2, // DataCount = 2
	}
	_, e6 := wasm.parse_module(dc_mismatch)
	testing.expect_value(t, e6, wasm.Error.DataCount_Mismatch)
}

// Helper: build a synthetic Wasm module containing:
// - Types: t0=()->(i32), t1=(i32)->(i32), t2=()->() (dup of unused), t3=()->(i32) (struct dup of t0)
// - Imports: f0 = env.dead_imp (t2), f1 = env.live_imp (t0)
// - Defined funcs:
//     f2 (t0): calls f1 (live_imp), returns i32
//     f3 (t0): dead helper calling f0 (dead_imp)
//     f4 (t1): table slot 1 — signature (i32)->(i32), called via call_indirect by f6
//     f5 (t2): table slot 2 — signature ()->(), NEVER called via call_indirect!
//     f6 (t0): exported "run": calls f2 + call_indirect(t1, table 0) with slot 1 + reads g1
//     f7 (t0): exported "dead_export": calls f3
// - Globals: g0 (dead), g1 (live, read by f6)
// - Table 0: min=4 funcref; active elem flags=0 offset=1: [f4, f5, f4]
// - Memory 0: min=1; DataCount=2; d0=active(off=0,"hi"), d1=passive("unused")
// - Custom "name" section naming f2..f7
@(private="file")
build_synthetic_module :: proc(allocator := context.allocator) -> []u8 {
	context.allocator = allocator
	out := make([dynamic]u8)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
	sec := make([dynamic]u8)
	defer delete(sec)

	// 1. Type: 4 types (t0=()->i32, t1=(i32)->i32, t2=()->(), t3=()->i32 dup)
	clear(&sec)
	wasm.write_uleb32(&sec, 4)
	wasm.write_bytes(&sec, []u8{0x60, 0, 1, 0x7F})       // t0
	wasm.write_bytes(&sec, []u8{0x60, 1, 0x7F, 1, 0x7F}) // t1
	wasm.write_bytes(&sec, []u8{0x60, 0, 0})             // t2
	wasm.write_bytes(&sec, []u8{0x60, 0, 1, 0x7F})       // t3 (dup of t0)
	wasm.write_section(&out, wasm.SECTION_TYPE, sec[:])

	// 2. Import: f0=env.dead_imp (t2), f1=env.live_imp (t0)
	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_name(&sec, "env"); wasm.write_name(&sec, "dead_imp"); wasm.write_byte(&sec, 0); wasm.write_uleb32(&sec, 2)
	wasm.write_name(&sec, "env"); wasm.write_name(&sec, "live_imp"); wasm.write_byte(&sec, 0); wasm.write_uleb32(&sec, 0)
	wasm.write_section(&out, wasm.SECTION_IMPORT, sec[:])

	// 3. Function: f2(t0), f3(t3), f4(t1), f5(t2), f6(t0), f7(t0)
	clear(&sec)
	wasm.write_uleb32(&sec, 6)
	for ti in ([?]u32{0, 3, 1, 2, 0, 0}) { wasm.write_uleb32(&sec, ti) }
	wasm.write_section(&out, wasm.SECTION_FUNCTION, sec[:])

	// 4. Table: 1 funcref table, min=4
	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_bytes(&sec, []u8{0x70, 0x00, 4})
	wasm.write_section(&out, wasm.SECTION_TABLE, sec[:])

	// 5. Memory: 1 mem, min=1
	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_bytes(&sec, []u8{0x00, 1})
	wasm.write_section(&out, wasm.SECTION_MEMORY, sec[:])

	// 6. Global: g0 (dead, i32=10), g1 (live, i32=7)
	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_bytes(&sec, []u8{0x7F, 0x00, 0x41, 10, 0x0B})
	wasm.write_bytes(&sec, []u8{0x7F, 0x00, 0x41, 7, 0x0B})
	wasm.write_section(&out, wasm.SECTION_GLOBAL, sec[:])

	// 7. Export: memory, run=f6, dead_export=f7
	clear(&sec)
	wasm.write_uleb32(&sec, 3)
	wasm.write_name(&sec, "memory");      wasm.write_byte(&sec, 2); wasm.write_uleb32(&sec, 0)
	wasm.write_name(&sec, "run");         wasm.write_byte(&sec, 0); wasm.write_uleb32(&sec, 6)
	wasm.write_name(&sec, "dead_export"); wasm.write_byte(&sec, 0); wasm.write_uleb32(&sec, 7)
	wasm.write_section(&out, wasm.SECTION_EXPORT, sec[:])

	// 9. Element: flags=0, offset=1, [f4, f5, f4] (slots 1, 2, 3)
	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_uleb32(&sec, 0)
	wasm.write_bytes(&sec, []u8{0x41, 1, 0x0B})
	wasm.write_uleb32(&sec, 3)
	wasm.write_uleb32(&sec, 4)
	wasm.write_uleb32(&sec, 5)
	wasm.write_uleb32(&sec, 4)
	wasm.write_section(&out, wasm.SECTION_ELEMENT, sec[:])

	// 12. DataCount = 2
	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_section(&out, wasm.SECTION_DATA_COUNT, sec[:])

	// 10. Code: 6 bodies
	write_body :: proc(s: ^[dynamic]u8, instrs: []u8) {
		wasm.write_uleb32(s, u32(1 + len(instrs)))
		wasm.write_byte(s, 0) // 0 locals
		wasm.write_bytes(s, instrs)
	}
	clear(&sec)
	wasm.write_uleb32(&sec, 6)
	// f2: call f1; end
	write_body(&sec, []u8{0x10, 1, 0x0B})
	// f3: call f0; i32.const 99; end
	write_body(&sec, []u8{0x10, 0, 0x41, 99, 0x0B})
	// f4: local.get 0; i32.const 1; i32.add; end
	write_body(&sec, []u8{0x20, 0, 0x41, 1, 0x6A, 0x0B})
	// f5: call f0; end
	write_body(&sec, []u8{0x10, 0, 0x0B})
	// f6 (run): call f2; global.get 1; i32.add; i32.const 1; call_indirect t1 tbl0; end
	write_body(&sec, []u8{0x10, 2, 0x23, 1, 0x6A, 0x41, 1, 0x11, 1, 0, 0x0B})
	// f7 (dead_export): call f3; end
	write_body(&sec, []u8{0x10, 3, 0x0B})
	wasm.write_section(&out, wasm.SECTION_CODE, sec[:])

	// 11. Data: d0 active("hi"), d1 passive("unused")
	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_uleb32(&sec, 0); wasm.write_bytes(&sec, []u8{0x41, 0, 0x0B}); wasm.write_uleb32(&sec, 2); wasm.write_bytes(&sec, []u8{'h', 'i'})
	wasm.write_uleb32(&sec, 1); wasm.write_uleb32(&sec, 6); wasm.write_bytes(&sec, []u8{'u', 'n', 'u', 's', 'e', 'd'})
	wasm.write_section(&out, wasm.SECTION_DATA, sec[:])

	// 0. Custom "name" section (subsection 1: func names)
	clear(&sec)
	wasm.write_name(&sec, "name")
	sub := make([dynamic]u8)
	defer delete(sub)
	wasm.write_uleb32(&sub, 4)
	wasm.write_uleb32(&sub, 2); wasm.write_name(&sub, "helper_live")
	wasm.write_uleb32(&sub, 3); wasm.write_name(&sub, "helper_dead")
	wasm.write_uleb32(&sub, 4); wasm.write_name(&sub, "cb_inc")
	wasm.write_uleb32(&sub, 6); wasm.write_name(&sub, "run")
	wasm.write_byte(&sec, 1)
	wasm.write_uleb32(&sec, u32(len(sub)))
	wasm.write_bytes(&sec, sub[:])
	wasm.write_section(&out, wasm.SECTION_CUSTOM, sec[:])

	return out[:]
}

@(test)
test_shake_sig_filtered_sparse_and_trap_stub :: proc(t: ^testing.T) {
	raw := build_synthetic_module()
	defer delete(raw)

	m, err := wasm.parse_module(raw)
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)
	testing.expect_value(t, len(m.func_names), 4)

	// 1. Shake keeping only "run" with signature-filtered sparse elem splitting.
	out_sparse, rep_s, serr := wasm.shake_module(&m, wasm.Shake_Options{
		exports               = []string{"run"},
		prune_indirect_by_sig = true,
		keep_memory_export    = true,
		strip_custom          = false,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(out_sparse)

	// f0 (dead_imp) pruned, f1 (live_imp) kept!
	testing.expect_value(t, rep_s.kept_func_imports, 1)
	// f2, f4, f6 kept; f3, f5, f7 pruned!
	testing.expect_value(t, rep_s.kept_funcs, 3)
	// g0 pruned, g1 kept!
	testing.expect_value(t, rep_s.kept_globals, 1)
	// t0 & t1 kept (t2 unused, t3 deduped with t0)
	testing.expect_value(t, rep_s.kept_types, 2)
	// Passive unused data segment d1 pruned; active d0 kept!
	testing.expect_value(t, rep_s.kept_datas, 1)
	// Table slot 2 (f5) pruned via sparse splitting -> 2 sparse segments (offset 1 and offset 3)!
	testing.expect_value(t, rep_s.pruned_table_slots, 1)
	testing.expect_value(t, rep_s.sparse_elem_segments, 2)
	testing.expect_value(t, rep_s.used_trap_stub, false)

	// Re-parse output and verify DataCount, sparse elem offsets, and remapped name section!
	m2, err2 := wasm.parse_module(out_sparse)
	testing.expect_value(t, err2, wasm.Error.None)
	defer wasm.module_destroy(&m2)
	testing.expect_value(t, len(m2.elems), 2)
	testing.expect_value(t, int(m2.data_count), 1)
	// Name section should have remapped 3 surviving named funcs (helper_live->1, cb_inc->2, run->3).
	testing.expect_value(t, len(m2.func_names), 3)
	testing.expect_value(t, m2.func_names[1], "helper_live")
	testing.expect_value(t, m2.func_names[2], "cb_inc")
	testing.expect_value(t, m2.func_names[3], "run")

	// 2. Shake with --trap-stub and --strip-custom.
	out_stub, rep_t, terr := wasm.shake_module(&m, wasm.Shake_Options{
		exports               = []string{"run"},
		prune_indirect_by_sig = true,
		use_trap_stub         = true,
		keep_memory_export    = true,
		strip_custom          = true,
	})
	testing.expect_value(t, terr, wasm.Error.None)
	defer delete(out_stub)

	testing.expect_value(t, rep_t.used_trap_stub, true)
	testing.expect_value(t, rep_t.kept_funcs, 4) // 3 live + 1 trap stub
	m3, err3 := wasm.parse_module(out_stub)
	testing.expect_value(t, err3, wasm.Error.None)
	defer wasm.module_destroy(&m3)
	testing.expect_value(t, len(m3.customs), 0)
	testing.expect_value(t, len(m3.elems), 1)
	testing.expect_value(t, len(m3.elems[0].func_indices), 3) // exact same 3 slots, middle = stub!
	// 3. Conservative mode MUST retain f5 (and its callee f0) when call_indirect is reachable!
	out_cons, rep_c, cerr := wasm.shake_module(&m, wasm.Shake_Options{
		exports               = []string{"run"},
		prune_indirect_by_sig = false,
		keep_memory_export    = true,
	})
	testing.expect_value(t, cerr, wasm.Error.None)
	defer delete(out_cons)
	testing.expect_value(t, rep_c.kept_func_imports, 2) // f0 kept via f5 in table!
	testing.expect_value(t, rep_c.kept_funcs, 4)        // f2, f4, f5, f6
	testing.expect_value(t, rep_c.pruned_table_slots, 0)
}

@(test)
test_s33_blocktype_ge_64_remapping :: proc(t: ^testing.T) {
	// Build a module with 70 unused dummy types (0..69) + type 70 = ()->(i32, i32)
	// and a function with `block (type 70)` encoded as 2-byte signed LEB33 (0xC6 0x00).
	// After shaking, type 70 compacts down to type 1 (1-byte s33: 0x01)!
	out := make([dynamic]u8)
	defer delete(out)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
	sec := make([dynamic]u8)
	defer delete(sec)

	// 1. Type: 71 types: t0..t69 = ()->(), t70 = ()->(i32, i32)
	clear(&sec)
	wasm.write_uleb32(&sec, 71)
	for _ in 0 ..< 70 {
		wasm.write_bytes(&sec, []u8{0x60, 0, 0})
	}
	wasm.write_bytes(&sec, []u8{0x60, 0, 2, 0x7F, 0x7F}) // t70
	wasm.write_section(&out, wasm.SECTION_TYPE, sec[:])

	// 3. Function: 1 func of type 0 ()->()
	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_uleb32(&sec, 0)
	wasm.write_section(&out, wasm.SECTION_FUNCTION, sec[:])

	// 7. Export: "f" -> func 0
	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_name(&sec, "f"); wasm.write_byte(&sec, 0); wasm.write_uleb32(&sec, 0)
	wasm.write_section(&out, wasm.SECTION_EXPORT, sec[:])

	// 10. Code: block (s33=70 -> 0xC6 0x00); i32.const 1; i32.const 2; end; drop; drop; end
	body := make([dynamic]u8)
	defer delete(body)
	wasm.write_byte(&body, 0) // 0 locals
	wasm.write_byte(&body, 0x02) // block
	wasm.write_sleb33(&body, 70) // 2-byte s33!
	wasm.write_bytes(&body, []u8{0x41, 1, 0x41, 2, 0x0B, 0x1A, 0x1A, 0x0B})
	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_uleb32(&sec, u32(len(body)))
	wasm.write_bytes(&sec, body[:])
	wasm.write_section(&out, wasm.SECTION_CODE, sec[:])

	m, err := wasm.parse_module(out[:])
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	shaken, rep, serr := wasm.shake_module(&m, wasm.Shake_Options{exports = []string{"f"}})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken)

	// 71 types compacted down to 2: t0=()->(), t1=()->(i32,i32)!
	testing.expect_value(t, rep.kept_types, 2)

	m2, err2 := wasm.parse_module(shaken)
	testing.expect_value(t, err2, wasm.Error.None)
	defer wasm.module_destroy(&m2)
	// Verify rewritten body has `block (type 1)` (0x02 0x01) instead of `0x02 0xC6 0x00`!
	testing.expect_value(t, m2.codes[0][1], u8(0x02))
	testing.expect_value(t, m2.codes[0][2], u8(0x01))
}

@(test)
test_js_export_extractor :: proc(t: ^testing.T) {
	raw := build_synthetic_module()
	defer delete(raw)
	m, err := wasm.parse_module(raw)
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	// Comments and strings should not trigger false positives; `run` should match.
	js1 := `
	// dead_export is mentioned only in a comment
	const msg = "dead_export in string";
	export function main(inst) { return inst.exports.run(); }
	`
	r1 := wasm.extract_exports_from_js(js1, &m)
	defer wasm.js_extract_result_destroy(&r1)
	testing.expect_value(t, r1.failed_open, false)
	testing.expect_value(t, len(r1.exports), 1)
	testing.expect_value(t, r1.exports[0], "run")

	// Dynamic `exports[name]` MUST fail open to all exports!
	js2 := `function callDyn(inst, k) { return inst.exports[k](); }`
	r2 := wasm.extract_exports_from_js(js2, &m)
	defer wasm.js_extract_result_destroy(&r2)
	testing.expect_value(t, r2.failed_open, true)
	testing.expect_value(t, len(r2.exports), len(m.exports))
}

@(test)
test_idempotence_on_tq_compiler :: proc(t: ^testing.T) {
	path := "../tinyquery/frontends/wasm/tq-compiler.wasm"
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil { return }
	defer delete(data)

	m1, e1 := wasm.parse_module(data)
	testing.expect_value(t, e1, wasm.Error.None)
	defer wasm.module_destroy(&m1)

	opts := wasm.Shake_Options{
		exports               = []string{"tq_build", "tq_input_ptr", "tq_alloc_input", "tq_ping"},
		prune_indirect_by_sig = true,
		keep_memory_export    = true,
	}
	s1, _, se1 := wasm.shake_module(&m1, opts)
	testing.expect_value(t, se1, wasm.Error.None)
	defer delete(s1)

	m2, e2 := wasm.parse_module(s1)
	testing.expect_value(t, e2, wasm.Error.None)
	defer wasm.module_destroy(&m2)

	s2, _, se2 := wasm.shake_module(&m2, opts)
	testing.expect_value(t, se2, wasm.Error.None)
	defer delete(s2)

	// Shake MUST be strictly idempotent: shake(shake(m)) == shake(m) byte-for-byte!
	testing.expect(t, bytes.equal(s1, s2), "shake must be byte-for-byte idempotent")
}

@(test)
test_tags_and_exception_handling :: proc(t: ^testing.T) {
	// Module with:
	// - Types: t0=()->(i32), t1=(i32)->(), t2=()->(), t3=(i64)->() (unused)
	// - Tag imports: tag0=env.dead_tag(t2), tag1=env.live_imp_tag(t1)
	// - Defined tags: tag2(t2, dead), tag3(t1, live)
	// - Defined funcs:
	//     f0 (t0, exported "modern_eh"): uses try_table (catch tag3, catch_all) + throw tag3
	//     f1 (t0, exported "legacy_eh"): uses legacy try/catch tag1/rethrow/delegate/catch_all
	//     f2 (t0, exported "dead_eh"): uses throw tag0 + throw tag2
	out := make([dynamic]u8)
	defer delete(out)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
	sec := make([dynamic]u8)
	defer delete(sec)

	// 1. Type
	clear(&sec)
	wasm.write_uleb32(&sec, 4)
	wasm.write_bytes(&sec, []u8{0x60, 0, 1, 0x7F}) // t0: ()->(i32)
	wasm.write_bytes(&sec, []u8{0x60, 1, 0x7F, 0}) // t1: (i32)->()
	wasm.write_bytes(&sec, []u8{0x60, 0, 0})       // t2: ()->()
	wasm.write_bytes(&sec, []u8{0x60, 1, 0x7E, 0}) // t3: (i64)->() unused
	wasm.write_section(&out, wasm.SECTION_TYPE, sec[:])

	// 2. Import: tag0 (dead, t2), tag1 (live, t1)
	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_name(&sec, "env"); wasm.write_name(&sec, "dead_tag"); wasm.write_byte(&sec, 4); wasm.write_byte(&sec, 0); wasm.write_uleb32(&sec, 2)
	wasm.write_name(&sec, "env"); wasm.write_name(&sec, "live_tag"); wasm.write_byte(&sec, 4); wasm.write_byte(&sec, 0); wasm.write_uleb32(&sec, 1)
	wasm.write_section(&out, wasm.SECTION_IMPORT, sec[:])

	// 3. Function: f0, f1, f2 all type 0
	clear(&sec)
	wasm.write_uleb32(&sec, 3)
	wasm.write_bytes(&sec, []u8{0, 0, 0})
	wasm.write_section(&out, wasm.SECTION_FUNCTION, sec[:])

	// 13. Tag: tag2 (dead, t2), tag3 (live, t1)
	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_bytes(&sec, []u8{0x00, 2, 0x00, 1})
	wasm.write_section(&out, wasm.SECTION_TAG, sec[:])

	// 7. Export
	clear(&sec)
	wasm.write_uleb32(&sec, 4)
	wasm.write_name(&sec, "modern_eh"); wasm.write_byte(&sec, 0); wasm.write_uleb32(&sec, 0)
	wasm.write_name(&sec, "legacy_eh"); wasm.write_byte(&sec, 0); wasm.write_uleb32(&sec, 1)
	wasm.write_name(&sec, "dead_eh");   wasm.write_byte(&sec, 0); wasm.write_uleb32(&sec, 2)
	wasm.write_name(&sec, "tag_out");   wasm.write_byte(&sec, 4); wasm.write_uleb32(&sec, 3)
	wasm.write_section(&out, wasm.SECTION_EXPORT, sec[:])

	// 10. Code
	write_body :: proc(s: ^[dynamic]u8, instrs: []u8) {
		wasm.write_uleb32(s, u32(1 + len(instrs)))
		wasm.write_byte(s, 0)
		wasm.write_bytes(s, instrs)
	}
	clear(&sec)
	wasm.write_uleb32(&sec, 3)
	// f0 (modern_eh): block(i32) { try_table() [catch tag=3 -> 0, catch_all -> 0] { i32.const 9; throw 3 } i32.const 0 } end
	write_body(&sec, []u8{0x02, 0x7F, 0x1F, 0x40, 2, 0x00, 3, 0, 0x02, 0, 0x41, 9, 0x08, 3, 0x0B, 0x41, 0, 0x0B, 0x0B})
	// f1 (legacy_eh): try(i32) { try() { i32.const 7; throw 1 } delegate 0; i32.const 1 } catch 1 { } catch_all { i32.const 2 } end; end
	write_body(&sec, []u8{0x06, 0x7F, 0x06, 0x40, 0x41, 7, 0x08, 1, 0x18, 0, 0x41, 1, 0x07, 1, 0x19, 0x41, 2, 0x0B, 0x0B})
	// f2 (dead_eh): throw 0; throw 2; i32.const 0; end
	write_body(&sec, []u8{0x08, 0, 0x08, 2, 0x41, 0, 0x0B})
	wasm.write_section(&out, wasm.SECTION_CODE, sec[:])

	m, err := wasm.parse_module(out[:])
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)
	testing.expect_value(t, int(m.n_tag_imports), 2)
	testing.expect_value(t, len(m.tags), 2)

	// Shake keeping modern_eh + legacy_eh + tag_out (drops dead_eh, tag0 import, tag2 def, t2, t3!)
	shaken, rep, serr := wasm.shake_module(&m, wasm.Shake_Options{
		exports = []string{"modern_eh", "legacy_eh", "tag_out"},
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken)

	testing.expect_value(t, rep.kept_funcs, 2)
	testing.expect_value(t, rep.kept_tag_imports, 1) // tag1 -> new tag0
	testing.expect_value(t, rep.kept_tags, 1)        // tag3 -> new tag1
	testing.expect_value(t, rep.kept_types, 2)       // t0 & t1 only!

	// Re-parse and verify tag export & bytecode remapping!
	m2, err2 := wasm.parse_module(shaken)
	testing.expect_value(t, err2, wasm.Error.None)
	defer wasm.module_destroy(&m2)
	testing.expect_value(t, int(m2.n_tag_imports), 1)
	testing.expect_value(t, len(m2.tags), 1)
	// Export "tag_out" should be remapped from old tag 3 -> new tag 1!
	found_tag_exp := false
	for ex in m2.exports {
		if ex.name == "tag_out" {
			testing.expect_value(t, ex.index, u32(1))
			found_tag_exp = true
		}
	}
	testing.expect(t, found_tag_exp, "tag_out export missing")
	// Scan rewritten bodies to confirm tag indices remapped to 0 and 1!
	refs0: wasm.Expr_Refs
	defer wasm.expr_refs_destroy(&refs0)
	testing.expect_value(t, wasm.scan_code_body(m2.codes[0], &refs0), wasm.Error.None)
	for tg in refs0.tags { testing.expect_value(t, tg, u32(1)) }
	refs1: wasm.Expr_Refs
	defer wasm.expr_refs_destroy(&refs1)
	testing.expect_value(t, wasm.scan_code_body(m2.codes[1], &refs1), wasm.Error.None)
	for tg in refs1.tags { testing.expect_value(t, tg, u32(0)) }
}

@(test)
test_tail_calls_relaxed_simd_and_extended_const :: proc(t: ^testing.T) {
	// Test return_call (0x12), return_call_indirect (0x13), Relaxed SIMD (0xFD 0x100..0x113),
	// and Extended Const Expr (`i32.const 2; i32.const 3; i32.mul; i32.const 4; i32.add; end` == 10).
	ext_expr := []u8{0x41, 2, 0x41, 3, 0x6C, 0x41, 4, 0x6A, 0x0B}
	val, ok := wasm.eval_const_i32_expr(ext_expr)
	testing.expect(t, ok, "extended const eval should succeed")
	testing.expect_value(t, val, i32(10))

	// Build a minimal body with Relaxed SIMD `i8x16.relaxed_swizzle` (0xFD 0x80 0x02) + `return_call 0` (0x12 0x00)
	body := []u8{
		0x00, // 0 locals
		0xFD, 0x0C, 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, // v128.const
		0xFD, 0x0C, 0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0, // v128.const
		0xFD, 0x80, 0x02,                             // 0x100: i8x16.relaxed_swizzle
		0x1A,                                         // drop
		0x12, 0x00,                                   // return_call 0
		0x0B,
	}
	refs: wasm.Expr_Refs
	defer wasm.expr_refs_destroy(&refs)
	testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	testing.expect_value(t, len(refs.calls), 1)
	testing.expect_value(t, refs.calls[0], u32(0))
}

@(test)
test_exported_table_open_vs_closed_tables :: proc(t: ^testing.T) {
	// Module with exported table "__indirect_function_table" holding [f0 (i32->i32), f1 (()->())].
	// Export "run" only does call_indirect (i32->i32).
	// Default sound mode MUST keep f1 when table export is kept; --closed-tables MUST prune f1!
	out := make([dynamic]u8)
	defer delete(out)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
	sec := make([dynamic]u8)
	defer delete(sec)

	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_bytes(&sec, []u8{0x60, 1, 0x7F, 1, 0x7F}) // t0: (i32)->(i32)
	wasm.write_bytes(&sec, []u8{0x60, 0, 0})             // t1: ()->()
	wasm.write_section(&out, wasm.SECTION_TYPE, sec[:])

	clear(&sec)
	wasm.write_uleb32(&sec, 3)
	wasm.write_bytes(&sec, []u8{0, 1, 0}) // f0(t0), f1(t1), f2(t0)
	wasm.write_section(&out, wasm.SECTION_FUNCTION, sec[:])

	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_bytes(&sec, []u8{0x70, 0x00, 4})
	wasm.write_section(&out, wasm.SECTION_TABLE, sec[:])

	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_name(&sec, "run"); wasm.write_byte(&sec, 0); wasm.write_uleb32(&sec, 2)
	wasm.write_name(&sec, "__indirect_function_table"); wasm.write_byte(&sec, 1); wasm.write_uleb32(&sec, 0)
	wasm.write_section(&out, wasm.SECTION_EXPORT, sec[:])

	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_bytes(&sec, []u8{0, 0x41, 1, 0x0B, 2, 0, 1}) // offset 1: [f0, f1]
	wasm.write_section(&out, wasm.SECTION_ELEMENT, sec[:])

	clear(&sec)
	wasm.write_uleb32(&sec, 3)
	wasm.write_bytes(&sec, []u8{4, 0, 0x20, 0, 0x0B})                       // f0: return p0
	wasm.write_bytes(&sec, []u8{2, 0, 0x0B})                                // f1: nop
	wasm.write_bytes(&sec, []u8{9, 0, 0x20, 0, 0x41, 1, 0x11, 0, 0, 0x0B})  // f2: call_indirect t0 tbl0
	wasm.write_section(&out, wasm.SECTION_CODE, sec[:])

	m, err := wasm.parse_module(out[:])
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	// 1. Default sound mode: exported table is OPEN -> all 3 funcs kept!
	s_open, rep_open, e1 := wasm.shake_module(&m, wasm.Shake_Options{
		prune_indirect_by_sig = true,
	})
	testing.expect_value(t, e1, wasm.Error.None)
	defer delete(s_open)
	testing.expect_value(t, rep_open.kept_funcs, 3)

	// 2. With closed_tables = true: f1 pruned!
	s_closed, rep_closed, e2 := wasm.shake_module(&m, wasm.Shake_Options{
		prune_indirect_by_sig = true,
		closed_tables         = true,
	})
	testing.expect_value(t, e2, wasm.Error.None)
	defer delete(s_closed)
	testing.expect_value(t, rep_closed.kept_funcs, 2)
	testing.expect_value(t, rep_closed.pruned_table_slots, 1)

	// 3. With devirt = true + closed_tables = true: single-target call_indirect rewritten & ALL table slots vanish!
	s_devirt, rep_devirt, e3 := wasm.shake_module(&m, wasm.Shake_Options{
		prune_indirect_by_sig = true,
		closed_tables         = true,
		devirt                = true,
	})
	testing.expect_value(t, e3, wasm.Error.None)
	defer delete(s_devirt)
	testing.expect_value(t, rep_devirt.devirt_sigs, 1)
	testing.expect_value(t, rep_devirt.devirt_sites, 1)
	testing.expect_value(t, rep_devirt.live_table_slots, 0)

	// 4. With devirt_unchecked = true + closed_tables = true: drop + call emitted!
	s_du, rep_du, e4 := wasm.shake_module(&m, wasm.Shake_Options{
		prune_indirect_by_sig = true,
		closed_tables         = true,
		devirt_unchecked      = true,
	})
	testing.expect_value(t, e4, wasm.Error.None)
	defer delete(s_du)
	testing.expect_value(t, rep_du.devirt_sigs, 1)
	testing.expect_value(t, rep_du.devirt_sites, 1)
	testing.expect_value(t, rep_du.live_table_slots, 0)
}

@(test)
test_trim_data_zeros :: proc(t: ^testing.T) {
	// Active data segment at offset 100 containing:
	// [4 leading zeros] [0xAA, 0xBB] [3 zeros < 16 -> kept!] [0xCC] [20 zeros >= 16 -> split!] [0xDD] [5 trailing zeros]
	payload := make([dynamic]u8)
	defer delete(payload)
	for _ in 0 ..< 4 { append(&payload, 0) }
	append(&payload, 0xAA, 0xBB, 0, 0, 0, 0xCC)
	for _ in 0 ..< 20 { append(&payload, 0) }
	append(&payload, 0xDD)
	for _ in 0 ..< 5 { append(&payload, 0) }

	out := make([dynamic]u8)
	defer delete(out)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
	sec := make([dynamic]u8)
	defer delete(sec)
	wasm.write_bytes(&sec, []u8{1, 0x00, 1})
	wasm.write_section(&out, wasm.SECTION_MEMORY, sec[:])
	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_uleb32(&sec, 0)
	wasm.write_bytes(&sec, []u8{0x41})
	wasm.write_sleb32(&sec, 100)
	wasm.write_byte(&sec, 0x0B)
	wasm.write_uleb32(&sec, u32(len(payload)))
	wasm.write_bytes(&sec, payload[:])
	wasm.write_section(&out, wasm.SECTION_DATA, sec[:])

	m, err := wasm.parse_module(out[:])
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	shaken, rep, serr := wasm.shake_module(&m, wasm.Shake_Options{trim_data_zeros = true})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken)

	// Should split into 2 segments:
	//   seg 0: offset 104, bytes [0xAA, 0xBB, 0, 0, 0, 0xCC] (6 B)
	//   seg 1: offset 130, bytes [0xDD] (1 B)
	// Trimmed zeros = 4 + 20 + 5 = 29 B!
	testing.expect_value(t, rep.kept_datas, 2)
	testing.expect_value(t, rep.kept_data_bytes, 7)
	testing.expect_value(t, rep.data_zero_bytes_trimmed, 29)

	m2, err2 := wasm.parse_module(shaken)
	testing.expect_value(t, err2, wasm.Error.None)
	defer wasm.module_destroy(&m2)
	off0, ok0 := wasm.eval_const_i32_expr(m2.datas[0].offset_expr)
	off1, ok1 := wasm.eval_const_i32_expr(m2.datas[1].offset_expr)
	testing.expect(t, ok0 && ok1, "split offsets must be constant i32")
	testing.expect_value(t, off0, i32(104))
	testing.expect_value(t, off1, i32(130))
	testing.expect(t, bytes.equal(m2.datas[0].bytes, []u8{0xAA, 0xBB, 0, 0, 0, 0xCC}), "seg 0 bytes mismatch")
	testing.expect(t, bytes.equal(m2.datas[1].bytes, []u8{0xDD}), "seg 1 bytes mismatch")

	// Strict idempotence!
	shaken2, _, serr2 := wasm.shake_module(&m2, wasm.Shake_Options{trim_data_zeros = true})
	testing.expect_value(t, serr2, wasm.Error.None)
	defer delete(shaken2)
	testing.expect(t, bytes.equal(shaken, shaken2), "trim-data-zeros must be idempotent")
}

@(test)
test_reloc_gc_on_tqc_relocs :: proc(t: ^testing.T) {
	path := "corpus/odin_relocs/tqc_relocs.wasm"
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil { return }
	defer delete(data)

	m, err := wasm.parse_module(data)
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	shaken, rep, serr := wasm.shake_module(&m, wasm.Shake_Options{
		exports               = []string{"tq_ping"},
		prune_indirect_by_sig = true,
		gc_data_relocs        = true,
		keep_memory_export    = true,
		strip_custom          = true,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken)

	testing.expect_value(t, rep.kept_funcs, 1)
	testing.expect_value(t, rep.kept_data_bytes, 0)
	testing.expect(t, rep.reloc_dead_data_syms > 1000, "expected >1000 dead DATA symbols reclaimed")
	testing.expect(t, len(shaken) < 100, "expected tq_ping with --gc-data-relocs to be <100 bytes")
}
