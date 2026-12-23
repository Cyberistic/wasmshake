package wasmshake_tests

import "core:bytes"
import "core:testing"
import wasm "../src/wasm"

// Helper: build a minimal valid Wasm module from raw type encodings, optional func imports,
// defined function (type_idx, body) pairs, optional name section entries, optional custom
// sections, and optional data segment.
@(private="file")
BH_Func_Spec :: struct {
	type_idx: u32,
	body:     []u8,
}

@(private="file")
BH_Name_Entry :: struct {
	func_idx: u32,
	name:     string,
}

@(private="file")
BH_Custom_Spec :: struct {
	name:        string,
	payload:     []u8,
	before_code: bool,
}

@(private="file")
build_bh_module :: proc(
	types: [][]u8,
	imp_funcs: [][2]string, // [module, field], all typed as type 0 unless imp_types set
	imp_types: []u32,
	funcs: []BH_Func_Spec,
	names: []BH_Name_Entry = nil,
	customs: []BH_Custom_Spec = nil,
	add_tag_type0: bool = false,
	add_mem_and_data: bool = false,
	allocator := context.allocator,
) -> []u8 {
	context.allocator = allocator
	out := make([dynamic]u8, 0, 256)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})

	sec := make([dynamic]u8)
	defer delete(sec)

	// 1. Type
	if len(types) > 0 {
		clear(&sec)
		wasm.write_uleb32(&sec, u32(len(types)))
		for t in types { wasm.write_bytes(&sec, t) }
		wasm.write_section(&out, wasm.SECTION_TYPE, sec[:])
	}

	// 2. Import
	if len(imp_funcs) > 0 {
		clear(&sec)
		wasm.write_uleb32(&sec, u32(len(imp_funcs)))
		for imp, idx in imp_funcs {
			wasm.write_name(&sec, imp[0])
			wasm.write_name(&sec, imp[1])
			wasm.write_byte(&sec, 0x00) // Func
			ti := imp_types[idx] if idx < len(imp_types) else u32(0)
			wasm.write_uleb32(&sec, ti)
		}
		wasm.write_section(&out, wasm.SECTION_IMPORT, sec[:])
	}

	// 3. Function
	if len(funcs) > 0 {
		clear(&sec)
		wasm.write_uleb32(&sec, u32(len(funcs)))
		for f in funcs { wasm.write_uleb32(&sec, f.type_idx) }
		wasm.write_section(&out, wasm.SECTION_FUNCTION, sec[:])
	}

	// 5. Memory
	if add_mem_and_data {
		clear(&sec)
		wasm.write_uleb32(&sec, 1)
		wasm.write_byte(&sec, 0x00)
		wasm.write_uleb32(&sec, 1)
		wasm.write_section(&out, wasm.SECTION_MEMORY, sec[:])
	}

	// 13. Tag
	if add_tag_type0 {
		clear(&sec)
		wasm.write_uleb32(&sec, 1)
		wasm.write_byte(&sec, 0x00)
		wasm.write_uleb32(&sec, 0)
		wasm.write_section(&out, wasm.SECTION_TAG, sec[:])
	}

	// 7. Export all defined functions as f0, f1, ...
	if len(funcs) > 0 {
		clear(&sec)
		wasm.write_uleb32(&sec, u32(len(funcs)))
		for _, di in funcs {
			buf := [8]u8{'f', u8('0' + (di % 10)), 0, 0, 0, 0, 0, 0}
			wasm.write_name(&sec, string(buf[:2]))
			wasm.write_byte(&sec, 0x00)
			wasm.write_uleb32(&sec, u32(len(imp_funcs) + di))
		}
		wasm.write_section(&out, wasm.SECTION_EXPORT, sec[:])
	}

	// 12. DataCount
	if add_mem_and_data {
		clear(&sec)
		wasm.write_uleb32(&sec, 1)
		wasm.write_section(&out, wasm.SECTION_DATA_COUNT, sec[:])
	}

	// Custom sections placed before Code
	for c in customs {
		if !c.before_code { continue }
		clear(&sec)
		wasm.write_name(&sec, c.name)
		wasm.write_bytes(&sec, c.payload)
		wasm.write_section(&out, wasm.SECTION_CUSTOM, sec[:])
	}

	// 10. Code
	if len(funcs) > 0 {
		clear(&sec)
		wasm.write_uleb32(&sec, u32(len(funcs)))
		for f in funcs {
			wasm.write_uleb32(&sec, u32(len(f.body)))
			wasm.write_bytes(&sec, f.body)
		}
		wasm.write_section(&out, wasm.SECTION_CODE, sec[:])
	}

	// 11. Data
	if add_mem_and_data {
		clear(&sec)
		wasm.write_uleb32(&sec, 1)
		wasm.write_uleb32(&sec, 0) // active mem 0
		wasm.write_bytes(&sec, []u8{0x41, 0x00, 0x0B})
		wasm.write_uleb32(&sec, 4)
		wasm.write_bytes(&sec, []u8{'t', 'e', 's', 't'})
		wasm.write_section(&out, wasm.SECTION_DATA, sec[:])
	}

	// Custom sections placed after Code
	for c in customs {
		if c.before_code { continue }
		clear(&sec)
		wasm.write_name(&sec, c.name)
		wasm.write_bytes(&sec, c.payload)
		wasm.write_section(&out, wasm.SECTION_CUSTOM, sec[:])
	}

	// Optional "name" custom section
	if len(names) > 0 {
		sub := make([dynamic]u8)
		defer delete(sub)
		wasm.write_uleb32(&sub, u32(len(names)))
		for ne in names {
			wasm.write_uleb32(&sub, ne.func_idx)
			wasm.write_name(&sub, ne.name)
		}
		clear(&sec)
		wasm.write_name(&sec, "name")
		wasm.write_byte(&sec, 1) // Function names subsection
		wasm.write_uleb32(&sec, u32(len(sub)))
		wasm.write_bytes(&sec, sub[:])
		wasm.write_section(&out, wasm.SECTION_CUSTOM, sec[:])
	}

	return out[:]
}

