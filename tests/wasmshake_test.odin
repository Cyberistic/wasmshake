package wasmshake_tests

import "core:bytes"
import "core:os"
import "core:strings"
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

@(test)
test_coupled_3way_reloc_vtable_gc :: proc(t: ^testing.T) {
	// 0. Self-contained synthetic 3-way CODE <-> DATA <-> TABLE vtable test (runs in CI without corpus/):
	//    - type 0: (i32) -> (i32)
	//    - f0 (exported "entry"): loads vtable0 ptr (reloc.CODE MEMORY_ADDR -> sym_vt0) and call_indirect(type 0, tbl 0)
	//    - f1 (table slot 0): live vtable0 method, references sym_lut0
	//    - f2 (table slot 1): DEAD vtable1 method sharing EXACT SAME type 0 signature, references sym_lut1
	//    - DATA seg 0 (64 bytes): [0..4)=vt0 (reloc.DATA TABLE_INDEX -> f1), [4..8)=vt1 (reloc.DATA TABLE_INDEX -> f2),
	//                             [8..36)=lut0 (28 non-zero bytes), [36..64)=lut1 (28 non-zero bytes)
	{
		m_syn: wasm.Module
		defer wasm.module_destroy(&m_syn)
		t0_raw := []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}
		append(&m_syn.types, wasm.Func_Type{raw = t0_raw, params = []u8{0x7F}, results = []u8{0x7F}})
		append(&m_syn.func_types, 0, 0, 0)
		append(&m_syn.tables, wasm.Table_Def{reftype = []u8{0x70}, flags = 0, min = 2, raw = []u8{0x70, 0x00, 0x02}})
		m_syn.has_memory = true
		m_syn.memory_raw = []u8{0x01, 0x00, 0x01}
		append(&m_syn.exports, wasm.Export{name = "entry", kind = .Func, index = 0})
		seg := wasm.Elem_Segment{flags = 0, table_idx = 0, offset_expr = []u8{0x41, 0x00, 0x0B}}
		append(&seg.func_indices, 1, 2)
		append(&m_syn.elems, seg)

		// f0: i32.const 1024; local.get 0; call_indirect (type 0, tbl 0); end
		b0 := []u8{0x00, 0x41, 0x80, 0x08, 0x20, 0x00, 0x11, 0x00, 0x00, 0x0B}
		// f1: i32.const 1032; drop; local.get 0; i32.const 1; i32.add; end
		b1 := []u8{0x00, 0x41, 0x88, 0x08, 0x1A, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B}
		// f2: i32.const 1060; drop; local.get 0; i32.const 2; i32.add; end
		b2 := []u8{0x00, 0x41, 0xA4, 0x08, 0x1A, 0x20, 0x00, 0x41, 0x02, 0x6A, 0x0B}
		append(&m_syn.codes, b0, b1, b2)

		dbuf := make([]u8, 64)
		defer delete(dbuf)
		for k in 0 ..< 64 { dbuf[k] = u8(0x10 + (k & 0x3F)) }
		append(&m_syn.datas, wasm.Data_Segment{flags = 0, offset_expr = []u8{0x41, 0x80, 0x08, 0x0B}, bytes = dbuf})

		// Encode base module once to get exact code_spans & data_payload_starts, then attach linking + reloc.CODE + reloc.DATA!
		base_bytes := wasm.encode_module(&m_syn)
		defer delete(base_bytes)
		m_parsed, perr := wasm.parse_module(base_bytes)
		testing.expect_value(t, perr, wasm.Error.None)
		defer wasm.module_destroy(&m_parsed)

		// Build linking (version=2, sub_id=8 SYMTAB):
		//   sym 0: DATA "vt0"  seg=0 off=0  size=4
		//   sym 1: DATA "vt1"  seg=0 off=4  size=4
		//   sym 2: DATA "lut0" seg=0 off=8  size=28
		//   sym 3: DATA "lut1" seg=0 off=36 size=28
		//   sym 4: FUNC index=1 "m0"
		//   sym 5: FUNC index=2 "m1"
		link_buf := make([dynamic]u8); defer delete(link_buf)
		sym_sub := make([dynamic]u8);  defer delete(sym_sub)
		wasm.write_uleb32(&sym_sub, 6)
		// sym 0..3 DATA
		write_data_sym :: proc(b: ^[dynamic]u8, name: string, off, sz: u32) {
			wasm.write_byte(b, 1) // SYMTAB_DATA
			wasm.write_uleb32(b, 0) // flags (defined)
			wasm.write_name(b, name)
			wasm.write_uleb32(b, 0) // seg 0
			wasm.write_uleb32(b, off)
			wasm.write_uleb32(b, sz)
		}
		write_func_sym :: proc(b: ^[dynamic]u8, idx: u32, name: string) {
			wasm.write_byte(b, 0) // SYMTAB_FUNCTION
			wasm.write_uleb32(b, 0)
			wasm.write_uleb32(b, idx)
			wasm.write_name(b, name)
		}
		write_data_sym(&sym_sub, "vt0", 0, 4)
		write_data_sym(&sym_sub, "vt1", 4, 4)
		write_data_sym(&sym_sub, "lut0", 8, 28)
		write_data_sym(&sym_sub, "lut1", 36, 28)
		write_func_sym(&sym_sub, 1, "m0")
		write_func_sym(&sym_sub, 2, "m1")
		wasm.write_uleb32(&link_buf, 2) // version 2
		wasm.write_byte(&link_buf, 8)   // WASM_SYMBOL_TABLE
		wasm.write_uleb32(&link_buf, u32(len(sym_sub)))
		wasm.write_bytes(&link_buf, sym_sub[:])

		// reloc.CODE: f0 -> MEMORY_ADDR_SLEB(4) sym 0 (vt0); f1 -> sym 2 (lut0); f2 -> sym 3 (lut1)
		rcode := make([dynamic]u8); defer delete(rcode)
		wasm.write_uleb32(&rcode, 0) // sec idx
		wasm.write_uleb32(&rcode, 3) // count
		wasm.write_byte(&rcode, 4); wasm.write_uleb32(&rcode, u32(m_parsed.code_spans[0][0] + 1)); wasm.write_uleb32(&rcode, 0); wasm.write_sleb32(&rcode, 0)
		wasm.write_byte(&rcode, 4); wasm.write_uleb32(&rcode, u32(m_parsed.code_spans[1][0] + 1)); wasm.write_uleb32(&rcode, 2); wasm.write_sleb32(&rcode, 0)
		wasm.write_byte(&rcode, 4); wasm.write_uleb32(&rcode, u32(m_parsed.code_spans[2][0] + 1)); wasm.write_uleb32(&rcode, 3); wasm.write_sleb32(&rcode, 0)

		// reloc.DATA: vt0 (off 0) -> TABLE_INDEX_I32(2) sym 4 (f1); vt1 (off 4) -> TABLE_INDEX_I32(2) sym 5 (f2)
		rdata := make([dynamic]u8); defer delete(rdata)
		wasm.write_uleb32(&rdata, 0) // sec idx
		wasm.write_uleb32(&rdata, 2) // count
		dstart := u32(m_parsed.data_payload_starts[0])
		wasm.write_byte(&rdata, 2); wasm.write_uleb32(&rdata, dstart + 0); wasm.write_uleb32(&rdata, 4)
		wasm.write_byte(&rdata, 2); wasm.write_uleb32(&rdata, dstart + 4); wasm.write_uleb32(&rdata, 5)

		append(&m_parsed.customs,
			wasm.Custom_Section{name = "linking", payload = link_buf[:]},
			wasm.Custom_Section{name = "reloc.CODE", payload = rcode[:]},
			wasm.Custom_Section{name = "reloc.DATA", payload = rdata[:]},
		)

		// Sig-only keeps BOTH f1 and f2 (2/2 slots, 3 funcs, 64 data bytes).
		s_sig, rep_sig, e_sig := wasm.shake_module(&m_parsed, wasm.Shake_Options{
			exports = []string{"entry"}, prune_indirect_by_sig = true, trim_data_zeros = true, strip_custom = true,
		})
		testing.expect_value(t, e_sig, wasm.Error.None)
		defer delete(s_sig)
		testing.expect_value(t, rep_sig.kept_funcs, 3)
		testing.expect_value(t, rep_sig.live_table_slots, 2)
		testing.expect_value(t, rep_sig.kept_data_bytes, 64)

		// 3-way coupled --gc-relocs eliminates f2 (dead vtable1 method), vt1 (4B), AND lut1 (28B)!
		s_3w, rep_3w, e_3w := wasm.shake_module(&m_parsed, wasm.Shake_Options{
			exports = []string{"entry"}, prune_indirect_by_sig = true, gc_data_relocs = true, strip_custom = true,
		})
		testing.expect_value(t, e_3w, wasm.Error.None)
		defer delete(s_3w)
		testing.expect_value(t, rep_3w.reloc_table_applied, true)
		testing.expect_value(t, rep_3w.kept_funcs, 2)
		testing.expect_value(t, rep_3w.live_table_slots, 1)
		testing.expect_value(t, rep_3w.pruned_table_slots, 1)
		testing.expect_value(t, rep_3w.reloc_dead_data_syms, 2) // vt1 + lut1
		testing.expect_value(t, rep_3w.reloc_zeroed_data_bytes, 32)
		testing.expect_value(t, rep_3w.kept_data_bytes, 36) // vt0(4) + 4B gap(<16B kept) + lut0(28) = 36B; trailing lut1(28B) trimmed!
	}

	// 1. Rust 40-impl dyn Trait vtable binary (all 80 methods share identical (i32,i32,i32)->(i32) sig).
	rust_data, rerr := os.read_entire_file("corpus/v02_vtables/rust_dyn_trait.wasm", context.allocator)
	if rerr == nil {
		defer delete(rust_data)
		m, err := wasm.parse_module(rust_data)
		testing.expect_value(t, err, wasm.Error.None)
		defer wasm.module_destroy(&m)

		// Sig-only cannot prune any of the 80 same-signature slots.
		s_sig, rep_sig, e1 := wasm.shake_module(&m, wasm.Shake_Options{
			exports               = []string{"run_filter_01"},
			prune_indirect_by_sig = true,
			trim_data_zeros       = true,
			keep_memory_export    = true,
			strip_custom          = true,
		})
		testing.expect_value(t, e1, wasm.Error.None)
		defer delete(s_sig)
		testing.expect_value(t, rep_sig.live_table_slots, 80)
		testing.expect_value(t, rep_sig.pruned_table_slots, 0)

		// Coupled 3-way CODE<->DATA<->TABLE eliminates 39/40 dead dyn Trait impls (78/80 slots)!
		s_3w, rep_3w, e2 := wasm.shake_module(&m, wasm.Shake_Options{
			exports               = []string{"run_filter_01"},
			prune_indirect_by_sig = true,
			gc_data_relocs        = true,
			keep_memory_export    = true,
			strip_custom          = true,
		})
		testing.expect_value(t, e2, wasm.Error.None)
		defer delete(s_3w)
		testing.expect_value(t, rep_3w.reloc_table_applied, true)
		testing.expect_value(t, rep_3w.kept_funcs, 4)
		testing.expect_value(t, rep_3w.live_table_slots, 2)
		testing.expect_value(t, rep_3w.pruned_table_slots, 78)
		testing.expect(t, rep_3w.kept_data_bytes < 2048, "expected dead vtables & LUTs reclaimed")
	}

	// 2. C++ 30-subclass virtual hierarchy binary (all 60 virtual methods share identical signature).
	cpp_data, cerr := os.read_entire_file("corpus/v02_vtables/cpp_vtables.wasm", context.allocator)
	if cerr == nil {
		defer delete(cpp_data)
		m, err := wasm.parse_module(cpp_data)
		testing.expect_value(t, err, wasm.Error.None)
		defer wasm.module_destroy(&m)

		s_3w, rep_3w, e2 := wasm.shake_module(&m, wasm.Shake_Options{
			exports               = []string{"run_codec_01"},
			prune_indirect_by_sig = true,
			gc_data_relocs        = true,
			keep_memory_export    = true,
			strip_custom          = true,
		})
		testing.expect_value(t, e2, wasm.Error.None)
		defer delete(s_3w)
		testing.expect_value(t, rep_3w.reloc_table_applied, true)
		testing.expect_value(t, rep_3w.kept_funcs, 4)
		testing.expect_value(t, rep_3w.live_table_slots, 2)
		testing.expect_value(t, rep_3w.pruned_table_slots, 58)
	}
}

@(test)
test_icf_safe_vs_all_and_fixed_point :: proc(t: ^testing.T) {
	// Build synthetic module with:
	//   type 0: () -> (i32)
	//   f0, f1: identical non-addr-taken leaves returning 42
	//   f2: calls f0; f3: calls f1 (become identical in round 2 after f1 folds into f0!)
	//   f4, f5: identical addr-taken table funcs returning 99
	//   f6: non-addr-taken clone of f4 returning 99
	//   f7 (exported "main"): calls f2, f3, f6, and call_indirect(type 0, tbl 0)
	m: wasm.Module
	defer wasm.module_destroy(&m)

	t0_raw := []u8{0x60, 0x00, 0x01, 0x7F}
	append(&m.types, wasm.Func_Type{raw = t0_raw, results = []u8{0x7F}})
	for _ in 0 ..< 8 { append(&m.func_types, 0) }
	append(&m.tables, wasm.Table_Def{
		reftype = []u8{0x70}, flags = 0, min = 2,
		raw     = []u8{0x70, 0x00, 0x02},
	})
	append(&m.exports, wasm.Export{name = "main", kind = .Func, index = 7})

	seg := wasm.Elem_Segment{flags = 0, table_idx = 0, offset_expr = []u8{0x41, 0x00, 0x0B}}
	append(&seg.func_indices, 4, 5)
	append(&m.elems, seg)

	leaf42 := []u8{0x00, 0x41, 42, 0x0B}
	call_f0 := []u8{0x00, 0x10, 0x00, 0x0B}
	call_f1 := []u8{0x00, 0x10, 0x01, 0x0B}
	leaf99 := []u8{0x00, 0x41, 0xE3, 0x00, 0x0B} // i32.const 99
	// main: call f2 + call f3 + call f6 + call_indirect(0,0,0)
	main_body := []u8{
		0x00,
		0x10, 0x02,
		0x10, 0x03, 0x6A,
		0x10, 0x06, 0x6A,
		0x41, 0x00, 0x11, 0x00, 0x00, 0x6A,
		0x0B,
	}
	append(&m.codes, leaf42, leaf42, call_f0, call_f1, leaf99, leaf99, leaf99, main_body)

	// 1. Safe ICF: folds f1->f0, f3->f2 (round 2!), and f6->f4, keeping f4 & f5 distinct!
	out_safe, rep_safe, e1 := wasm.shake_module(&m, wasm.Shake_Options{icf_mode = .Safe})
	testing.expect_value(t, e1, wasm.Error.None)
	defer delete(out_safe)
	testing.expect_value(t, rep_safe.icf_folded_funcs, 3)
	testing.expect_value(t, rep_safe.kept_funcs, 5)

	m_safe, ps := wasm.parse_module(out_safe)
	testing.expect_value(t, ps, wasm.Error.None)
	defer wasm.module_destroy(&m_safe)
	testing.expect_value(t, len(m_safe.elems[0].func_indices), 2)
	testing.expect(t, m_safe.elems[0].func_indices[0] != m_safe.elems[0].func_indices[1],
		"icf=safe must preserve distinct address-taken table functions")

	// 2. All ICF: ALSO folds f5->f4 (4 folded total, 4 funcs kept).
	out_all, rep_all, e2 := wasm.shake_module(&m, wasm.Shake_Options{icf_mode = .All})
	testing.expect_value(t, e2, wasm.Error.None)
	defer delete(out_all)
	testing.expect_value(t, rep_all.icf_folded_funcs, 4)
	testing.expect_value(t, rep_all.kept_funcs, 4)
}

@(test)
test_bloat_dominator_retained_sizes :: proc(t: ^testing.T) {
	// Graph:
	//   export "entry" -> f0 (10 B) -> f1 (20 B) -> f3 (30 B)
	//                              \-> f2 (15 B) -> f3 (30 B)
	//   f0 also exclusively calls f4 (50 B) -> f5 (100 B).
	// Expected dominator retained sizes:
	//   f5: 100 B (dominated by f4)
	//   f4: 150 B (50 + 100, dominated by f0)
	//   f3: 30 B (reachable via both f1 and f2 -> idom is f0!)
	//   f1: 20 B (does NOT dominate f3)
	//   f2: 15 B (does NOT dominate f3)
	//   f0: 225 B (10 + 20 + 15 + 30 + 150)
	make_pad_body :: proc(calls: []u8, total_len: int, alloc := context.allocator) -> []u8 {
		buf := make([dynamic]u8, 0, total_len, alloc)
		append(&buf, 0x00) // 0 locals
		for c in calls {
			append(&buf, 0x10, c)
		}
		for len(buf) + 1 < total_len {
			append(&buf, 0x01) // nop
		}
		append(&buf, 0x0B) // end
		return buf[:]
	}

	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
	for _ in 0 ..< 6 { append(&m.func_types, 0) }
	append(&m.exports, wasm.Export{name = "entry", kind = .Func, index = 0})

	b0 := make_pad_body([]u8{1, 2, 4}, 10); defer delete(b0)
	b1 := make_pad_body([]u8{3}, 20);       defer delete(b1)
	b2 := make_pad_body([]u8{3}, 15);       defer delete(b2)
	b3 := make_pad_body(nil, 30);           defer delete(b3)
	b4 := make_pad_body([]u8{5}, 50);       defer delete(b4)
	b5 := make_pad_body(nil, 100);          defer delete(b5)
	append(&m.codes, b0, b1, b2, b3, b4, b5)

	rep, err := wasm.analyze_bloat(&m, wasm.Bloat_Options{top_n = 10})
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.bloat_report_destroy(&rep)

	testing.expect_value(t, rep.live_code_bytes, 225)
	ret_by_func: [6]int
	for nd in rep.nodes {
		if nd.kind == .Func && nd.fidx < 6 {
			ret_by_func[nd.fidx] = nd.retained_bytes
		}
	}
	testing.expect_value(t, ret_by_func[0], 225)
	testing.expect_value(t, ret_by_func[1], 20)
	testing.expect_value(t, ret_by_func[2], 15)
	testing.expect_value(t, ret_by_func[3], 30)
	testing.expect_value(t, ret_by_func[4], 150)
	testing.expect_value(t, ret_by_func[5], 100)
}

@(test)
test_self_hosted_wasmshake_valid :: proc(t: ^testing.T) {
	data, rerr := os.read_entire_file("packages/wasmshake-plugin/wasmshake.wasm", context.allocator)
	if rerr != nil { return }
	defer delete(data)

	m, err := wasm.parse_module(data)
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)
	testing.expect(t, len(m.codes) > 50, "expected self-hosted wasmshake.wasm engine functions")
	for body in m.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		berr := wasm.scan_code_body(body, &refs)
		testing.expect_value(t, berr, wasm.Error.None)
	}
}

