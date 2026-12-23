package wasmshake_tests

import "core:bytes"
import "core:testing"
import wasm "../src/wasm"

@(private = "file")
slice_contains_u32 :: proc(s: []u32, target: u32) -> bool {
	for v in s {
		if v == target { return true }
	}
	return false
}

// Helper: build a valid WasmGC binary exercising:
//   - Rec group 0 (explicit 0x4E, 3 members):
//       type 0: (sub (struct (field (mut i32))))
//       type 1: (sub final 0 (struct (field (mut i32)) (field i8)))
//       type 2: (array (mut i16))
//   - Rec group 1 (explicit 0x4E, 1 member):
//       type 3: (struct (field i32))
//   - Rec group 2 (implicit singleton):
//       type 4: (struct (field i32))  -- byte-identical to type 3, distinct rec group!
//   - Rec group 3 (explicit 0x4E, 2 mutually-recursive members):
//       type 5: (struct (field (ref null 6)))
//       type 6: (struct (field (ref null 5)))
//   - Rec group 4 (implicit singleton func):
//       type 7: (func (param i32) (result i32))
//   - Rec group 5 (implicit singleton func using typed GC ref):
//       type 8: (func (param (ref null 0)) (result i32))
//   - DataCount = 1, passive data segment 0 (4 bytes)
//   - Function 0 (type 7): exercises struct.new, struct.get, array.new_fixed, array.len,
//       array.copy, array.new_data, ref.test, ref.cast, br_on_cast, ref.i31, i31.get_s
//   - Function 1 (type 8): reads field 0 of (ref null 0)
@(private = "file")
build_wasmgc_fixture :: proc(allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, allocator)
	sec := make([dynamic]u8)
	defer delete(sec)

	// Magic + version
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})

	// Type section: 6 rec groups total -> 9 flat types (0..8)
	clear(&sec)
	wasm.write_uleb32(&sec, 6)

	// Rec group 0: 0x4E 0x03 <t0> <t1> <t2>
	wasm.write_byte(&sec, 0x4E)
	wasm.write_uleb32(&sec, 3)
	// type 0: sub (0 supers) struct (1 field: mut i32)
	wasm.write_bytes(&sec, []u8{0x50, 0x00, 0x5F, 0x01, 0x7F, 0x01})
	// type 1: sub final (1 super: 0) struct (2 fields: mut i32, const i8)
	wasm.write_bytes(&sec, []u8{0x4F, 0x01, 0x00, 0x5F, 0x02, 0x7F, 0x01, 0x78, 0x00})
	// type 2: array (mut i16)
	wasm.write_bytes(&sec, []u8{0x5E, 0x77, 0x01})

	// Rec group 1: explicit singleton 0x4E 0x01 (struct (field i32))
	wasm.write_byte(&sec, 0x4E)
	wasm.write_uleb32(&sec, 1)
	wasm.write_bytes(&sec, []u8{0x5F, 0x01, 0x7F, 0x00})

	// Rec group 2: implicit singleton (struct (field i32)) -- identical bytes to type 3!
	wasm.write_bytes(&sec, []u8{0x5F, 0x01, 0x7F, 0x00})

	// Rec group 3: explicit 2-member mutually-recursive structs
	wasm.write_byte(&sec, 0x4E)
	wasm.write_uleb32(&sec, 2)
	// type 5: struct (field (ref null 6))
	wasm.write_bytes(&sec, []u8{0x5F, 0x01, 0x63, 0x06, 0x00})
	// type 6: struct (field (ref null 5))
	wasm.write_bytes(&sec, []u8{0x5F, 0x01, 0x63, 0x05, 0x00})

	// Rec group 4: func (i32) -> (i32)
	wasm.write_bytes(&sec, []u8{0x60, 0x01, 0x7F, 0x01, 0x7F})

	// Rec group 5: func ((ref null 0)) -> (i32)
	wasm.write_bytes(&sec, []u8{0x60, 0x01, 0x63, 0x00, 0x01, 0x7F})

	wasm.write_section(&out, wasm.SECTION_TYPE, sec[:])

	// Function section: 2 defined funcs (type 7, type 8)
	clear(&sec)
	wasm.write_bytes(&sec, []u8{0x02, 0x07, 0x08})
	wasm.write_section(&out, wasm.SECTION_FUNCTION, sec[:])

	// Export section: export "run" -> func 0
	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_name(&sec, "run")
	wasm.write_byte(&sec, u8(wasm.Export_Kind.Func))
	wasm.write_uleb32(&sec, 0)
	wasm.write_section(&out, wasm.SECTION_EXPORT, sec[:])

	// DataCount section: 1 (required by array.new_data)
	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_section(&out, wasm.SECTION_DATA_COUNT, sec[:])

	// Code section
	body0 := make([dynamic]u8)
	defer delete(body0)
	// Locals: 1 x (ref null 2) [local 1], 1 x (ref null 3) [local 2], 1 x anyref [local 3]
	wasm.write_uleb32(&body0, 3)
	wasm.write_bytes(&body0, []u8{0x01, 0x63, 0x02}) // 1 x (ref null 2)
	wasm.write_bytes(&body0, []u8{0x01, 0x63, 0x03}) // 1 x (ref null 3)
	wasm.write_bytes(&body0, []u8{0x01, 0x6E})       // 1 x anyref

	// local.get 0; struct.new 3; local.set 2
	wasm.write_bytes(&body0, []u8{0x20, 0x00, 0xFB, 0x00, 0x03, 0x21, 0x02})
	// Check ref.test against type 4 on type 3 instance -> must be 0 (distinct rec groups!)
	// local.get 2; local.set 3; local.get 3; ref.test 4; drop
	wasm.write_bytes(&body0, []u8{0x20, 0x02, 0x21, 0x03, 0x20, 0x03, 0xFB, 0x14, 0x04, 0x1A})
	// array.new_fixed 2 len=2: i32.const 10; i32.const 20; array.new_fixed 2 2; local.set 1
	wasm.write_bytes(&body0, []u8{0x41, 0x0A, 0x41, 0x14, 0xFB, 0x08, 0x02, 0x02, 0x21, 0x01})
	// array.new_data 2 seg=0: local.get 1; i32.const 0; (i32.const 0; i32.const 2; array.new_data 2 0); i32.const 0; i32.const 2; array.copy 2 2
	wasm.write_bytes(&body0, []u8{
		0x20, 0x01, 0x41, 0x00,
		0x41, 0x00, 0x41, 0x02, 0xFB, 0x09, 0x02, 0x00,
		0x41, 0x00, 0x41, 0x02, 0xFB, 0x11, 0x02, 0x02,
	})
	// block (result (ref 3))
	//   local.get 3
	//   br_on_cast 0 (ref null any) (ref 3)  => flags=0x01 (null1=true, null2=false), lbl=0, ht1=-18 (0x6E), ht2=3
	//   drop; local.get 0; struct.new 3
	// end
	// struct.get 3 0
	wasm.write_bytes(&body0, []u8{
		0x02, 0x40,
		0x20, 0x03,
		0xFB, 0x16, 0x03, // ref.cast 3 -> (ref 3)
		0xFB, 0x02, 0x03, 0x00, // struct.get 3 0
		0x1A, // drop
		0x0B, // end block
	})
	// br_on_cast test inside block (result anyref):
	wasm.write_bytes(&body0, []u8{
		0x02, 0x6E, // block (result anyref)
		0x20, 0x03, // local.get 3 (anyref = (ref null any))
		0xFB, 0x18, 0x01, 0x00, 0x6E, 0x03, // br_on_cast flags=1 lbl=0 ht1=any(-18) ht2=3
		0x0B, // end block
		0x1A, // drop
	})
	// ref.i31 + i31.get_s + array.len + struct.get 3 0 -> return sum
	wasm.write_bytes(&body0, []u8{
		0x20, 0x02, 0xFB, 0x02, 0x03, 0x00, // struct.get 3 0
		0x20, 0x01, 0xFB, 0x0F,             // array.len
		0x6A,                               // i32.add
		0x41, 0x05, 0xFB, 0x1C, 0xFB, 0x1D, // i32.const 5; ref.i31; i31.get_s
		0x6A,                               // i32.add
		0x0B,                               // end func
	})

	// body1 (type 8): (param (ref null 0)) -> i32: local.get 0; struct.get 0 0; end
	body1 := []u8{0x00, 0x20, 0x00, 0xFB, 0x02, 0x00, 0x00, 0x0B}

	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_uleb32(&sec, u32(len(body0)))
	wasm.write_bytes(&sec, body0[:])
	wasm.write_uleb32(&sec, u32(len(body1)))
	wasm.write_bytes(&sec, body1)
	wasm.write_section(&out, wasm.SECTION_CODE, sec[:])

	// Data section: 1 passive segment (4 bytes = two i16 values)
	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_uleb32(&sec, 1) // flags = 1 (passive)
	wasm.write_uleb32(&sec, 4)
	wasm.write_bytes(&sec, []u8{0x01, 0x00, 0x02, 0x00})
	wasm.write_section(&out, wasm.SECTION_DATA, sec[:])

	return out[:]
}

