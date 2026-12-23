package wasmshake_tests

import "core:encoding/endian"
import "core:hash"
import "core:testing"
import wasm "../src/wasm"

@(private="file")
ol_append_section :: proc(out: ^[dynamic]u8, id: u8, payload: []u8) {
	wasm.write_byte(out, id)
	wasm.write_uleb32(out, u32(len(payload)))
	wasm.write_bytes(out, payload)
}

@(private="file")
ol_append_body :: proc(code_sec: ^[dynamic]u8, body: []u8) {
	wasm.write_uleb32(code_sec, u32(len(body)))
	wasm.write_bytes(code_sec, body)
}

@(private="file")
ol_build_icf_locals_module :: proc(allocator := context.allocator) -> []u8 {
	context.allocator = allocator
	out := make([dynamic]u8)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
	sec := make([dynamic]u8)
	defer delete(sec)

	// Type 0: (i32, i32) -> (i32)
	wasm.write_uleb32(&sec, 1)
	wasm.write_bytes(&sec, []u8{0x60, 2, 0x7F, 0x7F, 1, 0x7F})
	ol_append_section(&out, wasm.SECTION_TYPE, sec[:])

	// 6 defined functions, all type 0:
	//   f0: (local i32 i64) -> uses local 2 (i32) then local 3 (i64)
	//   f1: (local i64 i32) -> uses local 3 (i32) then local 2 (i64) [SAME as f0 after canon!]
	//   f2: (local f64 i32 i64) -> unused f64 local 2; uses local 3 (i32) then local 4 (i64) [SAME as f0!]
	//   f3: swaps param 0 and param 1 vs f0 [MUST NOT FOLD with f0!]
	//   f4: (local i32) -> local.get 2; drop; local.get 0; end
	//   f5: (local i64) -> local.get 2; drop; local.get 0; end [DIFFERENT local type -> MUST NOT FOLD with f4!]
	clear(&sec)
	wasm.write_uleb32(&sec, 6)
	for _ in 0 ..< 6 { wasm.write_uleb32(&sec, 0) }
	ol_append_section(&out, wasm.SECTION_FUNCTION, sec[:])

	// Export all 6 so all are live (none address-taken -> all eligible for --icf=safe)
	clear(&sec)
	wasm.write_uleb32(&sec, 6)
	names := [6]string{"f0", "f1", "f2", "f3", "f4", "f5"}
	for nm, i in names {
		wasm.write_name(&sec, nm)
		wasm.write_byte(&sec, 0x00)
		wasm.write_uleb32(&sec, u32(i))
	}
	ol_append_section(&out, wasm.SECTION_EXPORT, sec[:])

	clear(&sec)
	wasm.write_uleb32(&sec, 6)

	// f0: (local i32 i64): local 2 = p0 + p1; local 3 = i64.extend_i32_u(local 2); return i32.wrap_i64(local 3) + local 2
	ol_append_body(&sec, []u8{
		2, 1, 0x7F, 1, 0x7E,
		0x20, 0, 0x20, 1, 0x6A, 0x22, 2, // local.tee 2 (i32)
		0xAD, 0x21, 3,                   // i64.extend_i32_u; local.set 3 (i64)
		0x20, 3, 0xA7, 0x20, 2, 0x6A,    // local.get 3; i32.wrap_i64; local.get 2; i32.add
		0x0B,
	})
	// f1: (local i64 i32): local 3 (i32), local 2 (i64) — swapped non-param local indices!
	ol_append_body(&sec, []u8{
		2, 1, 0x7E, 1, 0x7F,
		0x20, 0, 0x20, 1, 0x6A, 0x22, 3, // local.tee 3 (i32)
		0xAD, 0x21, 2,                   // i64.extend_i32_u; local.set 2 (i64)
		0x20, 2, 0xA7, 0x20, 3, 0x6A,    // local.get 2; i32.wrap_i64; local.get 3; i32.add
		0x0B,
	})
	// f2: (local f64 i32 i64): unused f64 local 2; local 3 (i32), local 4 (i64)
	ol_append_body(&sec, []u8{
		3, 1, 0x7C, 1, 0x7F, 1, 0x7E,
		0x20, 0, 0x20, 1, 0x6A, 0x22, 3,
		0xAD, 0x21, 4,
		0x20, 4, 0xA7, 0x20, 3, 0x6A,
		0x0B,
	})
	// f3: swaps param 0 and param 1 (non-commutative i32.sub -> semantically different!)
	ol_append_body(&sec, []u8{
		2, 1, 0x7F, 1, 0x7E,
		0x20, 1, 0x20, 0, 0x6A, 0x22, 2,
		0xAD, 0x21, 3,
		0x20, 3, 0xA7, 0x20, 2, 0x6A,
		0x0B,
	})
	// f4: (local i32) -> local.get 2; drop; local.get 0; end
	ol_append_body(&sec, []u8{
		1, 1, 0x7F,
		0x20, 2, 0x1A, 0x20, 0, 0x0B,
	})
	// f5: (local i64) -> local.get 2; drop; local.get 0; end (different local type!)
	ol_append_body(&sec, []u8{
		1, 1, 0x7E,
		0x20, 2, 0x1A, 0x20, 0, 0x0B,
	})
	ol_append_section(&out, wasm.SECTION_CODE, sec[:])

	return out[:]
}