@(test)
test_instrument_bitmask_and_profile_parser :: proc(t: ^testing.T) {
	// Build a module with 66 defined functions (spans 2 packed i64 bitmask words, exercising bit 62, 63, and word 1).
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}}) // () -> i32
	noop_i32 := []u8{0x00, 0x41, 0x07, 0x0B}
	for i in 0 ..< 66 {
		append(&m.func_types, 0)
		append(&m.codes, noop_i32)
		if i == 0 || i == 63 || i == 65 {
			append(&m.exports, wasm.Export{name = "f", kind = .Func, index = u32(i)})
		}
	}
	// Make export names unique.
	m.exports[0].name = "f0"
	m.exports[1].name = "f63"
	m.exports[2].name = "f65"

	inst_bytes, rep, err := wasm.instrument_module(&m)
	testing.expect_value(t, err, wasm.Error.None)
	defer delete(inst_bytes)
	testing.expect_value(t, rep.num_funcs, 66)
	testing.expect_value(t, rep.mask_words, 2)

	mi, perr := wasm.parse_module(inst_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&mi)
	testing.expect_value(t, len(mi.globals), 2)
	testing.expect_value(t, len(mi.codes), 69) // 66 original + 3 trace exports
	for body in mi.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	}

	// Profile parser: array & object forms + out-of-range rejection.
	mask1, cnt1, pe1 := wasm.parse_profile_json(transmute([]u8)string("[0, 63, 65]"), 66)
	testing.expect_value(t, pe1, wasm.Error.None)
	defer delete(mask1)
	testing.expect_value(t, cnt1, 3)
	testing.expect(t, mask1[0] && mask1[63] && mask1[65] && !mask1[1], "array profile mask mismatch")

	mask2, cnt2, pe2 := wasm.parse_profile_json(transmute([]u8)string(`{"definedFuncs":66,"executed_funcs":[2, 64]}`), 66)
	testing.expect_value(t, pe2, wasm.Error.None)
	defer delete(mask2)
	testing.expect_value(t, cnt2, 2)
	testing.expect(t, mask2[2] && mask2[64] && !mask2[0], "object profile mask mismatch")

	_, _, pe3 := wasm.parse_profile_json(transmute([]u8)string("[0, 999]"), 66)
	testing.expect_value(t, pe3, wasm.Error.Invalid_Profile)
}

@(test)
test_profile_on_cold_trap_stub_folding :: proc(t: ^testing.T) {
	// Module:
	//   f0 (hot, export "run"): if param0 -> call f1 (hot) else call f2 (cold)
	//   f1 (hot): returns 42
	//   f2 (cold, referenced by f0): calls f4 (cold helper)
	//   f3 (cold, same sig as f2, in open exported table): calls f4 (cold helper)
	//   f4 (cold helper, ONLY called by f2/f3 -> MUST be deleted completely!)
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}}) // t0: (i32)->(i32)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}})       // t1: ()->(i32)
	append(&m.func_types, 0, 1, 1, 1, 1)

	b0 := []u8{0x00, 0x20, 0x00, 0x04, 0x7F, 0x10, 0x01, 0x05, 0x10, 0x02, 0x0B, 0x0B}
	b1 := []u8{0x00, 0x41, 42, 0x0B}
	b2 := []u8{0x00, 0x10, 0x04, 0x0B}
	b3 := []u8{0x00, 0x10, 0x04, 0x0B}
	b4 := []u8{0x00, 0x41, 99, 0x0B}
	append(&m.codes, b0, b1, b2, b3, b4)

	// Open exported table holding f1, f2, f3
	append(&m.tables, wasm.Table_Def{reftype = []u8{0x70}, flags = 0x01, min = 3, max = 3, has_max = true, raw = []u8{0x70, 0x01, 0x03, 0x03}})
	eseg := wasm.Elem_Segment{flags = 0, table_idx = 0, offset_expr = []u8{0x41, 0x00, 0x0B}}
	append(&eseg.func_indices, 1, 2, 3)
	append(&m.elems, eseg)
	append(&m.exports, wasm.Export{name = "run", kind = .Func, index = 0})
	append(&m.exports, wasm.Export{name = "tbl", kind = .Table, index = 0})

	hot := []bool{true, true, false, false, false}
	opts := wasm.Shake_Options{
		has_profile      = true,
		profile_hot_defs = hot,
		cold_policy      = .Trap,
	}
	out_bytes, rep, serr := wasm.shake_module(&m, opts)
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(out_bytes)

	testing.expect(t, rep.profile_applied, "expected profile_applied")
	testing.expect_value(t, rep.profile_hot_funcs, 2)
	testing.expect_value(t, rep.profile_cold_funcs, 2) // f2 & f3 referenced-cold; f4 deleted completely!
	testing.expect_value(t, rep.profile_cold_stubs, 2) // trap mode: f2 & f3 each get their own 3B stub
	testing.expect_value(t, rep.kept_funcs, 4)         // f0, f1, 2 stubs

	mo, perr := wasm.parse_module(out_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&mo)
	testing.expect_value(t, len(mo.codes), 4)
	// Table slots 1 and 2 point at distinct stubs (2 and 3), so a trap in either names its function.
	testing.expect_value(t, mo.elems[0].func_indices[0], u32(1))
	testing.expect_value(t, mo.elems[0].func_indices[1], u32(2))
	testing.expect_value(t, mo.elems[0].func_indices[2], u32(3))
	testing.expect_value(t, len(mo.codes[2]), 3)
	testing.expect_value(t, len(mo.codes[3]), 3)

	// heal resolves a trap in the stub behind table slot 2 to exactly f3 (defined index 3).
	cands := wasm.stub_table_candidates(&m, &mo, 3)
	defer delete(cands)
	testing.expect_value(t, len(cands), 1)
	if len(cands) == 1 { testing.expect_value(t, cands[0], u32(3)) }
}

@(test)
test_profile_on_cold_split_primary_secondary :: proc(t: ^testing.T) {
	// Module with 1 memory, 1 mutable global, 1 table, hot f0/f1, cold f2 -> cold helper f3 -> hot f1.
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}}) // t0: (i32)->(i32)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}})       // t1: ()->(i32)
	append(&m.func_types, 0, 1, 1, 1)

	b0 := []u8{0x00, 0x20, 0x00, 0x04, 0x7F, 0x10, 0x01, 0x05, 0x10, 0x02, 0x0B, 0x0B}
	b1 := []u8{0x00, 0x23, 0x00, 0x41, 0x01, 0x6A, 0x0B} // global.get 0 + 1
	b2 := []u8{0x00, 0x10, 0x03, 0x0B}                   // call f3 (cold helper)
	b3 := []u8{0x00, 0x10, 0x01, 0x41, 0x0A, 0x6A, 0x0B} // call f1 (hot!) + 10
	append(&m.codes, b0, b1, b2, b3)

	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x01} // 1 memory min=1
	append(&m.globals, wasm.Global_Def{valtype = []u8{0x7F}, mutable = 1, init_expr = []u8{0x41, 0x05, 0x0B}})
	append(&m.exports, wasm.Export{name = "run", kind = .Func, index = 0})
	append(&m.exports, wasm.Export{name = "memory", kind = .Memory, index = 0})

	hot := []bool{true, true, false, false}
	opts := wasm.Shake_Options{
		has_profile      = true,
		profile_hot_defs = hot,
		cold_policy      = .Split,
	}
	sout, serr := wasm.split_module(&m, opts)
	testing.expect_value(t, serr, wasm.Error.None)
	defer wasm.split_output_destroy(&sout)

	testing.expect_value(t, sout.report.hot_funcs, 2)
	testing.expect_value(t, sout.report.entry_cold_funcs, 1) // f2 only
	testing.expect_value(t, sout.report.sec_cold_funcs, 2)   // f2 + f3
	testing.expect_value(t, sout.report.hot_exports_sec, 1)  // f1 exported for secondary

	pm, perr := wasm.parse_module(sout.primary_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&pm)
	for body in pm.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	}

	sm, smerr := wasm.parse_module(sout.secondary_bytes)
	testing.expect_value(t, smerr, wasm.Error.None)
	defer wasm.module_destroy(&sm)
	testing.expect(t, sm.has_start, "secondary must have start function to flip __ws_loaded")
	for body in sm.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	}
}

@(test)
test_v04_trace_data_and_gc_data_profile :: proc(t: ^testing.T) {
	// Module with 1 memory, active data segment [1024, 1536) (512 non-zero bytes = 2 blocks @ 256B),
	// f0 (hot) loads from 1024, f1 (cold) loads from 1280.
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}, results = []u8{0x7F}})
	append(&m.func_types, 0, 0)
	// f0: i32.const 1024; i32.load align=2 offset=0; end
	b0 := []u8{0x00, 0x41, 0x80, 0x08, 0x28, 0x02, 0x00, 0x0B}
	// f1: i32.const 1280; i32.load align=2 offset=0; end
	b1 := []u8{0x00, 0x41, 0x80, 0x0A, 0x28, 0x02, 0x00, 0x0B}
	append(&m.codes, b0, b1)
	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x01}

	payload := make([]u8, 512)
	defer delete(payload)
	for i in 0 ..< 512 { payload[i] = u8((i % 251) + 1) }
	append(&m.datas, wasm.Data_Segment{
		flags       = 0,
		offset_expr = []u8{0x41, 0x80, 0x08, 0x0B}, // i32.const 1024
		bytes       = payload,
	})
	append(&m.exports, wasm.Export{name = "hot", kind = .Func, index = 0})
	append(&m.exports, wasm.Export{name = "cold", kind = .Func, index = 1})
	append(&m.exports, wasm.Export{name = "memory", kind = .Memory, index = 0})

	// 1. Instrument with --trace-data --data-block=256
	inst_bytes, irep, ierr := wasm.instrument_module(&m, wasm.Instrument_Options{
		trace_data      = true,
		data_block_size = 256,
	})
	testing.expect_value(t, ierr, wasm.Error.None)
	defer delete(inst_bytes)
	testing.expect_value(t, irep.data_min, u32(1024))
	testing.expect_value(t, irep.data_max, u32(1536))
	testing.expect_value(t, irep.data_block_size, u32(256))
	testing.expect_value(t, irep.data_num_blocks, 2)

	mi, perr := wasm.parse_module(inst_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&mi)
	for body in mi.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	}

	// 2. Shake with --gc-data-profile (only block 0 touched -> block 1's 256 bytes zeroed & trimmed!)
	hot_defs := []bool{true, false}
	hot_data := []bool{true, false}
	shaken, srep, serr := wasm.shake_module(&m, wasm.Shake_Options{
		has_profile        = true,
		profile_hot_defs   = hot_defs,
		cold_policy        = .Trap,
		gc_data_profile    = true,
		profile_data_min   = 1024,
		profile_data_block = 256,
		profile_hot_data   = hot_data,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken)
	testing.expect_value(t, srep.profile_data_zeroed_bytes, 256)
	testing.expect_value(t, srep.kept_data_bytes, 256)

	// 3. Split with --on-cold=split --gc-data-profile: primary keeps block 0, secondary gets block 1 as active segment!
	sout, sperr := wasm.split_module(&m, wasm.Shake_Options{
		has_profile        = true,
		profile_hot_defs   = hot_defs,
		cold_policy        = .Split,
		gc_data_profile    = true,
		profile_data_min   = 1024,
		profile_data_block = 256,
		profile_hot_data   = hot_data,
	})
	testing.expect_value(t, sperr, wasm.Error.None)
	defer wasm.split_output_destroy(&sout)
	testing.expect_value(t, sout.report.cold_data_moved_bytes, 256)

	sm, smerr := wasm.parse_module(sout.secondary_bytes)
	testing.expect_value(t, smerr, wasm.Error.None)
	defer wasm.module_destroy(&sm)
	testing.expect_value(t, len(sm.datas), 1)
	testing.expect_value(t, sm.datas[0].flags, u32(0)) // active data segment restoring [1280, 1536)!
	testing.expect_value(t, len(sm.datas[0].bytes), 256)
}

@(test)
test_v04_trace_blocks_and_prune_cold_blocks :: proc(t: ^testing.T) {
	// Build a function with an `if / else` where the `else` arm is >= 32 bytes and calls `f1` (hot in profile
	// ONLY via this arm -> once pruned, `f1` becomes unreachable and deleted!).
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}})
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}, results = []u8{0x7F}})
	append(&m.func_types, 0, 1)

	b0_dyn := make([dynamic]u8)
	defer delete(b0_dyn)
	append(&b0_dyn, 0x00) // 0 locals
	append(&b0_dyn, 0x20, 0x00) // local.get 0
	append(&b0_dyn, 0x04, 0x7F) // if (result i32)
	// then-arm: 28 nops + i32.const 11 (30 bytes >= 24)
	for _ in 0 ..< 28 { append(&b0_dyn, 0x01) }
	append(&b0_dyn, 0x41, 11)
	append(&b0_dyn, 0x05) // else
	// else-arm: 28 nops + call f1 (30 bytes >= 24)
	for _ in 0 ..< 28 { append(&b0_dyn, 0x01) }
	append(&b0_dyn, 0x10, 0x01)
	append(&b0_dyn, 0x0B, 0x0B) // end if, end func

	b1 := []u8{0x00, 0x41, 77, 0x0B}
	append(&m.codes, b0_dyn[:], b1)
	append(&m.exports, wasm.Export{name = "dispatch", kind = .Func, index = 0})

	// Instrument with --trace-blocks --min-block-func=16 --min-block-arm=24
	inst_bytes, irep, ierr := wasm.instrument_module(&m, wasm.Instrument_Options{
		trace_blocks   = true,
		min_block_func = 16,
		min_block_arm  = 24,
	})
	testing.expect_value(t, ierr, wasm.Error.None)
	defer delete(inst_bytes)
	testing.expect_value(t, irep.block_sites, 2) // then-arm + else-arm

	mi, perr := wasm.parse_module(inst_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&mi)
	for body in mi.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	}

	// Shake with site 0 (then) hot, site 1 (else) cold -> else-arm becomes 1B `unreachable`,
	// AND `f1` becomes completely unreachable (cascading DCE!) AND all 28 `nop`s in then-arm vanish!
	hot_defs := []bool{true, true}
	hot_blks := []bool{true, false}
	shaken, srep, serr := wasm.shake_module(&m, wasm.Shake_Options{
		has_profile          = true,
		profile_hot_defs     = hot_defs,
		cold_policy          = .Trap,
		prune_cold_blocks    = true,
		profile_min_blk_func = 16,
		profile_min_blk_arm  = 24,
		profile_hot_blocks   = hot_blks,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken)
	testing.expect_value(t, srep.profile_pruned_blocks, 1)
	testing.expect_value(t, srep.kept_funcs, 1) // f1 vanished via cascading DCE!
	testing.expect_value(t, srep.compact_nops_stripped, 28)
}

@(test)
test_v04_cold_call_fold_and_dead_local_compaction :: proc(t: ^testing.T) {
	// f0 (hot) has 3 declared i32 locals (local 1 dead, local 2 used, local 3 dead),
	// calls f1 (cold) inside an `if` followed by dead tail calling f2 (hot-marked but only reachable after f1!).
	// Expect: `call f1` folds to `unreachable`, dead tail `call f2` truncated -> BOTH f1 and f2 vanish,
	// and dead locals 1 & 3 are compacted so local 2 remaps to local 1!
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}})
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
	append(&m.func_types, 0, 1, 1)

	b0 := []u8{
		0x01, 0x03, 0x7F, // 3 declared i32 locals (indices 1, 2, 3; param is 0)
		0x20, 0x00,       // local.get 0
		0x21, 0x02,       // local.set 2 (ONLY local 2 is used!)
		0x20, 0x00,       // local.get 0
		0x04, 0x40,       // if void
		0x10, 0x01,       // call f1 (cold!) -> folds to unreachable
		0x10, 0x02,       // dead tail calling f2 -> truncated!
		0x0B,             // end if
		0x01,             // nop -> stripped!
		0x20, 0x02,       // local.get 2 -> remapped to local 1!
		0x0B,             // end func
	}
	b1 := []u8{0x00, 0x0B}
	b2 := []u8{0x00, 0x0B}
	append(&m.codes, b0, b1, b2)
	append(&m.exports, wasm.Export{name = "main", kind = .Func, index = 0})

	hot_defs := []bool{true, false, true}
	shaken, rep, serr := wasm.shake_module(&m, wasm.Shake_Options{
		has_profile      = true,
		profile_hot_defs = hot_defs,
		cold_policy      = .Trap,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken)
	testing.expect_value(t, rep.profile_folded_cold_calls, 1)
	testing.expect_value(t, rep.profile_truncated_tails, 1)
	testing.expect_value(t, rep.compact_nops_stripped, 1)
	testing.expect_value(t, rep.compact_locals_removed, 2)
	testing.expect_value(t, rep.kept_funcs, 1) // both f1 AND f2 vanished completely!

	mo, perr := wasm.parse_module(shaken)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&mo)
	refs: wasm.Expr_Refs
	defer wasm.expr_refs_destroy(&refs)
	testing.expect_value(t, wasm.scan_code_body(mo.codes[0], &refs), wasm.Error.None)
}

@(test)
test_v04_profile_json_data_and_blocks :: proc(t: ^testing.T) {
	json := `{"definedFuncs":10,"executed_funcs":[0,3,9],"data_trace":{"min":1024,"max":2048,"block_size":256,"num_blocks":4,"touched_blocks":[0,2]},"block_trace":{"min_func":256,"min_arm":128,"num_sites":5,"executed_sites":[1,4]}}`
	prof, err := wasm.parse_profile_data(transmute([]u8)string(json), 10)
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.profile_data_destroy(&prof)

	testing.expect_value(t, prof.hot_count, 3)
	testing.expect(t, prof.has_data, "expected has_data")
	testing.expect_value(t, prof.data_min, u32(1024))
	testing.expect_value(t, prof.data_block_size, u32(256))
	testing.expect_value(t, prof.data_hot_count, 2)
	testing.expect(t, prof.data_hot_blocks[0] && !prof.data_hot_blocks[1] && prof.data_hot_blocks[2], "data mask mismatch")

	testing.expect(t, prof.has_blocks, "expected has_blocks")
	testing.expect_value(t, prof.min_block_func, 256)
	testing.expect_value(t, prof.min_block_arm, 128)
	testing.expect_value(t, prof.block_hot_count, 2)
	testing.expect(t, !prof.block_hot_sites[0] && prof.block_hot_sites[1] && prof.block_hot_sites[4], "block mask mismatch")
}

// ============================================================================
// v0.5.0 Unit Tests: Preinit, Fine-Grained Data Tracing, --opt, --reorder-funcs
// ============================================================================