@(test)
test_wasmgc_rec_groups_parse_and_roundtrip :: proc(t: ^testing.T) {
	raw_wasm := build_wasmgc_fixture()
	defer delete(raw_wasm)

	m, err := wasm.parse_module(raw_wasm)
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	// Verify flat type count & rec group count
	testing.expect_value(t, len(m.types), 9)
	testing.expect_value(t, len(m.rec_groups), 6)

	// Rec group 0: explicit 3-member group (sub struct, sub final struct w/ packed i8, array w/ packed i16)
	testing.expect_value(t, m.rec_groups[0].explicit, true)
	testing.expect_value(t, m.rec_groups[0].start_idx, u32(0))
	testing.expect_value(t, m.rec_groups[0].member_cnt, u32(3))

	testing.expect_value(t, m.types[0].kind, wasm.Type_Kind.Struct)
	testing.expect_value(t, m.types[0].is_final, false)
	testing.expect_value(t, len(m.types[0].supertypes), 0)
	testing.expect_value(t, m.types[0].rec_group_id, u32(0))
	testing.expect_value(t, m.types[0].rec_group_size, u32(3))
	testing.expect_value(t, m.types[0].rec_member_idx, u32(0))

	testing.expect_value(t, m.types[1].kind, wasm.Type_Kind.Struct)
	testing.expect_value(t, m.types[1].is_final, true)
	testing.expect_value(t, len(m.types[1].supertypes), 1)
	testing.expect_value(t, m.types[1].supertypes[0], u32(0))
	testing.expect(t, slice_contains_u32(m.types[1].type_refs, 0), "type 1 must record supertype 0 in type_refs")
	testing.expect_value(t, m.types[1].rec_group_id, u32(0))
	testing.expect_value(t, m.types[1].rec_group_size, u32(3))
	testing.expect_value(t, m.types[1].rec_member_idx, u32(1))

	testing.expect_value(t, m.types[2].kind, wasm.Type_Kind.Array)
	testing.expect_value(t, m.types[2].is_final, true)
	testing.expect_value(t, m.types[2].rec_group_id, u32(0))
	testing.expect_value(t, m.types[2].rec_group_size, u32(3))
	testing.expect_value(t, m.types[2].rec_member_idx, u32(2))

	// Critical isorecursive invariant: types[3] and types[4] are byte-identical structs
	// in DIFFERENT rec groups and MUST retain distinct rec_group_ids!
	testing.expect(t, bytes.equal(m.types[3].raw, m.types[4].raw), "types 3 and 4 should be byte-identical structs")
	testing.expect_value(t, m.types[3].rec_group_id, u32(1))
	testing.expect_value(t, m.types[4].rec_group_id, u32(2))
	testing.expect(t, m.types[3].rec_group_id != m.types[4].rec_group_id, "identical structs in distinct rec groups must keep distinct rec_group_id")
	testing.expect_value(t, m.rec_groups[1].explicit, true)
	testing.expect_value(t, m.rec_groups[2].explicit, false)

	// Mutually recursive rec group 3: type 5 references 6, type 6 references 5
	testing.expect_value(t, m.rec_groups[3].explicit, true)
	testing.expect_value(t, m.rec_groups[3].start_idx, u32(5))
	testing.expect_value(t, m.rec_groups[3].member_cnt, u32(2))
	testing.expect_value(t, m.types[5].rec_group_id, u32(3))
	testing.expect_value(t, m.types[6].rec_group_id, u32(3))
	testing.expect(t, slice_contains_u32(m.types[5].type_refs, 6), "type 5 must reference type 6")
	testing.expect(t, slice_contains_u32(m.types[6].type_refs, 5), "type 6 must reference type 5")

	// Func types retain params/results and concrete typed-ref type_refs
	testing.expect_value(t, m.types[7].kind, wasm.Type_Kind.Func)
	testing.expect(t, bytes.equal(m.types[7].params, []u8{0x7F}), "type 7 params")
	testing.expect(t, bytes.equal(m.types[7].results, []u8{0x7F}), "type 7 results")
	testing.expect_value(t, m.types[8].kind, wasm.Type_Kind.Func)
	testing.expect(t, slice_contains_u32(m.types[8].type_refs, 0), "type 8 param (ref null 0) must record type_ref 0")

	// Exact byte-for-byte round-trip encoding preserves all 0x4E rec-group boundaries!
	reencoded := wasm.encode_module(&m)
	defer delete(reencoded)
	testing.expect(t, bytes.equal(raw_wasm, reencoded), "WasmGC module must round-trip byte-for-byte")

	// Re-parse reencoded module and verify rec-group identity survives
	m2, err2 := wasm.parse_module(reencoded)
	testing.expect_value(t, err2, wasm.Error.None)
	defer wasm.module_destroy(&m2)
	testing.expect_value(t, len(m2.rec_groups), 6)
	testing.expect_value(t, len(m2.types), 9)
	testing.expect(t, m2.types[3].rec_group_id != m2.types[4].rec_group_id, "rec_group_id distinctness must survive round-trip")

	// Also verify synthetic Rec_Group encoding without rg.raw synthesizes 0x4E headers cleanly
	m_syn: wasm.Module
	defer wasm.module_destroy(&m_syn)
	append(&m_syn.types,
		wasm.Func_Type{raw = []u8{0x5F, 0x01, 0x7F, 0x00}, kind = .Struct, rec_group_id = 0, rec_group_size = 2, rec_member_idx = 0},
		wasm.Func_Type{raw = []u8{0x5E, 0x7F, 0x01}, kind = .Array, rec_group_id = 0, rec_group_size = 2, rec_member_idx = 1},
	)
	append(&m_syn.rec_groups, wasm.Rec_Group{id = 0, explicit = true, start_idx = 0, member_cnt = 2})
	syn_bytes := wasm.encode_module(&m_syn)
	defer delete(syn_bytes)
	m_syn2, syn_err := wasm.parse_module(syn_bytes)
	testing.expect_value(t, syn_err, wasm.Error.None)
	defer wasm.module_destroy(&m_syn2)
	testing.expect_value(t, len(m_syn2.rec_groups), 1)
	testing.expect_value(t, m_syn2.rec_groups[0].explicit, true)
	testing.expect_value(t, m_syn2.rec_groups[0].member_cnt, u32(2))
	testing.expect_value(t, m_syn2.types[0].kind, wasm.Type_Kind.Struct)
	testing.expect_value(t, m_syn2.types[1].kind, wasm.Type_Kind.Array)
}

