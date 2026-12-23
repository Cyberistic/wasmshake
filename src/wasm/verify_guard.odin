package wasm

import "base:runtime"
import "core:bytes"
import "core:fmt"

// Translation validation for fail-stop guarded data pruning (`--gc-data-profile=guarded`).
//
// Exposes three narrow, composable procedures for `verify_shake.odin` (plus a standalone
// `verify_guarded_shake` entrypoint for direct testing):
//
//   1. `detect_data_guard(b)`            — finds and byte-for-byte verifies the canonical guard
//                                          helper pair ($guard_load, $guard_word) directly from `b`'s
//                                          bytecode, extracting the exact pruned-block bitmap.
//   2. `verify_guarded_memory(a, b, s)`  — proves initial memory images of `a` and `b` differ ONLY
//                                          at addresses whose block bit is 1 in `s.pruned_words`.
//   3. `verify_guarded_body(s, ...)`     — proves EVERY memory-0 load / SIMD load / atomic read-RMW-
//                                          wait / memory.copy(src_mem==0) in `body_a` is immediately
//                                          preceded in `body_b` by the exact canonical guard sequence
//                                          with matching (offset, width) and disjoint scratch locals,
//                                          and all remaining instructions match up to renaming.
//
// Note on `memory.init`: passive data segments are never pruned under `--gc-data-profile=guarded`,
// and `pair_data` requires every referenced passive segment to be byte-for-byte identical, so
// `memory.init` sources can never read pruned bytes.

Data_Guard_Spec :: struct {
	fn_guard_load:   u32,   // full funcidx of (i32, i32, i32) -> i32 guard_load helper
	fn_guard_word:   u32,   // full funcidx of (i32) -> i64 guard_word helper
	dmin:            u64,   // inclusive start of guarded byte region (relative to base_gidx if has_base_global)
	dmax:            u64,   // exclusive end of guarded byte region (== dmin + n_blocks << shift)
	shift:           u32,   // log2(block_size)
	n_blocks:        u32,   // number of blocks covering [dmin, dmax)
	has_base_global: bool,  // true for PIC/dylink guards relative to global.get base_gidx
	base_gidx:       u32,   // global index in shaken module b (when has_base_global)
	pruned_words:    []u64, // bit (b & 63) of pruned_words[b >> 6] == 1 iff block b is pruned
}

Guard_Verify_Report :: struct {
	kept_funcs:     int,
	stub_funcs:     int,
	imported_funcs: int,
	globals:        int,
	table_slots:    int,
	emptied_slots:  int,
	memory_bytes:   int,
	pruned_bytes:   int,
	guard_sites:    int,
}

// Callback types so `verify_shake.odin` can plug its `same_inst` and `probe_hit` closures directly into `verify_guarded_body`.
Guard_Same_Inst_Proc :: #type proc(user_data: rawptr, ia: []u8, opa: u8, ib: []u8) -> bool
Guard_Probe_Hit_Proc :: #type proc(user_data: rawptr, ia: []u8, opa: u8, ib: []u8, pa: int)

data_guard_spec_destroy :: proc(spec: ^Data_Guard_Spec, allocator := context.allocator) {
	delete(spec.pruned_words, allocator)
	spec^ = {}
}

// --- Step 1: Discover and canonical-verify the guard helpers directly from bytecode ---

@(private = "file")
GUARD_LOAD_TYPE_RAW := [?]u8{0x60, 0x03, 0x7F, 0x7F, 0x7F, 0x01, 0x7F}
@(private = "file")
GUARD_WORD_TYPE_RAW := [?]u8{0x60, 0x01, 0x7F, 0x01, 0x7E}

