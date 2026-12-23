package wasmshake_tests

import "core:bytes"
import "core:testing"
import wasm "../src/wasm"

@(private="file")
build_multi_func_data_module :: proc(
	num_funcs: int,
	target_func: int,
	target_const: i32,
	marker_data: []u8,
	allocator := context.allocator,
) -> []u8 {
	context.allocator = allocator
	out := make([dynamic]u8)
	wasm.write_bytes(&out, []u8{0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00})

	sec := make([dynamic]u8)
	defer delete(sec)

	// Type 0: () -> i32
	wasm.write_uleb32(&sec, 1)
	wasm.write_bytes(&sec, []u8{0x60, 0x00, 0x01, 0x7F})
	wasm.write_section(&out, wasm.SECTION_TYPE, sec[:])

	// Function section: num_funcs functions all type 0
	clear(&sec)
	wasm.write_uleb32(&sec, u32(num_funcs))
	for _ in 0 ..< num_funcs {
		wasm.write_uleb32(&sec, 0)
	}
	wasm.write_section(&out, wasm.SECTION_FUNCTION, sec[:])

	// Memory section: 1 page
	clear(&sec)
	wasm.write_bytes(&sec, []u8{0x01, 0x00, 0x01})
	wasm.write_section(&out, wasm.SECTION_MEMORY, sec[:])

	// Export section: export every function + memory
	clear(&sec)
	wasm.write_uleb32(&sec, u32(num_funcs + 1))
	wasm.write_name(&sec, "memory")
	wasm.write_byte(&sec, u8(wasm.Export_Kind.Memory))
	wasm.write_uleb32(&sec, 0)
	for i in 0 ..< num_funcs {
		name_buf: [16]u8
		name_buf[0] = 'f'
		n := i
		if n < 10 {
			name_buf[1] = u8('0' + n)
			wasm.write_name(&sec, string(name_buf[:2]))
		} else {
			name_buf[1] = u8('0' + (n / 10))
			name_buf[2] = u8('0' + (n % 10))
			wasm.write_name(&sec, string(name_buf[:3]))
		}
		wasm.write_byte(&sec, u8(wasm.Export_Kind.Func))
		wasm.write_uleb32(&sec, u32(i))
	}
	wasm.write_section(&out, wasm.SECTION_EXPORT, sec[:])

	// Code section: each function computes a padded i32 expression; target_func embeds target_const
	clear(&sec)
	wasm.write_uleb32(&sec, u32(num_funcs))
	body := make([dynamic]u8)
	defer delete(body)
	for i in 0 ..< num_funcs {
		clear(&body)
		wasm.write_byte(&body, 0x00) // 0 locals
		if i == target_func {
			// Add some removable nop/arithmetic padding plus the target marker constant
			wasm.write_byte(&body, 0x01) // nop
			wasm.write_byte(&body, 0x01) // nop
			wasm.write_byte(&body, 0x41)
			wasm.write_sleb32(&body, target_const)
			wasm.write_byte(&body, 0x01) // nop
		} else {
			// Bulkier decoy body: i32.const A; i32.const B; i32.add; i32.const C; i32.xor
			wasm.write_byte(&body, 0x41); wasm.write_sleb32(&body, i32(1000 + i * 7))
			wasm.write_byte(&body, 0x41); wasm.write_sleb32(&body, i32(2000 + i * 13))
			wasm.write_byte(&body, 0x6A) // i32.add
			wasm.write_byte(&body, 0x41); wasm.write_sleb32(&body, i32(3000 + i * 17))
			wasm.write_byte(&body, 0x73) // i32.xor
			wasm.write_byte(&body, 0x41); wasm.write_sleb32(&body, i32(4000 + i * 19))
			wasm.write_byte(&body, 0x6A) // i32.add
		}
		wasm.write_byte(&body, 0x0B) // end
		wasm.write_uleb32(&sec, u32(len(body)))
		wasm.write_bytes(&sec, body[:])
	}
	wasm.write_section(&out, wasm.SECTION_CODE, sec[:])

	// Data section: 6 active segments, only segment #4 holds `marker_data` surrounded by padding.
	clear(&sec)
	wasm.write_uleb32(&sec, 6)
	for s in 0 ..< 6 {
		wasm.write_uleb32(&sec, 0) // active mem 0
		wasm.write_byte(&sec, 0x41)
		wasm.write_sleb32(&sec, i32(s * 128))
		wasm.write_byte(&sec, 0x0B)
		if s == 4 && len(marker_data) > 0 {
			seg_bytes := make([dynamic]u8, 0, 64 + len(marker_data))
			for _ in 0 ..< 32 { append(&seg_bytes, 'A') }
			append(&seg_bytes, ..marker_data)
			for _ in 0 ..< 32 { append(&seg_bytes, 'Z') }
			wasm.write_uleb32(&sec, u32(len(seg_bytes)))
			wasm.write_bytes(&sec, seg_bytes[:])
			delete(seg_bytes)
		} else {
			pad: [64]u8
			for j in 0 ..< len(pad) { pad[j] = u8('a' + (s + j) % 26) }
			wasm.write_uleb32(&sec, u32(len(pad)))
			wasm.write_bytes(&sec, pad[:])
		}
	}
	wasm.write_section(&out, wasm.SECTION_DATA, sec[:])

	// Custom section: removable bloat
	clear(&sec)
	wasm.write_name(&sec, "producers")
	for _ in 0 ..< 128 { wasm.write_byte(&sec, 'x') }
	wasm.write_section(&out, wasm.SECTION_CUSTOM, sec[:])

	return out[:]
}