@(test)
test_wasmgc_0xfb_opcodes_scan_and_remap :: proc(t: ^testing.T) {
	// Exercise every 0xFB sub-opcode (0..=30) for scanning + index remapping.
	body := make([dynamic]u8)
	defer delete(body)

	// 1 local group: 1 x (ref null 2) -> tests typed-ref local scanning & remapping!
	wasm.write_bytes(&body, []u8{0x01, 0x01, 0x63, 0x02})

	// 0..1: struct.new 1, struct.new_default 2
	wasm.write_bytes(&body, []u8{0xFB, 0x00, 0x01})
	wasm.write_bytes(&body, []u8{0xFB, 0x01, 0x02})
	// 2..5: struct.get 1 field=3, struct.get_s 1 field=4, struct.get_u 1 field=5, struct.set 1 field=6
	wasm.write_bytes(&body, []u8{0xFB, 0x02, 0x01, 0x03})
	wasm.write_bytes(&body, []u8{0xFB, 0x03, 0x01, 0x04})
	wasm.write_bytes(&body, []u8{0xFB, 0x04, 0x01, 0x05})
	wasm.write_bytes(&body, []u8{0xFB, 0x05, 0x01, 0x06})
	// 6..7: array.new 3, array.new_default 3
	wasm.write_bytes(&body, []u8{0xFB, 0x06, 0x03})
	wasm.write_bytes(&body, []u8{0xFB, 0x07, 0x03})
	// 8: array.new_fixed 3 count=7
	wasm.write_bytes(&body, []u8{0xFB, 0x08, 0x03, 0x07})
	// 9..10: array.new_data 3 data=2, array.new_elem 3 elem=1
	wasm.write_bytes(&body, []u8{0xFB, 0x09, 0x03, 0x02})
	wasm.write_bytes(&body, []u8{0xFB, 0x0A, 0x03, 0x01})
	// 11..14: array.get/get_s/get_u/set 3
	wasm.write_bytes(&body, []u8{0xFB, 0x0B, 0x03})
	wasm.write_bytes(&body, []u8{0xFB, 0x0C, 0x03})
	wasm.write_bytes(&body, []u8{0xFB, 0x0D, 0x03})
	wasm.write_bytes(&body, []u8{0xFB, 0x0E, 0x03})
	// 15: array.len (no imm)
	wasm.write_bytes(&body, []u8{0xFB, 0x0F})
	// 16: array.fill 3
	wasm.write_bytes(&body, []u8{0xFB, 0x10, 0x03})
	// 17: array.copy dst=4 src=3
	wasm.write_bytes(&body, []u8{0xFB, 0x11, 0x04, 0x03})
	// 18..19: array.init_data 4 data=3, array.init_elem 4 elem=2
	wasm.write_bytes(&body, []u8{0xFB, 0x12, 0x04, 0x03})
	wasm.write_bytes(&body, []u8{0xFB, 0x13, 0x04, 0x02})
	// 20..23: ref.test 5, ref.test null -18 (any), ref.cast 5, ref.cast null -20 (i31)
	wasm.write_bytes(&body, []u8{0xFB, 0x14, 0x05})
	wasm.write_bytes(&body, []u8{0xFB, 0x15, 0x6E})
	wasm.write_bytes(&body, []u8{0xFB, 0x16, 0x05})
	wasm.write_bytes(&body, []u8{0xFB, 0x17, 0x6C})
	// 24..25: br_on_cast flags=1 lbl=0 ht1=any(0x6E) ht2=5; br_on_cast_fail flags=3 lbl=1 ht1=4 ht2=5
	wasm.write_bytes(&body, []u8{0xFB, 0x18, 0x01, 0x00, 0x6E, 0x05})
	wasm.write_bytes(&body, []u8{0xFB, 0x19, 0x03, 0x01, 0x04, 0x05})
	// 26..30: any.convert_extern, extern.convert_any, ref.i31, i31.get_s, i31.get_u (no imm)
	wasm.write_bytes(&body, []u8{0xFB, 0x1A, 0xFB, 0x1B, 0xFB, 0x1C, 0xFB, 0x1D, 0xFB, 0x1E})
	// end
	wasm.write_byte(&body, 0x0B)

	// Step every instruction cleanly via step_instruction
	expr_off, loff_err := wasm.skip_locals(body[:])
	testing.expect_value(t, loff_err, wasm.Error.None)
	rs := wasm.reader_init(body[expr_off:])
	step_count := 0
	for {
		op, serr := wasm.step_instruction(&rs)
		testing.expect_value(t, serr, wasm.Error.None)
		step_count += 1
		if op == 0x0B { break }
	}
	testing.expect_value(t, rs.pos, len(body) - expr_off)
	testing.expect_value(t, step_count, 32) // 31 0xFB ops + end

	// Scan references
	refs: wasm.Expr_Refs
	defer wasm.expr_refs_destroy(&refs)
	testing.expect_value(t, wasm.scan_code_body(body[:], &refs), wasm.Error.None)
	for tidx in ([?]u32{1, 2, 3, 4, 5}) {
		testing.expect(t, slice_contains_u32(refs.type_refs[:], tidx), "expected typeidx in refs.type_refs")
	}
	testing.expect(t, slice_contains_u32(refs.data_refs[:], 2), "array.new_data must record data_ref 2")
	testing.expect(t, slice_contains_u32(refs.data_refs[:], 3), "array.init_data must record data_ref 3")
	testing.expect(t, slice_contains_u32(refs.elem_refs[:], 1), "array.new_elem must record elem_ref 1")
	testing.expect(t, slice_contains_u32(refs.elem_refs[:], 2), "array.init_elem must record elem_ref 2")

	// Remap all indices: type_map[i] = i + 10, data_map[i] = i + 20, elem_map[i] = i + 30
	type_map := []u32{10, 11, 12, 13, 14, 15}
	data_map := []u32{20, 21, 22, 23}
	elem_map := []u32{30, 31, 32}
	remap := wasm.Index_Remap{
		type_map = type_map,
		data_map = data_map,
		elem_map = elem_map,
	}
	rewritten, rerr := wasm.rewrite_code_body(body[:], &remap)
	testing.expect_value(t, rerr, wasm.Error.None)
	defer delete(rewritten)

	// Re-scan rewritten body and verify all remapped indices!
	refs2: wasm.Expr_Refs
	defer wasm.expr_refs_destroy(&refs2)
	testing.expect_value(t, wasm.scan_code_body(rewritten, &refs2), wasm.Error.None)
	for tidx in ([?]u32{11, 12, 13, 14, 15}) {
		testing.expect(t, slice_contains_u32(refs2.type_refs[:], tidx), "expected remapped typeidx in refs2.type_refs")
	}
	testing.expect(t, !slice_contains_u32(refs2.type_refs[:], 1), "old typeidx 1 must not remain")
	testing.expect(t, !slice_contains_u32(refs2.type_refs[:], 2), "old local typeidx 2 must be remapped to 12")
	testing.expect(t, slice_contains_u32(refs2.data_refs[:], 22), "remapped data_ref 2 -> 22")
	testing.expect(t, slice_contains_u32(refs2.data_refs[:], 23), "remapped data_ref 3 -> 23")
	testing.expect(t, slice_contains_u32(refs2.elem_refs[:], 31), "remapped elem_ref 1 -> 31")
	testing.expect(t, slice_contains_u32(refs2.elem_refs[:], 32), "remapped elem_ref 2 -> 32")

	// Verify specific non-uniform immediates stayed intact (struct.get fieldidx=3, array.new_fixed count=7,
	// array.copy dst=14 src=13, br_on_cast flags=1 lbl=0 ht1=0x6E ht2=15).
	testing.expect(t, bytes.contains(rewritten, []u8{0x01, 0x01, 0x63, 12}), "local (ref null 2) must remap to (ref null 12)")
	testing.expect(t, bytes.contains(rewritten, []u8{0xFB, 0x02, 11, 0x03}), "struct.get fieldidx=3 preserved")
	testing.expect(t, bytes.contains(rewritten, []u8{0xFB, 0x08, 13, 0x07}), "array.new_fixed count=7 preserved")
	testing.expect(t, bytes.contains(rewritten, []u8{0xFB, 0x11, 14, 13}), "array.copy remaps both dst and src typeidx")
	testing.expect(t, bytes.contains(rewritten, []u8{0xFB, 0x18, 0x01, 0x00, 0x6E, 15}), "br_on_cast keeps abstract ht1 and remaps ht2")
	testing.expect(t, bytes.contains(rewritten, []u8{0xFB, 0x19, 0x03, 0x01, 14, 15}), "br_on_cast_fail remaps both ht1 and ht2")

	// Unknown 0xFB sub-opcodes must fail closed with .Unsupported_Opcode
	for bad_sub in ([?]u8{0x1F, 0x20, 0x7F}) {
		bad := []u8{0xFB, bad_sub, 0x0B}
		r1 := wasm.reader_init(bad)
		_, e1 := wasm.step_instruction(&r1)
		testing.expect_value(t, e1, wasm.Error.Unsupported_Opcode)
		r2 := wasm.reader_init(bad)
		testing.expect_value(t, wasm.walk_expr(&r2), wasm.Error.Unsupported_Opcode)
	}
}