@(test)
test_icf_local_index_canonicalization :: proc(t: ^testing.T) {
	raw := ol_build_icf_locals_module()
	defer delete(raw)

	m, perr := wasm.parse_module(raw)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&m)

	opts := wasm.Shake_Options{}
	rc, rerr := wasm.analyze_reachability(&m, opts)
	testing.expect_value(t, rerr, wasm.Error.None)
	defer wasm.reachability_destroy(&rc)

	icf, ierr := wasm.compute_icf(&m, &rc, .Safe)
	testing.expect_value(t, ierr, wasm.Error.None)
	defer wasm.icf_result_destroy(&icf)

	// f0, f1, f2 should fold into the same canonical representative (2 folded funcs).
	testing.expect_value(t, icf.canon_func[1], icf.canon_func[0])
	testing.expect_value(t, icf.canon_func[2], icf.canon_func[0])
	// f3 differs in parameter order (local.get 1 before local.get 0) -> MUST NOT fold with f0.
	testing.expect(t, icf.canon_func[3] != icf.canon_func[0], "f3 with swapped params must not fold with f0")
	// f4 (local i32) vs f5 (local i64) have identical opcodes but different local types -> MUST NOT fold.
	testing.expect(t, icf.canon_func[4] != icf.canon_func[5], "f4 and f5 with differing local types must not fold")
	testing.expect_value(t, icf.folded_funcs, 2)
}

@(private="file")
ol_build_egraph_cse_module :: proc(allocator := context.allocator) -> []u8 {
	context.allocator = allocator
	out := make([dynamic]u8)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
	sec := make([dynamic]u8)
	defer delete(sec)

	// Type 0: (i32) -> (i32); Type 1: (i64) -> (i64)
	wasm.write_uleb32(&sec, 2)
	wasm.write_bytes(&sec, []u8{0x60, 1, 0x7F, 1, 0x7F})
	wasm.write_bytes(&sec, []u8{0x60, 1, 0x7E, 1, 0x7E})
	ol_append_section(&out, wasm.SECTION_TYPE, sec[:])

	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_uleb32(&sec, 0)
	wasm.write_uleb32(&sec, 1)
	ol_append_section(&out, wasm.SECTION_FUNCTION, sec[:])

	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_name(&sec, "cse_i32")
	wasm.write_byte(&sec, 0x00)
	wasm.write_uleb32(&sec, 0)
	wasm.write_name(&sec, "cse_i64")
	wasm.write_byte(&sec, 0x00)
	wasm.write_uleb32(&sec, 1)
	ol_append_section(&out, wasm.SECTION_EXPORT, sec[:])

	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	// f0: ((x * 13) + 7) ^ (((x * 13) + 7) >>> 3)
	// Subexpression S = local.get 0; i32.const 13; i32.mul; i32.const 7; i32.add (8 bytes)
	// Original expr = 20 bytes + 1 byte locals header + 1 byte end = 22 bytes.
	ol_append_body(&sec, []u8{
		0x00, // 0 local groups
		0x20, 0, 0x41, 13, 0x6C, 0x41, 7, 0x6A,
		0x20, 0, 0x41, 13, 0x6C, 0x41, 7, 0x6A,
		0x41, 3, 0x76, // i32.const 3; i32.shr_u
		0x73,          // i32.xor
		0x0B,
	})
	// f1: i64 version: ((x * 13) + 7) ^ (((x * 13) + 7) >>> 3)
	ol_append_body(&sec, []u8{
		0x00, // 0 local groups
		0x20, 0, 0x42, 13, 0x7E, 0x42, 7, 0x7C,
		0x20, 0, 0x42, 13, 0x7E, 0x42, 7, 0x7C,
		0x42, 3, 0x88, // i64.const 3; i64.shr_u
		0x85,          // i64.xor
		0x0B,
	})
	ol_append_section(&out, wasm.SECTION_CODE, sec[:])

	return out[:]
}