@(test)
test_v05_expose_globals_and_preinit_snapshot :: proc(t: ^testing.T) {
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}, results = []u8{0x7F}})
	append(&m.func_types, 0, 1) // f0 = start (void), f1 = init_fn () -> i32

	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x01} // 1 memory, min=1 page

	// 4 mutable scalar globals (i32, i64, f32, f64) + 1 immutable i32 global
	append(&m.globals,
		wasm.Global_Def{valtype = []u8{0x7F}, mutable = 1, init_expr = []u8{0x41, 0x00, 0x0B}},
		wasm.Global_Def{valtype = []u8{0x7E}, mutable = 1, init_expr = []u8{0x42, 0x00, 0x0B}},
		wasm.Global_Def{valtype = []u8{0x7D}, mutable = 1, init_expr = []u8{0x43, 0, 0, 0, 0, 0x0B}},
		wasm.Global_Def{valtype = []u8{0x7C}, mutable = 1, init_expr = []u8{0x44, 0, 0, 0, 0, 0, 0, 0, 0, 0x0B}},
		wasm.Global_Def{valtype = []u8{0x7F}, mutable = 0, init_expr = []u8{0x41, 0x07, 0x0B}},
	)
	append(&m.exports, wasm.Export{name = "init_fn", kind = .Func, index = 1})
	m.has_start = true
	m.start_func = 0
	// f0 initializes passive seg 0 via memory.init, f1 returns 1
	append(&m.codes,
		[]u8{0x00, 0x41, 0x00, 0x41, 0x00, 0x41, 0x04, 0xFC, 0x08, 0x00, 0x00, 0x0B},
		[]u8{0x00, 0x41, 0x01, 0x0B},
	)
	append(&m.datas, wasm.Data_Segment{flags = 1, bytes = []u8{1, 2, 3, 4}})
	m.has_data_count = true
	m.data_count = 1

	// Step 1: expose-globals
	exp_bytes, erep, eerr := wasm.expose_globals_module(&m)
	testing.expect_value(t, eerr, wasm.Error.None)
	defer delete(exp_bytes)
	testing.expect_value(t, erep.exposed_globals, 4)
	testing.expect(t, erep.exposed_memory, "expected __ws_mem exported")

	m_exp, perr := wasm.parse_module(exp_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&m_exp)
	found_mem := false
	found_g3 := false
	found_g4 := false
	for ex in m_exp.exports {
		if ex.name == "__ws_mem" && ex.kind == .Memory { found_mem = true }
		if ex.name == "__ws_g_3" && ex.kind == .Global && ex.index == 3 { found_g3 = true }
		if ex.name == "__ws_g_4" { found_g4 = true }
	}
	testing.expect(t, found_mem && found_g3 && !found_g4, "unexpected exposed exports")

	// Step 2: Build WSS1 snapshot (mem_pages=2, 4 globals, 1 chunk with 20B zero run inside)
	snap := make([dynamic]u8)
	defer delete(snap)
	put_u32 :: proc(b: ^[dynamic]u8, v: u32) {
		append(b, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
	}
	put_u64 :: proc(b: ^[dynamic]u8, v: u64) {
		for sh in u32(0) ..< 8 { append(b, u8(v >> (sh * 8))) }
	}
	append(&snap, 'W', 'S', 'S', '1')
	put_u32(&snap, 2) // mem_pages = 2
	put_u32(&snap, 4) // num_globals = 4
	put_u32(&snap, 1) // num_chunks = 1
	// g0: i32 = -42
	neg42: i32 = -42
	put_u32(&snap, 0); append(&snap, 0x7F); put_u32(&snap, u32(neg42))
	// g1: i64 = 0x0102030405060708
	put_u32(&snap, 1); append(&snap, 0x7E); put_u64(&snap, 0x0102030405060708)
	// g2: f32 = 3.5 (0x40600000)
	put_u32(&snap, 2); append(&snap, 0x7D); put_u32(&snap, 0x40600000)
	// g3: f64 = -12.25 (0xC028800000000000)
	put_u32(&snap, 3); append(&snap, 0x7C); put_u64(&snap, 0xC028800000000000)
	// chunk at offset 16: [0xAA, 0xBB] + 20 zeros + [0xCC, 0xDD]
	put_u32(&snap, 16)
	put_u32(&snap, 24)
	append(&snap, 0xAA, 0xBB)
	for _ in 0 ..< 20 { append(&snap, 0) }
	append(&snap, 0xCC, 0xDD)

	pre_bytes, prep, prerr := wasm.preinit_module(&m, wasm.Preinit_Options{
		snapshot_bytes = snap[:],
		noop_funcs     = []string{"init_fn=777"},
		drop_start     = true,
	})
	testing.expect_value(t, prerr, wasm.Error.None)
	defer delete(pre_bytes)
	testing.expect_value(t, prep.patched_globals, 4)
	testing.expect_value(t, prep.nooped_funcs, 1)
	testing.expect(t, prep.dropped_start, "expected dropped_start")
	testing.expect_value(t, prep.data_segments, 2) // zero-run split into 2 active segments
	testing.expect_value(t, prep.data_bytes, 4)

	m_pre, perr2 := wasm.parse_module(pre_bytes)
	testing.expect_value(t, perr2, wasm.Error.None)
	defer wasm.module_destroy(&m_pre)
	testing.expect(t, !m_pre.has_start, "start section should be dropped")
	testing.expect(t, !m_pre.has_data_count, "data count should vanish when no data_refs remain")
	testing.expect_value(t, len(m_pre.datas), 2)
	// Verify memory min raised to 2
	mr := wasm.reader_init(m_pre.memory_raw)
	mcnt, _ := wasm.read_uleb32(&mr)
	testing.expect_value(t, mcnt, u32(1))
	_, mmin, _, _, _ := wasm.read_limits(&mr)
	testing.expect_value(t, mmin, u64(2))
	// Verify g0 == -42
	g0v, g0ok := wasm.eval_const_i32_expr(m_pre.globals[0].init_expr)
	testing.expect(t, g0ok && g0v == -42, "g0 init_expr should evaluate to -42")
	// Verify init_fn returns 777
	testing.expect(t, len(m_pre.codes[1]) >= 4 && m_pre.codes[1][0] == 0x00 && m_pre.codes[1][1] == 0x41, "init_fn should be i32.const 777")
}

@(test)
test_v05_fine_grained_data_block_64_and_32 :: proc(t: ^testing.T) {
	// 12 MiB span at 64 B granularity requires 3072 i64 globals (<= 4096 v0.5 cap!).
	bs, sh, nb, nw := wasm.choose_data_block_params(0, 12 * 1024 * 1024, 64)
	testing.expect_value(t, bs, u32(64))
	testing.expect_value(t, sh, u32(6))
	testing.expect_value(t, nb, 196608)
	testing.expect_value(t, nw, 3072)

	// Instrument a module with 128 KiB data at 32 B granularity (64+ globals -> exercises 2-level 64x64 br_table!).
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}})
	append(&m.func_types, 0)
	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x04}
	append(&m.exports, wasm.Export{name = "load_u8", kind = .Func, index = 0})
	append(&m.codes, []u8{0x00, 0x20, 0x00, 0x2D, 0x00, 0x00, 0x0B})
	big_data := make([]u8, 131072)
	defer delete(big_data)
	big_data[0] = 1
	big_data[len(big_data) - 1] = 2
	append(&m.datas, wasm.Data_Segment{flags = 0, offset_expr = []u8{0x41, 0x00, 0x0B}, bytes = big_data})

	inst_bytes, irep, ierr := wasm.instrument_module(&m, wasm.Instrument_Options{
		trace_data      = true,
		data_block_size = 32,
	})
	testing.expect_value(t, ierr, wasm.Error.None)
	defer delete(inst_bytes)
	testing.expect_value(t, irep.data_block_size, u32(32))
	testing.expect_value(t, irep.data_mask_words, 64)

	mi, perr := wasm.parse_module(inst_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&mi)
	for body in mi.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	}
}

@(test)
test_v05_opt_peephole_dae_and_leaf_inline :: proc(t: ^testing.T) {
	// f0 (exported `main(x: i32) -> i32`):
	//   - contains `nop`, `i32.const 99; drop`, `local.tee 1; drop`, empty trailing `else`,
	//     empty `if (void) end`, untargeted `block (void)` wrapping `br 1`, and `if (void) unreachable else ... end`
	//   - calls f1(x, 123) where f1 ignores its 2nd param (DAE!)
	//   - calls f2(res) where f2 is tiny leaf `local.get 0; i32.const 7; i32.add; end` (Leaf inline!)
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}})
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F}, params = []u8{0x7F, 0x7F}, results = []u8{0x7F}})
	append(&m.func_types, 0, 1, 0) // f0: (i32)->i32, f1: (i32,i32)->i32, f2: (i32)->i32
	append(&m.exports, wasm.Export{name = "main", kind = .Func, index = 0})

	// f0 body: 1 local (i32, idx 1)
	b0 := []u8{
		0x01, 0x01, 0x7F, // 1 i32 local (idx 1)
		0x01,             // nop
		0x41, 0x63, 0x1A, // i32.const 99; drop -> folded!
		0x20, 0x00, 0x22, 0x01, 0x1A, // local.get 0; local.tee 1; drop -> local.set 1!
		0x20, 0x00, 0x04, 0x40, 0x05, 0x0B, // if void else end -> empty else + empty if -> drop -> folded with local.get 0!
		0x02, 0x40,       // block $outer (targeted)
		0x02, 0x40,       // block $unused (untargeted -> collapsed, br 1 -> br 0!)
		0x20, 0x00, 0x0D, 0x01, // local.get 0; br_if 1
		0x0B,             // end $unused
		0x0B,             // end $outer
		0x20, 0x01,       // local.get 1 (arg0)
		0x41, 0x7B,       // i32.const 123 (unused arg1 -> dropped + folded after DAE!)
		0x10, 0x01,       // call f1
		0x10, 0x02,       // call f2 (tiny leaf -> inlined!)
		0x0B,             // end func
	}
	// f1: (a: i32, unused_b: i32) -> i32, has 1 declared local (idx 2 -> shifts to idx 1 after DAE!)
	b1 := []u8{
		0x01, 0x01, 0x7F, // 1 i32 local (orig idx 2)
		0x20, 0x00, 0x41, 0x01, 0x6A, 0x21, 0x02, // local 2 = a + 1
		0x20, 0x02, 0x20, 0x02, 0x6A, // return local2 + local2 (big enough not to inline)
		0x41, 0x03, 0x6A, 0x41, 0x05, 0x6A, 0x0B,
	}
	// f2: tiny leaf (x: i32) -> i32: x + 7
	b2 := []u8{0x00, 0x20, 0x00, 0x41, 0x07, 0x6A, 0x0B}
	append(&m.codes, b0, b1, b2)

	shaken, rep, serr := wasm.shake_module(&m, wasm.Shake_Options{
		opt      = true,
		icf_mode = .Safe,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken)

	testing.expect(t, rep.opt_peephole_edits >= 4, "expected peephole edits")
	testing.expect_value(t, rep.opt_dae_funcs, 1)
	testing.expect_value(t, rep.opt_dae_params, 1)
	testing.expect_value(t, rep.opt_inlined_funcs, 1)
	testing.expect_value(t, rep.opt_inlined_sites, 1)

	mo, perr := wasm.parse_module(shaken)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&mo)
	// f2 was inlined and eliminated -> only 2 funcs remain (main + f1), and only 1 deduped type (i32)->(i32)!
	testing.expect_value(t, len(mo.codes), 2)
	testing.expect_value(t, len(mo.types), 1)
	for body in mo.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	}
}

@(test)
test_v05_reorder_funcs_and_name_section :: proc(t: ^testing.T) {
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}, results = []u8{0x7F}})
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
	append(&m.func_types, 0, 0, 0, 1) // f0, f1, f2 -> i32; f3 = start () -> ()
	// f2 is exported and calls f0; f3 (start) calls f1
	append(&m.codes,
		[]u8{0x00, 0x41, 0x0A, 0x0B},       // f0: return 10
		[]u8{0x00, 0x41, 0x14, 0x0B},       // f1: return 20
		[]u8{0x00, 0x10, 0x00, 0x0B},       // f2: call f0
		[]u8{0x00, 0x10, 0x01, 0x1A, 0x0B}, // f3: call f1; drop
	)
	append(&m.exports, wasm.Export{name = "entry", kind = .Func, index = 2})
	m.has_start = true
	m.start_func = 3

	// Attach a "name" custom section with subsection 1 function names.
	name_payload := make([dynamic]u8)
	defer delete(name_payload)
	sub1 := make([dynamic]u8)
	defer delete(sub1)
	wasm.write_uleb32(&sub1, 4)
	wasm.write_uleb32(&sub1, 0); wasm.write_name(&sub1, "fn_zero")
	wasm.write_uleb32(&sub1, 1); wasm.write_name(&sub1, "fn_one")
	wasm.write_uleb32(&sub1, 2); wasm.write_name(&sub1, "fn_entry")
	wasm.write_uleb32(&sub1, 3); wasm.write_name(&sub1, "fn_start")
	wasm.write_byte(&name_payload, 1)
	wasm.write_uleb32(&name_payload, u32(len(sub1)))
	wasm.write_bytes(&name_payload, sub1[:])
	append(&m.customs, wasm.Custom_Section{name = "name", payload = name_payload[:]})

	shaken, rep, serr := wasm.shake_module(&m, wasm.Shake_Options{
		reorder_funcs = true,
		strip_custom  = false,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken)
	testing.expect(t, rep.reordered_funcs, "expected reordered_funcs")

	mo, perr := wasm.parse_module(shaken)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&mo)
	testing.expect_value(t, len(mo.codes), 4)
	// Start function should be first in DFS order (new idx 0), and its name in "name" section must still be "fn_start"!
	testing.expect_value(t, mo.start_func, u32(0))
	testing.expect_value(t, mo.func_names[mo.start_func], "fn_start")
	testing.expect_value(t, mo.func_names[mo.exports[0].index], "fn_entry")
	for body in mo.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	}
}

@(test)
test_v06_dts_generation_and_local_names :: proc(t: ^testing.T) {
	m: wasm.Module
	defer wasm.module_destroy(&m)
	// Types:
	// 0: (i32, i64, f32, funcref, externref) -> (i32, i64)
	// 1: (i32) -> ()
	append(&m.types, wasm.Func_Type{
		raw     = []u8{0x60, 0x05, 0x7F, 0x7E, 0x7D, 0x70, 0x6F, 0x02, 0x7F, 0x7E},
		params  = []u8{0x7F, 0x7E, 0x7D, 0x70, 0x6F},
		results = []u8{0x7F, 0x7E},
	})
	append(&m.types, wasm.Func_Type{
		raw     = []u8{0x60, 0x01, 0x7F, 0x00},
		params  = []u8{0x7F},
		results = nil,
	})
	append(&m.imports, wasm.Import{module_name = "env", field_name = "log", kind = .Func, type_idx = 1})
	append(&m.imp_func_types, 1)
	m.n_func_imports = 1
	append(&m.func_types, 0)
	append(&m.codes, []u8{0x00, 0x20, 0x00, 0x20, 0x01, 0x0B})
	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x01}
	append(&m.globals,
		wasm.Global_Def{valtype = []u8{0x7F}, mutable = 0, init_expr = []u8{0x41, 0x07, 0x0B}},
		wasm.Global_Def{valtype = []u8{0x7E}, mutable = 1, init_expr = []u8{0x42, 0x09, 0x0B}},
	)
	append(&m.exports,
		wasm.Export{name = "memory", kind = .Memory, index = 0},
		wasm.Export{name = "compute", kind = .Func, index = 1},
		wasm.Export{name = "g_const", kind = .Global, index = 0},
		wasm.Export{name = "g_mut", kind = .Global, index = 1},
	)

	// Attach custom "name" section subsection 2 with local parameter names for func 1 ("width", "default", "scale").
	name_payload := make([dynamic]u8)
	defer delete(name_payload)
	sub2 := make([dynamic]u8)
	defer delete(sub2)
	wasm.write_uleb32(&sub2, 1) // 1 func
	wasm.write_uleb32(&sub2, 1) // func idx 1
	wasm.write_uleb32(&sub2, 3) // 3 named params
	wasm.write_uleb32(&sub2, 0); wasm.write_name(&sub2, "width")
	wasm.write_uleb32(&sub2, 1); wasm.write_name(&sub2, "default") // reserved keyword -> sanitized to default_
	wasm.write_uleb32(&sub2, 2); wasm.write_name(&sub2, "scale")
	wasm.write_byte(&name_payload, 2)
	wasm.write_uleb32(&name_payload, u32(len(sub2)))
	wasm.write_bytes(&name_payload, sub2[:])
	append(&m.customs, wasm.Custom_Section{name = "name", payload = name_payload[:]})

	dts, err := wasm.generate_dts(&m)
	testing.expect_value(t, err, wasm.Error.None)
	defer delete(dts)

	testing.expect(t, strings.contains(dts, "export interface WasmImports"), "missing WasmImports")
	testing.expect(t, strings.contains(dts, "readonly log: (arg0: number) => void;"), "missing log import")
	testing.expect(t, strings.contains(dts, "readonly compute: (width: number, default_: bigint, scale: number, arg3: Function | null, arg4: unknown) => readonly [number, bigint];"), "missing multi-value named compute sig")
	testing.expect(t, strings.contains(dts, `readonly g_const: Readonly<WebAssembly.Global<"i32">>;`), "missing readonly global")
	testing.expect(t, strings.contains(dts, `readonly g_mut: WebAssembly.Global<"i64">;`), "missing mutable global")

	// Also verify --module-name + --split-manifest emission.
	manifest := `{"version":1,"primary":"primary.wasm","hotExports":["memory","compute"],"chunks":[{"id":0,"name":"chunk_blur","file":"chunk_blur.wasm","exports":["compute"]}]}`
	dts2, err2 := wasm.generate_dts(&m, wasm.Dts_Options{
		module_name         = "my-wasm",
		split_manifest_json = transmute([]u8)manifest,
	})
	testing.expect_value(t, err2, wasm.Error.None)
	defer delete(dts2)
	testing.expect(t, strings.contains(dts2, `declare module "my-wasm"`), "missing module wrapper")
	testing.expect(t, strings.contains(dts2, `export type ChunkName = "chunk_blur";`), "missing ChunkName")
	testing.expect(t, strings.contains(dts2, "export interface SplitWasmInstance"), "missing SplitWasmInstance")
}

@(test)
test_v06_specialize_ro_data_and_br_table :: proc(t: ^testing.T) {
	m: wasm.Module
	defer wasm.module_destroy(&m)
	// Types:
	// 0: (i32, i32) -> (i32)  -- dispatch(x, mode)
	// 1: (i32) -> (i32)       -- kernel_0, kernel_1, kernel_2
	append(&m.types,
		wasm.Func_Type{raw = []u8{0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F}, params = []u8{0x7F, 0x7F}, results = []u8{0x7F}},
		wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}},
	)
	append(&m.func_types, 1, 1, 1, 0)
	// Read-only memory with 4-byte i32 LUT at offset 16: [10, 20, 30]
	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x01}
	append(&m.datas, wasm.Data_Segment{
		flags       = 0,
		offset_expr = []u8{0x41, 0x10, 0x0B},
		bytes       = []u8{10, 0, 0, 0, 20, 0, 0, 0, 30, 0, 0, 0},
	})
	// f0 = kernel_0(x): x + 1
	// f1 = kernel_1(x): x + 2
	// f2 = kernel_2(x): x + i32.load(16 + 8) = x + 30
	// f3 = dispatch(x, mode): br_table over mode -> f0 / f1 / f2!
	f0 := []u8{0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B}
	f1 := []u8{0x00, 0x20, 0x00, 0x41, 0x02, 0x6A, 0x0B}
	f2 := []u8{0x00, 0x20, 0x00, 0x41, 0x18, 0x28, 0x02, 0x00, 0x6A, 0x0B}
	f3 := []u8{
		0x00,
		0x02, 0x40,       // block $c2
		0x02, 0x40,       // block $c1
		0x02, 0x40,       // block $c0
		0x20, 0x01,       // local.get mode
		0x0E, 0x02, 0x00, 0x01, 0x02, // br_table 0 1 2
		0x0B,             // end $c0
		0x20, 0x00, 0x10, 0x00, 0x0F, // return f0(x)
		0x0B,             // end $c1
		0x20, 0x00, 0x10, 0x01, 0x0F, // return f1(x)
		0x0B,             // end $c2
		0x20, 0x00, 0x10, 0x02, 0x0F, // return f2(x)
		0x0B,
	}
	append(&m.codes, f0, f1, f2, f3)
	append(&m.exports, wasm.Export{name = "dispatch", kind = .Func, index = 3})

	sargs := []wasm.Spec_Arg{{arg_idx = 1, raw_val = "2"}}
	tgts := []wasm.Spec_Target{{export_name = "dispatch", args = sargs}}
	out_bytes, rep, serr := wasm.specialize_module(&m, wasm.Specialize_Options{
		targets        = tgts,
		keep_signature = false,
		run_opt        = true,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(out_bytes)

	testing.expect(t, rep.ro_memory_enabled, "expected ro_memory_enabled")
	testing.expect_value(t, rep.switches_folded, 1)
	testing.expect(t, rep.dead_arms_eliminated >= 2, "expected dead switch arms eliminated")

	mo, perr := wasm.parse_module(out_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&mo)
	// f0 and f1 must be completely eliminated! Only specialized dispatch (+ f2 if not inlined) survive!
	testing.expect(t, len(mo.codes) <= 2, "expected dead kernels f0 & f1 eliminated")
	// Signature of `dispatch` must be narrowed to 1 param (i32)->(i32)!
	ti, ok := wasm.func_type_index(&mo, mo.exports[0].index)
	testing.expect(t, ok, "export type lookup failed")
	testing.expect_value(t, len(mo.types[ti].params), 1)
	for body in mo.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	}
}