@(test)
test_wasmgc_valtype_heaptype_helpers :: proc(t: ^testing.T) {
	tmap := []u32{10, 11, 12, 13}
	out := make([dynamic]u8)
	defer delete(out)

	// Concrete nullable (ref null 3) -> 3 remapped to 13
	ti, ok := wasm.scan_valtype_heaptype([]u8{0x63, 0x03})
	testing.expect(t, ok, "expected concrete heaptype")
	testing.expect_value(t, ti, u32(3))
	clear(&out)
	testing.expect(t, wasm.remap_valtype_heaptype([]u8{0x63, 0x03}, tmap, &out), "expected remap=true")
	testing.expect(t, bytes.equal(out[:], []u8{0x63, 13}), "expected remapped (ref null 13)")

	// Concrete non-null (ref 1) -> 1 remapped to 11
	ti2, ok2 := wasm.scan_valtype_heaptype([]u8{0x64, 0x01})
	testing.expect(t, ok2, "expected concrete non-null heaptype")
	testing.expect_value(t, ti2, u32(1))
	clear(&out)
	testing.expect(t, wasm.remap_valtype_heaptype([]u8{0x64, 0x01}, tmap, &out), "expected remap=true")
	testing.expect(t, bytes.equal(out[:], []u8{0x64, 11}), "expected remapped (ref 11)")

	// Abstract heaptype (ref null func = 0x63 0x70) -> untouched
	_, ok3 := wasm.scan_valtype_heaptype([]u8{0x63, 0x70})
	testing.expect(t, !ok3, "abstract heaptype must not report concrete typeidx")
	clear(&out)
	testing.expect(t, !wasm.remap_valtype_heaptype([]u8{0x63, 0x70}, tmap, &out), "abstract heaptype not remapped")
	testing.expect(t, bytes.equal(out[:], []u8{0x63, 0x70}), "abstract heaptype preserved verbatim")

	// Scalar valtype i32 (0x7F) -> untouched
	_, ok4 := wasm.scan_valtype_heaptype([]u8{0x7F})
	testing.expect(t, !ok4, "scalar valtype must not report concrete typeidx")
	clear(&out)
	testing.expect(t, !wasm.remap_valtype_heaptype([]u8{0x7F}, tmap, &out), "scalar valtype not remapped")
	testing.expect(t, bytes.equal(out[:], []u8{0x7F}), "scalar valtype preserved verbatim")
}

