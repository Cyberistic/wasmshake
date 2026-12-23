package wasm

import "core:bytes"

// Fail-stop guarded data pruning (`--gc-data-profile=guarded`).
//
// Zeroes untouched .data blocks in memory 0 like `--gc-data-profile`, AND rewrites every
// memory-0 load / SIMD load / atomic read-RMW-wait / memory.copy(src_mem==0) in kept code to
// trap (`unreachable`) if the effective byte range [base + offset, base + offset + width)
// overlaps any pruned block.
//
// Zero linear memory overhead and zero extra globals: the pruned-block bitmap is encoded as
// `i64.const` literals in a pure O(1) `br_table` helper `$__ws_guard_word(word_idx) -> i64`,
// called from `$__ws_guard_load(base, offset, width) -> base` after a 1-branch fast path that
// skips all stack/heap loads outside [dmin, dmax).

Mem_Read_Kind :: enum u8 {
	None = 0,
	Simple,      // [addr: i32] -> [val] (scalar/SIMD/atomic loads; 0 scratch locals)
	V128_Lane,   // [addr: i32, vec: v128] -> [v128]
	Rmw_I32,     // [addr: i32, val: i32] -> [i32]
	Rmw_I64,     // [addr: i32, val: i64] -> [i64]
	Wait32,      // [addr: i32, exp: i32, timeout: i64] -> [i32]
	Wait64,      // [addr: i32, exp: i64, timeout: i64] -> [i32]
	Cmpxchg_I32, // [addr: i32, exp: i32, rep: i32] -> [i32]
	Cmpxchg_I64, // [addr: i32, exp: i64, rep: i64] -> [i64]
	Memory_Copy, // [dst: i32, src: i32, len: i32] -> [] (src_mem == 0)
}

Mem_Read_Info :: struct {
	kind:   Mem_Read_Kind,
	offset: u32,
	width:  u32, // exact byte width for fixed-width loads; 0 for Memory_Copy (runtime len)
}