@(test)
test_branch_pred_loop_backedge_and_exit :: proc(t: ^testing.T) {
	// Function (param i32) -> (result i32) with 1 local i32 (3-byte locals header: 0x01 0x01 0x7F):
	//   block
	//     loop
	//       local.get 0
	//       i32.eqz
	//       br_if 1        ;; loop exit -> unlikely (~0.20)
	//       local.get 0
	//       i32.const 1
	//       i32.sub
	//       local.tee 0
	//       br_if 0        ;; loop back-edge -> likely (~0.88)
	//     end
	//   end
	//   local.get 0
	//   end
	body := []u8{
		0x01, 0x01, 0x7F,       // 1 local i32 (expr_off = 3)
		0x02, 0x40,             // block
		0x03, 0x40,             // loop
		0x20, 0x00,             // local.get 0
		0x45,                   // i32.eqz
		0x0D, 0x01,             // br_if 1 (inst_off = 7, func_off = 10)
		0x20, 0x00,             // local.get 0
		0x41, 0x01,             // i32.const 1
		0x6B,                   // i32.sub
		0x22, 0x00,             // local.tee 0
		0x0D, 0x00,             // br_if 0 (inst_off = 16, func_off = 19)
		0x0B,                   // end loop
		0x0B,                   // end block
		0x20, 0x00,             // local.get 0
		0x0B,                   // end func
	}
	types := [][]u8{[]u8{0x60, 1, 0x7F, 1, 0x7F}}
	funcs := []BH_Func_Spec{{type_idx = 0, body = body}}

	raw := build_bh_module(types, nil, nil, funcs)
	defer delete(raw)

	m, err := wasm.parse_module(raw)
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	preds, perr := wasm.predict_module_branches(&m)
	testing.expect_value(t, perr, wasm.Error.None)
	defer delete(preds)

	testing.expect_value(t, len(preds), 2)
	// 1st branch: loop exit
	testing.expect_value(t, preds[0].kind, wasm.Branch_Site_Kind.Br_If)
	testing.expect_value(t, preds[0].inst_off, 7)
	testing.expect_value(t, preds[0].func_off, 10)
	testing.expect_value(t, body[preds[0].func_off], u8(0x0D))
	testing.expect(t, preds[0].taken_p <= 0.25, "loop exit should be predicted unlikely (~0.20)")
	testing.expect(t, preds[0].confidence >= 0.75, "loop exit should have high confidence")

	// 2nd branch: loop back-edge
	testing.expect_value(t, preds[1].kind, wasm.Branch_Site_Kind.Br_If)
	testing.expect_value(t, preds[1].inst_off, 16)
	testing.expect_value(t, preds[1].func_off, 19)
	testing.expect_value(t, body[preds[1].func_off], u8(0x0D))
	testing.expect(t, preds[1].taken_p >= 0.85, "loop back-edge should be predicted likely (~0.88)")
	testing.expect(t, preds[1].confidence >= 0.80, "loop back-edge should have high confidence")
}