@(test)
test_egraph_dag_local_tee_cse :: proc(t: ^testing.T) {
	raw := ol_build_egraph_cse_module()
	defer delete(raw)

	m, perr := wasm.parse_module(raw)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&m)

	out_bytes, rep, serr := wasm.superopt_module(&m)
	testing.expect_value(t, serr, wasm.Error.None)
	defer delete(out_bytes)

	testing.expect(t, rep.runs_rewritten == 2, "both i32 and i64 CSE runs should rewrite via local.tee")
	testing.expect(t, rep.bytes_saved > 0, "DAG CSE should strictly save bytes")
	testing.expect(t, len(out_bytes) < len(raw), "superopt output must be strictly smaller than input")

	m2, perr2 := wasm.parse_module(out_bytes)
	testing.expect_value(t, perr2, wasm.Error.None)
	defer wasm.module_destroy(&m2)
	testing.expect_value(t, len(m2.codes), 2)

	// Verify f0 has appended i32 local (0x01, 0x01, 0x7F) and uses local.tee (0x22) + local.get 1.
	b0 := m2.codes[0]
	testing.expect(t, len(b0) < len(m.codes[0]), "f0 code body must shrink")
	testing.expect(t, len(b0) >= 3 && b0[0] == 1 && b0[1] == 1 && b0[2] == 0x7F, "f0 should declare 1 i32 scratch local")
	has_tee_0 := false
	for i in 3 ..< len(b0) - 1 {
		if b0[i] == 0x22 && b0[i + 1] == 1 { has_tee_0 = true; break }
	}
	testing.expect(t, has_tee_0, "f0 should emit local.tee 1")

	// Verify f1 has appended i64 local (0x01, 0x01, 0x7E) and uses local.tee 1.
	b1 := m2.codes[1]
	testing.expect(t, len(b1) < len(m.codes[1]), "f1 code body must shrink")
	testing.expect(t, len(b1) >= 3 && b1[0] == 1 && b1[1] == 1 && b1[2] == 0x7E, "f1 should declare 1 i64 scratch local")
	has_tee_1 := false
	for i in 3 ..< len(b1) - 1 {
		if b1[i] == 0x22 && b1[i + 1] == 1 { has_tee_1 = true; break }
	}
	testing.expect(t, has_tee_1, "f1 should emit local.tee 1")

	// Verify compression tie-breaker prefers canonical i32.eqz (0x45) over i32.const 0; i32.eq.
	eqz_body := []u8{0x00, 0x20, 0, 0x41, 0, 0x46, 0x0B}
	eqz_opt, eqz_did, eqz_err := wasm.superopt_code_body(eqz_body, nil, context.allocator, 1)
	testing.expect_value(t, eqz_err, wasm.Error.None)
	testing.expect(t, eqz_did, "i32.const 0; i32.eq should rewrite to i32.eqz")
	defer delete(eqz_opt)
	testing.expect(t, len(eqz_opt) == 5 && eqz_opt[3] == 0x45, "expected canonical i32.eqz opcode 0x45")
}