@(test)
test_v06_multi_chunk_split_traces_and_clusters :: proc(t: ^testing.T) {
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}, results = []u8{0x7F}})
	// 5 functions: f0=hot, f1=cold_a (calls f3 shared), f2=cold_b (calls f3 shared), f3=shared, f4=rest
	append(&m.func_types, 0, 0, 0, 0, 0)
	append(&m.codes,
		[]u8{0x00, 0x41, 0x01, 0x0B},       // f0 hot
		[]u8{0x00, 0x10, 0x03, 0x0B},       // f1 -> call f3
		[]u8{0x00, 0x10, 0x03, 0x0B},       // f2 -> call f3
		[]u8{0x00, 0x41, 0x2A, 0x0B},       // f3 shared
		[]u8{0x00, 0x41, 0x63, 0x0B},       // f4 rest
	)
	append(&m.exports,
		wasm.Export{name = "hot", kind = .Func, index = 0},
		wasm.Export{name = "feat_a", kind = .Func, index = 1},
		wasm.Export{name = "feat_b", kind = .Func, index = 2},
		wasm.Export{name = "rest", kind = .Func, index = 4},
	)

	hot_defs := []bool{true, false, false, false, false}
	tr_a := []bool{false, true, false, true, false}
	tr_b := []bool{false, false, true, true, false}
	ctraces := []wasm.Cluster_Trace_Input{
		{name = "chunk_a", hot_defs = tr_a},
		{name = "chunk_b", hot_defs = tr_b},
	}

	ms, err := wasm.split_module_multi(&m, wasm.Multi_Split_Options{
		shake          = wasm.Shake_Options{has_profile = true, profile_hot_defs = hot_defs, cold_policy = .Split},
		cluster_traces = ctraces,
		primary_name   = "primary.wasm",
	})
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.multi_split_output_destroy(&ms)

	// Expect 4 chunks: chunk_a, chunk_b, chunk_shared, chunk_rest!
	testing.expect_value(t, len(ms.chunks), 4)
	pm, perr := wasm.parse_module(ms.primary_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&pm)
	for ch in ms.chunks {
		cm, cerr := wasm.parse_module(ch.bytes)
		testing.expect_value(t, cerr, wasm.Error.None)
		wasm.module_destroy(&cm)
	}

	// Verify automatic --clusters=2 mode too!
	ms2, err2 := wasm.split_module_multi(&m, wasm.Multi_Split_Options{
		shake        = wasm.Shake_Options{has_profile = true, profile_hot_defs = hot_defs, cold_policy = .Split},
		clusters     = 2,
		primary_name = "primary.wasm",
	})
	testing.expect_value(t, err2, wasm.Error.None)
	defer wasm.multi_split_output_destroy(&ms2)
	testing.expect(t, len(ms2.chunks) >= 1 && len(ms2.chunks) <= 2, "expected 1..2 auto clusters")
}

@(test)
test_v06_fuse_multi_memory_and_table :: proc(t: ^testing.T) {
	// Module A: mem 0 (data "AA" at 0), export memory + read_a() -> i32.load(0), import env.ping
	ma: wasm.Module
	defer wasm.module_destroy(&ma)
	append(&ma.types,
		wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}},
		wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}, results = []u8{0x7F}},
	)
	append(&ma.imports, wasm.Import{module_name = "env", field_name = "ping", kind = .Func, type_idx = 0})
	append(&ma.imp_func_types, 0)
	ma.n_func_imports = 1
	append(&ma.func_types, 1)
	append(&ma.codes, []u8{0x00, 0x10, 0x00, 0x41, 0x00, 0x28, 0x02, 0x00, 0x0B}) // call ping; i32.load(0)
	ma.has_memory = true
	ma.memory_raw = []u8{0x01, 0x00, 0x01}
	append(&ma.datas, wasm.Data_Segment{flags = 0, offset_expr = []u8{0x41, 0x00, 0x0B}, bytes = []u8{0x11, 0x22, 0x33, 0x44}})
	append(&ma.exports,
		wasm.Export{name = "memory", kind = .Memory, index = 0},
		wasm.Export{name = "read_val", kind = .Func, index = 1},
	)

	// Module B: mem 0 (data at 0), export memory + read_val() -> i32.load(0), SAME import env.ping!
	mb: wasm.Module
	defer wasm.module_destroy(&mb)
	append(&mb.types,
		wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}},
		wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}, results = []u8{0x7F}},
	)
	append(&mb.imports, wasm.Import{module_name = "env", field_name = "ping", kind = .Func, type_idx = 0})
	append(&mb.imp_func_types, 0)
	mb.n_func_imports = 1
	append(&mb.func_types, 1)
	append(&mb.codes, []u8{0x00, 0x10, 0x00, 0x41, 0x00, 0x28, 0x02, 0x00, 0x0B})
	mb.has_memory = true
	mb.memory_raw = []u8{0x01, 0x00, 0x01}
	append(&mb.datas, wasm.Data_Segment{flags = 0, offset_expr = []u8{0x41, 0x00, 0x0B}, bytes = []u8{0x55, 0x66, 0x77, 0x88}})
	append(&mb.exports,
		wasm.Export{name = "memory", kind = .Memory, index = 0},
		wasm.Export{name = "read_val", kind = .Func, index = 1},
	)

	mods := []^wasm.Module{&ma, &mb}
	prefixes := []string{"a_", "b_"}
	fused, rep, ferr := wasm.fuse_modules(mods, wasm.Fuse_Options{prefixes = prefixes, run_opt = true})
	testing.expect_value(t, ferr, wasm.Error.None)
	defer delete(fused)

	testing.expect_value(t, rep.total_memories, 2)
	testing.expect_value(t, rep.deduped_imports, 1)
	testing.expect_value(t, rep.exports_count, 4)

	fm, perr := wasm.parse_module(fused)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&fm)
	testing.expect_value(t, len(fm.imports), 1) // deduped env.ping!
	testing.expect_value(t, len(fm.datas), 2)
	testing.expect_value(t, fm.datas[1].flags, u32(2))
	testing.expect_value(t, fm.datas[1].mem_idx, u32(1))
	for body in fm.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	}
}

@(test)
test_v07_defrag_shrink_memory_min_and_hwm_instrument :: proc(t: ^testing.T) {
	// Module with bloated initial memory (min=64 pages = 4 MiB, max=1024 growable) and tiny active data at 1024..1032.
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}})
	append(&m.func_types, 0)
	// func(addr: i32) -> i32 { return i32.load(addr) }
	append(&m.codes, []u8{0x00, 0x20, 0x00, 0x28, 0x02, 0x00, 0x0B})
	m.has_memory = true
	// 1 memory, flags=1 (has max), min=64 (0x40), max=1024 (0x80 0x08)
	m.memory_raw = []u8{0x01, 0x01, 0x40, 0x80, 0x08}
	append(&m.datas, wasm.Data_Segment{
		flags       = 0,
		offset_expr = []u8{0x41, 0x80, 0x08, 0x0B}, // i32.const 1024
		bytes       = []u8{1, 2, 3, 4, 5, 6, 7, 8},
	})
	append(&m.exports,
		wasm.Export{name = "memory", kind = .Memory, index = 0},
		wasm.Export{name = "load_i32", kind = .Func, index = 0},
	)

	// 1. Instrument with --trace-mem-hwm
	inst_bytes, irep, ierr := wasm.instrument_module(&m, wasm.Instrument_Options{trace_mem_hwm = true})
	testing.expect_value(t, ierr, wasm.Error.None)
	defer delete(inst_bytes)
	testing.expect(t, irep.mem_hwm_enabled, "expected mem_hwm_enabled=true")

	im, perr := wasm.parse_module(inst_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&im)
	has_hwm_exp := false
	has_pages_exp := false
	for ex in im.exports {
		if ex.name == "__wasmshake_mem_hwm" { has_hwm_exp = true }
		if ex.name == "__wasmshake_mem_pages" { has_pages_exp = true }
	}
	testing.expect(t, has_hwm_exp && has_pages_exp, "expected __wasmshake_mem_hwm and __wasmshake_mem_pages exports")
	for body in im.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	}

	// 2. Parse profile with mem_hwm (max_addr = 80000 -> 2 pages!) and defrag with shrink_memory_min = 0 (auto)
	prof_json := `{"definedFuncs":1,"executed_funcs":[0],"mem_hwm":{"max_addr":80000,"mem_pages":64}}`
	pd, pderr := wasm.parse_profile_data(transmute([]u8)prof_json, 1)
	testing.expect_value(t, pderr, wasm.Error.None)
	defer wasm.profile_data_destroy(&pd)
	testing.expect(t, pd.has_mem_hwm, "expected has_mem_hwm=true")
	testing.expect_value(t, pd.mem_hwm_max_addr, u32(80000))

	out_bytes, drep, derr := wasm.defrag_module(&m, wasm.Defrag_Options{
		shrink_memory_min = 0,
		has_profile       = true,
		profile_mem_hwm   = pd.mem_hwm_max_addr,
	})
	testing.expect_value(t, derr, wasm.Error.None)
	defer delete(out_bytes)
	testing.expect(t, drep.mem_min_shrunk, "expected mem_min_shrunk=true")
	testing.expect_value(t, drep.orig_mem_min, u64(64))
	testing.expect_value(t, drep.out_mem_min, u64(2))

	om, operr := wasm.parse_module(out_bytes)
	testing.expect_value(t, operr, wasm.Error.None)
	defer wasm.module_destroy(&om)
	mr := wasm.reader_init(om.memory_raw)
	cnt, _ := wasm.read_uleb32(&mr)
	testing.expect_value(t, cnt, u32(1))
	fl, mn, mx, hm, lerr := wasm.read_limits(&mr)
	testing.expect_value(t, lerr, wasm.Error.None)
	testing.expect_value(t, fl, u8(1))
	testing.expect_value(t, mn, u64(2))
	testing.expect(t, hm && mx == 1024, "expected max=1024 preserved for growability")
}

@(test)
test_v07_to_js_compile_and_fail_closed :: proc(t: ^testing.T) {
	// Valid MVP module with i32 loop + f32 arithmetic + memory + active data.
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x02, 0x7F, 0x7D, 0x01, 0x7D}, params = []u8{0x7F, 0x7D}, results = []u8{0x7D}})
	append(&m.func_types, 0)
	// (n: i32, x: f32) -> f32: returns x * f32(n) + f32.load(0)
	append(&m.codes, []u8{
		0x00,
		0x20, 0x01,       // local.get 1 (x)
		0x20, 0x00,       // local.get 0 (n)
		0xB2,             // f32.convert_i32_s
		0x94,             // f32.mul
		0x41, 0x00,       // i32.const 0
		0x2A, 0x02, 0x00, // f32.load align=2 off=0
		0x92,             // f32.add
		0x0B,
	})
	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x01} // min=1 page (64 KB)
	append(&m.datas, wasm.Data_Segment{flags = 0, offset_expr = []u8{0x41, 0x00, 0x0B}, bytes = []u8{0x00, 0x00, 0x80, 0x3F}}) // 1.0f
	append(&m.exports,
		wasm.Export{name = "memory", kind = .Memory, index = 0},
		wasm.Export{name = "scale_add", kind = .Func, index = 0},
	)

	js_str, rep, err := wasm.compile_module_to_js(&m)
	defer wasm.to_js_report_destroy(&rep)
	testing.expect_value(t, err, wasm.Error.None)
	defer delete(js_str)
	testing.expect(t, rep.js_initial_bytes < 65536, "expected zero-page tight ArrayBuffer < 64 KB")
	testing.expect(t, strings.contains(js_str, "export function createInstance"), "expected createInstance export")
	testing.expect(t, !strings.contains(js_str, "WebAssembly."), "pure-JS output must never call WebAssembly API")

	dts_str, derr := wasm.generate_to_js_dts(&m)
	testing.expect_value(t, derr, wasm.Error.None)
	defer delete(dts_str)
	testing.expect(t, strings.contains(dts_str, "export interface SyncMemory"), "expected SyncMemory in to-js dts")
	testing.expect(t, strings.contains(dts_str, "export function createInstance"), "expected createInstance in to-js dts")

	// Fail-closed test: module using v128 SIMD opcode (0xFD) must cleanly error!
	ms: wasm.Module
	defer wasm.module_destroy(&ms)
	append(&ms.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
	append(&ms.func_types, 0)
	append(&ms.codes, []u8{0x00, 0x41, 0x00, 0xFD, 0x00, 0x04, 0x00, 0x1A, 0x0B}) // v128.load; drop
	append(&ms.exports, wasm.Export{name = "simd_fn", kind = .Func, index = 0})
	_, srep, serr := wasm.compile_module_to_js(&ms)
	defer wasm.to_js_report_destroy(&srep)
	testing.expect_value(t, serr, wasm.Error.Unsupported_Opcode)
	testing.expect(t, len(srep.error_msg) > 0, "expected descriptive fail-closed error message")
}

@(test)
test_v07_bridge_allocator_and_views :: proc(t: ^testing.T) {
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types,
		wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}}, // (i32)->i32
		wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x00}, params = []u8{0x7F}},                              // (i32)->()
		wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}, results = []u8{0x7F}},                             // ()->i32
	)
	append(&m.func_types, 0, 1, 2)
	append(&m.codes,
		[]u8{0x00, 0x20, 0x00, 0x0B},
		[]u8{0x00, 0x0B},
		[]u8{0x00, 0x41, 0x10, 0x0B},
	)
	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x01}
	append(&m.exports,
		wasm.Export{name = "memory", kind = .Memory, index = 0},
		wasm.Export{name = "malloc", kind = .Func, index = 0},
		wasm.Export{name = "free", kind = .Func, index = 1},
		wasm.Export{name = "in_ptr", kind = .Func, index = 2},
	)

	mjs, dts, rep, err := wasm.generate_bridge(&m, wasm.Bridge_Options{wasm_path = "./mod.wasm"})
	testing.expect_value(t, err, wasm.Error.None)
	defer delete(mjs)
	defer delete(dts)

	testing.expect(t, rep.has_memory, "expected has_memory=true")
	testing.expect_value(t, rep.alloc_export, "malloc")
	testing.expect_value(t, rep.free_export, "free")
	testing.expect_value(t, rep.ptr_exports, 1)
	testing.expect(t, strings.contains(mjs, "if (b !== _buf)"), "expected detached-buffer refresh guard")
	testing.expect(t, strings.contains(mjs, "function allocUtf8"), "expected auto-wired allocUtf8")
	testing.expect(t, strings.contains(dts, "export interface WasmBridge"), "expected WasmBridge interface")
}

@(test)
test_v07_gpu_lift_scalar_simd_rgba_and_fail_closed :: proc(t: ^testing.T) {
	// 1. Scalar f32 ReLU kernel: relu(in_ptr, out_ptr, n)
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types,
		wasm.Func_Type{raw = []u8{0x60, 0x03, 0x7F, 0x7F, 0x7F, 0x00}, params = []u8{0x7F, 0x7F, 0x7F}}, // 0: (i32,i32,i32)->()
		wasm.Func_Type{raw = []u8{0x60, 0x05, 0x7F, 0x7F, 0x7F, 0x7F, 0x7D, 0x00}, params = []u8{0x7F, 0x7F, 0x7F, 0x7F, 0x7D}}, // 1: saxpy
		wasm.Func_Type{raw = []u8{0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F}, params = []u8{0x7F, 0x7F}, results = []u8{0x7F}}, // 2: sum (non-liftable)
	)
	// func 0: relu(in_ptr=0, out_ptr=1, n=2), local 3=i
	relu_body := []u8{
		0x01, 0x01, 0x7F, // 1 i32 local (3: i)
		0x03, 0x40,       // loop
		  0x20, 0x01, 0x20, 0x03, 0x41, 0x02, 0x74, 0x6A, // out_ptr + (i << 2)
		  0x20, 0x00, 0x20, 0x03, 0x41, 0x02, 0x74, 0x6A, // in_ptr + (i << 2)
		  0x2A, 0x02, 0x00,                               // f32.load
		  0x43, 0x00, 0x00, 0x00, 0x00,                   // f32.const 0.0
		  0x97,                                           // f32.max
		  0x38, 0x02, 0x00,                               // f32.store
		  0x20, 0x03, 0x41, 0x01, 0x6A, 0x22, 0x03,       // i = i + 1
		  0x20, 0x02, 0x48, 0x0D, 0x00,                   // br_if 0 (i < n)
		0x0B,
		0x0B,
	}
	// func 1: simd_saxpy(x=0, y=1, out=2, n=3, alpha=4), local 5=i (step 4, addr = ptr + (i<<2))
	saxpy_body := []u8{
		0x01, 0x01, 0x7F,
		0x03, 0x40,
		  0x20, 0x02, 0x20, 0x05, 0x41, 0x02, 0x74, 0x6A, // out + (i<<2)
		  0x20, 0x00, 0x20, 0x05, 0x41, 0x02, 0x74, 0x6A, // x + (i<<2)
		  0xFD, 0x00, 0x04, 0x00,                         // v128.load
		  0x20, 0x04, 0xFD, 0x13,                         // f32x4.splat(alpha)
		  0xFD, 0xE6, 0x01,                               // f32x4.mul (0xE6 = 230 -> ULEB: 0xE6 0x01)
		  0x20, 0x01, 0x20, 0x05, 0x41, 0x02, 0x74, 0x6A, // y + (i<<2)
		  0xFD, 0x00, 0x04, 0x00,                         // v128.load
		  0xFD, 0xE4, 0x01,                               // f32x4.add (0xE4 = 228 -> ULEB: 0xE4 0x01)
		  0xFD, 0x0B, 0x04, 0x00,                         // v128.store
		  0x20, 0x05, 0x41, 0x04, 0x6A, 0x22, 0x05,       // i += 4
		  0x20, 0x03, 0x48, 0x0D, 0x00,                   // br_if 0 (i < n)
		0x0B,
		0x0B,
	}
	// func 2: non-liftable reduction loop (loop-carried dependency on local 3 = sum!)
	sum_body := []u8{
		0x01, 0x02, 0x7F, // local 2=i, local 3=sum
		0x03, 0x40,
		  0x20, 0x03,
		  0x20, 0x00, 0x20, 0x02, 0x41, 0x02, 0x74, 0x6A, 0x28, 0x02, 0x00,
		  0x6A, 0x21, 0x03, // sum = sum + a[i]
		  0x20, 0x02, 0x41, 0x01, 0x6A, 0x22, 0x02,
		  0x20, 0x01, 0x48, 0x0D, 0x00,
		0x0B,
		0x20, 0x03,
		0x0B,
	}
	append(&m.func_types, 0, 1, 2)
	append(&m.codes, relu_body, saxpy_body, sum_body)
	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x01}
	append(&m.exports,
		wasm.Export{name = "relu", kind = .Func, index = 0},
		wasm.Export{name = "saxpy", kind = .Func, index = 1},
		wasm.Export{name = "sum_reduce", kind = .Func, index = 2},
	)

	wgsl1, ts1, r1, e1 := wasm.lift_func_to_wgsl(&m, "relu")
	defer wasm.gpu_lift_report_destroy(&r1)
	testing.expect_value(t, e1, wasm.Error.None)
	defer delete(wgsl1)
	defer delete(ts1)
	testing.expect(t, !r1.is_simd && r1.buffer_count == 2 && r1.elem_stride == 4, "expected 2 scalar f32 buffers for relu")
	testing.expect(t, strings.contains(wgsl1, "@compute @workgroup_size(64)"), "expected @compute @workgroup_size(64)")
	testing.expect(t, strings.contains(wgsl1, "max("), "expected max() in relu WGSL")

	wgsl2, ts2, r2, e2 := wasm.lift_func_to_wgsl(&m, "saxpy")
	defer wasm.gpu_lift_report_destroy(&r2)
	testing.expect_value(t, e2, wasm.Error.None)
	defer delete(wgsl2)
	defer delete(ts2)
	testing.expect(t, r2.is_simd && r2.buffer_count == 3 && r2.uniform_count == 1 && r2.len_div_factor == 4, "expected SIMD vec4 saxpy")
	testing.expect(t, strings.contains(wgsl2, "array<vec4<f32>>"), "expected array<vec4<f32>> in SIMD WGSL")

	_, _, r3, e3 := wasm.lift_func_to_wgsl(&m, "sum_reduce")
	defer wasm.gpu_lift_report_destroy(&r3)
	testing.expect_value(t, e3, wasm.Error.Unsupported_Opcode)
	testing.expect(t, strings.contains(r3.error_msg, "loop-carried"), "expected loop-carried fail-closed diagnostic")
}