// Parse the canonical `emit_guard_word_fn` body and extract its constant u64 words.
@(private = "file")
parse_guard_word_body :: proc(body: []u8, expected_words: int, allocator := context.allocator) -> (words: []u64, ok: bool) {
	if expected_words <= 0 || expected_words > 4096 { return nil, false }
	r := reader_init(body)
	n_loc, e0 := read_uleb32(&r)
	if e0 != .None || n_loc != 0 { return nil, false }

	words = make([]u64, expected_words, allocator)
	if expected_words == 1 {
		op, e1 := read_byte(&r)
		val, e2 := read_sleb64(&r)
		end_b, e3 := read_byte(&r)
		if e1 != .None || e2 != .None || e3 != .None || op != 0x42 || end_b != 0x0B || r.pos != len(body) {
			delete(words, allocator)
			return nil, false
		}
		words[0] = u64(val)
		return words, true
	}

	// Scan for every `0x0B 0x42 <sleb64> 0x0F` arm in emit_guard_word_fn order, then verify canonical bytes!
	found_idx := 0
	if expected_words <= 64 {
		// Skip `(expected_words + 1)` blocks (`0x02 0x40`), `local.get 0`, `br_table ...`
		for _ in 0 ..< expected_words + 1 {
			o1, ea := read_byte(&r)
			o2, eb := read_byte(&r)
			if ea != .None || eb != .None || o1 != 0x02 || o2 != 0x40 { delete(words, allocator); return nil, false }
		}
		if _, err := step_instruction(&r); err != .None { delete(words, allocator); return nil, false } // local.get 0
		if _, err := step_instruction(&r); err != .None { delete(words, allocator); return nil, false } // br_table
		for j in 0 ..< expected_words {
			b_end, e1 := read_byte(&r)
			b_op, e2 := read_byte(&r)
			val, e3 := read_sleb64(&r)
			b_ret, e4 := read_byte(&r)
			if e1 != .None || e2 != .None || e3 != .None || e4 != .None || b_end != 0x0B || b_op != 0x42 || b_ret != 0x0F {
				delete(words, allocator)
				return nil, false
			}
			words[j] = u64(val)
			found_idx += 1
		}
	} else {
		CHUNK :: 64
		n_chunks := (expected_words + CHUNK - 1) / CHUNK
		for _ in 0 ..< n_chunks + 1 {
			o1, ea := read_byte(&r)
			o2, eb := read_byte(&r)
			if ea != .None || eb != .None || o1 != 0x02 || o2 != 0x40 { delete(words, allocator); return nil, false }
		}
		for _ in 0 ..< 4 { // local.get 0; i32.const 6; i32.shr_u; br_table
			if _, err := step_instruction(&r); err != .None { delete(words, allocator); return nil, false }
		}
		for c in 0 ..< n_chunks {
			b_end, e1 := read_byte(&r)
			if e1 != .None || b_end != 0x0B { delete(words, allocator); return nil, false }
			start_w := c * CHUNK
			cnt := min(CHUNK, expected_words - start_w)
			for _ in 0 ..< cnt + 1 {
				o1, ea := read_byte(&r)
				o2, eb := read_byte(&r)
				if ea != .None || eb != .None || o1 != 0x02 || o2 != 0x40 { delete(words, allocator); return nil, false }
			}
			for _ in 0 ..< 4 { // local.get 0; i32.const 63; i32.and; br_table
				if _, err := step_instruction(&r); err != .None { delete(words, allocator); return nil, false }
			}
			for j in 0 ..< cnt {
				be, ea := read_byte(&r)
				bo, eb := read_byte(&r)
				val, ec := read_sleb64(&r)
				br, ed := read_byte(&r)
				if ea != .None || eb != .None || ec != .None || ed != .None || be != 0x0B || bo != 0x42 || br != 0x0F {
					delete(words, allocator)
					return nil, false
				}
				words[start_w + j] = u64(val)
				found_idx += 1
			}
			// end $oob; i64.const 0; return
			be2, ea := read_byte(&r)
			bo2, eb := read_byte(&r)
			v0, ec := read_sleb64(&r)
			br2, ed := read_byte(&r)
			if ea != .None || eb != .None || ec != .None || ed != .None || be2 != 0x0B || bo2 != 0x42 || v0 != 0 || br2 != 0x0F {
				delete(words, allocator)
				return nil, false
			}
		}
	}

	if found_idx != expected_words {
		delete(words, allocator)
		return nil, false
	}

	// Re-synthesize canonical bytes and require EXACT equality!
	canon := emit_guard_word_fn(words, context.temp_allocator)
	if !bytes.equal(body, canon) {
		delete(words, allocator)
		return nil, false
	}
	return words, true
}