// Classify any Wasm instruction that reads bytes from linear memory 0.
// `inst` is the full encoded instruction slice (opcode + immediates).
classify_mem0_read :: proc(inst: []u8) -> (info: Mem_Read_Info, bad_memarg: bool) {
	if len(inst) == 0 { return {}, false }
	op := inst[0]
	imm := inst[1:]

	switch op {
	case 0x28 ..= 0x35: // core scalar loads
		r := reader_init(imm)
		ma, err := read_memarg(&r)
		if err != .None { return {}, true }
		if ma.mem_idx != 0 { return {}, false }
		if ma.offset > 0xFFFFFFFF { return {}, true }
		w: u32 = 0
		switch op {
		case 0x28, 0x2A, 0x34, 0x35: w = 4
		case 0x29, 0x2B:             w = 8
		case 0x2C, 0x2D, 0x30, 0x31: w = 1
		case 0x2E, 0x2F, 0x32, 0x33: w = 2
		}
		return Mem_Read_Info{kind = .Simple, offset = u32(ma.offset), width = w}, false

	case 0xFC: // bulk memory
		r := reader_init(imm)
		sub, err := read_uleb32(&r)
		if err != .None { return {}, true }
		if sub == 10 { // memory.copy dst_mem src_mem
			_, e1 := read_uleb32(&r)
			src_m, e2 := read_uleb32(&r)
			if e1 != .None || e2 != .None { return {}, true }
			if src_m == 0 {
				return Mem_Read_Info{kind = .Memory_Copy}, false
			}
		}

	case 0xFD: // SIMD v128 loads
		r := reader_init(imm)
		sub, err := read_uleb32(&r)
		if err != .None { return {}, true }
		switch sub {
		case 0x00 ..= 0x0A, 0x5C, 0x5D:
			ma, e := read_memarg(&r)
			if e != .None { return {}, true }
			if ma.mem_idx != 0 { return {}, false }
			if ma.offset > 0xFFFFFFFF { return {}, true }
			w: u32 = 0
			switch sub {
			case 0x00:         w = 16
			case 0x01 ..= 0x06: w = 8
			case 0x07:         w = 1
			case 0x08:         w = 2
			case 0x09, 0x5C:   w = 4
			case 0x0A, 0x5D:   w = 8
			}
			return Mem_Read_Info{kind = .Simple, offset = u32(ma.offset), width = w}, false
		case 0x54 ..= 0x57: // v128.load{8,16,32,64}_lane
			ma, e := read_memarg(&r)
			if e != .None { return {}, true }
			if ma.mem_idx != 0 { return {}, false }
			if ma.offset > 0xFFFFFFFF { return {}, true }
			w: u32 = 1 << u32(sub - 0x54)
			return Mem_Read_Info{kind = .V128_Lane, offset = u32(ma.offset), width = w}, false
		}

	case 0xFE: // Threads / Atomics
		r := reader_init(imm)
		sub, err := read_uleb32(&r)
		if err != .None { return {}, true }
		if sub == 0x03 || sub == 0x00 { return {}, false } // atomic.fence, memory.atomic.notify
		if sub >= 0x17 && sub <= 0x1D { return {}, false } // atomic.store* (write-only)
		ma, e := read_memarg(&r)
		if e != .None { return {}, true }
		if ma.mem_idx != 0 { return {}, false }
		if ma.offset > 0xFFFFFFFF { return {}, true }
		off := u32(ma.offset)

		switch sub {
		case 0x01: // memory.atomic.wait32
			return Mem_Read_Info{kind = .Wait32, offset = off, width = 4}, false
		case 0x02: // memory.atomic.wait64
			return Mem_Read_Info{kind = .Wait64, offset = off, width = 8}, false
		case 0x10: return Mem_Read_Info{kind = .Simple, offset = off, width = 4}, false
		case 0x11: return Mem_Read_Info{kind = .Simple, offset = off, width = 8}, false
		case 0x12: return Mem_Read_Info{kind = .Simple, offset = off, width = 1}, false
		case 0x13: return Mem_Read_Info{kind = .Simple, offset = off, width = 2}, false
		case 0x14: return Mem_Read_Info{kind = .Simple, offset = off, width = 1}, false
		case 0x15: return Mem_Read_Info{kind = .Simple, offset = off, width = 2}, false
		case 0x16: return Mem_Read_Info{kind = .Simple, offset = off, width = 4}, false
		case 0x1E ..= 0x47: // atomic.rmw.* (stride-7)
			widths := [7]u32{4, 8, 1, 2, 1, 2, 4}
			rel := (sub - 0x1E) % 7
			k: Mem_Read_Kind = .Rmw_I32 if (rel == 0 || rel == 2 || rel == 3) else .Rmw_I64
			return Mem_Read_Info{kind = k, offset = off, width = widths[rel]}, false
		case 0x48 ..= 0x4E: // atomic.rmw*.cmpxchg (stride-7)
			widths := [7]u32{4, 8, 1, 2, 1, 2, 4}
			rel := sub - 0x48
			k: Mem_Read_Kind = .Cmpxchg_I32 if (rel == 0 || rel == 2 || rel == 3) else .Cmpxchg_I64
			return Mem_Read_Info{kind = k, offset = off, width = widths[rel]}, false
		}
	}
	return {}, false
}