@(test)
test_tier_adaptive_bundle :: proc(t: ^testing.T) {
	// Module with scalar ReLU loop kernel + dead function + memory export -> full 3-tier bundle (WebGPU + Wasm + JS-CSP)!
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types,
		wasm.Func_Type{raw = []u8{0x60, 0x03, 0x7F, 0x7F, 0x7F, 0x00}, params = []u8{0x7F, 0x7F, 0x7F}, results = nil},
		wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}},
	)
	relu_ok := []u8{
		0x01, 0x01, 0x7F,
		0x03, 0x40,
		  0x20, 0x01, 0x20, 0x03, 0x41, 0x02, 0x74, 0x6A,
		  0x20, 0x00, 0x20, 0x03, 0x41, 0x02, 0x74, 0x6A,
		  0x2A, 0x02, 0x00,
		  0x43, 0x00, 0x00, 0x00, 0x00,
		  0x97,
		  0x38, 0x02, 0x00,
		  0x20, 0x03, 0x41, 0x01, 0x6A, 0x22, 0x03,
		  0x20, 0x02, 0x48, 0x0D, 0x00,
		0x0B,
		0x0B,
	}
	dead_body := []u8{0x00, 0x20, 0x00, 0x41, 0x2A, 0x6A, 0x0B}
	append(&m.func_types, 0, 1)
	append(&m.codes, relu_ok, dead_body)
	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x01}
	append(&m.exports,
		wasm.Export{name = "memory", kind = .Memory, index = 0},
		wasm.Export{name = "relu", kind = .Func, index = 0},
		wasm.Export{name = "dead_fn", kind = .Func, index = 1},
	)

	tout, err := wasm.tier_module(&m, wasm.Tier_Options{
		exports      = []string{"memory", "relu"},
		gpu_func     = "relu",
		strip_custom = true,
	})
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.tier_output_destroy(&tout)

	testing.expect(t, len(tout.wasm_bytes) > 0, "expected non-empty app.wasm")
	testing.expect(t, tout.report.kept_funcs == 1, "expected dead_fn to be shaken out")
	testing.expect(t, tout.report.has_csp_js && len(tout.csp_js) > 0, "expected app.csp.mjs emitted")
	testing.expect(t, tout.report.has_webgpu && tout.wgsl_file == "app.relu.wgsl", "expected app.relu.wgsl emitted")
	testing.expect(t, strings.contains(tout.wgsl, "@compute @workgroup_size(64)"), "expected WGSL compute shader")
	testing.expect(t, len(tout.loader_mjs) > 400 && len(tout.loader_mjs) < 2200, "expected tiny zero-dep loader.mjs")
	testing.expect(t, strings.contains(tout.loader_dts, `export type TierKind = "webgpu" | "wasm" | "js-csp";`), "expected strict TierKind")
	testing.expect(t, strings.contains(tout.manifest_json, `"status": "emitted"`), "expected emitted status in manifest")
}

@(test)
test_tier_simd_skips_csp_cleanly :: proc(t: ^testing.T) {
	// SIMD-only module: tier_module must still emit app.wasm + loader.mjs + loader.d.ts and skip app.csp.mjs cleanly!
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}})
	simd_body := []u8{
		0x00,
		0x20, 0x00,
		0xFD, 0x0C, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // v128.const
		0xFD, 0x1B, 0x00,                                           // i32x4.extract_lane 0
		0x6A,                                                       // i32.add
		0x0B,
	}
	append(&m.func_types, 0)
	append(&m.codes, simd_body)
	append(&m.exports, wasm.Export{name = "f", kind = .Func, index = 0})

	tout, err := wasm.tier_module(&m, wasm.Tier_Options{strip_custom = true})
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.tier_output_destroy(&tout)

	testing.expect(t, !tout.report.has_csp_js && tout.csp_skipped, "expected CSP JS cleanly skipped for v128 module")
	testing.expect(t, len(tout.csp_reason) > 0, "expected diagnostic reason for skipped CSP JS")
	testing.expect(t, strings.contains(tout.manifest_json, `"status": "skipped"`), "expected skipped status in manifest")
}

@(test)
test_to_js_f32_convert_i64_single_rounding :: proc(t: ^testing.T) {
	// Regression test for fuzzer-discovered IEEE-754 double-rounding bug in f32.convert_i64_s/u (0xB4/0xB5).
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{params = []u8{0x7E}, results = []u8{0x7D}})
	body_s := []u8{0x00, 0x20, 0x00, 0xB4, 0x0B}
	body_u := []u8{0x00, 0x20, 0x00, 0xB5, 0x0B}
	append(&m.func_types, 0, 0)
	append(&m.codes, body_s, body_u)
	append(&m.exports,
		wasm.Export{name = "conv_s", kind = .Func, index = 0},
		wasm.Export{name = "conv_u", kind = .Func, index = 1},
	)
	js, rep, err := wasm.compile_module_to_js(&m)
	defer wasm.to_js_report_destroy(&rep)
	testing.expect_value(t, err, wasm.Error.None)
	defer delete(js)
	testing.expect(t, strings.contains(js, "_f32FromS64("), "expected exact single-rounding _f32FromS64 helper")
	testing.expect(t, strings.contains(js, "_f32FromU64("), "expected exact single-rounding _f32FromU64 helper")
}

@(test)
test_v09_egraph_superopt_identities_and_rotl :: proc(t: ^testing.T) {
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}})

	// func 0: (x + 0) + (x - x) -> x
	b_ident := []u8{
		0x00,
		0x20, 0x00, 0x41, 0x00, 0x6A, // x + 0
		0x20, 0x00, 0x20, 0x00, 0x6B, // x - x
		0x6A,                         // add
		0x0B,
	}
	// func 1: (x << 5) | (x >>> 27) -> i32.rotl(x, 5)
	b_rotl := []u8{
		0x00,
		0x20, 0x00, 0x41, 0x05, 0x74, // x << 5
		0x20, 0x00, 0x41, 0x1B, 0x76, // x >>> 27
		0x72,                         // i32.or
		0x0B,
	}
	// func 2: (x * 1024) + 0; double-not ((x ^ -1) ^ -1) -> x; select(x, x, x & 7) -> x
	b_multi := []u8{
		0x00,
		0x20, 0x00, 0x41, 0x80, 0x08, 0x6C, // x * 1024 (41 80 08 is 1024 in sleb32) -> x << 10
		0x41, 0x7F, 0x73,                   // ^ -1
		0x41, 0x7F, 0x73,                   // ^ -1
		0x0B,
	}
	// func 3: select(x, x, x & 1) -> x
	b_sel := []u8{
		0x00,
		0x20, 0x00,
		0x20, 0x00,
		0x20, 0x00, 0x41, 0x01, 0x71,
		0x1B,
		0x0B,
	}

	append(&m.func_types, 0, 0, 0, 0)
	append(&m.codes, b_ident, b_rotl, b_multi, b_sel)
	append(&m.exports,
		wasm.Export{name = "f_ident", kind = .Func, index = 0},
		wasm.Export{name = "f_rotl", kind = .Func, index = 1},
		wasm.Export{name = "f_multi", kind = .Func, index = 2},
		wasm.Export{name = "f_sel", kind = .Func, index = 3},
	)

	out_bytes, rep, err := wasm.superopt_module(&m)
	testing.expect_value(t, err, wasm.Error.None)
	defer delete(out_bytes)

	testing.expect(t, rep.funcs_rewritten == 4, "expected all 4 functions rewritten by E-Graph superoptimizer")
	testing.expect(t, rep.bytes_saved >= 20, "expected >= 20 bytes saved across identities, rotl, double-not, select")

	om, perr := wasm.parse_module(out_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&om)

	// f_ident should be exact `0x00 0x20 0x00 0x0B` (local.get 0; end)
	testing.expect(t, len(om.codes[0]) == 4 && om.codes[0][1] == 0x20 && om.codes[0][2] == 0x00, "expected f_ident -> local.get 0")
	// f_rotl should contain i32.rotl (0x77)
	found_rotl := false
	for b in om.codes[1] { if b == 0x77 { found_rotl = true } }
	testing.expect(t, found_rotl, "expected i32.rotl (0x77) synthesized for (x<<5)|(x>>>27)")
	// f_sel should be exact `0x00 0x20 0x00 0x0B`
	testing.expect(t, len(om.codes[3]) == 4 && om.codes[3][1] == 0x20, "expected select(x,x,c) -> x")
}

@(test)
test_v09_inline_math_imports_zero_imports :: proc(t: ^testing.T) {
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7C, 0x01, 0x7C}, params = []u8{0x7C}, results = []u8{0x7C}})
	names := [7]string{"sqrt", "abs", "floor", "exp", "log", "sin", "cos"}
	for nm in names {
		append(&m.imports, wasm.Import{module_name = "Math", field_name = nm, kind = .Func, type_idx = 0})
		append(&m.imp_func_types, 0)
	}
	m.n_func_imports = 7

	// Exported defined func calling all 7 math imports: cos(sin(log(exp(floor(abs(sqrt(x)))))))
	body := []u8{
		0x00,
		0x20, 0x00,
		0x10, 0x00,
		0x10, 0x01,
		0x10, 0x02,
		0x10, 0x03,
		0x10, 0x04,
		0x10, 0x05,
		0x10, 0x06,
		0x0B,
	}
	append(&m.func_types, 0)
	append(&m.codes, body)
	append(&m.exports, wasm.Export{name = "combo", kind = .Func, index = 7})

	out_bytes, rep, err := wasm.shake_module(&m, wasm.Shake_Options{
		inline_imports = true,
		opt            = true,
		strip_custom   = true,
	})
	testing.expect_value(t, err, wasm.Error.None)
	defer delete(out_bytes)

	testing.expect_value(t, rep.inlined_math_imports, 7)
	testing.expect_value(t, rep.kept_func_imports, 0)

	om, perr := wasm.parse_module(out_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&om)
	testing.expect_value(t, len(om.imports), 0)
	testing.expect_value(t, len(om.exports), 1)
}

@(test)
test_v09_component_model_shake :: proc(t: ^testing.T) {
	// Build a core module with 2 exported functions (`keep_fn` and `dead_fn`) + 1 dead internal helper.
	cm: wasm.Module
	defer wasm.module_destroy(&cm)
	append(&cm.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}})
	append(&cm.func_types, 0, 0, 0)
	append(&cm.codes,
		[]u8{0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B},
		[]u8{0x00, 0x20, 0x00, 0x10, 0x02, 0x0B},
		[]u8{0x00, 0x20, 0x00, 0x41, 0x2A, 0x6C, 0x0B},
	)
	append(&cm.exports,
		wasm.Export{name = "keep_fn", kind = .Func, index = 0},
		wasm.Export{name = "dead_fn", kind = .Func, index = 1},
	)
	core_bytes := wasm.encode_module(&cm)
	defer delete(core_bytes)

	// Assemble a minimal valid WebAssembly Component wrapping `core_bytes`:
	//   Sec 1: Core Module (core_bytes)
	//   Sec 2: Core Instance (instantiate mod 0, 0 args)
	//   Sec 6: Alias (core func keep_fn, core func dead_fn)
	//   Sec 7: Component Type (func (param "x" s32) (result s32))
	//   Sec 8: Canon (lift core_func 0, lift core_func 1)
	//   Sec 11: Export ("keep_fn" -> func 0, "dead_fn" -> func 1)
	comp := make([dynamic]u8)
	defer delete(comp)
	append(&comp, 0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00)
	// Sec 1: Core Module
	append(&comp, 1)
	wasm.write_uleb32(&comp, u32(len(core_bytes)))
	append(&comp, ..core_bytes)
	// Sec 2: Core Instance
	sec2 := []u8{1, 0x00, 0x00, 0x00}
	append(&comp, 2, u8(len(sec2)))
	append(&comp, ..sec2)
	// Sec 6: Alias (2 core func aliases)
	sec6 := make([dynamic]u8)
	defer delete(sec6)
	append(&sec6, 2)
	append(&sec6, 0x00, 0x00, 0x01, 0x00); wasm.write_name(&sec6, "keep_fn")
	append(&sec6, 0x00, 0x00, 0x01, 0x00); wasm.write_name(&sec6, "dead_fn")
	append(&comp, 6); wasm.write_uleb32(&comp, u32(len(sec6))); append(&comp, ..sec6[:])
	// Sec 7: Component Type (1 func type: 0x40, params=[("x", 0x7A s32)], result=0x00 0x7A)
	sec7 := []u8{1, 0x40, 1, 1, 'x', 0x7A, 0x00, 0x7A}
	append(&comp, 7, u8(len(sec7))); append(&comp, ..sec7)
	// Sec 8: Canon (2 lifts: core func 0 -> type 0, core func 1 -> type 0)
	sec8 := []u8{2, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00}
	append(&comp, 8, u8(len(sec8))); append(&comp, ..sec8)
	// Sec 11: Component Export ("keep_fn" -> func 0, "dead_fn" -> func 1)
	sec11 := make([dynamic]u8)
	defer delete(sec11)
	append(&sec11, 2)
	append(&sec11, 0x00); wasm.write_name(&sec11, "keep_fn"); append(&sec11, 0x01, 0x00, 0x00)
	append(&sec11, 0x00); wasm.write_name(&sec11, "dead_fn"); append(&sec11, 0x01, 0x01, 0x00)
	append(&comp, 11); wasm.write_uleb32(&comp, u32(len(sec11))); append(&comp, ..sec11[:])

	shaken_comp, rep, err := wasm.shake_component(comp[:], wasm.Component_Shake_Options{
		exports       = []string{"keep_fn"},
		opt           = true,
		superopt      = true,
		reorder_funcs = true,
	})
	testing.expect_value(t, err, wasm.Error.None)
	defer delete(shaken_comp)

	testing.expect(t, wasm.is_component_binary(shaken_comp), "output must have valid Component Model header")
	testing.expect_value(t, rep.core_modules, 1)
	testing.expect_value(t, rep.orig_component_exports, 2)
	testing.expect_value(t, rep.kept_component_exports, 1)
	testing.expect_value(t, rep.pruned_component_exports, 1)
	testing.expect_value(t, rep.orig_core_funcs, 3)
	testing.expect_value(t, rep.kept_core_funcs, 1)
	testing.expect(t, rep.out_bytes < rep.orig_bytes, "expected component binary to shrink")
}

@(test)
test_v09_attest_and_tamper_rejection :: proc(t: ^testing.T) {
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}})
	append(&m.func_types, 0, 0)
	append(&m.codes,
		[]u8{0x00, 0x20, 0x00, 0x41, 0x00, 0x6A, 0x0B},
		[]u8{0x00, 0x20, 0x00, 0x41, 0x63, 0x6C, 0x0B},
	)
	append(&m.exports,
		wasm.Export{name = "live", kind = .Func, index = 0},
		wasm.Export{name = "dead", kind = .Func, index = 1},
	)
	in_bytes := wasm.encode_module(&m)
	defer delete(in_bytes)

	sopts := wasm.Shake_Options{
		exports            = []string{"live"},
		opt                = true,
		superopt           = true,
		strip_custom       = true,
		keep_memory_export = true,
	}
	out_bytes, _, serr := wasm.shake_module(&m, sopts)
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(out_bytes)

	att_json, aerr := wasm.generate_attestation_json(in_bytes, out_bytes, sopts, wasm.Attest_Extra{
		leadin_receipt_sha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
	})
	testing.expect_value(t, aerr, wasm.Error.None)
	defer delete(att_json)

	// 1. Clean verification must succeed and prove byte-for-byte reproducibility!
	v_ok := wasm.verify_attestation(transmute([]u8)att_json, in_bytes, out_bytes)
	defer wasm.attest_verify_result_destroy(&v_ok)
	testing.expect(t, v_ok.ok && v_ok.reproducible && v_ok.subset_verified, "clean attestation must verify 100%")

	// 2. Flip 1 byte in output -> MUST fail closed!
	tampered_out := make([]u8, len(out_bytes))
	defer delete(tampered_out)
	copy(tampered_out, out_bytes)
	tampered_out[len(tampered_out) - 1] ~= 0x01
	v_bad_out := wasm.verify_attestation(transmute([]u8)att_json, in_bytes, tampered_out)
	defer wasm.attest_verify_result_destroy(&v_bad_out)
	testing.expect(t, !v_bad_out.ok && !v_bad_out.output_hash_match, "1-byte output tamper must fail closed")

	// 3. Flip 1 byte in input -> MUST fail closed!
	tampered_in := make([]u8, len(in_bytes))
	defer delete(tampered_in)
	copy(tampered_in, in_bytes)
	tampered_in[len(tampered_in) - 1] ~= 0x01
	v_bad_in := wasm.verify_attestation(transmute([]u8)att_json, tampered_in, out_bytes)
	defer wasm.attest_verify_result_destroy(&v_bad_in)
	testing.expect(t, !v_bad_in.ok && !v_bad_in.input_hash_match, "1-byte input tamper must fail closed")
}

@(test)
test_v09_edge_bundle_and_budget_enforcement :: proc(t: ^testing.T) {
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}})
	append(&m.func_types, 0, 0)
	append(&m.codes,
		[]u8{0x00, 0x20, 0x00, 0x41, 0x00, 0x6A, 0x0B},
		[]u8{0x00, 0x20, 0x00, 0x41, 0x07, 0x6C, 0x0B},
	)
	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x10} // 16 pages = 1 MiB
	append(&m.exports,
		wasm.Export{name = "memory", kind = .Memory, index = 0},
		wasm.Export{name = "live", kind = .Func, index = 0},
		wasm.Export{name = "dead", kind = .Func, index = 1},
	)

	eout, err := wasm.edge_bundle_module(&m, wasm.Edge_Options{
		exports     = []string{"memory", "live"},
		worker_name = "test-edge-worker",
		budget_kb   = 1024,
	})
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.edge_output_destroy(&eout)

	testing.expect(t, eout.report.budget_ok && eout.report.ram_ok, "expected edge worker within CF Free-Tier budget & RAM")
	testing.expect_value(t, eout.report.kept_funcs, 1)
	testing.expect(t, strings.contains(eout.worker_ts, "import wasmModule from './shaken.wasm';"), "expected static CompiledWasm import")
	testing.expect(t, !strings.contains(eout.worker_ts, "WebAssembly.compile"), "must never emit runtime WebAssembly.compile")
	testing.expect(t, strings.contains(eout.wrangler_toml, `type = "CompiledWasm"`), "expected CompiledWasm rule in wrangler.toml")

	// Verify RAM limit fail-closed on a module declaring 2048 pages (128 MiB).
	m_big: wasm.Module
	defer wasm.module_destroy(&m_big)
	append(&m_big.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
	append(&m_big.func_types, 0)
	append(&m_big.codes, []u8{0x00, 0x0B})
	m_big.has_memory = true
	m_big.memory_raw = []u8{0x01, 0x00, 0x80, 0x10} // 2048 pages (128 MiB == limit, NOT strictly under!)
	// Put an active data segment near 128 MiB so defrag cannot shrink memory[0].min below 2048 pages!
	off_big := make([dynamic]u8)
	defer delete(off_big)
	append(&off_big, 0x41); wasm.write_sleb32(&off_big, 2047 * 65536); append(&off_big, 0x0B)
	append(&m_big.datas, wasm.Data_Segment{flags = 0, offset_expr = off_big[:], bytes = []u8{1, 2, 3, 4}})
	append(&m_big.exports, wasm.Export{name = "memory", kind = .Memory, index = 0}, wasm.Export{name = "f", kind = .Func, index = 0})

	eout_big, err_big := wasm.edge_bundle_module(&m_big, wasm.Edge_Options{budget_kb = 1024})
	testing.expect_value(t, err_big, wasm.Error.None)
	defer wasm.edge_output_destroy(&eout_big)
	testing.expect(t, !eout_big.report.ram_ok, "expected 128 MiB initial memory to fail Cloudflare RAM contract")
}