@(test)
test_version_constant :: proc(t: ^testing.T) {
	testing.expect(t, len(wasm.WASMSHAKE_VERSION) > 0, "WASMSHAKE_VERSION must be non-empty")
	testing.expect_value(t, wasm.WASMSHAKE_VERSION, "0.10.4")
}

@(test)
test_shrink_repro_reduces_multi_func_and_data :: proc(t: ^testing.T) {
	marker_bytes := []u8{'B', 'U', 'G', '!', '4', '2'}
	orig := build_multi_func_data_module(16, 11, 0x1337, marker_bytes)
	defer delete(orig)

	// Encode the target i32.const 0x1337 pattern as bytes to search inside valid code bodies.
	pattern_buf := make([dynamic]u8)
	defer delete(pattern_buf)
	wasm.write_byte(&pattern_buf, 0x41)
	wasm.write_sleb32(&pattern_buf, 0x1337)

	Pred_State :: struct {
		code_pat: []u8,
		data_pat: []u8,
	}
	pstate := Pred_State{code_pat = pattern_buf[:], data_pat = marker_bytes}

	// Predicate: candidate must parse cleanly, pass bytecode scan, contain 0x1337 in a defined func,
	// AND contain marker_bytes in an active data segment.
	pred :: proc(cand: []u8, u: rawptr) -> bool {
		st := (^Pred_State)(u)
		m, perr := wasm.parse_module(cand)
		if perr != .None { return false }
		defer wasm.module_destroy(&m)

		found_code := false
		for body in m.codes {
			refs: wasm.Expr_Refs
			defer wasm.expr_refs_destroy(&refs)
			if wasm.scan_code_body(body, &refs) != .None { return false }
			if bytes.index(body, st.code_pat) >= 0 {
				found_code = true
			}
		}
		if !found_code { return false }

		found_data := false
		for d in m.datas {
			if bytes.index(d.bytes, st.data_pat) >= 0 {
				found_data = true
				break
			}
		}
		return found_data
	}

	reduced, rep, err := wasm.shrink_repro(orig, pred, &pstate, wasm.Shrink_Options{max_iters = 300})
	defer delete(reduced)

	testing.expect_value(t, err, wasm.Error.None)
	testing.expect(t, len(reduced) < len(orig) / 4, "expected >75% size reduction")
	testing.expect(t, rep.out_funcs <= 1, "expected reduction to <=1 defined function")
	testing.expect(t, rep.out_data_bytes <= len(marker_bytes) + 2, "expected data trimmed close to marker")
	testing.expect(t, rep.accepted_steps > 0, "expected positive accepted steps")
	testing.expect(t, pred(reduced, &pstate), "reduced witness must still satisfy predicate")

	// Also verify reduced module has zero custom sections remaining.
	mr, merr := wasm.parse_module(reduced)
	testing.expect_value(t, merr, wasm.Error.None)
	defer wasm.module_destroy(&mr)
	testing.expect_value(t, len(mr.customs), 0)
	testing.expect_value(t, len(mr.datas), 1)
}

@(test)
test_shrink_repro_rejects_non_failing_input :: proc(t: ^testing.T) {
	orig := build_multi_func_data_module(4, 2, 0x42, nil)
	defer delete(orig)

	always_false :: proc(cand: []u8, u: rawptr) -> bool {
		_ = cand
		_ = u
		return false
	}

	reduced, _, err := wasm.shrink_repro(orig, always_false)
	defer delete(reduced)
	testing.expect_value(t, err, wasm.Error.Verify_Failed)
	testing.expect_value(t, len(reduced), 0)
}