@(test)
test_branch_pred_panic_guards_and_confidence_gating :: proc(t: ^testing.T) {
	// Types:
	//   t0: () -> ()
	//   t1: (i32) -> (i32)
	// Import:
	//   f0: env.abort_panic (t0)
	// Defined:
	//   f1 (def 0, t0): named "my_bounds_check_fail" -> unreachable
	//   f2 (def 1, t1):
	//     1. if -> unreachable else i32.const 1 end        (unlikely <= 0.05, conf >= 0.90)
	//     2. if -> call f0 (abort_panic) end               (unlikely <= 0.05, conf >= 0.90)
	//     3. if -> i32.const 7 else call f1 end            (mirror: likely >= 0.95, conf >= 0.90)
	//     4. if -> throw 0 end                             (unlikely <= 0.05, conf >= 0.90)
	//     5. if -> throw_ref end                           (unlikely <= 0.05, conf >= 0.90)
	//     6. if -> i32.const 10 else i32.const 20 end      (neutral: taken_p == 0.5, conf == 0.0)
	f1_body := []u8{0x00, 0x00, 0x0B}
	f2_body := []u8{
		0x00, // 0 locals
		// 1. unreachable in then
		0x20, 0x00,
		0x04, 0x7F, 0x00, 0x05, 0x41, 0x01, 0x0B, 0x1A,
		// 2. call import f0 (env.abort_panic) in then
		0x20, 0x00,
		0x04, 0x40, 0x10, 0x00, 0x0B,
		// 3. mirror: else arm calls f1 ("my_bounds_check_fail")
		0x20, 0x00,
		0x04, 0x40, 0x01, 0x01, 0x05, 0x10, 0x01, 0x0B,
		// 4. throw 0 in then
		0x20, 0x00,
		0x04, 0x40, 0x08, 0x00, 0x0B,
		// 5. throw_ref in then
		0x20, 0x00,
		0x04, 0x40, 0x0A, 0x0B,
		// 6. neutral 50/50 if/else (no heuristic fires)
		0x20, 0x00,
		0x04, 0x7F, 0x41, 0x0A, 0x05, 0x41, 0x14, 0x0B,
		0x0B,
	}

	types := [][]u8{
		[]u8{0x60, 0, 0},
		[]u8{0x60, 1, 0x7F, 1, 0x7F},
	}
	imps := [][2]string{{"env", "abort_panic"}}
	imp_types := []u32{0}
	funcs := []BH_Func_Spec{
		{type_idx = 0, body = f1_body},
		{type_idx = 1, body = f2_body},
	}
	names := []BH_Name_Entry{
		{func_idx = 1, name = "my_bounds_check_fail"},
	}

	raw := build_bh_module(types, imps, imp_types, funcs, names, nil, true, false)
	defer delete(raw)

	m, err := wasm.parse_module(raw)
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	preds, perr := wasm.predict_module_branches(&m)
	testing.expect_value(t, perr, wasm.Error.None)
	defer delete(preds)

	testing.expect_value(t, len(preds), 6)

	// 1. unreachable in then
	testing.expect(t, preds[0].taken_p <= 0.10, "unreachable then-arm must be unlikely")
	testing.expect(t, preds[0].confidence >= 0.90, "unreachable guard must have confidence >= 0.90")
	testing.expect(t, preds[0].cold_arm_start >= 0 && preds[0].cold_arm_end > preds[0].cold_arm_start, "cold arm span set")

	// 2. panic import call in then
	testing.expect(t, preds[1].taken_p <= 0.10, "panic import call must be unlikely")
	testing.expect(t, preds[1].confidence >= 0.90, "panic import call must have confidence >= 0.90")

	// 3. mirror: panic named callee in else
	testing.expect(t, preds[2].taken_p >= 0.90, "mirror else panic must be likely")
	testing.expect(t, preds[2].confidence >= 0.90, "mirror else panic must have confidence >= 0.90")
	testing.expect(t, preds[2].cold_arm_start >= 0 && preds[2].cold_arm_end > preds[2].cold_arm_start, "else cold arm span set")

	// 4. throw in then
	testing.expect(t, preds[3].taken_p <= 0.10, "throw in then must be unlikely")
	testing.expect(t, preds[3].confidence >= 0.90, "throw guard must have confidence >= 0.90")

	// 5. throw_ref in then
	testing.expect(t, preds[4].taken_p <= 0.10, "throw_ref in then must be unlikely")
	testing.expect(t, preds[4].confidence >= 0.90, "throw_ref guard must have confidence >= 0.90")

	// 6. neutral 50/50 branch
	testing.expect_value(t, preds[5].taken_p, f32(0.5))
	testing.expect_value(t, preds[5].confidence, f32(0.0))
	testing.expect_value(t, preds[5].cold_arm_start, -1)

	// Jacobsen-Rotenberg-Smith confidence gating keeps ONLY the 5 high-confidence cold arms!
	gated := wasm.filter_high_confidence_cold_sites(preds, 0.85)
	defer delete(gated)
	testing.expect_value(t, len(gated), 5)
}