// Emit canonical `(word_idx: i32) -> i64` returning `words[word_idx]` (0 if OOB).
// Pure function: zero linear memory, zero globals.
emit_guard_word_fn :: proc(words: []u64, allocator := context.allocator) -> []u8 {
	n_words := len(words)
	b := make([dynamic]u8, 0, max(n_words * 14 + 32, 32), allocator)
	write_byte(&b, 0x00) // 0 local decl groups

	if n_words == 0 {
		write_byte(&b, 0x42); write_sleb64(&b, 0)
		write_byte(&b, 0x0B)
		return b[:]
	}
	if n_words == 1 {
		write_byte(&b, 0x42); write_sleb64(&b, i64(words[0]))
		write_byte(&b, 0x0B)
		return b[:]
	}

	if n_words <= 64 {
		write_byte(&b, 0x02); write_byte(&b, 0x40) // block $oob
		for _ in 0 ..< n_words {
			write_byte(&b, 0x02); write_byte(&b, 0x40)
		}
		write_byte(&b, 0x20); write_uleb32(&b, 0) // local.get 0
		write_byte(&b, 0x0E)                      // br_table
		write_uleb32(&b, u32(n_words))
		for j in 0 ..< n_words { write_uleb32(&b, u32(j)) }
		write_uleb32(&b, u32(n_words)) // default -> $oob
		for j in 0 ..< n_words {
			write_byte(&b, 0x0B) // end block j
			write_byte(&b, 0x42); write_sleb64(&b, i64(words[j]))
			write_byte(&b, 0x0F) // return
		}
		write_byte(&b, 0x0B) // end $oob
	} else {
		CHUNK :: 64
		n_chunks := (n_words + CHUNK - 1) / CHUNK
		write_byte(&b, 0x02); write_byte(&b, 0x40) // block $outer_oob
		for _ in 0 ..< n_chunks {
			write_byte(&b, 0x02); write_byte(&b, 0x40)
		}
		write_byte(&b, 0x20); write_uleb32(&b, 0)
		write_byte(&b, 0x41); write_sleb32(&b, 6)
		write_byte(&b, 0x76) // i32.shr_u
		write_byte(&b, 0x0E) // br_table
		write_uleb32(&b, u32(n_chunks))
		for c in 0 ..< n_chunks { write_uleb32(&b, u32(c)) }
		write_uleb32(&b, u32(n_chunks)) // default -> $outer_oob
		for c in 0 ..< n_chunks {
			write_byte(&b, 0x0B) // end outer block c
			start_w := c * CHUNK
			cnt := min(CHUNK, n_words - start_w)
			write_byte(&b, 0x02); write_byte(&b, 0x40) // block $oob
			for _ in 0 ..< cnt {
				write_byte(&b, 0x02); write_byte(&b, 0x40)
			}
			write_byte(&b, 0x20); write_uleb32(&b, 0)
			write_byte(&b, 0x41); write_sleb32(&b, 63)
			write_byte(&b, 0x71) // i32.and
			write_byte(&b, 0x0E) // br_table
			write_uleb32(&b, u32(cnt))
			for j in 0 ..< cnt { write_uleb32(&b, u32(j)) }
			write_uleb32(&b, u32(cnt)) // default -> $oob
			for j in 0 ..< cnt {
				write_byte(&b, 0x0B) // end block j
				write_byte(&b, 0x42); write_sleb64(&b, i64(words[start_w + j]))
				write_byte(&b, 0x0F) // return
			}
			write_byte(&b, 0x0B) // end $oob
			write_byte(&b, 0x42); write_sleb64(&b, 0)
			write_byte(&b, 0x0F) // return 0
		}
		write_byte(&b, 0x0B) // end $outer_oob
	}
	write_byte(&b, 0x42); write_sleb64(&b, 0) // out-of-range fallback
	write_byte(&b, 0x0B)
	return b[:]
}