@(private="file")
ol_build_reorder_module :: proc(allocator := context.allocator) -> []u8 {
	context.allocator = allocator
	out := make([dynamic]u8)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})
	sec := make([dynamic]u8)
	defer delete(sec)

	// Type 0: () -> (i32)
	wasm.write_uleb32(&sec, 1)
	wasm.write_bytes(&sec, []u8{0x60, 0, 1, 0x7F})
	ol_append_section(&out, wasm.SECTION_TYPE, sec[:])

	// 5 functions:
	//   f0: giant cold body (> 32 KiB) named "cold::giant"
	//   f1: cold helper named "beta::cold_helper"
	//   f2: hot leaf C named "alpha::c"
	//   f3: hot mid B (calls C=f2) named "alpha::b"
	//   f4: hot entry A (calls B=f3) named "alpha::a"
	clear(&sec)
	wasm.write_uleb32(&sec, 5)
	for _ in 0 ..< 5 { wasm.write_uleb32(&sec, 0) }
	ol_append_section(&out, wasm.SECTION_FUNCTION, sec[:])

	clear(&sec)
	wasm.write_uleb32(&sec, 2)
	wasm.write_name(&sec, "hot_entry")
	wasm.write_byte(&sec, 0x00)
	wasm.write_uleb32(&sec, 4) // f4 = A
	wasm.write_name(&sec, "cold_giant")
	wasm.write_byte(&sec, 0x00)
	wasm.write_uleb32(&sec, 0) // f0 = giant D
	ol_append_section(&out, wasm.SECTION_EXPORT, sec[:])

	clear(&sec)
	wasm.write_uleb32(&sec, 5)

	// f0: giant 36 KiB body (12,000 * 3 bytes of `i32.const 1; drop` + `i32.const 99; end`)
	giant := make([dynamic]u8, 0, 36100)
	defer delete(giant)
	wasm.write_byte(&giant, 0x00) // 0 locals
	for _ in 0 ..< 12000 {
		wasm.write_bytes(&giant, []u8{0x41, 1, 0x1A})
	}
	wasm.write_bytes(&giant, []u8{0x41, 99, 0x0B})
	ol_append_body(&sec, giant[:])

	// f1: cold helper
	ol_append_body(&sec, []u8{0x00, 0x41, 7, 0x0B})
	// f2: hot C
	ol_append_body(&sec, []u8{0x00, 0x41, 42, 0x0B})
	// f3: hot B -> calls f2
	ol_append_body(&sec, []u8{0x00, 0x10, 2, 0x41, 1, 0x6A, 0x0B})
	// f4: hot A -> calls f3
	ol_append_body(&sec, []u8{0x00, 0x10, 3, 0x41, 2, 0x6A, 0x0B})
	ol_append_section(&out, wasm.SECTION_CODE, sec[:])

	// Custom "name" section with subsection 1 (function names)
	clear(&sec)
	wasm.write_name(&sec, "name")
	sub := make([dynamic]u8)
	defer delete(sub)
	wasm.write_uleb32(&sub, 5)
	fnames := [5]string{"cold::giant", "beta::helper", "alpha::c", "alpha::b", "alpha::a"}
	for fn, i in fnames {
		wasm.write_uleb32(&sub, u32(i))
		wasm.write_name(&sub, fn)
	}
	wasm.write_byte(&sec, 1)
	wasm.write_uleb32(&sec, u32(len(sub)))
	wasm.write_bytes(&sec, sub[:])
	ol_append_section(&out, wasm.SECTION_CUSTOM, sec[:])

	return out[:]
}