@(test)
test_multi_memory_memory64_custom_page_size_and_wide_arith :: proc(t: ^testing.T) {
	// Build a module with:
	//   - 2 defined memories:
	//       mem 0: standard 32-bit min=1 max=4 (flags=0x01)
	//       mem 1: Memory64 min=2 max=8 (flags=0x05)
	//   - Active data segment on mem 1 with Memory64 extended-const i64 offset:
	//       (i64.add (i64.const 0x1_0000_0000) (i64.const 64)) = 4294967360
	//   - Function 0 using wide arithmetic 0xFC 19..22 + multi-memory load/store
	out := make([dynamic]u8)
	defer delete(out)
	sec := make([dynamic]u8)
	defer delete(sec)

	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})

	// Type: () -> ()
	clear(&sec)
	wasm.write_bytes(&sec, []u8{0x01, 0x60, 0x00, 0x00})
	wasm.write_section(&out, wasm.SECTION_TYPE, sec[:])

	// Function: 1 func of type 0
	clear(&sec)
	wasm.write_bytes(&sec, []u8{0x01, 0x00})
	wasm.write_section(&out, wasm.SECTION_FUNCTION, sec[:])

	// Memory: 2 memories (mem0: flags=0x01 min=1 max=4; mem1: flags=0x05 mem64 min=2 max=8)
	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_bytes(&sec, []u8{0x01, 0x01, 0x04})
	wasm.write_bytes(&sec, []u8{0x05, 0x02, 0x08})
	wasm.write_section(&out, wasm.SECTION_MEMORY, sec[:])

	// Code: wide arithmetic 0xFC 19..22 + FP16 0xFC 48..49 on mem 1
	body := make([dynamic]u8)
	defer delete(body)
	wasm.write_byte(&body, 0x00) // 0 locals
	wasm.write_bytes(&body, []u8{0xFC, 19, 0xFC, 20, 0xFC, 21, 0xFC, 22})
	// f32.load_f16 (0xFC 48) with multi-memory memarg (align=1 | 0x40 = 0x41, mem_idx=1, offset=8)
	wasm.write_bytes(&body, []u8{0xFC, 48, 0x41, 0x01, 0x08})
	// f32.store_f16 (0xFC 49) with standard memarg (align=1, offset=0)
	wasm.write_bytes(&body, []u8{0xFC, 49, 0x01, 0x00})
	wasm.write_byte(&body, 0x0B)

	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_uleb32(&sec, u32(len(body)))
	wasm.write_bytes(&sec, body[:])
	wasm.write_section(&out, wasm.SECTION_CODE, sec[:])

	// Data: active segment on mem 1 with i64.const extended offset (0x1_0000_0000 + 64)
	off64 := make([dynamic]u8)
	defer delete(off64)
	wasm.write_byte(&off64, 0x42)
	wasm.write_sleb64(&off64, 0x1_0000_0000)
	wasm.write_byte(&off64, 0x42)
	wasm.write_sleb64(&off64, 64)
	wasm.write_byte(&off64, 0x7C) // i64.add
	wasm.write_byte(&off64, 0x0B) // end

	clear(&sec)
	wasm.write_uleb32(&sec, 1)
	wasm.write_uleb32(&sec, 2) // active with explicit mem_idx
	wasm.write_uleb32(&sec, 1) // mem_idx = 1
	wasm.write_bytes(&sec, off64[:])
	wasm.write_uleb32(&sec, 4)
	wasm.write_bytes(&sec, []u8{0xDE, 0xAD, 0xBE, 0xEF})
	wasm.write_section(&out, wasm.SECTION_DATA, sec[:])

	// Parse & verify multi-memory + Memory64
	m, err := wasm.parse_module(out[:])
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	testing.expect(t, m.has_memory, "has_memory must remain true for backward compatibility")
	testing.expect_value(t, len(m.memories), 2)
	testing.expect_value(t, m.memories[0].flags, u8(0x01))
	testing.expect_value(t, m.memories[0].min, u64(1))
	testing.expect_value(t, m.memories[0].max, u64(4))
	testing.expect_value(t, m.memories[0].has_max, true)
	testing.expect_value(t, m.memories[0].page_size_log2, u32(16))

	testing.expect_value(t, m.memories[1].flags, u8(0x05))
	testing.expect_value(t, m.memories[1].min, u64(2))
	testing.expect_value(t, m.memories[1].max, u64(8))
	testing.expect_value(t, m.memories[1].has_max, true)
	testing.expect_value(t, m.memories[1].page_size_log2, u32(16))

	// Evaluate Memory64 i64.const extended offset
	val64, ok64 := wasm.eval_const_i64_expr(m.datas[0].offset_expr)
	testing.expect(t, ok64, "eval_const_i64_expr must evaluate extended i64.const offset")
	testing.expect_value(t, val64, i64(0x1_0000_0040))

	// Also verify i64.sub and i64.mul in eval_const_i64_expr
	sub_mul := []u8{0x42, 0x0A, 0x42, 0x03, 0x7D, 0x42, 0x06, 0x7E, 0x0B} // (10 - 3) * 6 = 42
	v_sm, ok_sm := wasm.eval_const_i64_expr(sub_mul)
	testing.expect(t, ok_sm, "eval_const_i64_expr must evaluate i64.sub and i64.mul")
	testing.expect_value(t, v_sm, i64(42))

	// Scan code body for wide arithmetic + FP16 mem_refs
	refs: wasm.Expr_Refs
	defer wasm.expr_refs_destroy(&refs)
	testing.expect_value(t, wasm.scan_code_body(m.codes[0], &refs), wasm.Error.None)
	testing.expect(t, slice_contains_u32(refs.mem_refs[:], 1), "FP16 load on mem 1 must record mem_ref 1")
	testing.expect(t, slice_contains_u32(refs.mem_refs[:], 0), "FP16 store on mem 0 must record mem_ref 0")

	// Exact round-trip encoding of Multi-Memory module
	reenc := wasm.encode_module(&m)
	defer delete(reenc)
	testing.expect(t, bytes.equal(out[:], reenc), "Multi-Memory module must round-trip byte-for-byte")

	// Custom page size bit 0x08 (page_size_log2 = 0 => 1-byte pages)
	{
		cps_raw := []u8{0x09, 0x40, 0x80, 0x02, 0x00} // flags=0x09 (has_max|custom_page), min=64, max=256, page_size_log2=0
		r := wasm.reader_init(cps_raw)
		fl, mn, mx, hm, psl2, lerr := wasm.read_memory_limits(&r)
		testing.expect_value(t, lerr, wasm.Error.None)
		testing.expect_value(t, fl, u8(0x09))
		testing.expect_value(t, mn, u64(64))
		testing.expect_value(t, mx, u64(256))
		testing.expect_value(t, hm, true)
		testing.expect_value(t, psl2, u32(0))

		// read_limits with allow_custom_page_size=true also accepts 0x08
		r2 := wasm.reader_init(cps_raw)
		fl2, mn2, mx2, hm2, lerr2 := wasm.read_limits(&r2, true)
		testing.expect_value(t, lerr2, wasm.Error.None)
		testing.expect_value(t, fl2, u8(0x09))
		testing.expect_value(t, mn2, u64(64))
		testing.expect_value(t, mx2, u64(256))
		testing.expect_value(t, hm2, true)

		// Invalid upper bits 0x10 / 0xF0 and invalid page_size_log2 > 16 must fail closed
		for bad in ([?][]u8{
			[]u8{0x10, 0x01},
			[]u8{0xF0, 0x01},
			[]u8{0x08, 0x01, 17},
		}) {
			rb := wasm.reader_init(bad)
			_, _, _, _, _, berr := wasm.read_memory_limits(&rb)
			testing.expect_value(t, berr, wasm.Error.Invalid_Limits)
		}

		// Full module round-trip with custom-page-size memory (flags=0x08, min=64, page_size_log2=0)
		cps_mod := make([dynamic]u8)
		defer delete(cps_mod)
		wasm.write_bytes(&cps_mod, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
		wasm.write_section(&cps_mod, wasm.SECTION_MEMORY, []u8{0x01, 0x08, 0x40, 0x00})
		mcps, mcerr := wasm.parse_module(cps_mod[:])
		testing.expect_value(t, mcerr, wasm.Error.None)
		defer wasm.module_destroy(&mcps)
		testing.expect_value(t, len(mcps.memories), 1)
		testing.expect_value(t, mcps.memories[0].flags, u8(0x08))
		testing.expect_value(t, mcps.memories[0].min, u64(64))
		testing.expect_value(t, mcps.memories[0].page_size_log2, u32(0))
		cps_reenc := wasm.encode_module(&mcps)
		defer delete(cps_reenc)
		testing.expect(t, bytes.equal(cps_mod[:], cps_reenc), "custom-page-size memory module must round-trip")
	}
}