// Try to parse a candidate `(i32, i32, i32) -> i32` body as `emit_guard_load_fn`
// (both constant-offset `n_grp == 2` and PIC/dylink `has_base_global` `n_grp == 3` modes).
@(private = "file")
try_parse_guard_load_body :: proc(body: []u8) -> (dmin, dmax: u64, shift, n_blocks, fn_word: u32, has_base_global: bool, base_gidx: u32, ok: bool) {
	// Extract the key immediates from the canonical emit_guard_load_fn layout, then prove
	// byte-for-byte equality against `emit_guard_load_fn(...)`.
	r := reader_init(body)
	n_grp, e0 := read_uleb32(&r)
	if e0 != .None || (n_grp != 2 && n_grp != 3) { return }
	c0, e1 := read_uleb32(&r); t0, e2 := read_byte(&r)
	c1, e3 := read_uleb32(&r); t1, e4 := read_byte(&r)
	if e1 != .None || e2 != .None || e3 != .None || e4 != .None { return }
	if c0 != 2 || t0 != 0x7E || c1 != 2 || t1 != 0x7F { return }
	if n_grp == 3 {
		c2, e5 := read_uleb32(&r); t2, e6 := read_byte(&r)
		if e5 != .None || e6 != .None || c2 != 2 || t2 != 0x7E { return }
		has_base_global = true

		// Parse prefix:
		//   global.get base_gidx; i64.extend_i32_u; [i64.const dmin; i64.add;]
		//   local.tee 7; i64.const (dmax - dmin); i64.add; local.set 8
		op0, pe0 := read_byte(&r)
		if pe0 != .None || op0 != 0x23 { return }
		bg, pe1 := read_uleb32(&r)
		if pe1 != .None { return }
		base_gidx = bg
		op1, pe2 := read_byte(&r)
		if pe2 != .None || op1 != 0xAD { return }

		op2, pe3 := read_byte(&r)
		if pe3 != .None { return }
		if op2 == 0x42 {
			v_dmin, pe4 := read_sleb64(&r)
			if pe4 != .None || v_dmin <= 0 { return }
			dmin = u64(v_dmin)
			op_add, pe5 := read_byte(&r)
			if pe5 != .None || op_add != 0x7C { return }
			op_tee, pe6 := read_byte(&r)
			if pe6 != .None || op_tee != 0x22 { return }
		} else if op2 == 0x22 {
			dmin = 0
		} else {
			return
		}
		l7, pe7 := read_uleb32(&r)
		if pe7 != .None || l7 != 7 { return }

		op_span, pe8 := read_byte(&r)
		if pe8 != .None || op_span != 0x42 { return }
		v_span, pe9 := read_sleb64(&r)
		if pe9 != .None || v_span <= 0 { return }
		if u64(v_span) > max(u64) - dmin { return }
		dmax = dmin + u64(v_span)

		op_add2, pe10 := read_byte(&r)
		if pe10 != .None || op_add2 != 0x7C { return }
		op_set8, pe11 := read_byte(&r)
		if pe11 != .None || op_set8 != 0x21 { return }
		l8, pe12 := read_uleb32(&r)
		if pe12 != .None || l8 != 8 { return }
	}

	// Walk remaining instructions to collect:
	//   - (if !has_base_global) first `i64.const` -> dmax, second `i64.const` -> dmin
	//   - first `i64.shr_u` preceded by `i64.const` -> shift
	//   - first `i32.const` after 2nd `if (result i32)` (`0x04 0x7F`) in b_hi block -> n_blocks - 1
	//   - first `call` -> fn_word
	i64_consts := [8]i64{}
	n_i64 := 0
	found_call := false
	found_nblk := false
	prev_op: u8 = 0
	prev_i64: i64 = 0
	found_shift := false
	seen_if_i32 := 0

	for r.pos < len(body) {
		istart := r.pos
		op, err := step_instruction(&r)
		if err != .None { return }
		inst := body[istart:r.pos]

		if op == 0x04 && len(inst) == 2 && inst[1] == 0x7F {
			seen_if_i32 += 1
		}
		if op == 0x42 { // i64.const
			ir := reader_init(inst[1:])
			v, verr := read_sleb64(&ir)
			if verr != .None { return }
			if n_i64 < len(i64_consts) {
				i64_consts[n_i64] = v
				n_i64 += 1
			}
			prev_i64 = v
		} else if op == 0x88 && prev_op == 0x42 && !found_shift { // i64.shr_u after i64.const
			if prev_i64 < 0 || prev_i64 > 31 { return }
			shift = u32(prev_i64)
			found_shift = true
		} else if op == 0x41 && seen_if_i32 == 2 && !found_nblk { // i32.const (n_blocks - 1)
			ir := reader_init(inst[1:])
			v, verr := read_sleb32(&ir)
			if verr != .None || v < 0 { return }
			n_blocks = u32(v) + 1
			found_nblk = true
		} else if op == 0x10 && !found_call { // call fn_guard_word
			ir := reader_init(inst[1:])
			fi, ferr := read_uleb32(&ir)
			if ferr != .None { return }
			fn_word = fi
			found_call = true
		}
		prev_op = op
	}

	if !found_shift || !found_nblk || !found_call { return }
	if !has_base_global {
		if n_i64 < 2 || i64_consts[0] <= 0 || i64_consts[1] < 0 { return }
		dmax = u64(i64_consts[0])
		dmin = u64(i64_consts[1])
	}
	if dmin >= dmax || u64(n_blocks) == 0 { return }
	expected_blocks := ((dmax - dmin) + (u64(1) << shift) - 1) >> shift
	if expected_blocks != u64(n_blocks) { return }

	// Re-synthesize canonical bytes and require EXACT byte-for-byte equality!
	canon := emit_guard_load_fn(dmin, dmax, shift, n_blocks, fn_word, has_base_global, base_gidx, context.temp_allocator)
	if !bytes.equal(body, canon) { return }
	return dmin, dmax, shift, n_blocks, fn_word, has_base_global, base_gidx, true
}