@(test)
test_v010_cf_trampolines_pool_and_edge_default :: proc(t: ^testing.T) {
	// 1. Module WITH an existing funcref table (min=4, existing slot 1 = f4) — verify 0 slot shift!
	raw := build_synthetic_module()
	defer delete(raw)
	m, perr := wasm.parse_module(raw)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&m)

	tbytes, trep, terr := wasm.inject_cf_trampolines(&m, wasm.Cf_Trampoline_Options{
		spec               = "vi:3,iii:2",
		force_create_table = false,
	})
	testing.expect_value(t, terr, wasm.Error.None)
	defer delete(tbytes)
	defer wasm.cf_trampoline_report_destroy(&trep)

	testing.expect(t, trep.applied, "expected trampolines to be applied when table 0 exists")
	testing.expect(t, !trep.created_table, "must not create a new table when table 0 exists")
	testing.expect_value(t, trep.base_slot, u32(4)) // existing table.min == 4 -> 0 shift!
	testing.expect_value(t, trep.total_slots, u32(5))
	testing.expect_value(t, trep.added_imports, 2)
	testing.expect_value(t, trep.added_funcs, 5)
	testing.expect_value(t, len(trep.ranges), 2)
	testing.expect_value(t, trep.ranges[0].sig, "vi")
	testing.expect_value(t, trep.ranges[0].base_slot, u32(4))
	testing.expect_value(t, trep.ranges[0].count, u32(3))
	testing.expect_value(t, trep.ranges[1].sig, "iii")
	testing.expect_value(t, trep.ranges[1].base_slot, u32(7))
	testing.expect_value(t, trep.ranges[1].count, u32(2))

	// Parse output and verify table grew safely to 9, existing elem at offset=1 preserved, new elem at offset=4 added!
	om, operr := wasm.parse_module(tbytes)
	testing.expect_value(t, operr, wasm.Error.None)
	defer wasm.module_destroy(&om)

	testing.expect_value(t, len(om.tables), 1)
	testing.expect_value(t, om.tables[0].min, u64(9))
	testing.expect_value(t, om.n_func_imports, m.n_func_imports + 2)
	testing.expect_value(t, len(om.codes), len(m.codes) + 5)
	testing.expect_value(t, len(om.elems), len(m.elems) + 1)
	// Existing active elem segment offset MUST still be 1 (0 shift!)
	orig_off, orig_ok := wasm.eval_const_i32_expr(om.elems[0].offset_expr)
	testing.expect(t, orig_ok && orig_off == 1, "existing table elem offset must stay 1")
	// Appended trampoline elem segment offset MUST be 4 with 5 trampoline funcs
	tramp_off, tramp_ok := wasm.eval_const_i32_expr(om.elems[len(om.elems) - 1].offset_expr)
	testing.expect(t, tramp_ok && tramp_off == 4, "trampoline elem offset must be 4")
	testing.expect_value(t, len(om.elems[len(om.elems) - 1].func_indices), 5)

	// 2. Edge bundle on a module WITH table -> trampolines ON by default, opt-out via no_cf_trampolines!
	e_on, eerr1 := wasm.edge_bundle_module(&m, wasm.Edge_Options{
		exports     = []string{"memory", "run"},
		worker_name = "tramp-edge",
		budget_kb   = 1024,
	})
	testing.expect_value(t, eerr1, wasm.Error.None)
	defer wasm.edge_output_destroy(&e_on)
	testing.expect(t, e_on.report.cf_trampolines_applied, "edge must enable CF trampolines by default when table exists")
	testing.expect_value(t, e_on.report.cf_trampolines_total_slots, u32(22))
	testing.expect(t, strings.contains(e_on.manifest_json, `"trampolines":`), "manifest must include trampolines map")
	testing.expect(t, strings.contains(e_on.worker_ts, "TRAMPOLINE_MANIFEST"), "worker.ts must wire trampoline pool")
	testing.expect(t, strings.contains(e_on.worker_ts, "cfTrampolines.imports"), "worker.ts must pass __ws_cb imports")

	e_off, eerr2 := wasm.edge_bundle_module(&m, wasm.Edge_Options{
		exports           = []string{"memory", "run"},
		worker_name       = "tramp-edge-off",
		budget_kb         = 1024,
		no_cf_trampolines = true,
	})
	testing.expect_value(t, eerr2, wasm.Error.None)
	defer wasm.edge_output_destroy(&e_off)
	testing.expect(t, !e_off.report.cf_trampolines_applied, "--no-cf-trampolines must disable trampoline injection")
	testing.expect(t, !strings.contains(e_off.manifest_json, `"trampolines":`), "manifest must omit trampolines when disabled")

	// 3. Module WITHOUT a table: auto skips; force_create_table creates exported `__indirect_function_table`!
	m_notbl: wasm.Module
	defer wasm.module_destroy(&m_notbl)
	append(&m_notbl.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
	append(&m_notbl.func_types, 0)
	append(&m_notbl.codes, []u8{0x00, 0x0B})
	append(&m_notbl.exports, wasm.Export{name = "noop", kind = .Func, index = 0})

	b_skip, r_skip, err_skip := wasm.inject_cf_trampolines(&m_notbl, wasm.Cf_Trampoline_Options{force_create_table = false})
	testing.expect_value(t, err_skip, wasm.Error.None)
	defer delete(b_skip)
	defer wasm.cf_trampoline_report_destroy(&r_skip)
	testing.expect(t, !r_skip.applied, "auto mode must skip table-less module")

	b_force, r_force, err_force := wasm.inject_cf_trampolines(&m_notbl, wasm.Cf_Trampoline_Options{
		spec               = "vi:2",
		force_create_table = true,
	})
	testing.expect_value(t, err_force, wasm.Error.None)
	defer delete(b_force)
	defer wasm.cf_trampoline_report_destroy(&r_force)
	testing.expect(t, r_force.applied && r_force.created_table, "forced mode must create __indirect_function_table")
	testing.expect_value(t, r_force.base_slot, u32(1))
	mf, mferr := wasm.parse_module(b_force)
	testing.expect_value(t, mferr, wasm.Error.None)
	defer wasm.module_destroy(&mf)
	testing.expect_value(t, len(mf.tables), 1)
	testing.expect_value(t, mf.tables[0].min, u64(3)) // slot 0 null + 2 trampoline slots
	found_tbl_exp := false
	for ex in mf.exports {
		if ex.name == "__indirect_function_table" && ex.kind == .Table && ex.index == 0 {
			found_tbl_exp = true
		}
	}
	testing.expect(t, found_tbl_exp, "created table must be exported as __indirect_function_table")
}

@(test)
test_global_rel_trace_data_and_gc_data_profile :: proc(t: ^testing.T) {
	// Relocatable dylink.0-style module: active data segment uses `global.get $__memory_base`,
	// plus an exported `__wasm_apply_data_relocs` writer that touches all blocks (must be skipped
	// during data tracing so untouched cold blocks are still pruned!).
	m: wasm.Module
	defer wasm.module_destroy(&m)

	// Import 0: env.__memory_base (immutable i32 global -> global idx 0)
	append(&m.imports, wasm.Import{
		module_name = "env",
		field_name  = "__memory_base",
		kind        = .Global,
		raw_desc    = []u8{0x7F, 0x00},
	})
	m.n_global_imports = 1

	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}, results = []u8{0x7F}})
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
	append(&m.func_types, 0, 1) // f0 = hot loader, f1 = __wasm_apply_data_relocs

	// f0: global.get 0; i32.load align=2 offset=0; end
	b0 := []u8{0x00, 0x23, 0x00, 0x28, 0x02, 0x00, 0x0B}
	// f1 (__wasm_apply_data_relocs): global.get 0; i32.const 42; i32.store align=2 offset=256; end
	b1 := []u8{0x00, 0x23, 0x00, 0x41, 42, 0x36, 0x02, 0x80, 0x02, 0x0B}
	append(&m.codes, b0, b1)
	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x01}

	payload := make([]u8, 512)
	defer delete(payload)
	for i in 0 ..< 512 { payload[i] = u8((i % 251) + 1) }
	append(&m.datas, wasm.Data_Segment{
		flags       = 0,
		offset_expr = []u8{0x23, 0x00, 0x0B}, // global.get 0; end
		bytes       = payload,
	})
	append(&m.exports, wasm.Export{name = "hot", kind = .Func, index = 0})
	append(&m.exports, wasm.Export{name = "__wasm_apply_data_relocs", kind = .Func, index = 1})
	append(&m.exports, wasm.Export{name = "memory", kind = .Memory, index = 0})

	// 1. Instrument with --trace-data --data-block=256
	inst_bytes, irep, ierr := wasm.instrument_module(&m, wasm.Instrument_Options{
		trace_data      = true,
		data_block_size = 256,
	})
	testing.expect_value(t, ierr, wasm.Error.None)
	defer delete(inst_bytes)
	testing.expect_value(t, irep.data_min, u32(0))
	testing.expect_value(t, irep.data_max, u32(512))
	testing.expect_value(t, irep.data_num_blocks, 2)

	mi, perr := wasm.parse_module(inst_bytes)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&mi)
	for body in mi.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
	}

	// 2. Shake with --gc-data-profile (only block 1 touched -> block 0 zeroed & split to global.get 0 + 256!)
	hot_defs := []bool{true, true}
	hot_data := []bool{false, true}
	shaken, srep, serr := wasm.shake_module(&m, wasm.Shake_Options{
		has_profile        = true,
		profile_hot_defs   = hot_defs,
		cold_policy        = .Trap,
		gc_data_profile    = true,
		profile_data_min   = 0,
		profile_data_block = 256,
		profile_hot_data   = hot_data,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken)
	testing.expect_value(t, srep.profile_data_zeroed_bytes, 256)
	testing.expect_value(t, srep.kept_data_bytes, 256)

	ms, mserr := wasm.parse_module(shaken)
	testing.expect_value(t, mserr, wasm.Error.None)
	defer wasm.module_destroy(&ms)
	testing.expect_value(t, len(ms.datas), 1)
	gidx, off, gok := wasm.eval_global_rel_i32_expr(ms.datas[0].offset_expr)
	testing.expect(t, gok, "split active segment must preserve global.get + i32.const offset")
	testing.expect_value(t, gidx, u32(0))
	testing.expect_value(t, off, i32(256))
}

@(test)
test_open_table_call_indirect_trace_data :: proc(t: ^testing.T) {
	// Emscripten addFunction-style module: exported open table with 1 static Wasm func at slot 1,
	// `.rodata` C-string at offset 1024 ("locale -a\0"), and `call_indirect` invoking a runtime-added
	// host callback slot (>= 2) with that `.rodata` pointer (never read by Wasm load instructions).
	ty0_raw := []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}
	ty0_pr  := []u8{0x7F}
	b0      := []u8{0x00, 0x20, 0x00, 0x0B}
	b1      := []u8{0x00, 0x41, 0x80, 0x08, 0x20, 0x00, 0x11, 0x00, 0x00, 0x0B}
	tbl_rt  := []u8{0x70}
	tbl_raw := []u8{0x70, 0x00, 0x02}
	el_off  := []u8{0x41, 0x01, 0x0B}
	mem_raw := []u8{0x01, 0x00, 0x01}
	dat_off := []u8{0x41, 0x80, 0x08, 0x0B}
	dat_str := transmute([]u8)string("locale -a\x00")

	// 1. Open (exported) table: `call_indirect` in f1 must be rewritten to a direct call to an
	//    open-table JS-callback wrapper with signature (i32, i32) -> (i32) that invokes call_indirect!
	m_open: wasm.Module
	defer wasm.module_destroy(&m_open)
	append(&m_open.types, wasm.Func_Type{raw = ty0_raw, params = ty0_pr, results = ty0_pr})
	append(&m_open.func_types, 0, 0)
	append(&m_open.codes, b0, b1)
	append(&m_open.tables, wasm.Table_Def{reftype = tbl_rt, flags = 0x00, min = 2, raw = tbl_raw})
	elem_funcs_open := make([dynamic]u32)
	append(&elem_funcs_open, 0) // slot 1 -> f0 (static_end == 2)
	append(&m_open.elems, wasm.Elem_Segment{flags = 0, table_idx = 0, offset_expr = el_off, func_indices = elem_funcs_open})
	m_open.has_memory = true
	m_open.memory_raw = mem_raw
	append(&m_open.datas, wasm.Data_Segment{flags = 0, offset_expr = dat_off, bytes = dat_str})
	append(&m_open.exports, wasm.Export{name = "invoke_cb", kind = .Func, index = 1})
	append(&m_open.exports, wasm.Export{name = "memory", kind = .Memory, index = 0})
	append(&m_open.exports, wasm.Export{name = "__indirect_function_table", kind = .Table, index = 0})

	inst_open, irep_open, ierr_open := wasm.instrument_module(&m_open, wasm.Instrument_Options{
		trace_data      = true,
		data_block_size = 64,
	})
	testing.expect_value(t, ierr_open, wasm.Error.None)
	defer delete(inst_open)
	testing.expect_value(t, irep_open.data_min, u32(1024))

	mi_open, perr_open := wasm.parse_module(inst_open)
	testing.expect_value(t, perr_open, wasm.Error.None)
	defer wasm.module_destroy(&mi_open)

	// f1 must now contain a direct `call` to the wrapper and NO raw `call_indirect`!
	refs_f1: wasm.Expr_Refs
	defer wasm.expr_refs_destroy(&refs_f1)
	testing.expect_value(t, wasm.scan_code_body(mi_open.codes[1], &refs_f1), wasm.Error.None)
	testing.expect_value(t, len(refs_f1.indirect_calls), 0)
	testing.expect_value(t, len(refs_f1.calls), 1)
	wrap_fidx := refs_f1.calls[0]
	testing.expect(t, int(wrap_fidx) < len(mi_open.codes), "wrapper func index must exist")

	// The wrapper itself must have signature (i32, i32) -> (i32), call $__ws_mark_data_cstr, and call_indirect!
	wrap_ft := mi_open.types[mi_open.func_types[wrap_fidx]]
	testing.expect_value(t, len(wrap_ft.params), 2)
	testing.expect_value(t, len(wrap_ft.results), 1)
	refs_w: wasm.Expr_Refs
	defer wasm.expr_refs_destroy(&refs_w)
	testing.expect_value(t, wasm.scan_code_body(mi_open.codes[wrap_fidx], &refs_w), wasm.Error.None)
	testing.expect_value(t, len(refs_w.indirect_calls), 1)
	testing.expect(t, len(refs_w.calls) >= 1, "wrapper must call $__ws_mark_data_cstr")

	// All instrumented bodies must scan cleanly.
	for body in mi_open.codes {
		r_all: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&r_all)
		testing.expect_value(t, wasm.scan_code_body(body, &r_all), wasm.Error.None)
	}

	// 2. Closed (non-exported, non-imported) table: f1 must retain its raw `call_indirect` untouched!
	m_closed: wasm.Module
	defer wasm.module_destroy(&m_closed)
	append(&m_closed.types, wasm.Func_Type{raw = ty0_raw, params = ty0_pr, results = ty0_pr})
	append(&m_closed.func_types, 0, 0)
	append(&m_closed.codes, b0, b1)
	append(&m_closed.tables, wasm.Table_Def{reftype = tbl_rt, flags = 0x00, min = 2, raw = tbl_raw})
	elem_funcs_closed := make([dynamic]u32)
	append(&elem_funcs_closed, 0)
	append(&m_closed.elems, wasm.Elem_Segment{flags = 0, table_idx = 0, offset_expr = el_off, func_indices = elem_funcs_closed})
	m_closed.has_memory = true
	m_closed.memory_raw = mem_raw
	append(&m_closed.datas, wasm.Data_Segment{flags = 0, offset_expr = dat_off, bytes = dat_str})
	append(&m_closed.exports, wasm.Export{name = "invoke_cb", kind = .Func, index = 1})
	append(&m_closed.exports, wasm.Export{name = "memory", kind = .Memory, index = 0})

	inst_closed, _, ierr_closed := wasm.instrument_module(&m_closed, wasm.Instrument_Options{
		trace_data      = true,
		data_block_size = 64,
	})
	testing.expect_value(t, ierr_closed, wasm.Error.None)
	defer delete(inst_closed)

	mi_closed, perr_closed := wasm.parse_module(inst_closed)
	testing.expect_value(t, perr_closed, wasm.Error.None)
	defer wasm.module_destroy(&mi_closed)

	refs_closed: wasm.Expr_Refs
	defer wasm.expr_refs_destroy(&refs_closed)
	testing.expect_value(t, wasm.scan_code_body(mi_closed.codes[1], &refs_closed), wasm.Error.None)
	testing.expect_value(t, len(refs_closed.indirect_calls), 1)
}