@(test)
test_branch_pred_null_error_and_disagreement :: proc(t: ^testing.T) {
	// 1. Direct Wu-Larus combiner checks: agreement vs disagreement vs empty.
	p_empty, c_empty := wasm.combine_branch_heuristics(nil)
	testing.expect_value(t, p_empty, f32(0.5))
	testing.expect_value(t, c_empty, f32(0.0))

	p_agree, c_agree := wasm.combine_branch_heuristics([]wasm.Branch_Vote{
		{taken_p = 0.15, weight = 0.72},
		{taken_p = 0.28, weight = 0.55},
	})
	testing.expect(t, p_agree < 0.15, "agreeing unlikely votes should strengthen unlikeliness")
	testing.expect(t, c_agree >= 0.72, "agreeing votes should keep high confidence")

	p_disagree, c_disagree := wasm.combine_branch_heuristics([]wasm.Branch_Vote{
		{taken_p = 0.95, weight = 0.94},
		{taken_p = 0.12, weight = 0.74},
	})
	testing.expect(t, p_disagree > 0.12 && p_disagree < 0.95, "disagreeing votes pull probability toward middle")
	testing.expect(t, c_disagree < 0.30, "disagreeing heuristics must substantially lower confidence")

	// 2. End-to-end Wasm function testing:
	//    - i32.eqz null-check early-return guard -> unlikely
	//    - ref.is_null null-check early-return guard -> unlikely
	//    - i32.const 0; i32.lt_s error-code early-return guard -> unlikely
	//    - i32.const -1; i32.eq error-code early-return guard -> unlikely
	//    - Conflicting branch: loop-exit br_if 1 immediately followed by unreachable!
	f_guards := []u8{
		0x00, // 0 locals
		// Null/zero check: if (x == 0) return -1; <substantial continuation>
		0x20, 0x00, 0x45,                   // local.get 0; i32.eqz
		0x04, 0x40, 0x41, 0x7F, 0x0F, 0x0B, // if; i32.const -1; return; end
		// ref.is_null check: if (ref == null) return -1; <substantial continuation>
		0xD0, 0x70, 0xD1,                   // ref.null funcref; ref.is_null
		0x04, 0x40, 0x41, 0x7F, 0x0F, 0x0B, // if; i32.const -1; return; end
		// Error-code check: if (x < 0) return -2; <substantial continuation>
		0x20, 0x00, 0x41, 0x00, 0x48,       // local.get 0; i32.const 0; i32.lt_s
		0x04, 0x40, 0x41, 0x7E, 0x0F, 0x0B, // if; i32.const -2; return; end
		// Error-code check: if (x == -1) return -3; <substantial continuation>
		0x20, 0x00, 0x41, 0x7F, 0x46,       // local.get 0; i32.const -1; i32.eq
		0x04, 0x40, 0x41, 0x7D, 0x0F, 0x0B, // if; i32.const -3; return; end
		// Substantial continuation (>= 12 bytes)
		0x20, 0x00, 0x41, 0x01, 0x6A, 0x41, 0x02, 0x6A, 0x41, 0x03, 0x6A,
		0x0B,
	}

	// Conflicting branch: loop-exit (votes unlikely 0.20) whose fallthrough traps (votes likely 0.95).
	f_conflict := []u8{
		0x00, // 0 locals
		0x02, 0x40,       // block
		0x03, 0x40,       // loop
		0x20, 0x00,       // local.get 0
		0x0D, 0x01,       // br_if 1 (loop exit vs fallthrough unreachable!)
		0x00,             // unreachable
		0x0B,             // end loop
		0x0B,             // end block
		0x41, 0x00,       // i32.const 0
		0x0B,
	}

	types := [][]u8{[]u8{0x60, 1, 0x7F, 1, 0x7F}}
	funcs := []BH_Func_Spec{
		{type_idx = 0, body = f_guards},
		{type_idx = 0, body = f_conflict},
	}

	raw := build_bh_module(types, nil, nil, funcs)
	defer delete(raw)

	m, err := wasm.parse_module(raw)
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	preds, perr := wasm.predict_module_branches(&m)
	testing.expect_value(t, perr, wasm.Error.None)
	defer delete(preds)

	testing.expect_value(t, len(preds), 5)
	// i32.eqz null check
	testing.expect(t, preds[0].taken_p <= 0.20, "i32.eqz bailout guard should be unlikely")
	testing.expect(t, preds[0].confidence >= 0.70, "i32.eqz guard should have solid confidence")
	// ref.is_null null check
	testing.expect(t, preds[1].taken_p <= 0.20, "ref.is_null bailout guard should be unlikely")
	testing.expect(t, preds[1].confidence >= 0.70, "ref.is_null guard should have solid confidence")
	// i32.lt_s 0 error-code check
	testing.expect(t, preds[2].taken_p <= 0.20, "i32.lt_s 0 error check should be unlikely")
	testing.expect(t, preds[2].confidence >= 0.70, "i32.lt_s 0 guard should have solid confidence")
	// i32.const -1; i32.eq error-code check
	testing.expect(t, preds[3].taken_p <= 0.20, "i32.eq -1 error check should be unlikely")
	testing.expect(t, preds[3].confidence >= 0.70, "i32.eq -1 guard should have solid confidence")
	// Disagreement branch: confidence strictly lower than unambiguous loop exit (0.80) or trap (0.92)!
	testing.expect(t, preds[4].confidence < 0.25, "heuristic disagreement must lower confidence sharply")
}