@(test)
test_reorder_c3_warmup_and_compressed :: proc(t: ^testing.T) {
	raw := ol_build_reorder_module()
	defer delete(raw)

	m, perr := wasm.parse_module(raw)
	testing.expect_value(t, perr, wasm.Error.None)
	defer wasm.module_destroy(&m)

	// 1. Warmup mode with profile_hot_defs marking A(4), B(3), C(2) hot and D(0), cold(1) cold.
	hot := [5]bool{false, false, true, true, true}
	warm_bytes, werr := wasm.reorder_module_funcs(&m, context.allocator, .Warmup, hot[:])
	testing.expect_value(t, werr, wasm.Error.None)
	defer delete(warm_bytes)

	mw, mwerr := wasm.parse_module(warm_bytes)
	testing.expect_value(t, mwerr, wasm.Error.None)
	defer wasm.module_destroy(&mw)

	// Verify A -> B -> C occupy indices 0, 1, 2 contiguously and giant D is pushed to index 4!
	testing.expect_value(t, mw.func_names[0], "alpha::a")
	testing.expect_value(t, mw.func_names[1], "alpha::b")
	testing.expect_value(t, mw.func_names[2], "alpha::c")
	testing.expect_value(t, mw.func_names[4], "cold::giant")

	// Independent fail-stop verification must accept the reordered module!
	_, vreason := wasm.verify_shake(&m, &mw)
	testing.expect_value(t, vreason, "")

	// 2. Compressed mode: groups C³ cluster `alpha::a -> alpha::b -> alpha::c` contiguously
	//    and places prefixes in deterministic sorted order (`alpha` < `beta` < `cold`).
	comp_bytes, cerr := wasm.reorder_module_funcs(&m, context.allocator, .Compressed)
	testing.expect_value(t, cerr, wasm.Error.None)
	defer delete(comp_bytes)

	mc, mcerr := wasm.parse_module(comp_bytes)
	testing.expect_value(t, mcerr, wasm.Error.None)
	defer wasm.module_destroy(&mc)

	testing.expect_value(t, mc.func_names[0], "alpha::a")
	testing.expect_value(t, mc.func_names[1], "alpha::b")
	testing.expect_value(t, mc.func_names[2], "alpha::c")
	testing.expect_value(t, mc.func_names[3], "beta::helper")
	testing.expect_value(t, mc.func_names[4], "cold::giant")

	_, vreason2 := wasm.verify_shake(&m, &mc)
	testing.expect_value(t, vreason2, "")

	// 3. Explicit func_weights: heavy weight on beta::helper pushes it to slot 0 in Default_Locality.
	weights := [5]u64{0, 50000, 10, 10, 10}
	wgt_bytes, wgterr := wasm.reorder_module_funcs(&m, context.allocator, .Default_Locality, nil, weights[:])
	testing.expect_value(t, wgterr, wasm.Error.None)
	defer delete(wgt_bytes)

	mwg, mwgerr := wasm.parse_module(wgt_bytes)
	testing.expect_value(t, mwgerr, wasm.Error.None)
	defer wasm.module_destroy(&mwg)
	testing.expect_value(t, mwg.func_names[0], "beta::helper")
}

@(test)
test_edge_dynamic_huffman_gzip :: proc(t: ^testing.T) {
	// 16 KiB repetitive Wasm-like bytecode stream (biased opcode/immediate distribution).
	payload := make([]u8, 16384)
	defer delete(payload)
	pattern := [?]u8{
		0x20, 0x00, 0x41, 0x04, 0x6A, 0x28, 0x02, 0x00,
		0x20, 0x01, 0x6A, 0x21, 0x02, 0x20, 0x02, 0x0B,
	}
	for i in 0 ..< len(payload) {
		b := pattern[i % len(pattern)]
		if (i % 97) == 0 { b = u8((i / 97) & 0x3F) }
		payload[i] = b
	}

	fix := wasm.gzip_compress_fixed(payload)
	defer delete(fix)
	dyn := wasm.gzip_compress_dynamic(payload)
	defer delete(dyn)
	best := wasm.gzip_compress_bytes(payload)
	defer delete(best)

	// Validate RFC 1952 header + BFINAL=1, BTYPE=10 (low 3 bits of byte 10 == 0b101 == 5).
	testing.expect(t, len(dyn) >= 18, "gzip stream too short")
	testing.expect_value(t, dyn[0], u8(0x1F))
	testing.expect_value(t, dyn[1], u8(0x8B))
	testing.expect_value(t, dyn[2], u8(0x08))
	testing.expect_value(t, dyn[10] & 0x07, u8(0x05))

	// Dynamic Huffman must strictly beat Fixed Huffman on realistic biased payloads.
	testing.expect(t, len(dyn) < len(fix), "dynamic Huffman must shrink below fixed Huffman")
	testing.expect(t, len(best) <= len(fix), "gzip_compress_bytes must never exceed fixed Huffman")
	testing.expect_value(t, len(best), len(dyn))

	// Verify RFC 1952 CRC32 & ISIZE trailer match payload.
	want_crc := hash.crc32(payload)
	got_crc, _ := endian.get_u32(dyn[len(dyn) - 8 : len(dyn) - 4], .Little)
	got_sz, _ := endian.get_u32(dyn[len(dyn) - 4 : len(dyn)], .Little)
	testing.expect_value(t, got_crc, want_crc)
	testing.expect_value(t, got_sz, u32(len(payload)))

	// Edge cases: empty, tiny, all-identical, and high-entropy payloads never panic or leak.
	empty_gz := wasm.gzip_compress_bytes([]u8{})
	defer delete(empty_gz)
	testing.expect(t, len(empty_gz) >= 18 && empty_gz[0] == 0x1F && empty_gz[1] == 0x8B, "empty gzip valid")

	tiny := [3]u8{1, 2, 3}
	tiny_gz := wasm.gzip_compress_bytes(tiny[:])
	defer delete(tiny_gz)
	testing.expect(t, len(tiny_gz) >= 18 && tiny_gz[0] == 0x1F && tiny_gz[1] == 0x8B, "tiny gzip valid")

	// Pseudo-random incompressible 4 KiB buffer: gzip_compress_bytes <= fixed.
	rnd := make([]u8, 4096)
	defer delete(rnd)
	seed: u32 = 0x12345678
	for i in 0 ..< len(rnd) {
		seed = seed * 1664525 + 1013904223
		rnd[i] = u8(seed >> 24)
	}
	rnd_fix := wasm.gzip_compress_fixed(rnd)
	defer delete(rnd_fix)
	rnd_best := wasm.gzip_compress_bytes(rnd)
	defer delete(rnd_best)
	testing.expect(t, len(rnd_best) <= len(rnd_fix), "gzip_compress_bytes must not regress on random data")
}