// Emit canonical `$__ws_guard_load(base: i32, off: i32, width: i32) -> (base: i32)`.
// Traps (`unreachable`) iff [u64(base)+u64(off), u64(base)+u64(off)+u64(width)) overlaps any
// pruned block in [dmin, dmax) according to `fn_guard_word`. Otherwise returns `base`.
// When `has_base_global` is true, `dmin` is relative to `u64(global.get base_gidx)`.
emit_guard_load_fn :: proc(
	dmin:            u64,
	dmax:            u64,
	shift:           u32,
	n_blocks:        u32,
	fn_guard_word:   u32,
	has_base_global: bool = false,
	base_gidx:       u32  = 0,
	allocator := context.allocator,
) -> []u8 {
	b := make([dynamic]u8, 0, 200, allocator)

	// Locals:
	//   param 0 = base (i32), param 1 = off (i32), param 2 = width (i32)
	//   local 3 = ea (i64),   local 4 = end (i64)
	//   local 5 = b (i32),    local 6 = b_hi (i32)
	//   if has_base_global: local 7 = dmin64 (i64), local 8 = dmax64 (i64)
	if has_base_global {
		write_uleb32(&b, 3)
		write_uleb32(&b, 2); write_byte(&b, 0x7E) // 3, 4: i64
		write_uleb32(&b, 2); write_byte(&b, 0x7F) // 5, 6: i32
		write_uleb32(&b, 2); write_byte(&b, 0x7E) // 7, 8: i64
		// local 7 = u64(global.get base_gidx) + dmin
		write_byte(&b, 0x23); write_uleb32(&b, base_gidx)
		write_byte(&b, 0xAD) // i64.extend_i32_u
		if dmin != 0 {
			write_byte(&b, 0x42); write_sleb64(&b, i64(dmin))
			write_byte(&b, 0x7C) // i64.add
		}
		write_byte(&b, 0x22); write_uleb32(&b, 7) // local.tee 7
		write_byte(&b, 0x42); write_sleb64(&b, i64(dmax - dmin))
		write_byte(&b, 0x7C) // i64.add
		write_byte(&b, 0x21); write_uleb32(&b, 8) // local.set 8
	} else {
		write_uleb32(&b, 2)
		write_uleb32(&b, 2); write_byte(&b, 0x7E) // 3, 4: i64
		write_uleb32(&b, 2); write_byte(&b, 0x7F) // 5, 6: i32
	}

	emit_dmin :: proc(b: ^[dynamic]u8, has_bg: bool, dmin: u64) {
		if has_bg {
			write_byte(b, 0x20); write_uleb32(b, 7)
		} else {
			write_byte(b, 0x42); write_sleb64(b, i64(dmin))
		}
	}
	emit_dmax :: proc(b: ^[dynamic]u8, has_bg: bool, dmax: u64) {
		if has_bg {
			write_byte(b, 0x20); write_uleb32(b, 8)
		} else {
			write_byte(b, 0x42); write_sleb64(b, i64(dmax))
		}
	}

	// ea = u64(base) + u64(off)
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0xAD) // i64.extend_i32_u
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0xAD) // i64.extend_i32_u
	write_byte(&b, 0x7C) // i64.add
	write_byte(&b, 0x22); write_uleb32(&b, 3) // local.tee 3 (ea)

	// Fast path 1 (stack/heap loads): if ea >= dmax -> return base
	emit_dmax(&b, has_base_global, dmax)
	write_byte(&b, 0x5A) // i64.ge_u
	write_byte(&b, 0x04); write_byte(&b, 0x40) // if
	write_byte(&b, 0x20); write_uleb32(&b, 0)  // local.get 0
	write_byte(&b, 0x0F)                       // return
	write_byte(&b, 0x0B)                       // end

	// Zero-length guard (for memory.copy with len == 0): if width == 0 -> return base
	write_byte(&b, 0x20); write_uleb32(&b, 2)
	write_byte(&b, 0x45) // i32.eqz
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)

	// end = ea + u64(width)
	write_byte(&b, 0x20); write_uleb32(&b, 3)
	write_byte(&b, 0x20); write_uleb32(&b, 2)
	write_byte(&b, 0xAD) // i64.extend_i32_u
	write_byte(&b, 0x7C) // i64.add
	write_byte(&b, 0x22); write_uleb32(&b, 4) // local.tee 4 (end)

	// Fast path 2: if end <= dmin -> return base
	emit_dmin(&b, has_base_global, dmin)
	write_byte(&b, 0x58) // i64.le_u
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)

	// b = ea > dmin ? i32((ea - dmin) >> shift) : 0
	write_byte(&b, 0x20); write_uleb32(&b, 3)
	emit_dmin(&b, has_base_global, dmin)
	write_byte(&b, 0x56) // i64.gt_u
	write_byte(&b, 0x04); write_byte(&b, 0x7F) // if (result i32)
	write_byte(&b, 0x20); write_uleb32(&b, 3)
	emit_dmin(&b, has_base_global, dmin)
	write_byte(&b, 0x7D) // i64.sub
	write_byte(&b, 0x42); write_sleb64(&b, i64(shift))
	write_byte(&b, 0x88) // i64.shr_u
	write_byte(&b, 0xA7) // i32.wrap_i64
	write_byte(&b, 0x05) // else
	write_byte(&b, 0x41); write_sleb32(&b, 0)
	write_byte(&b, 0x0B) // end
	write_byte(&b, 0x21); write_uleb32(&b, 5) // local.set 5 (b)

	// b_hi = end >= dmax ? (n_blocks - 1) : i32(((end - 1) - dmin) >> shift)
	write_byte(&b, 0x20); write_uleb32(&b, 4)
	emit_dmax(&b, has_base_global, dmax)
	write_byte(&b, 0x5A) // i64.ge_u
	write_byte(&b, 0x04); write_byte(&b, 0x7F) // if (result i32)
	write_byte(&b, 0x41); write_sleb32(&b, i32(n_blocks - 1))
	write_byte(&b, 0x05) // else
	write_byte(&b, 0x20); write_uleb32(&b, 4)
	write_byte(&b, 0x42); write_sleb64(&b, 1)
	write_byte(&b, 0x7D) // i64.sub
	emit_dmin(&b, has_base_global, dmin)
	write_byte(&b, 0x7D) // i64.sub
	write_byte(&b, 0x42); write_sleb64(&b, i64(shift))
	write_byte(&b, 0x88) // i64.shr_u
	write_byte(&b, 0xA7) // i32.wrap_i64
	write_byte(&b, 0x0B) // end
	write_byte(&b, 0x21); write_uleb32(&b, 6) // local.set 6 (b_hi)

	// loop $L: check bit b in fn_guard_word(b >> 6)
	write_byte(&b, 0x03); write_byte(&b, 0x40) // loop
	write_byte(&b, 0x20); write_uleb32(&b, 5)
	write_byte(&b, 0x41); write_sleb32(&b, 6)
	write_byte(&b, 0x76) // i32.shr_u
	write_byte(&b, 0x10); write_uleb32(&b, fn_guard_word)
	write_byte(&b, 0x20); write_uleb32(&b, 5)
	write_byte(&b, 0x41); write_sleb32(&b, 63)
	write_byte(&b, 0x71) // i32.and
	write_byte(&b, 0xAD) // i64.extend_i32_u
	write_byte(&b, 0x88) // i64.shr_u
	write_byte(&b, 0x42); write_sleb64(&b, 1)
	write_byte(&b, 0x83) // i64.and
	write_byte(&b, 0xA7) // i32.wrap_i64
	write_byte(&b, 0x04); write_byte(&b, 0x40) // if
	write_byte(&b, 0x00)                       // unreachable
	write_byte(&b, 0x0B)                       // end
	write_byte(&b, 0x20); write_uleb32(&b, 5)
	write_byte(&b, 0x20); write_uleb32(&b, 6)
	write_byte(&b, 0x49) // i32.lt_u
	write_byte(&b, 0x04); write_byte(&b, 0x40) // if
	write_byte(&b, 0x20); write_uleb32(&b, 5)
	write_byte(&b, 0x41); write_sleb32(&b, 1)
	write_byte(&b, 0x6A) // i32.add
	write_byte(&b, 0x21); write_uleb32(&b, 5)
	write_byte(&b, 0x0C); write_uleb32(&b, 1) // br 1 (continue loop)
	write_byte(&b, 0x0B)                      // end if
	write_byte(&b, 0x0B)                      // end loop

	write_byte(&b, 0x20); write_uleb32(&b, 0) // return base
	write_byte(&b, 0x0B)                      // end func
	return b[:]
}