@(test)
test_predictions_from_block_trace_pgo :: proc(t: ^testing.T) {
	// Build a function with 3 if/else branches, each arm >= 8 bytes so find_block_sites
	// tracks all 6 arms (min_func=16, min_arm=8).
	//   Branch 0: then=HOT,  else=COLD -> Likely   (taken_p >= 0.95, conf >= 0.95)
	//   Branch 1: then=COLD, else=HOT  -> Unlikely (taken_p <= 0.05, conf >= 0.95)
	//   Branch 2: then=HOT,  else=HOT  -> skipped  (both hot -> no skewed hint)
	body := make([dynamic]u8)
	defer delete(body)
	wasm.write_byte(&body, 0x00) // 0 locals

	emit_arm := proc(b: ^[dynamic]u8, val: i32) {
		// 10 bytes: nop x 7, i32.const val, drop
		for _ in 0 ..< 7 { wasm.write_byte(b, 0x01) }
		wasm.write_byte(b, 0x41); wasm.write_sleb32(b, val)
		wasm.write_byte(b, 0x1A)
	}

	for br in 0 ..< 3 {
		wasm.write_byte(&body, 0x20); wasm.write_uleb32(&body, 0) // local.get 0
		wasm.write_byte(&body, 0x04); wasm.write_byte(&body, 0x40) // if
		emit_arm(&body, i32(br * 2 + 1))
		wasm.write_byte(&body, 0x05) // else
		emit_arm(&body, i32(br * 2 + 2))
		wasm.write_byte(&body, 0x0B) // end
	}
	wasm.write_byte(&body, 0x20); wasm.write_uleb32(&body, 0)
	wasm.write_byte(&body, 0x0B) // end func

	types := [][]u8{[]u8{0x60, 1, 0x7F, 1, 0x7F}}
	funcs := []BH_Func_Spec{{type_idx = 0, body = body[:]}}
	raw := build_bh_module(types, nil, nil, funcs)
	defer delete(raw)

	m, err := wasm.parse_module(raw)
	testing.expect_value(t, err, wasm.Error.None)
	defer wasm.module_destroy(&m)

	// Discover exact site count via find_block_sites so hot_blocks aligns 100%.
	expr_off, eerr := wasm.skip_locals(m.codes[0])
	testing.expect_value(t, eerr, wasm.Error.None)
	sites, serr := wasm.find_block_sites(m.codes[0][expr_off:], 8)
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(sites)

	hot_blocks := make([]bool, len(sites))
	defer delete(hot_blocks)
	// Map each site by arm_start: mark branch 0 (then=T, else=F), branch 1 (then=F, else=T), branch 2 (T, T).
	// Note: find_block_sites also emits post-end continuation sites if >= 8 bytes; mark those hot too.
	// Inspect the 3 `if` arm starts:
	if_count := 0
	r := wasm.reader_init(m.codes[0][expr_off:])
	then_starts: [3]int
	else_starts: [3]int
	for wasm.reader_remaining(&r) > 0 {
		op, _ := wasm.step_instruction(&r)
		if op == 0x04 && if_count < 3 {
			then_starts[if_count] = r.pos
		} else if op == 0x05 && if_count < 3 {
			else_starts[if_count] = r.pos
			if_count += 1
		}
	}
	for s, idx in sites {
		if s.arm_start == then_starts[0] { hot_blocks[idx] = true }
		else if s.arm_start == else_starts[0] { hot_blocks[idx] = false }
		else if s.arm_start == then_starts[1] { hot_blocks[idx] = false }
		else if s.arm_start == else_starts[1] { hot_blocks[idx] = true }
		else { hot_blocks[idx] = true }
	}

	pgo_preds, perr := wasm.predictions_from_block_trace(&m, hot_blocks, 16, 8)
	testing.expect_value(t, perr, wasm.Error.None)
	defer delete(pgo_preds)

	testing.expect_value(t, len(pgo_preds), 2)
	// Branch 0: hot then, cold else -> Likely
	testing.expect(t, pgo_preds[0].taken_p >= 0.95, "hot then + cold else must be Likely")
	testing.expect(t, pgo_preds[0].confidence >= 0.95, "PGO prediction must be high confidence")
	testing.expect_value(t, pgo_preds[0].cold_arm_start, else_starts[0])
	// Branch 1: cold then, hot else -> Unlikely
	testing.expect(t, pgo_preds[1].taken_p <= 0.05, "cold then + hot else must be Unlikely")
	testing.expect(t, pgo_preds[1].confidence >= 0.95, "PGO prediction must be high confidence")
	testing.expect_value(t, pgo_preds[1].cold_arm_start, then_starts[1])

	// Attach PGO hints and verify round-trip decode.
	hinted, aerr := wasm.attach_branch_hints_to_module(raw, pgo_preds, 0.75)
	testing.expect_value(t, aerr, wasm.Error.None)
	defer delete(hinted)

	mh, merr := wasm.parse_module(hinted)
	testing.expect_value(t, merr, wasm.Error.None)
	defer wasm.module_destroy(&mh)

	entries, found, rerr := wasm.read_branch_hints(&mh)
	testing.expect_value(t, rerr, wasm.Error.None)
	testing.expect(t, found, "branch_hint section must be present")
	defer wasm.destroy_branch_hints(entries)

	testing.expect_value(t, len(entries), 1)
	testing.expect_value(t, entries[0].func_idx, u32(0))
	testing.expect_value(t, len(entries[0].items), 2)
	testing.expect_value(t, entries[0].items[0].hint, wasm.Branch_Hint_Value.Likely)
	testing.expect_value(t, entries[0].items[1].hint, wasm.Branch_Hint_Value.Unlikely)
}