@(test)
test_stack_switching_0xe0_to_0xe6_scan_and_remap :: proc(t: ^testing.T) {
	body := make([dynamic]u8)
	defer delete(body)

	wasm.write_byte(&body, 0x00) // 0 locals
	// 0xE0 cont.new type=1
	wasm.write_bytes(&body, []u8{0xE0, 0x01})
	// 0xE1 cont.bind src=1 dst=2
	wasm.write_bytes(&body, []u8{0xE1, 0x01, 0x02})
	// 0xE2 suspend tag=1
	wasm.write_bytes(&body, []u8{0xE2, 0x01})
	// 0xE3 resume type=2 handlers=2: (0x00 on tag=1 lbl=0), (0x01 on tag=2 switch)
	wasm.write_bytes(&body, []u8{0xE3, 0x02, 0x02, 0x00, 0x01, 0x00, 0x01, 0x02})
	// 0xE4 resume_throw type=2 exn_tag=3 handlers=1: (0x00 on tag=1 lbl=0)
	wasm.write_bytes(&body, []u8{0xE4, 0x02, 0x03, 0x01, 0x00, 0x01, 0x00})
	// 0xE5 resume_throw_ref type=2 handlers=1: (0x01 on tag=2 switch)
	wasm.write_bytes(&body, []u8{0xE5, 0x02, 0x01, 0x01, 0x02})
	// 0xE6 switch type=2 tag=3
	wasm.write_bytes(&body, []u8{0xE6, 0x02, 0x03})
	wasm.write_byte(&body, 0x0B) // end

	// step_instruction steps every 0xE0..0xE6 cleanly
	rs := wasm.reader_init(body[1:])
	n_ops := 0
	for {
		op, serr := wasm.step_instruction(&rs)
		testing.expect_value(t, serr, wasm.Error.None)
		n_ops += 1
		if op == 0x0B { break }
	}
	testing.expect_value(t, rs.pos, len(body) - 1)
	testing.expect_value(t, n_ops, 8) // 7 stack-switching ops + end

	// Scan refs
	refs: wasm.Expr_Refs
	defer wasm.expr_refs_destroy(&refs)
	testing.expect_value(t, wasm.scan_code_body(body[:], &refs), wasm.Error.None)
	testing.expect(t, slice_contains_u32(refs.type_refs[:], 1), "cont.new/bind type 1")
	testing.expect(t, slice_contains_u32(refs.type_refs[:], 2), "cont.bind/resume/switch type 2")
	testing.expect(t, slice_contains_u32(refs.tags[:], 1), "suspend/handler tag 1")
	testing.expect(t, slice_contains_u32(refs.tags[:], 2), "handler switch tag 2")
	testing.expect(t, slice_contains_u32(refs.tags[:], 3), "resume_throw/switch tag 3")

	// Remap type_map and tag_map
	type_map := []u32{10, 11, 12}
	tag_map := []u32{20, 21, 22, 23}
	remap := wasm.Index_Remap{type_map = type_map, tag_map = tag_map}
	rw, rwerr := wasm.rewrite_code_body(body[:], &remap)
	testing.expect_value(t, rwerr, wasm.Error.None)
	defer delete(rw)

	refs2: wasm.Expr_Refs
	defer wasm.expr_refs_destroy(&refs2)
	testing.expect_value(t, wasm.scan_code_body(rw, &refs2), wasm.Error.None)
	testing.expect(t, slice_contains_u32(refs2.type_refs[:], 11), "remapped type 1 -> 11")
	testing.expect(t, slice_contains_u32(refs2.type_refs[:], 12), "remapped type 2 -> 12")
	testing.expect(t, slice_contains_u32(refs2.tags[:], 21), "remapped tag 1 -> 21")
	testing.expect(t, slice_contains_u32(refs2.tags[:], 22), "remapped tag 2 -> 22")
	testing.expect(t, slice_contains_u32(refs2.tags[:], 23), "remapped tag 3 -> 23")

	// Invalid resume handler kind (0x02) must fail closed
	bad_resume := []u8{0xE3, 0x00, 0x01, 0x02, 0x00, 0x0B}
	rb1 := wasm.reader_init(bad_resume)
	_, e1 := wasm.step_instruction(&rb1)
	testing.expect_value(t, e1, wasm.Error.Unsupported_Opcode)
	rb2 := wasm.reader_init(bad_resume)
	testing.expect_value(t, wasm.walk_expr(&rb2), wasm.Error.Unsupported_Opcode)
}