// Discover and verify the canonical data-guard helper pair in shaken module `b`.
// Returns `(spec, true, "")` if a verified canonical guard pair is present; `( {}, false, "" )`
// if `b` has no data guard; or `( {}, false, reason )` on malformed/tampered guard.
detect_data_guard :: proc(b: ^Module, allocator := context.allocator) -> (spec: Data_Guard_Spec, found: bool, reason: string) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	for di in 0 ..< len(b.codes) {
		tidx := b.func_types[di]
		if int(tidx) >= len(b.types) { continue }
		if !bytes.equal(b.types[tidx].raw, GUARD_LOAD_TYPE_RAW[:]) { continue }

		dmin, dmax, shift, n_blocks, fn_word, has_bg, base_gidx, ok := try_parse_guard_load_body(b.codes[di])
		if !ok { continue }

		if has_bg {
			if base_gidx >= b.n_global_imports {
				return {}, false, "data guard base global must be an imported immutable i32 global"
			}
			imp := nth_import(b, .Global, base_gidx)
			if imp == nil || len(imp.raw_desc) != 2 || imp.raw_desc[0] != 0x7F || imp.raw_desc[1] != 0 {
				return {}, false, "data guard base global must be an imported immutable i32 global"
			}
		}

		if fn_word < b.n_func_imports || fn_word >= total_func_count(b) {
			return {}, false, "data guard word helper index out of range"
		}
		wdi := fn_word - b.n_func_imports
		wtidx := b.func_types[wdi]
		if int(wtidx) >= len(b.types) || !bytes.equal(b.types[wtidx].raw, GUARD_WORD_TYPE_RAW[:]) {
			return {}, false, "data guard word helper has wrong signature"
		}
		n_words := int((u64(n_blocks) + 63) / 64)
		words, wok := parse_guard_word_body(b.codes[wdi], n_words, allocator)
		if !wok {
			return {}, false, "data guard word helper failed canonical verification"
		}

		spec = Data_Guard_Spec{
			fn_guard_load   = b.n_func_imports + u32(di),
			fn_guard_word   = fn_word,
			dmin            = dmin,
			dmax            = dmax,
			shift           = shift,
			n_blocks        = n_blocks,
			has_base_global = has_bg,
			base_gidx       = base_gidx,
			pruned_words    = words,
		}
		return spec, true, ""
	}
	return {}, false, ""
}

// --- Step 2: Verify initial memory image differs ONLY inside pruned blocks ---

@(private = "file")
guard_memory_image :: proc(m: ^Module, allocator := context.allocator) -> (img: []u8, reason: string, base: i64) {
	size := 0
	base = -2
	for d in m.datas {
		if d.flags == 1 { continue }
		if d.mem_idx != 0 { return nil, "multi-memory data is not supported", -1 }
		so, ok := seg_offset(m, d.offset_expr)
		if !ok || so.off < 0 { return nil, "data segment offset is not a constant", -1 }
		if base == -2 { base = so.base } else if base != so.base { return nil, "data segments use different bases", -1 }
		size = max(size, int(so.off) + len(d.bytes))
	}
	if base == -2 { base = -1 }
	img = make([]u8, size, allocator)
	for d in m.datas {
		if d.flags == 1 { continue }
		so, _ := seg_offset(m, d.offset_expr)
		copy(img[int(so.off):], d.bytes)
	}
	return img, "", base
}

// Check that `addr` falls inside a block whose bit is 1 in `spec.pruned_words`.
guard_spec_covers_addr :: proc(spec: ^Data_Guard_Spec, addr: u64) -> bool {
	if spec == nil || addr < spec.dmin || addr >= spec.dmax { return false }
	blk := u32((addr - spec.dmin) >> spec.shift)
	if blk >= spec.n_blocks { return false }
	w := int(blk >> 6)
	if w >= len(spec.pruned_words) { return false }
	return (spec.pruned_words[w] & (u64(1) << (blk & 63))) != 0
}