@(test)
test_branch_hint_roundtrip_placement_and_verify_shake :: proc(t: ^testing.T) {
	// Module with 1 imported func (f0), 2 defined funcs (f1, f2), locals, memory + DataCount + Data,
	// AND a stale branch_hint section placed AFTER Code that must be stripped and replaced before Code!
	f1_body := []u8{
		0x01, 0x01, 0x7F, // 1 local i32 (expr_off = 3)
		// Panic guard: unlikely (func_off = 5)
		0x20, 0x00, 0x04, 0x40, 0x00, 0x0B,
		// Neutral 50/50 branch: must be skipped by attach_branch_hints_to_module!
		0x20, 0x00, 0x04, 0x7F, 0x41, 0x01, 0x05, 0x41, 0x02, 0x0B,
		0x0B,
	}
	f2_body := []u8{
		0x00, // 0 locals (expr_off = 1)
		0x02, 0x40,       // block
		0x03, 0x40,       // loop
		0x20, 0x00,
		0x0D, 0x01,       // loop exit -> unlikely (func_off = 7)
		0x20, 0x00,
		0x41, 0x01, 0x6B,
		0x22, 0x00,
		0x0D, 0x00,       // loop back-edge -> likely (func_off = 16)
		0x0B, 0x0B,
		0x20, 0x00,
		0x0B,
	}

	types := [][]u8{
		[]u8{0x60, 0, 0},
		[]u8{0x60, 1, 0x7F, 1, 0x7F},
	}
	imps := [][2]string{{"env", "imp0"}}
	imp_types := []u32{0}
	funcs := []BH_Func_Spec{
		{type_idx = 1, body = f1_body},
		{type_idx = 1, body = f2_body},
	}
	stale_customs := []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{0x00}, before_code = false},
		{name = "other.custom", payload = []u8{0xDE, 0xAD}, before_code = false},
	}

	orig_bytes := build_bh_module(types, imps, imp_types, funcs, nil, stale_customs, false, true)
	defer delete(orig_bytes)

	m_orig, err1 := wasm.parse_module(orig_bytes)
	testing.expect_value(t, err1, wasm.Error.None)
	defer wasm.module_destroy(&m_orig)

	preds, perr := wasm.predict_module_branches(&m_orig)
	testing.expect_value(t, perr, wasm.Error.None)
	defer delete(preds)
	testing.expect_value(t, len(preds), 4) // 2 in f1 (1 panic + 1 neutral) + 2 in f2 (exit + back-edge)

	hinted_bytes, aerr := wasm.attach_branch_hints_to_module(orig_bytes, preds, 0.75)
	testing.expect_value(t, aerr, wasm.Error.None)
	defer delete(hinted_bytes)

	m_hinted, err2 := wasm.parse_module(hinted_bytes)
	testing.expect_value(t, err2, wasm.Error.None)
	defer wasm.module_destroy(&m_hinted)

	// Verify exact section order: metadata.code.branch_hint MUST appear strictly before SECTION_CODE,
	// and only ONE branch_hint section exists (stale one stripped), while other.custom is preserved.
	bh_count := 0
	other_count := 0
	bh_pos := -1
	code_pos := -1
	for st, idx in m_hinted.section_stats {
		if st.id == wasm.SECTION_CUSTOM && st.name == wasm.BRANCH_HINT_SECTION_NAME {
			bh_count += 1
			bh_pos = idx
		}
		if st.id == wasm.SECTION_CUSTOM && st.name == "other.custom" {
			other_count += 1
		}
		if st.id == wasm.SECTION_CODE {
			code_pos = idx
		}
	}
	testing.expect_value(t, bh_count, 1)
	testing.expect_value(t, other_count, 1)
	testing.expect(t, bh_pos >= 0 && code_pos >= 0 && bh_pos < code_pos, "branch_hint must appear strictly before Code section")

	// Round-trip read & validate hints.
	entries, found, rerr := wasm.read_branch_hints(&m_hinted)
	testing.expect_value(t, rerr, wasm.Error.None)
	testing.expect(t, found, "branch hints must be found")
	defer wasm.destroy_branch_hints(entries)

	testing.expect_value(t, len(entries), 2)
	// f1 (func_idx 1, def 0): 1 hint (neutral branch skipped!)
	testing.expect_value(t, entries[0].func_idx, u32(1))
	testing.expect_value(t, len(entries[0].items), 1)
	testing.expect_value(t, entries[0].items[0].off, u32(5))
	testing.expect_value(t, entries[0].items[0].hint, wasm.Branch_Hint_Value.Unlikely)
	testing.expect_value(t, f1_body[entries[0].items[0].off], u8(0x04))

	// f2 (func_idx 2, def 1): 2 hints (exit unlikely, back-edge likely)
	testing.expect_value(t, entries[1].func_idx, u32(2))
	testing.expect_value(t, len(entries[1].items), 2)
	testing.expect_value(t, entries[1].items[0].off, u32(7))
	testing.expect_value(t, entries[1].items[0].hint, wasm.Branch_Hint_Value.Unlikely)
	testing.expect_value(t, entries[1].items[1].off, u32(16))
	testing.expect_value(t, entries[1].items[1].hint, wasm.Branch_Hint_Value.Likely)

	// Re-encode payload and verify byte-for-byte determinism.
	reencoded := wasm.encode_branch_hint_payload(entries)
	defer delete(reencoded)
	for c in m_hinted.customs {
		if c.name == wasm.BRANCH_HINT_SECTION_NAME {
			testing.expect(t, bytes.equal(c.payload, reencoded), "re-encoded branch_hint payload must match byte-for-byte")
		}
	}

	// Zero semantic change: verify_shake(orig, hinted) MUST PASS!
	_, reason := wasm.verify_shake(&m_orig, &m_hinted)
	defer delete(reason)
	testing.expect_value(t, reason, "")
}