@(test)
test_keep_patterns_and_go_preset :: proc(t: ^testing.T) {
	// 1. Missing name section must return a hard error.
	m_noname: wasm.Module
	defer wasm.module_destroy(&m_noname)
	append(&m_noname.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
	append(&m_noname.func_types, 0)
	append(&m_noname.codes, []u8{0x00, 0x0B})
	defs0, err0 := wasm.match_keep_patterns(&m_noname, []string{wasm.GO_RUNTIME_KEEP_PATTERN})
	defer delete(defs0)
	testing.expect(t, err0 != "", "expected hard error when binary has no name section")

	// 2. Named binary with 1 import + 5 defined funcs: verify Go preset & custom regex matching.
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
	append(&m.imports, wasm.Import{module_name = "env", field_name = "imp", kind = .Func, type_idx = 0})
	append(&m.imp_func_types, 0)
	m.n_func_imports = 1
	for _ in 0 ..< 5 {
		append(&m.func_types, 0)
		append(&m.codes, []u8{0x00, 0x0B})
	}
	m.func_names[0] = "runtime.imported_ignored" // import: not a defined func
	m.func_names[1] = "runtime.mallocgc"         // def 0: Go runtime
	m.func_names[2] = "internal_abi.Name"        // def 1: Go runtime
	m.func_names[3] = "main.handleRequest"       // def 2: user code
	m.func_names[4] = "gcWriteBarrier"           // def 3: Go runtime
	m.func_names[5] = "custom_helper_42"         // def 4: custom pattern

	go_pat, go_ok := wasm.keep_runtime_pattern("go")
	testing.expect(t, go_ok && go_pat == wasm.GO_RUNTIME_KEEP_PATTERN, "expected go runtime preset")
	_, bad_rt := wasm.keep_runtime_pattern("unknown")
	testing.expect(t, !bad_rt, "expected unknown runtime preset to fail")

	defs, merr := wasm.match_keep_patterns(&m, []string{go_pat, "^custom_helper_"})
	defer delete(defs)
	testing.expect_value(t, merr, "")
	testing.expect_value(t, len(defs), 4)
	testing.expect_value(t, defs[0], u32(0))
	testing.expect_value(t, defs[1], u32(1))
	testing.expect_value(t, defs[2], u32(3))
	testing.expect_value(t, defs[3], u32(4))

	// 3. Invalid regex returns a clean error.
	defs_bad, err_bad := wasm.match_keep_patterns(&m, []string{"[unclosed"})
	defer delete(defs_bad)
	testing.expect(t, err_bad != "", "expected invalid regex error")
}

@(test)
test_guarded_data_pruning_all_opcodes_and_verify_guard :: proc(t: ^testing.T) {
	// Build a module with active .data across 2 blocks (256 B each: block 0 hot, block 1 cold/pruned)
	// and functions exercising scalar load, SIMD load + load_lane, atomic load/rmw/cmpxchg/wait32, and memory.copy.
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types,
		wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}},             // 0: (i32)->i32
		wasm.Func_Type{raw = []u8{0x60, 0x03, 0x7F, 0x7F, 0x7F, 0x00}, params = []u8{0x7F, 0x7F, 0x7F}},                  // 1: (i32,i32,i32)->()
		wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7B}, params = []u8{0x7F}, results = []u8{0x7B}},             // 2: (i32)->v128
	)

	// f0: i32.load offset=4
	b_scalar := []u8{0x00, 0x20, 0x00, 0x28, 0x02, 0x04, 0x0B}
	// f1: memory.copy 0 0
	b_copy := []u8{0x00, 0x20, 0x00, 0x20, 0x01, 0x20, 0x02, 0xFC, 0x0A, 0x00, 0x00, 0x0B}
	// f2: v128.load offset=0; then v128.load8_lane offset=2 lane=0
	b_simd := []u8{
		0x00,
		0x20, 0x00,                     // addr for load8_lane
		0x20, 0x00, 0xFD, 0x00, 0x04, 0x00, // v128.load align=4 offset=0
		0xFD, 0x54, 0x00, 0x02, 0x00,   // v128.load8_lane align=0 offset=2 lane=0
		0x0B,
	}
	// f3: atomic load + rmw.add + cmpxchg + wait32
	b_atom := []u8{
		0x00,
		0x20, 0x00, 0xFE, 0x10, 0x02, 0x00,                   // i32.atomic.load offset=0
		0x20, 0x00, 0x41, 0x01, 0xFE, 0x1E, 0x02, 0x04,       // i32.atomic.rmw.add offset=4
		0x6A,                                                 // i32.add
		0x20, 0x00, 0x41, 0x01, 0x41, 0x02, 0xFE, 0x48, 0x02, 0x08, // i32.atomic.rmw.cmpxchg offset=8
		0x6A,                                                 // i32.add
		0x20, 0x00, 0x41, 0x00, 0x42, 0x00, 0xFE, 0x01, 0x02, 0x0C, // memory.atomic.wait32 offset=12
		0x6A,                                                 // i32.add
		0x0B,
	}

	append(&m.func_types, 0, 1, 2, 0)
	append(&m.codes, b_scalar, b_copy, b_simd, b_atom)
	m.has_memory = true
	m.memory_raw = []u8{0x01, 0x00, 0x01}
	data_buf := make([]u8, 512)
	defer delete(data_buf)
	for i in 0 ..< 512 { data_buf[i] = u8((i % 251) + 1) } // all non-zero
	append(&m.datas, wasm.Data_Segment{flags = 0, offset_expr = []u8{0x41, 0x00, 0x0B}, bytes = data_buf})
	append(&m.exports,
		wasm.Export{name = "memory", kind = .Memory, index = 0},
		wasm.Export{name = "f_scalar", kind = .Func, index = 0},
		wasm.Export{name = "f_copy", kind = .Func, index = 1},
		wasm.Export{name = "f_simd", kind = .Func, index = 2},
		wasm.Export{name = "f_atom", kind = .Func, index = 3},
	)

	hot_defs := []bool{true, true, true, true}
	hot_data := []bool{true, false} // block 0 [0,256) hot, block 1 [256,512) pruned
	shaken, srep, serr := wasm.shake_module(&m, wasm.Shake_Options{
		has_profile             = true,
		profile_hot_defs        = hot_defs,
		cold_policy             = .Trap,
		gc_data_profile         = true,
		gc_data_profile_guarded = true,
		profile_data_min        = 0,
		profile_data_block      = 256,
		profile_hot_data        = hot_data,
	})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(shaken)
	testing.expect_value(t, srep.profile_data_zeroed_bytes, 256)
	testing.expect_value(t, srep.profile_data_guard_sites, 8) // 1 scalar + 1 copy + 2 simd + 4 atomic

	ms, perr := wasm.parse_module(shaken)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&ms)

	// 1. Positive verification: verify_shake MUST accept!
	vrep, vreason := wasm.verify_shake(&m, &ms)
	defer delete(vreason)
	testing.expect_value(t, vreason, "")
	testing.expect_value(t, vrep.pruned_bytes, 256)
	testing.expect_value(t, vrep.guard_sites, 8)

	// 2. Negative test A: replacing f0's guarded body with unguarded original body MUST be rejected!
	ms_unguarded, _ := wasm.parse_module(shaken)
	defer wasm.module_destroy(&ms_unguarded)
	ms_unguarded.codes[0] = b_scalar
	_, bad_r1 := wasm.verify_shake(&m, &ms_unguarded)
	defer delete(bad_r1)
	testing.expect(t, bad_r1 != "", "verify_guard must reject unguarded load")

	// 3. Negative test B: flipping bit 0 of guard_word bitmap from 1 to 0 MUST be rejected!
	ms_badword, _ := wasm.parse_module(shaken)
	defer wasm.module_destroy(&ms_badword)
	spec, found, derr := wasm.detect_data_guard(&ms_badword)
	defer wasm.data_guard_spec_destroy(&spec)
	testing.expect(t, found && derr == "", "expected guard detected")
	// Overwrite guard_word body with constant 0 (claiming nothing is pruned)
	zero_word := wasm.emit_guard_word_fn([]u64{0})
	defer delete(zero_word)
	ms_badword.codes[spec.fn_guard_word - ms_badword.n_func_imports] = zero_word
	_, bad_r2 := wasm.verify_shake(&m, &ms_badword)
	defer delete(bad_r2)
	testing.expect(t, bad_r2 != "", "verify_guard must reject bitmap not covering pruned memory diff")

	// 4. Negative test C: modifying 1 byte in unpruned block 0 MUST be rejected!
	ms_badmem, _ := wasm.parse_module(shaken)
	defer wasm.module_destroy(&ms_badmem)
	mut_seg := make([]u8, len(ms_badmem.datas[0].bytes))
	defer delete(mut_seg)
	copy(mut_seg, ms_badmem.datas[0].bytes)
	mut_seg[0] ~= 0xFF
	ms_badmem.datas[0].bytes = mut_seg
	_, bad_r3 := wasm.verify_shake(&m, &ms_badmem)
	defer delete(bad_r3)
	testing.expect(t, bad_r3 != "", "verify_guard must reject memory diff in unpruned block")

	// 5. The scalar load uses the inline range filter; shrinking its span by one MUST be rejected
	//    (it would skip the guard for the last overlapping address).
	ms_badspan, _ := wasm.parse_module(shaken)
	defer wasm.module_destroy(&ms_badspan)
	c, span, fok := wasm.guard_filter_consts(wasm.Guard_Filter{enabled = true, dmin = spec.dmin, dmax = spec.dmax}, 4, 4)
	testing.expect(t, fok, "filter constants for the scalar site")
	body := ms_badspan.codes[0]
	mut_body := make([]u8, len(body))
	defer delete(mut_body)
	copy(mut_body, body)
	patched := false
	for i in 0 ..< len(mut_body) - 3 {
		// i32.sub; i32.const span (2-byte sleb for 256 <= span < 8192); i32.lt_u
		if mut_body[i] == 0x6B && mut_body[i + 1] == 0x41 && mut_body[i + 4] == 0x49 && u32(mut_body[i + 2] & 0x7F) | u32(mut_body[i + 3]) << 7 == span {
			mut_body[i + 2] -= 1
			patched = true
			break
		}
	}
	testing.expect(t, patched, "found the scalar site's filter span")
	ms_badspan.codes[0] = mut_body
	_, bad_r4 := wasm.verify_shake(&m, &ms_badspan)
	defer delete(bad_r4)
	testing.expect(t, bad_r4 != "", "verify_guard must reject a filter span that skips overlapping reads")
	_ = c
}

@(test)
test_guard_filter_never_skips_an_overlapping_read :: proc(t: ^testing.T) {
	// Exhaustive over small regions/bases: every read that overlaps [dmin, dmax) must reach the guard.
	for dmin in ([]u64{0, 1, 3, 64, 256, 1000}) {
		for size in ([]u64{1, 7, 256}) {
			dmax := dmin + size
			for off in ([]u32{0, 1, 4, 300, 0xFFFF_FFF0}) {
				for width in ([]u32{1, 2, 4, 8, 16}) {
					c, span, ok := wasm.guard_filter_consts(wasm.Guard_Filter{enabled = true, dmin = dmin, dmax = dmax}, off, width)
					testing.expect(t, ok)
					for base in u32(0) ..< 1400 {
						ea := u64(base) + u64(off)
						overlaps := ea < dmax && ea + u64(width) > dmin
						reaches := (base - c) < span // i32 wrapping, exactly as emitted
						if overlaps && !reaches {
							testing.expectf(t, false, "skipped overlap: dmin=%d dmax=%d off=%d width=%d base=%d", dmin, dmax, off, width, base)
							return
						}
					}
				}
			}
		}
	}
	// Regions that don't fit 32 bits, and zero widths, get no filter (plain guard call instead).
	_, _, ok1 := wasm.guard_filter_consts(wasm.Guard_Filter{enabled = true, dmin = 0, dmax = (1 << 32) + 1}, 0, 4)
	_, _, ok2 := wasm.guard_filter_consts(wasm.Guard_Filter{enabled = true, dmin = 0, dmax = 64}, 0, 0)
	testing.expect(t, !ok1 && !ok2)
}

@(test)
test_verify_position_independent_segments :: proc(t: ^testing.T) {
	// Data and table placed at imported __memory_base / __table_base (Emscripten PIC): images compare
	// base-relative. Moving a segment or swapping the base import must be rejected.
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}, results = []u8{0x7F}})
	append(&m.imports,
		wasm.Import{module_name = "env", field_name = "__memory_base", kind = .Global, raw_desc = []u8{0x7F, 0x00}},
		wasm.Import{module_name = "env", field_name = "__table_base", kind = .Global, raw_desc = []u8{0x7F, 0x00}},
	)
	m.n_global_imports = 2
	append(&m.func_types, 0, 0)
	b0 := []u8{0x00, 0x41, 0x01, 0x0B}
	b1 := []u8{0x00, 0x41, 0x02, 0x0B}
	append(&m.codes, b0, b1)
	m.has_memory = true
	m.memory_raw = []u8{0x00, 0x01}
	data := []u8{1, 2, 3, 4}
	append(&m.datas, wasm.Data_Segment{flags = 0, offset_expr = []u8{0x23, 0x00, 0x0B}, bytes = data})
	append(&m.tables, wasm.Table_Def{reftype = []u8{0x70}, flags = 0x00, min = 2, raw = []u8{0x70, 0x00, 0x02}})
	eseg := wasm.Elem_Segment{flags = 0, table_idx = 0, offset_expr = []u8{0x23, 0x01, 0x41, 0x01, 0x6A, 0x0B}}
	append(&eseg.func_indices, 0, 1)
	append(&m.elems, eseg)
	append(&m.exports, wasm.Export{name = "f", kind = .Func, index = 0}, wasm.Export{name = "memory", kind = .Memory, index = 0})

	out, _, serr := wasm.shake_module(&m, wasm.Shake_Options{})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(out)
	b, perr := wasm.parse_module(out)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&b)
	_, ok_r := wasm.verify_shake(&m, &b)
	testing.expect_value(t, ok_r, "")

	// Moving the data segment 4 bytes past the base changes the image.
	moved, _ := wasm.parse_module(out)
	defer wasm.module_destroy(&moved)
	moved.datas[0].offset_expr = []u8{0x23, 0x00, 0x41, 0x04, 0x6A, 0x0B}
	_, r1 := wasm.verify_shake(&m, &moved)
	defer delete(r1)
	testing.expect(t, r1 != "", "moved PIC data segment must be rejected")

	// Placing the data relative to __table_base instead of __memory_base is a different base.
	swapped, _ := wasm.parse_module(out)
	defer wasm.module_destroy(&swapped)
	swapped.datas[0].offset_expr = []u8{0x23, 0x01, 0x0B}
	_, r2 := wasm.verify_shake(&m, &swapped)
	defer delete(r2)
	testing.expect(t, r2 != "", "data placed at a different base import must be rejected")
}

@(test)
test_verify_pair_tag_soundness :: proc(t: ^testing.T) {
	// Module with 2 imported tags (env.tag_a, env.tag_b) and 2 defined tags (2, 3), all type (i32)->().
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x00}, params = []u8{0x7F}})
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
	append(&m.imports,
		wasm.Import{module_name = "env", field_name = "tag_a", kind = .Tag, tag_attr = 0, type_idx = 0},
		wasm.Import{module_name = "env", field_name = "tag_b", kind = .Tag, tag_attr = 0, type_idx = 0},
	)
	m.n_tag_imports = 2
	append(&m.tags,
		wasm.Tag_Def{attribute = 0, type_idx = 0},
		wasm.Tag_Def{attribute = 0, type_idx = 0},
	)
	append(&m.func_types, 1, 1, 1, 1)
	b0 := []u8{0x00, 0x41, 0x01, 0x08, 0x00, 0x0B} // throw 0 (tag_a)
	b1 := []u8{0x00, 0x41, 0x02, 0x08, 0x01, 0x0B} // throw 1 (tag_b)
	b2 := []u8{0x00, 0x41, 0x03, 0x08, 0x02, 0x0B} // throw 2 (def 0)
	b3 := []u8{0x00, 0x41, 0x04, 0x08, 0x03, 0x0B} // throw 3 (def 1)
	append(&m.codes, b0, b1, b2, b3)
	append(&m.exports,
		wasm.Export{name = "f0", kind = .Func, index = 0},
		wasm.Export{name = "f1", kind = .Func, index = 1},
		wasm.Export{name = "f2", kind = .Func, index = 2},
		wasm.Export{name = "f3", kind = .Func, index = 3},
	)

	out, _, serr := wasm.shake_module(&m, wasm.Shake_Options{})
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(out)

	// Positive: shaken module verifies cleanly.
	b, perr := wasm.parse_module(out)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&b)
	_, ok_r := wasm.verify_shake(&m, &b)
	defer delete(ok_r)
	testing.expect_value(t, ok_r, "")

	// Negative A: merging two defined tags (f3 throws tag 2 instead of tag 3) must be rejected.
	merged, _ := wasm.parse_module(out)
	defer wasm.module_destroy(&merged)
	merged.codes[3] = []u8{0x00, 0x41, 0x04, 0x08, 0x02, 0x0B}
	_, r_merge := wasm.verify_shake(&m, &merged)
	defer delete(r_merge)
	testing.expect(t, r_merge != "", "pair_tag must reject two original tags mapped to one shaken tag")

	// Negative B: swapping imported tags (env.tag_a <-> env.tag_b) must be rejected.
	swapped, _ := wasm.parse_module(out)
	defer wasm.module_destroy(&swapped)
	swapped.imports[0].field_name = "tag_b"
	swapped.imports[1].field_name = "tag_a"
	_, r_swap := wasm.verify_shake(&m, &swapped)
	defer delete(r_swap)
	testing.expect(t, r_swap != "", "pair_tag must reject swapped imported tags")

	// Negative C: changing an imported tag into a defined tag must be rejected.
	imp_to_def, _ := wasm.parse_module(out)
	defer wasm.module_destroy(&imp_to_def)
	imp_to_def.n_tag_imports = 1
	ordered_remove(&imp_to_def.imports, 1)
	inject_at(&imp_to_def.tags, 0, wasm.Tag_Def{attribute = 0, type_idx = 0})
	_, r_kind := wasm.verify_shake(&m, &imp_to_def)
	defer delete(r_kind)
	testing.expect(t, r_kind != "", "pair_tag must reject imported tag becoming a defined tag")

	// Negative D: changing tag attribute on imported or defined tag must be rejected.
	bad_imp_attr, _ := wasm.parse_module(out)
	defer wasm.module_destroy(&bad_imp_attr)
	bad_imp_attr.imports[0].tag_attr = 1
	_, r_iattr := wasm.verify_shake(&m, &bad_imp_attr)
	defer delete(r_iattr)
	testing.expect(t, r_iattr != "", "pair_tag must reject imported tag attribute mismatch")

	bad_def_attr, _ := wasm.parse_module(out)
	defer wasm.module_destroy(&bad_def_attr)
	bad_def_attr.tags[0].attribute = 1
	_, r_dattr := wasm.verify_shake(&m, &bad_def_attr)
	defer delete(r_dattr)
	testing.expect(t, r_dattr != "", "pair_tag must reject defined tag attribute mismatch")
}

@(test)
test_guarded_devirt_return_call_indirect_mismatched_block :: proc(t: ^testing.T) {
	// return_call_indirect inside (block (result f64) ...) inside a function returning i32:
	// guarded devirt must emit trailing `unreachable` (0x00) after `if (type $t) ... end`
	// so the sequence stays stack-polymorphic inside the mismatched-result block.
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}})
	append(&m.func_types, 0, 0)
	// f0: (x: i32) -> x + 1
	b0 := []u8{0x00, 0x20, 0x00, 0x41, 0x01, 0x6A, 0x0B}
	// f1: (x: i32) -> (block (result f64) local.get 0; i32.const 0; return_call_indirect 0 0 end) drop; i32.const 0
	b1 := []u8{0x00, 0x02, 0x7C, 0x20, 0x00, 0x41, 0x00, 0x13, 0x00, 0x00, 0x0B, 0x1A, 0x41, 0x00, 0x0B}
	append(&m.codes, b0, b1)
	append(&m.tables, wasm.Table_Def{reftype = []u8{0x70}, flags = 0x00, min = 1, raw = []u8{0x70, 0x00, 0x01}})
	eseg := wasm.Elem_Segment{flags = 0, table_idx = 0, offset_expr = []u8{0x41, 0x00, 0x0B}}
	append(&eseg.func_indices, 0)
	append(&m.elems, eseg)
	append(&m.exports, wasm.Export{name = "entry", kind = .Func, index = 1})

	out, rep, err := wasm.shake_module(&m, wasm.Shake_Options{
		devirt        = true,
		closed_tables = true,
	})
	testing.expect_value(t, err, wasm.Error.None)
	defer delete(out)
	testing.expect_value(t, rep.devirt_sites, 1)

	ms, perr := wasm.parse_module(out)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&ms)

	// Verify entry body has guarded if + return_call + else unreachable + end + trailing unreachable.
	expected_seq := []u8{0x41, 0x00, 0x46, 0x04, 0x00, 0x12, 0x00, 0x05, 0x00, 0x0B, 0x00}
	testing.expect(t, bytes.contains(ms.codes[1], expected_seq), "guarded return_call_indirect must emit trailing unreachable after end")
}

@(test)
test_simd_explicit_allowlist :: proc(t: ^testing.T) {
	// Valid Relaxed SIMD: 0xFD 0x100 (0x80 0x02) and 0xFD 0x113 (0x93 0x02)
	ok_bodies := [?][]u8{
		[]u8{0x00, 0xFD, 0x80, 0x02, 0x0B},
		[]u8{0x00, 0xFD, 0x93, 0x02, 0x0B},
	}
	for body in ok_bodies {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.None)
		r := wasm.reader_init(body[1:])
		op, serr := wasm.step_instruction(&r)
		testing.expect_value(t, serr, wasm.Error.None)
		testing.expect_value(t, op, u8(0xFD))
	}

	// Unassigned / unknown holes: 0x9A (0x9A 0x01), 0xA2 (0xA2 0x01), 0x114 (0x94 0x02) must fail closed!
	bad_bodies := [?][]u8{
		[]u8{0x00, 0xFD, 0x9A, 0x01, 0x0B},
		[]u8{0x00, 0xFD, 0xA2, 0x01, 0x0B},
		[]u8{0x00, 0xFD, 0x94, 0x02, 0x0B},
	}
	for body in bad_bodies {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		testing.expect_value(t, wasm.scan_code_body(body, &refs), wasm.Error.Unsupported_Opcode)
		r := wasm.reader_init(body[1:])
		_, serr := wasm.step_instruction(&r)
		testing.expect_value(t, serr, wasm.Error.Unsupported_Opcode)
	}
}