// Prove that initial memory-0 images of `a` and `b` differ ONLY inside blocks marked pruned in `spec`.
verify_guarded_memory :: proc(a, b: ^Module, spec: ^Data_Guard_Spec) -> (memory_bytes: int, pruned_bytes: int, reason: string) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	ia, r1, base_a := guard_memory_image(a, context.temp_allocator)
	if r1 != "" { return 0, 0, r1 }
	ib, r2, base_b := guard_memory_image(b, context.temp_allocator)
	if r2 != "" { return 0, 0, r2 }

	if spec.has_base_global {
		if spec.base_gidx >= b.n_global_imports {
			return 0, 0, "data guard base global must be an imported immutable i32 global"
		}
		imp := nth_import(b, .Global, spec.base_gidx)
		if imp == nil || len(imp.raw_desc) != 2 || imp.raw_desc[0] != 0x7F || imp.raw_desc[1] != 0 {
			return 0, 0, "data guard base global must be an imported immutable i32 global"
		}
		if len(ia) > 0 && (base_a < 0 || !same_base(a, b, base_a, i64(spec.base_gidx))) {
			return 0, 0, "guarded data segments do not match guard base global"
		}
		if len(ib) > 0 && base_b != i64(spec.base_gidx) {
			return 0, 0, "shaken data segments do not match guard base global"
		}
	} else {
		if (len(ia) > 0 && base_a != -1) || (len(ib) > 0 && base_b != -1) {
			return 0, 0, "data segments use a base global but data guard uses constant offsets"
		}
	}

	n := max(len(ia), len(ib))
	for addr in 0 ..< n {
		x := ia[addr] if addr < len(ia) else 0
		y := ib[addr] if addr < len(ib) else 0
		if x == y { continue }
		if !guard_spec_covers_addr(spec, u64(addr)) {
			return n, pruned_bytes, fmt.tprintf("initial memory differs at unguarded address %d (0x%02x -> 0x%02x)", addr, x, y)
		}
		pruned_bytes += 1
	}
	return n, pruned_bytes, ""
}

// --- Step 3: Verify every memory-0 read in a shaken body is guarded ---

@(private = "file")
vg_next_inst :: proc(r: ^Reader) -> (inst: []u8, op: u8, err: Error) {
	for {
		start := r.pos
		op, err = step_instruction(r)
		if err != .None { return nil, 0, err }
		if op != 0x01 { return r.data[start:r.pos], op, .None }
	}
}

@(private = "file")
vg_is_terminator :: proc(op: u8) -> bool {
	switch op {
	case 0x00, 0x08, 0x09, 0x0A, 0x0C, 0x0E, 0x0F, 0x12, 0x13, 0x15: return true
	}
	return false
}

@(private = "file")
vg_skip_arm :: proc(r: ^Reader) -> Error {
	depth := 0
	for {
		start := r.pos
		op, err := step_instruction(r)
		if err != .None { return err }
		if depth == 0 && (op == 0x05 || op == 0x07 || op == 0x19 || op == 0x18 || op == 0x0B) {
			r.pos = start
			return .None
		}
		if op == 0x02 || op == 0x03 || op == 0x04 || op == 0x06 || op == 0x1F { depth += 1 }
		if op == 0x0B || op == 0x18 { depth -= 1 }
	}
}

@(private = "file")
vg_expand_locals :: proc(params, body: []u8, allocator := context.allocator) -> (types: [dynamic]string, n_params: int, err: Error) {
	types = make([dynamic]string, 0, 16, allocator)
	pr := reader_init(params)
	for pr.pos < len(params) {
		start := pr.pos
		skip_valtype(&pr) or_return
		append(&types, string(params[start:pr.pos]))
	}
	n_params = len(types)
	r := reader_init(body)
	groups := read_uleb32(&r) or_return
	for _ in 0 ..< groups {
		n := read_uleb32(&r) or_return
		start := r.pos
		skip_valtype(&r) or_return
		t := body[start:r.pos]
		if len(types) + int(n) > 1 << 20 { return types, 0, .Invalid_Type }
		for _ in 0 ..< n { append(&types, string(t)) }
	}
	return types, n_params, .None
}

@(private = "file")
match_i32_const :: proc(inst: []u8, op: u8, expected: u32) -> bool {
	if op != 0x41 || len(inst) < 2 { return false }
	r := reader_init(inst[1:])
	v, err := read_sleb32(&r)
	return err == .None && r.pos == len(inst) - 1 && u32(v) == expected
}

@(private = "file")
match_call_fn :: proc(inst: []u8, op: u8, expected_fn: u32) -> bool {
	if op != 0x10 || len(inst) < 2 { return false }
	r := reader_init(inst[1:])
	fi, err := read_uleb32(&r)
	return err == .None && r.pos == len(inst) - 1 && fi == expected_fn
}