@(test)
test_branch_hint_strict_validation_rejections :: proc(t: ^testing.T) {
	// Body with:
	//   0x00           (0 locals)
	//   0x41 0x04      (i32.const 4 -> NOTE byte at offset 2 is 0x04, an immediate, NOT an `if`!)
	//   0x04 0x40      (if at offset 3)
	//   0x01           (nop at offset 5)
	//   0x0B           (end at offset 6)
	//   0x20 0x00      (local.get 0 at offset 7)
	//   0x04 0x40      (if at offset 9)
	//   0x01           (nop at offset 11)
	//   0x0B           (end at offset 12)
	//   0x0B           (end func at offset 13)
	body := []u8{0x00, 0x41, 0x04, 0x04, 0x40, 0x01, 0x0B, 0x20, 0x00, 0x04, 0x40, 0x01, 0x0B, 0x0B}
	types := [][]u8{[]u8{0x60, 1, 0x7F, 0}}
	imps := [][2]string{{"env", "imp0"}}
	imp_types := []u32{0}
	funcs := []BH_Func_Spec{
		{type_idx = 0, body = body}, // func_idx 1
		{type_idx = 0, body = body}, // func_idx 2
	}

	check_reject :: proc(
		t: ^testing.T,
		types: [][]u8,
		imps: [][2]string,
		imp_types: []u32,
		funcs: []BH_Func_Spec,
		customs: []BH_Custom_Spec,
		expected_err: wasm.Error,
	) {
		raw := build_bh_module(types, imps, imp_types, funcs, nil, customs)
		defer delete(raw)
		m, perr := wasm.parse_module(raw)
		testing.expect_value(t, perr, wasm.Error.None)
		defer wasm.module_destroy(&m)
		entries, _, rerr := wasm.read_branch_hints(&m)
		defer wasm.destroy_branch_hints(entries)
		testing.expect_value(t, rerr, expected_err)
	}

	// 1. Valid baseline (func_idx=1, offs=3,9)
	{
		valid_payload := []u8{1, 1, 2, 3, 1, 0, 9, 1, 1}
		raw := build_bh_module(types, imps, imp_types, funcs, nil, []BH_Custom_Spec{
			{name = wasm.BRANCH_HINT_SECTION_NAME, payload = valid_payload, before_code = true},
		})
		defer delete(raw)
		m, perr := wasm.parse_module(raw)
		testing.expect_value(t, perr, wasm.Error.None)
		defer wasm.module_destroy(&m)
		entries, found, rerr := wasm.read_branch_hints(&m)
		defer wasm.destroy_branch_hints(entries)
		testing.expect_value(t, rerr, wasm.Error.None)
		testing.expect(t, found, "valid baseline must parse")
		testing.expect_value(t, len(entries), 1)
		testing.expect_value(t, len(entries[0].items), 2)
	}

	// 2. Placed AFTER Code section -> Invalid_Section_Order
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{1, 1, 1, 3, 1, 1}, before_code = false},
	}, .Invalid_Section_Order)

	// 3. Duplicate branch_hint sections -> Duplicate_Section
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{0}, before_code = true},
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{0}, before_code = true},
	}, .Duplicate_Section)

	// 4. Non-monotonic funcidx (2 then 1) -> Verify_Failed
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{2, 2, 1, 3, 1, 1, 1, 1, 3, 1, 1}, before_code = true},
	}, .Verify_Failed)

	// 5. Duplicate funcidx (1 then 1) -> Verify_Failed
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{2, 1, 1, 3, 1, 1, 1, 1, 9, 1, 1}, before_code = true},
	}, .Verify_Failed)

	// 6. funcidx targeting an import (0 < n_func_imports=1) -> Verify_Failed
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{1, 0, 1, 3, 1, 1}, before_code = true},
	}, .Verify_Failed)

	// 7. funcidx out of range (3 >= total_func_count=3) -> Verify_Failed
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{1, 3, 1, 3, 1, 1}, before_code = true},
	}, .Verify_Failed)

	// 8. Non-monotonic off (9 then 3) -> Verify_Failed
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{1, 1, 2, 9, 1, 1, 3, 1, 0}, before_code = true},
	}, .Verify_Failed)

	// 9. Duplicate off (3 then 3) -> Verify_Failed
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{1, 1, 2, 3, 1, 1, 3, 1, 0}, before_code = true},
	}, .Verify_Failed)

	// 10. Invalid size != 1 (size = 2) -> Verify_Failed
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{1, 1, 1, 3, 2, 1}, before_code = true},
	}, .Verify_Failed)

	// 11. Invalid hint byte (0x02) -> Verify_Failed
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{1, 1, 1, 3, 1, 2}, before_code = true},
	}, .Verify_Failed)

	// 12. Offset pointing inside `i32.const 4` immediate byte (value 0x04 at off=2, NOT an `if` instruction!) -> Verify_Failed
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{1, 1, 1, 2, 1, 1}, before_code = true},
	}, .Verify_Failed)

	// 13. Offset pointing to `nop` (off=5) -> Verify_Failed
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{1, 1, 1, 5, 1, 1}, before_code = true},
	}, .Verify_Failed)

	// 14. Trailing garbage bytes -> Section_Size_Mismatch
	check_reject(t, types, imps, imp_types, funcs, []BH_Custom_Spec{
		{name = wasm.BRANCH_HINT_SECTION_NAME, payload = []u8{1, 1, 1, 3, 1, 1, 0xFF}, before_code = true},
	}, .Section_Size_Mismatch)
}