@(test)
test_tiers_meta_and_did_you_mean :: proc(t: ^testing.T) {
	stable_cmds := [?]string{
		"shake", "verify-shake", "heal", "inspect", "bloat", "check",
		"dts", "attest", "verify-attest", "instrument", "split", "shrink-repro",
	}
	beta_cmds := [?]string{
		"preinit", "defrag", "edge", "tier", "bridge", "expose-globals",
	}
	exp_cmds := [?]string{
		"gpu-lift", "to-js", "fuse", "component", "specialize",
	}

	for c in stable_cmds {
		info, ok := wasm.lookup_command_tier(c)
		testing.expect(t, ok, "missing stable command")
		testing.expect_value(t, info.tier, wasm.Stability_Tier.Stable)
		testing.expect_value(t, wasm.stability_tier_string(info.tier), "stable")
	}
	for c in beta_cmds {
		info, ok := wasm.lookup_command_tier(c)
		testing.expect(t, ok, "missing beta command")
		testing.expect_value(t, info.tier, wasm.Stability_Tier.Beta)
		testing.expect_value(t, wasm.stability_tier_string(info.tier), "beta")
	}
	for c in exp_cmds {
		info, ok := wasm.lookup_command_tier(c)
		testing.expect(t, ok, "missing experimental command")
		testing.expect_value(t, info.tier, wasm.Stability_Tier.Experimental)
		testing.expect_value(t, wasm.stability_tier_string(info.tier), "experimental")
	}

	_, missing := wasm.lookup_command_tier("nonexistent-cmd")
	testing.expect(t, !missing, "unknown command should not match")

	// Bounded Levenshtein & did_you_mean tests
	exports := [?]string{"add_nums", "mul_nums", "resize_image", "memory"}
	s1, ok1 := wasm.did_you_mean("add_num", exports[:])
	testing.expect(t, ok1, "expected distance-1 match")
	testing.expect_value(t, s1, "add_nums")

	s2, ok2 := wasm.did_you_mean("resze_imge", exports[:])
	testing.expect(t, ok2, "expected distance-2 match")
	testing.expect_value(t, s2, "resize_image")

	_, ok3 := wasm.did_you_mean("totally_different", exports[:])
	testing.expect(t, !ok3, "distance > 2 should return false")

	_, ok4 := wasm.did_you_mean("", exports[:])
	testing.expect(t, !ok4, "empty query should return false")

	cmd1, cok1 := wasm.did_you_mean_command("verfy-shake")
	testing.expect(t, cok1, "expected command typo match")
	testing.expect_value(t, cmd1, "verify-shake")

	cmd2, cok2 := wasm.did_you_mean_command("shrnk-rpro")
	testing.expect(t, cok2, "expected distance-2 command typo match")
	testing.expect_value(t, cmd2, "shrink-repro")

	testing.expect_value(t, wasm.levenshtein_bounded("abc", "abc"), 0)
	testing.expect_value(t, wasm.levenshtein_bounded("abc", "ab"), 1)
	testing.expect_value(t, wasm.levenshtein_bounded("abc", "axc"), 1)
	testing.expect_value(t, wasm.levenshtein_bounded("abc", "xyz", 2), 3)
}