@(private = "file")
read_local_op :: proc(inst: []u8, op: u8, expected_op: u8) -> (idx: u32, ok: bool) {
	if op != expected_op || len(inst) < 2 { return 0, false }
	r := reader_init(inst[1:])
	x, err := read_uleb32(&r)
	return x, err == .None && r.pos == len(inst) - 1
}

@(private = "file")
claim_scratch_local :: proc(idx: u32, expected_vtype: string, np: int, tb: []string, lrev: []u32, scratch: []bool) -> bool {
	if int(idx) < np || int(idx) >= len(tb) { return false }
	if tb[idx] != expected_vtype { return false }
	if lrev[idx] != VERIFY_UNSET { return false } // would alias a real local of body_a!
	scratch[idx] = true
	return true
}

// Expect `i32.const off; i32.const width; call spec.fn_guard_load` from `rb`.
@(private = "file")
consume_call_guard :: proc(rb: ^Reader, spec: ^Data_Guard_Spec, off, width: u32) -> bool {
	i1, o1, e1 := vg_next_inst(rb)
	if e1 != .None || !match_i32_const(i1, o1, off) { return false }
	i2, o2, e2 := vg_next_inst(rb)
	if e2 != .None || !match_i32_const(i2, o2, width) { return false }
	i3, o3, e3 := vg_next_inst(rb)
	if e3 != .None || !match_call_fn(i3, o3, spec.fn_guard_load) { return false }
	return true
}

// Expect the inline-filtered guard (see `Guard_Filter`): `local.tee $t; i32.const c; i32.sub;
// i32.const span; i32.lt_u; if; local.get $t; <canonical call guard>; drop; end; local.get $t`,
// with c and span recomputed here from the verified spec, and $t a fresh i32 scratch local.
@(private = "file")
consume_filtered_guard :: proc(rb: ^Reader, spec: ^Data_Guard_Spec, off, width: u32, np: int, tb: []string, lrev: []u32, scratch: []bool) -> bool {
	if spec.has_base_global { return false }
	c, span, ok := guard_filter_consts(Guard_Filter{enabled = true, dmin = spec.dmin, dmax = spec.dmax}, off, width)
	if !ok { return false }
	i0, o0, e0 := vg_next_inst(rb)
	t, okt := read_local_op(i0, o0, 0x22)
	if e0 != .None || !okt || !claim_scratch_local(t, "\x7F", np, tb, lrev, scratch) { return false }
	i1, o1, e1 := vg_next_inst(rb); if e1 != .None || !match_i32_const(i1, o1, c) { return false }
	i2, o2, e2 := vg_next_inst(rb); if e2 != .None || o2 != 0x6B || len(i2) != 1 { return false }
	i3, o3, e3 := vg_next_inst(rb); if e3 != .None || !match_i32_const(i3, o3, span) { return false }
	i4, o4, e4 := vg_next_inst(rb); if e4 != .None || o4 != 0x49 || len(i4) != 1 { return false }
	i5, o5, e5 := vg_next_inst(rb); if e5 != .None || o5 != 0x04 || len(i5) != 2 || i5[1] != 0x40 { return false }
	i6, o6, e6 := vg_next_inst(rb); t6, ok6 := read_local_op(i6, o6, 0x20); if e6 != .None || !ok6 || t6 != t { return false }
	if !consume_call_guard(rb, spec, off, width) { return false }
	i7, o7, e7 := vg_next_inst(rb); if e7 != .None || o7 != 0x1A || len(i7) != 1 { return false }
	i8, o8, e8 := vg_next_inst(rb); if e8 != .None || o8 != 0x0B || len(i8) != 1 { return false }
	i9, o9, e9 := vg_next_inst(rb); t9, ok9 := read_local_op(i9, o9, 0x20); if e9 != .None || !ok9 || t9 != t { return false }
	return true
}