// Inline range filter for plain loads: call the exact guard only when the read can overlap the
// guarded region. A read [ea, ea + width) overlaps [dmin, dmax) iff lo <= ea < dmax, with
// lo = max(0, dmin - width + 1). Then ea < dmax <= 2^32, so `base - (lo - off)` (i32, wrapping)
// equals ea - lo exactly and is < span = dmax - lo: every overlapping read reaches the guard.
// Non-overlapping reads may also reach it (harmless: the guard is exact). Only for a static
// region (no base global) that fits in 32 bits.
Guard_Filter :: struct {
	enabled: bool,
	dmin:    u64,
	dmax:    u64,
}

guard_filter_consts :: proc(f: Guard_Filter, off, width: u32) -> (c: u32, span: u32, ok: bool) {
	if !f.enabled || width == 0 || f.dmax > 1 << 32 || f.dmin >= f.dmax { return 0, 0, false }
	lo: u64 = f.dmin - u64(width) + 1 if f.dmin >= u64(width) - 1 else 0
	return u32((lo - u64(off)) & 0xFFFF_FFFF), u32(f.dmax - lo), true
}

// Rewrite a single function body to insert `call $fn_guard_load` immediately before every
// memory-0 load, SIMD load, atomic read/RMW/wait, and memory.copy (src_mem == 0).
// Returns (new_body, sites_guarded, err). If sites_guarded == 0, returns a cloned copy (or nil if unchanged).
insert_data_guards_body :: proc(
	body:          []u8,
	n_params:      u32,
	fn_guard_load: u32,
	filter:        Guard_Filter = {},
	allocator := context.allocator,
) -> (
	out:   []u8,
	sites: int,
	err:   Error,
) {
	// Parse local declarations to know existing local count.
	r := reader_init(body)
	n_groups := read_uleb32(&r) or_return
	Local_Group :: struct { count: u32, vtype: []u8 }
	groups := make([dynamic]Local_Group, 0, int(n_groups))
	defer delete(groups)
	total_locals := n_params
	for _ in 0 ..< n_groups {
		cnt := read_uleb32(&r) or_return
		vt_start := r.pos
		skip_valtype(&r) or_return
		append(&groups, Local_Group{count = cnt, vtype = body[vt_start:r.pos]})
		total_locals += cnt
	}
	expr_start := r.pos

	// Pass 1: count guard sites and scratch locals needed.
	need_i32 := 0
	need_i64 := 0
	need_v128 := 0
	scan := reader_init(body[expr_start:])
	for scan.pos < len(scan.data) {
		istart := scan.pos
		_, serr := step_instruction(&scan)
		if serr != .None { return nil, 0, serr }
		info, bad := classify_mem0_read(scan.data[istart:scan.pos])
		if bad { return nil, 0, .Unsupported_Opcode }
		if info.kind == .None { continue }
		sites += 1
		switch info.kind {
		case .None:
		case .Simple:      if _, _, fok := guard_filter_consts(filter, info.offset, info.width); fok { need_i32 = max(need_i32, 1) }
		case .V128_Lane:   need_v128 = max(need_v128, 1)
		case .Rmw_I32:     need_i32 = max(need_i32, 1)
		case .Rmw_I64:     need_i64 = max(need_i64, 1)
		case .Wait32:      need_i32 = max(need_i32, 1); need_i64 = max(need_i64, 1)
		case .Wait64:      need_i64 = max(need_i64, 2)
		case .Cmpxchg_I32: need_i32 = max(need_i32, 2)
		case .Cmpxchg_I64: need_i64 = max(need_i64, 2)
		case .Memory_Copy: need_i32 = max(need_i32, 1)
		}
	}
	if sites == 0 {
		return nil, 0, .None
	}

	// Assign scratch local indices right after existing locals.
	next_loc := total_locals
	l_i32_0, l_i32_1: u32
	l_i64_0, l_i64_1: u32
	l_v128: u32
	extra_groups := 0
	if need_i32 > 0 {
		l_i32_0 = next_loc
		l_i32_1 = next_loc + 1
		next_loc += u32(need_i32)
		extra_groups += 1
	}
	if need_i64 > 0 {
		l_i64_0 = next_loc
		l_i64_1 = next_loc + 1
		next_loc += u32(need_i64)
		extra_groups += 1
	}
	if need_v128 > 0 {
		l_v128 = next_loc
		next_loc += u32(need_v128)
		extra_groups += 1
	}

	// Pass 2: emit local declarations + guarded instruction stream.
	buf := make([dynamic]u8, 0, len(body) + sites * 10 + 16, allocator)
	write_uleb32(&buf, u32(len(groups) + extra_groups))
	for g in groups {
		write_uleb32(&buf, g.count)
		write_bytes(&buf, g.vtype)
	}
	if need_i32 > 0  { write_uleb32(&buf, u32(need_i32));  write_byte(&buf, 0x7F) }
	if need_i64 > 0  { write_uleb32(&buf, u32(need_i64));  write_byte(&buf, 0x7E) }
	if need_v128 > 0 { write_uleb32(&buf, u32(need_v128)); write_byte(&buf, 0x7B) }

	emit_call_guard :: proc(buf: ^[dynamic]u8, off, width, fn_guard_load: u32) {
		write_byte(buf, 0x41); write_sleb32(buf, i32(off))
		write_byte(buf, 0x41); write_sleb32(buf, i32(width))
		write_byte(buf, 0x10); write_uleb32(buf, fn_guard_load)
	}

	rw := reader_init(body[expr_start:])
	for rw.pos < len(rw.data) {
		istart := rw.pos
		_, serr := step_instruction(&rw)
		if serr != .None { delete(buf); return nil, 0, serr }
		inst := rw.data[istart:rw.pos]
		info, _ := classify_mem0_read(inst)
		switch info.kind {
		case .None:
			// unchanged
		case .Simple:
			// [addr] -> [addr]
			if c, span, fok := guard_filter_consts(filter, info.offset, info.width); fok {
				// local.tee $t; i32.const c; i32.sub; i32.const span; i32.lt_u;
				// if; local.get $t; <call guard>; drop; end; local.get $t
				write_byte(&buf, 0x22); write_uleb32(&buf, l_i32_0)
				write_byte(&buf, 0x41); write_sleb32(&buf, i32(c))
				write_byte(&buf, 0x6B)
				write_byte(&buf, 0x41); write_sleb32(&buf, i32(span))
				write_byte(&buf, 0x49)
				write_byte(&buf, 0x04); write_byte(&buf, 0x40)
				write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_0)
				emit_call_guard(&buf, info.offset, info.width, fn_guard_load)
				write_byte(&buf, 0x1A)
				write_byte(&buf, 0x0B)
				write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_0)
			} else {
				emit_call_guard(&buf, info.offset, info.width, fn_guard_load)
			}
		case .V128_Lane:
			// [addr, vec] -> save vec, guard addr, restore vec
			write_byte(&buf, 0x21); write_uleb32(&buf, l_v128)
			emit_call_guard(&buf, info.offset, info.width, fn_guard_load)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_v128)
		case .Rmw_I32:
			write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_0)
			emit_call_guard(&buf, info.offset, info.width, fn_guard_load)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_0)
		case .Rmw_I64:
			write_byte(&buf, 0x21); write_uleb32(&buf, l_i64_0)
			emit_call_guard(&buf, info.offset, info.width, fn_guard_load)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_i64_0)
		case .Wait32:
			// [addr, exp:i32, timeout:i64]
			write_byte(&buf, 0x21); write_uleb32(&buf, l_i64_0)
			write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_0)
			emit_call_guard(&buf, info.offset, info.width, fn_guard_load)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_0)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_i64_0)
		case .Wait64:
			// [addr, exp:i64, timeout:i64]
			write_byte(&buf, 0x21); write_uleb32(&buf, l_i64_1)
			write_byte(&buf, 0x21); write_uleb32(&buf, l_i64_0)
			emit_call_guard(&buf, info.offset, info.width, fn_guard_load)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_i64_0)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_i64_1)
		case .Cmpxchg_I32:
			// [addr, exp:i32, rep:i32]
			write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_1)
			write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_0)
			emit_call_guard(&buf, info.offset, info.width, fn_guard_load)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_0)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_1)
		case .Cmpxchg_I64:
			// [addr, exp:i64, rep:i64]
			write_byte(&buf, 0x21); write_uleb32(&buf, l_i64_1)
			write_byte(&buf, 0x21); write_uleb32(&buf, l_i64_0)
			emit_call_guard(&buf, info.offset, info.width, fn_guard_load)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_i64_0)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_i64_1)
		case .Memory_Copy:
			// [dst, src, len] -> save len, call guard_load(src, 0, len) -> src, restore len
			write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_0)
			write_byte(&buf, 0x41); write_sleb32(&buf, 0)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_0)
			write_byte(&buf, 0x10); write_uleb32(&buf, fn_guard_load)
			write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_0)
		}
		write_bytes(&buf, inst)
	}
	return buf[:], sites, .None
}