@(test)
test_verify_guard_dylink_base_global :: proc(t: ^testing.T) {
	// Test both spec.dmin == 0 (pruned block 0 at __memory_base -> no i64.add in guard prefix)
	// and spec.dmin > 0 (pruned block 1 at __memory_base + 512 -> i64.add in guard prefix).
	Case :: struct {
		dmin_off:      u32,
		hot_data:      [2]bool,
		expected_dmin: u64,
	}
	cases := [?]Case{
		{dmin_off = 0,   hot_data = {false, true}, expected_dmin = 0},
		{dmin_off = 256, hot_data = {true, false}, expected_dmin = 512},
	}
	for tc in cases {
		m: wasm.Module
		defer wasm.module_destroy(&m)
		append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x01, 0x7F, 0x01, 0x7F}, params = []u8{0x7F}, results = []u8{0x7F}})
		append(&m.imports,
			wasm.Import{module_name = "env", field_name = "__memory_base", kind = .Global, raw_desc = []u8{0x7F, 0x00}},
			wasm.Import{module_name = "env", field_name = "__table_base", kind = .Global, raw_desc = []u8{0x7F, 0x00}},
		)
		m.n_global_imports = 2
		append(&m.func_types, 0)
		b_load := []u8{0x00, 0x20, 0x00, 0x28, 0x02, 0x04, 0x0B}
		append(&m.codes, b_load)
		m.has_memory = true
		m.memory_raw = []u8{0x01, 0x00, 0x01}

		data_buf := make([]u8, 512)
		defer delete(data_buf)
		for i in 0 ..< 512 { data_buf[i] = u8((i % 251) + 1) }

		off_dyn := make([dynamic]u8)
		defer delete(off_dyn)
		wasm.write_byte(&off_dyn, 0x23); wasm.write_uleb32(&off_dyn, 0) // global.get 0 (__memory_base)
		if tc.dmin_off != 0 {
			wasm.write_byte(&off_dyn, 0x41); wasm.write_sleb32(&off_dyn, i32(tc.dmin_off))
			wasm.write_byte(&off_dyn, 0x6A) // i32.add
		}
		wasm.write_byte(&off_dyn, 0x0B)
		off_expr := off_dyn[:]

		append(&m.datas, wasm.Data_Segment{flags = 0, offset_expr = off_expr, bytes = data_buf})
		append(&m.exports,
			wasm.Export{name = "memory", kind = .Memory, index = 0},
			wasm.Export{name = "read", kind = .Func, index = 0},
		)

		hot_slice := tc.hot_data
		shaken, srep, serr := wasm.shake_module(&m, wasm.Shake_Options{
			has_profile             = true,
			profile_hot_defs        = []bool{true},
			cold_policy             = .Trap,
			gc_data_profile         = true,
			gc_data_profile_guarded = true,
			profile_data_min        = tc.dmin_off,
			profile_data_block      = 256,
			profile_hot_data        = hot_slice[:],
		})
		testing.expect_value(t, serr, wasm.Error.None)
		defer delete(shaken)
		testing.expect_value(t, srep.profile_data_zeroed_bytes, 256)
		testing.expect_value(t, srep.profile_data_guard_sites, 1)

		ms, perr := wasm.parse_module(shaken)
		testing.expect_value(t, perr, wasm.Error.None)
		defer wasm.module_destroy(&ms)

		spec, found, greason := wasm.detect_data_guard(&ms)
		defer wasm.data_guard_spec_destroy(&spec)
		testing.expect(t, found && greason == "", "dylink guard must be detected")
		testing.expect(t, spec.has_base_global, "dylink guard must set has_base_global")
		testing.expect_value(t, spec.base_gidx, u32(0))
		testing.expect_value(t, spec.dmin, tc.expected_dmin)

		vrep, vr := wasm.verify_shake(&m, &ms)
		defer delete(vr)
		testing.expect_value(t, vr, "")
		testing.expect_value(t, vrep.pruned_bytes, 256)
		testing.expect_value(t, vrep.guard_sites, 1)

		// Negative: tampering base_gidx from __memory_base (0) to __table_base (1) must be rejected!
		ms_bad_bg, _ := wasm.parse_module(shaken)
		defer wasm.module_destroy(&ms_bad_bg)
		append(&ms_bad_bg.imports, wasm.Import{module_name = "env", field_name = "__table_base", kind = .Global, raw_desc = []u8{0x7F, 0x00}})
		ms_bad_bg.n_global_imports += 1
		bad_load := wasm.emit_guard_load_fn(spec.dmin, spec.dmax, spec.shift, spec.n_blocks, spec.fn_guard_word, true, 1)
		defer delete(bad_load)
		ms_bad_bg.codes[spec.fn_guard_load - ms_bad_bg.n_func_imports] = bad_load
		_, vr_bad := wasm.verify_shake(&m, &ms_bad_bg)
		defer delete(vr_bad)
		testing.expect(t, vr_bad != "", "dylink guard referencing wrong base global must be rejected")
	}
}

@(test)
test_bounded_parser_allocations_oom_bombs :: proc(t: ^testing.T) {
	// 1. Core Wasm sections with cnt = 0xFFFFFFFF (5-byte uleb: FF FF FF FF 0F) in tiny payloads.
	sec_bombs := [?][]u8{
		// Function section (id=3): cnt=0xFFFFFFFF, 0 items
		[]u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 3, 5, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F},
		// Tag section (id=13): cnt=0xFFFFFFFF, 0 items
		[]u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 13, 5, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F},
		// Element section (id=9): 1 segment, flags=0, off=i32.const 0 end, n_items=0xFFFFFFFF
		[]u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 9, 10, 1, 0, 0x41, 0, 0x0B, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F},
		// Code section (id=10): cnt=0xFFFFFFFF, 0 items
		[]u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 10, 5, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F},
		// Data section (id=11): cnt=0xFFFFFFFF, 0 items
		[]u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 11, 5, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F},
	}
	for bomb in sec_bombs {
		_, err := wasm.parse_module(bomb)
		testing.expect(t, err != .None, "oversized section count bomb must return an error without OOM")
	}

	// 2. WSS1 snapshot bomb: huge num_globals / num_chunks in 16-byte buffer.
	snap_bomb1 := []u8{
		'W', 'S', 'S', '1',
		1, 0, 0, 0,       // mem_pages = 1
		0x3F, 0x42, 0x0F, 0, // num_globals = 999999
		0, 0, 0, 0,       // num_chunks = 0
	}
	_, se1 := wasm.parse_snapshot(snap_bomb1)
	testing.expect_value(t, se1, wasm.Error.Invalid_Snapshot)

	snap_bomb2 := []u8{
		'W', 'S', 'S', '1',
		1, 0, 0, 0,          // mem_pages = 1
		0, 0, 0, 0,          // num_globals = 0
		0x7F, 0x96, 0x98, 0, // num_chunks = 9999999
	}
	_, se2 := wasm.parse_snapshot(snap_bomb2)
	testing.expect_value(t, se2, wasm.Error.Invalid_Snapshot)

	// 3. Component export section bomb: cnt = 0xFFFFFFFF in 5-byte section.
	comp_bomb := []u8{
		0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00,
		11, 5, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F,
	}
	cout, _, cerr := wasm.shake_component(comp_bomb, wasm.Component_Shake_Options{})
	defer delete(cout)
	testing.expect_value(t, cerr, wasm.Error.None)

	// 4. Reloc linking symtab bomb: cnt = 0xFFFFFFFF.
	reloc_mod: wasm.Module
	defer wasm.module_destroy(&reloc_mod)
	append(&reloc_mod.customs,
		wasm.Custom_Section{name = "linking", payload = []u8{2, 8, 5, 0xFF, 0xFF, 0xFF, 0xFF, 0x0F}},
		wasm.Custom_Section{name = "reloc.CODE", payload = []u8{10, 0}},
	)
	rg := wasm.parse_reloc_graph(&reloc_mod)
	defer wasm.reloc_graph_destroy(&rg)
	testing.expect(t, !rg.valid, "linking symtab count bomb must fail cleanly without OOM")

	// 5. Trace JSON OOM bombs: huge num_blocks / num_sites.
	prof_bombs := [?]string{
		`{"executed_funcs":[],"data_trace":{"min":0,"max":1,"block_size":1,"num_blocks":999999999,"touched_blocks":[]}}`,
		`{"executed_funcs":[],"data_trace":{"min":0,"max":1,"block_size":1,"num_blocks":2000000,"touched_blocks":[]}}`,
		`{"executed_funcs":[],"block_trace":{"min_func":256,"min_arm":24,"num_sites":999999999,"executed_sites":[]}}`,
		`{"executed_funcs":[],"block_trace":{"min_func":256,"min_arm":24,"num_sites":2000000,"executed_sites":[]}}`,
	}
	for pb in prof_bombs {
		_, pe := wasm.parse_profile_data(transmute([]u8)pb, 4)
		testing.expect_value(t, pe, wasm.Error.Invalid_Profile)
	}
}

@(test)
test_component_depth_cap_and_bounds_safety :: proc(t: ^testing.T) {
	// Helper: wrap a component binary inside N nested COMP_SEC_COMPONENT (id=4) layers.
	wrap_nested :: proc(depth: int) -> []u8 {
		cur := make([dynamic]u8)
		wasm.write_bytes(&cur, []u8{0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00})
		for _ in 0 ..< depth {
			next := make([dynamic]u8, 0, len(cur) + 16)
			wasm.write_bytes(&next, []u8{0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00})
			wasm.write_byte(&next, wasm.COMP_SEC_COMPONENT)
			wasm.write_uleb32(&next, u32(len(cur)))
			wasm.write_bytes(&next, cur[:])
			delete(cur)
			cur = next
		}
		return cur[:]
	}

	// Shallow nesting (5) succeeds.
	shallow := wrap_nested(5)
	defer delete(shallow)
	out5, rep5, err5 := wasm.shake_component(shallow, wasm.Component_Shake_Options{})
	defer delete(out5)
	testing.expect_value(t, err5, wasm.Error.None)
	testing.expect_value(t, rep5.nested_components, 1)

	// Deep nesting (40 > MAX_COMPONENT_DEPTH=32) fails closed cleanly.
	deep := wrap_nested(40)
	defer delete(deep)
	out40, _, err40 := wasm.shake_component(deep, wasm.Component_Shake_Options{})
	defer delete(out40)
	testing.expect_value(t, err40, wasm.Error.Unsupported_Section)

	// Malformed component with canon lift referencing OOB core_func_idx=99 must not panic.
	oob_comp := make([dynamic]u8)
	defer delete(oob_comp)
	wasm.write_bytes(&oob_comp, []u8{0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00})
	// COMP_SEC_CANON (8): 1 entry: canon lift (0x00, 0x00), core_func=99, 0 opts, type=0
	canon_sec := []u8{1, 0x00, 0x00, 99, 0, 0}
	wasm.write_byte(&oob_comp, wasm.COMP_SEC_CANON)
	wasm.write_uleb32(&oob_comp, u32(len(canon_sec)))
	wasm.write_bytes(&oob_comp, canon_sec)
	// COMP_SEC_EXPORT (11): 1 entry: disc=0, name="f", sort=0x01 (func), idx=0, has_desc=0
	exp_sec := []u8{1, 0x00, 1, 'f', 0x01, 0, 0}
	wasm.write_byte(&oob_comp, wasm.COMP_SEC_EXPORT)
	wasm.write_uleb32(&oob_comp, u32(len(exp_sec)))
	wasm.write_bytes(&oob_comp, exp_sec)

	oob_out, _, oob_err := wasm.shake_component(oob_comp[:], wasm.Component_Shake_Options{exports = []string{"f"}})
	defer delete(oob_out)
	testing.expect_value(t, oob_err, wasm.Error.None)
}

@(test)
test_edge_quoted_control_escaping :: proc(t: ^testing.T) {
	m: wasm.Module
	defer wasm.module_destroy(&m)
	append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x01, 0x7F}, results = []u8{0x7F}})
	append(&m.func_types, 0)
	append(&m.codes, []u8{0x00, 0x41, 0x2A, 0x0B})
	append(&m.exports, wasm.Export{name = "answer", kind = .Func, index = 0})

	tricky := "w\r\n\t\x01\x1f\"\\"
	eo, err := wasm.edge_bundle_module(&m, wasm.Edge_Options{
		worker_name       = tricky,
		no_cf_trampolines = true,
	})
	defer wasm.edge_output_destroy(&eo)
	testing.expect_value(t, err, wasm.Error.None)

	want := `"w\r\n\t\u0001\u001f\"\\"`
	testing.expect(t, strings.contains(eo.manifest_json, want), "edge manifest must escape CR/LF/TAB/control chars")
	testing.expect(t, strings.contains(eo.wrangler_toml, want), "wrangler.toml must escape CR/LF/TAB/control chars")
	testing.expect(t, strings.contains(eo.worker_ts, want), "worker.ts must escape CR/LF/TAB/control chars")
	testing.expect(t, !strings.contains_any(eo.manifest_json, "\r\x01\x1f"), "manifest must not contain raw control chars")
}

@(test)
test_preinit_oob_snapshot_and_start_func_refs :: proc(t: ^testing.T) {
	// Helper: build a WSS1 snapshot with 0 globals and 1 chunk.
	make_snap :: proc(pages, off, clen: u32, payload: []u8) -> []u8 {
		buf := make([dynamic]u8, 0, 24 + len(payload))
		append(&buf, 'W', 'S', 'S', '1')
		put_le32 :: proc(b: ^[dynamic]u8, v: u32) {
			append(b, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
		}
		put_le32(&buf, pages)
		put_le32(&buf, 0) // num_globals
		put_le32(&buf, 1) // num_chunks
		put_le32(&buf, off)
		put_le32(&buf, clen)
		append(&buf, ..payload)
		return buf[:]
	}

	// 1. Out-of-bounds snapshot chunks rejected.
	oob1 := make_snap(1, 65530, 10, []u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10})
	defer delete(oob1)
	_, e1 := wasm.parse_snapshot(oob1)
	testing.expect_value(t, e1, wasm.Error.Invalid_Snapshot)

	oob2 := make_snap(0, 0, 4, []u8{1, 2, 3, 4})
	defer delete(oob2)
	_, e2 := wasm.parse_snapshot(oob2)
	testing.expect_value(t, e2, wasm.Error.Invalid_Snapshot)

	// Exact page boundary accepted.
	ok_snap := make_snap(1, 65532, 4, []u8{1, 2, 3, 4})
	defer delete(ok_snap)
	s_ok, e_ok := wasm.parse_snapshot(ok_snap)
	defer wasm.snapshot_destroy(&s_ok)
	testing.expect_value(t, e_ok, wasm.Error.None)

	// 2. --drop-start preserves start_func body when called by another function.
	start_body := []u8{0x00, 0x41, 0x00, 0x41, 0x2A, 0x36, 0x02, 0x00, 0x0B} // i32.store(0, 42)
	caller_body := []u8{0x00, 0x10, 0x00, 0x0B}                              // call 0 (start_func)
	empty_snap := []u8{'W', 'S', 'S', '1', 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	{
		m: wasm.Module
		defer wasm.module_destroy(&m)
		append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
		append(&m.func_types, 0, 0)
		append(&m.codes, start_body, caller_body)
		m.has_memory = true
		m.memory_raw = []u8{0x01, 0x00, 0x01}
		m.has_start = true
		m.start_func = 0
		append(&m.exports, wasm.Export{name = "run", kind = .Func, index = 1})

		out, rep, err := wasm.preinit_module(&m, wasm.Preinit_Options{
			snapshot_bytes = empty_snap,
			drop_start     = true,
		})
		testing.expect_value(t, err, wasm.Error.None)
		defer delete(out)
		testing.expect(t, rep.dropped_start, "start section must be dropped")

		pm, perr := wasm.parse_module(out)
		testing.expect_value(t, perr, wasm.Error.None)
		defer wasm.module_destroy(&pm)
		testing.expect(t, !pm.has_start, "start section must be removed")
		testing.expect(t, bytes.equal(pm.codes[0], start_body), "called start_func body must be preserved")
	}

	// 3. --drop-start preserves start_func body when referenced in elems.
	{
		m: wasm.Module
		defer wasm.module_destroy(&m)
		append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
		append(&m.func_types, 0)
		append(&m.codes, start_body)
		m.has_memory = true
		m.memory_raw = []u8{0x01, 0x00, 0x01}
		append(&m.tables, wasm.Table_Def{reftype = []u8{0x70}, flags = 0x00, min = 1, raw = []u8{0x70, 0x00, 0x01}})
		eseg := wasm.Elem_Segment{flags = 0, table_idx = 0, offset_expr = []u8{0x41, 0x00, 0x0B}}
		append(&eseg.func_indices, 0)
		append(&m.elems, eseg)
		m.has_start = true
		m.start_func = 0

		out, _, err := wasm.preinit_module(&m, wasm.Preinit_Options{
			snapshot_bytes = empty_snap,
			drop_start     = true,
		})
		testing.expect_value(t, err, wasm.Error.None)
		defer delete(out)
		pm, _ := wasm.parse_module(out)
		defer wasm.module_destroy(&pm)
		testing.expect(t, !pm.has_start)
		testing.expect(t, bytes.equal(pm.codes[0], start_body), "elem-referenced start_func body must be preserved")
	}

	// 4. --drop-start neutralizes start_func body when completely unreferenced.
	{
		m: wasm.Module
		defer wasm.module_destroy(&m)
		append(&m.types, wasm.Func_Type{raw = []u8{0x60, 0x00, 0x00}})
		append(&m.func_types, 0)
		append(&m.codes, start_body)
		m.has_memory = true
		m.memory_raw = []u8{0x01, 0x00, 0x01}
		m.has_start = true
		m.start_func = 0

		out, _, err := wasm.preinit_module(&m, wasm.Preinit_Options{
			snapshot_bytes = empty_snap,
			drop_start     = true,
		})
		testing.expect_value(t, err, wasm.Error.None)
		defer delete(out)
		pm, _ := wasm.parse_module(out)
		defer wasm.module_destroy(&pm)
		testing.expect(t, !pm.has_start)
		testing.expect(t, bytes.equal(pm.codes[0], []u8{0x00, 0x0B}), "unreferenced start_func should be neutralized to no-op")
	}
}

@(test)
test_synthetic_shake_idempotence :: proc(t: ^testing.T) {
	// Self-contained shake(shake(m)) == shake(m) idempotence check (never skipped in CI).
	raw := build_synthetic_module()
	defer delete(raw)
	m, err := wasm.parse_module(raw)
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	opt_sets := [?]wasm.Shake_Options{
		{
			exports               = []string{"run"},
			prune_indirect_by_sig = true,
			trim_data_zeros       = true,
		},
		{
			exports               = []string{"run"},
			prune_indirect_by_sig = true,
			closed_tables         = true,
			trim_data_zeros       = true,
			icf_mode              = .Safe,
			opt                   = true,
			strip_custom          = true,
		},
	}

	for sopts in opt_sets {
		out1, _, e1 := wasm.shake_module(&m, sopts)
		testing.expect_value(t, e1, wasm.Error.None)
		defer delete(out1)

		m1, pe1 := wasm.parse_module(out1)
		testing.expect_value(t, pe1, wasm.Error.None)
		defer wasm.module_destroy(&m1)

		out2, _, e2 := wasm.shake_module(&m1, sopts)
		testing.expect_value(t, e2, wasm.Error.None)
		defer delete(out2)

		testing.expect(t, bytes.equal(out1, out2), "shake(shake(m)) must be byte-for-byte identical to shake(m)")
	}
}