// Verify a single shaken body `body_b` against original `body_a` under data guard `spec`.
// Every memory-0 load, SIMD load, atomic read/RMW/wait, and memory.copy(src_mem==0) in `body_a`
// must be immediately preceded in `body_b` by the exact canonical guard sequence calling
// `spec.fn_guard_load` with matching (offset, width) and scratch locals strictly disjoint from
// all original locals.
verify_guarded_body :: proc(
	spec:         ^Data_Guard_Spec,
	params:       []u8,
	body_a:       []u8,
	body_b:       []u8,
	user_data:    rawptr,
	same_inst:    Guard_Same_Inst_Proc,
	probe_hit_cb: Guard_Probe_Hit_Proc = nil,
) -> (
	guard_sites: int,
	reason:      string,
) {
	if spec == nil { return 0, "missing Data_Guard_Spec" }
	la, e1 := skip_locals(body_a)
	lb, e2 := skip_locals(body_b)
	if e1 != .None || e2 != .None { return 0, "bad body" }
	ta, np, e3 := vg_expand_locals(params, body_a, context.temp_allocator)
	tb, np_b, e4 := vg_expand_locals(params, body_b, context.temp_allocator)
	if e3 != .None || e4 != .None || np != np_b { return 0, "bad locals" }

	lmap := make([]u32, len(ta), context.temp_allocator)
	lrev := make([]u32, len(tb), context.temp_allocator)
	scratch := make([]bool, len(tb), context.temp_allocator)
	for &x in lmap { x = VERIFY_UNSET }
	for &x in lrev { x = VERIFY_UNSET }

	ra, rb := reader_init(body_a[la:]), reader_init(body_b[lb:])
	depth := 1
	for depth > 0 {
		pa := ra.pos
		pb := rb.pos
		ia, opa, ea := vg_next_inst(&ra)
		if ea != .None { return guard_sites, "truncated original body" }

		// Peek first instruction in shaken body to check for an inserted `unreachable` trap.
		ib, opb, eb := vg_next_inst(&rb)
		if eb != .None { return guard_sites, "truncated shaken body" }
		if opb == 0x00 && opa != 0x00 {
			if probe_hit_cb != nil { probe_hit_cb(user_data, ia, opa, ib, pa) }
			ra.pos = pa
			if vg_skip_arm(&ra) != .None || vg_skip_arm(&rb) != .None {
				return guard_sites, "truncated body after inserted trap"
			}
			continue
		}

		// Check if `ia` reads memory 0 — if so, REQUIRE the canonical guard right before it!
		info, bad := classify_mem0_read(ia)
		if bad { return guard_sites, "unsupported memarg on memory read" }

		if info.kind != .None {
			rb.pos = pb // rewind to consume the full guard sequence
			switch info.kind {
			case .None:
			case .Simple:
				if !consume_call_guard(&rb, spec, info.offset, info.width) {
					rb.pos = pb
					if !consume_filtered_guard(&rb, spec, info.offset, info.width, np, tb[:], lrev, scratch) {
						return guard_sites, fmt.tprintf("unguarded or malformed load guard before opcode 0x%02x (off=%d w=%d)", opa, info.offset, info.width)
					}
				}
			case .V128_Lane, .Rmw_I32, .Rmw_I64:
				vt := "\x7B" if info.kind == .V128_Lane else ("\x7F" if info.kind == .Rmw_I32 else "\x7E")
				s1, o1, e_1 := vg_next_inst(&rb)
				loc, ok1 := read_local_op(s1, o1, 0x21)
				if e_1 != .None || !ok1 || !claim_scratch_local(loc, vt, np, tb[:], lrev, scratch) {
					return guard_sites, "malformed scratch save before multi-operand load"
				}
				if !consume_call_guard(&rb, spec, info.offset, info.width) {
					return guard_sites, "malformed guard call before multi-operand load"
				}
				g1, o2, e_2 := vg_next_inst(&rb)
				loc2, ok2 := read_local_op(g1, o2, 0x20)
				if e_2 != .None || !ok2 || loc2 != loc {
					return guard_sites, "malformed scratch restore before multi-operand load"
				}
			case .Wait32, .Wait64, .Cmpxchg_I32, .Cmpxchg_I64:
				vt_top := "\x7E" if (info.kind == .Wait32 || info.kind == .Wait64 || info.kind == .Cmpxchg_I64) else "\x7F"
				vt_mid := "\x7E" if (info.kind == .Wait64 || info.kind == .Cmpxchg_I64) else "\x7F"
				s_top, ot, e_t := vg_next_inst(&rb)
				l_top, ok_t := read_local_op(s_top, ot, 0x21)
				s_mid, om, e_m := vg_next_inst(&rb)
				l_mid, ok_m := read_local_op(s_mid, om, 0x21)
				if e_t != .None || e_m != .None || !ok_t || !ok_m || l_top == l_mid ||
				   !claim_scratch_local(l_top, vt_top, np, tb[:], lrev, scratch) ||
				   !claim_scratch_local(l_mid, vt_mid, np, tb[:], lrev, scratch) {
					return guard_sites, "malformed 2-operand scratch save before atomic read"
				}
				if !consume_call_guard(&rb, spec, info.offset, info.width) {
					return guard_sites, "malformed guard call before atomic read"
				}
				g_mid, om2, e_m2 := vg_next_inst(&rb)
				l_mid2, ok_m2 := read_local_op(g_mid, om2, 0x20)
				g_top, ot2, e_t2 := vg_next_inst(&rb)
				l_top2, ok_t2 := read_local_op(g_top, ot2, 0x20)
				if e_m2 != .None || e_t2 != .None || !ok_m2 || !ok_t2 || l_mid2 != l_mid || l_top2 != l_top {
					return guard_sites, "malformed 2-operand scratch restore before atomic read"
				}
			case .Memory_Copy:
				// local.set $len; i32.const 0; local.get $len; call $guard_load; local.get $len
				s_len, o_s, e_s := vg_next_inst(&rb)
				l_len, ok_s := read_local_op(s_len, o_s, 0x21)
				if e_s != .None || !ok_s || !claim_scratch_local(l_len, "\x7F", np, tb[:], lrev, scratch) {
					return guard_sites, "malformed scratch save before memory.copy"
				}
				ic0, oc0, e_c0 := vg_next_inst(&rb)
				if e_c0 != .None || !match_i32_const(ic0, oc0, 0) {
					return guard_sites, "memory.copy guard missing offset 0"
				}
				gl1, ogl1, e_g1 := vg_next_inst(&rb)
				ll1, ok_g1 := read_local_op(gl1, ogl1, 0x20)
				if e_g1 != .None || !ok_g1 || ll1 != l_len {
					return guard_sites, "memory.copy guard missing len argument"
				}
				icall, ocall, e_call := vg_next_inst(&rb)
				if e_call != .None || !match_call_fn(icall, ocall, spec.fn_guard_load) {
					return guard_sites, "memory.copy guard missing call to guard_load"
				}
				gl2, ogl2, e_g2 := vg_next_inst(&rb)
				ll2, ok_g2 := read_local_op(gl2, ogl2, 0x20)
				if e_g2 != .None || !ok_g2 || ll2 != l_len {
					return guard_sites, "memory.copy guard missing len restore"
				}
			}

			// Now consume the actual load/copy instruction and verify it matches `ia`!
			ib_load, _, e_ld := vg_next_inst(&rb)
			if e_ld != .None || !same_inst(user_data, ia, opa, ib_load) {
				return guard_sites, fmt.tprintf("guarded load instruction changed (% x -> % x)", ia, ib_load)
			}
			if probe_hit_cb != nil { probe_hit_cb(user_data, ia, opa, rb.data[pb:rb.pos], pa) }
			guard_sites += 1
			continue
		}

		// Non-load instruction: handle local.get/set/tee (with scratch disjointness!) or same_inst.
		if opa == opb && (opa == 0x20 || opa == 0x21 || opa == 0x22) {
			r1, r2 := reader_init(ia[1:]), reader_init(ib[1:])
			x, x_err := read_uleb32(&r1)
			y, y_err := read_uleb32(&r2)
			if x_err != .None || y_err != .None || int(x) >= len(ta) || int(y) >= len(tb) {
				return guard_sites, "bad local index"
			}
			if scratch[y] {
				return guard_sites, fmt.tprintf("original local %d aliases guard scratch local %d", x, y)
			}
			if ta[x] != tb[y] || (int(x) < np) != (int(y) < np) || (int(x) < np && x != y) {
				return guard_sites, fmt.tprintf("local %d -> %d changes type or parameter", x, y)
			}
			if lmap[x] == VERIFY_UNSET && lrev[y] == VERIFY_UNSET { lmap[x] = y; lrev[y] = x }
			if lmap[x] != y || lrev[y] != x {
				return guard_sites, fmt.tprintf("local %d renamed inconsistently", x)
			}
			continue
		}

		if probe_hit_cb != nil { probe_hit_cb(user_data, ia, opa, ib, pa) }
		if same_inst(user_data, ia, opa, ib) {
			if opa == 0x02 || opa == 0x03 || opa == 0x04 || opa == 0x06 || opa == 0x1F { depth += 1 }
			if opa == 0x0B || opa == 0x18 { depth -= 1 }
			if !vg_is_terminator(opa) { continue }
		} else {
			return guard_sites, fmt.tprintf("instruction changed beyond renaming (% x -> % x)", ia, ib)
		}
		if vg_skip_arm(&ra) != .None || vg_skip_arm(&rb) != .None {
			return guard_sites, "truncated body"
		}
	}
	if ra.pos != len(ra.data) || rb.pos != len(rb.data) {
		return guard_sites, "trailing bytes after end"
	}
	return guard_sites, ""
}