// Helper: find or append an exact canonical Func_Type in a type list (used when appending guard helpers).
find_or_append_func_type :: proc(types: ^[dynamic]Func_Type, raw, params, results: []u8) -> u32 {
	for t, i in types {
		if bytes.equal(t.raw, raw) {
			return u32(i)
		}
	}
	idx := u32(len(types))
	append(types, Func_Type{raw = raw, params = params, results = results})
	return idx
}

// Track which blocks in [data_min, data_min + n_blocks * block_size) actually had >= 1 non-zero byte zeroed,
// and update `max_pruned_end` to the exclusive upper byte address of any zeroed byte so the guard never spills into .bss.
zero_untouched_segment_tracked :: proc(
	seg_bytes:      []u8,
	seg_addr:       u32,
	data_min:       u32,
	block_size:     u32,
	hot_blocks:     []bool,
	pruned_mask:    []bool,
	max_pruned_end: ^u64,
	allocator := context.allocator,
) -> (
	out:    []u8,
	zeroed: int,
) {
	out = make([]u8, len(seg_bytes), allocator)
	copy(out, seg_bytes)
	if block_size == 0 || len(hot_blocks) == 0 {
		return out, 0
	}
	for i in 0 ..< len(out) {
		if out[i] == 0 { continue }
		addr := seg_addr + u32(i)
		if addr < data_min { continue }
		blk := (addr - data_min) / block_size
		if int(blk) < len(hot_blocks) && !hot_blocks[blk] {
			out[i] = 0
			zeroed += 1
			if int(blk) < len(pruned_mask) {
				pruned_mask[blk] = true
			}
			end_byte := u64(addr) + 1
			if max_pruned_end != nil && end_byte > max_pruned_end^ {
				max_pruned_end^ = end_byte
			}
		}
	}
	return out, zeroed
}
