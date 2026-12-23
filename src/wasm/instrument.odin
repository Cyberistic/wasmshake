package wasm

import "core:bytes"
import "core:strings"

// Zero-source WebAssembly binary instrumentation for v0.4.0 profile-guided tree-shaking:
//   1. Function-level execution bitmask (always on): ceil(N / 64) mutable i64 globals
//   2. Optional Pass A (`--trace-data`): linear-memory .data read/write/memcpy block tracing
//      covering both active memory-0 segments and Emscripten constant start-init passive segments
//   3. Optional Pass B (`--trace-blocks`): basic-block / branch / switch-arm execution tracing
//      using the exact same `find_block_sites` enumeration as `shake --prune-cold-blocks`

Instrument_Options :: struct {
	trace_data:      bool,
	data_block_size: int, // default DEFAULT_DATA_BLOCK_SIZE (256)
	trace_blocks:    bool,
	min_block_func:  int, // default DEFAULT_MIN_BLOCK_FUNC (256)
	min_block_arm:   int, // default DEFAULT_MIN_BLOCK_ARM (24)
	trace_mem_hwm:   bool,
}

Instrument_Report :: struct {
	orig_bytes:       int,
	out_bytes:        int,
	num_funcs:        int,
	mask_words:       int,
	data_min:         u32,
	data_max:         u32,
	data_block_size:  u32,
	data_num_blocks:  int,
	data_mask_words:  int,
	block_sites:      int,
	block_mask_words: int,
	min_block_func:   int,
	min_block_arm:    int,
	mem_hwm_enabled:  bool,
}

Profile_Data :: struct {
	hot_defs:        []bool,
	hot_count:       int,
	has_data:        bool,
	data_min:        u32,
	data_max:        u32,
	data_block_size: u32,
	data_hot_blocks: []bool,
	data_hot_count:  int,
	has_blocks:      bool,
	min_block_func:  int,
	min_block_arm:   int,
	block_hot_sites: []bool,
	block_hot_count: int,
	has_mem_hwm:     bool,
	mem_hwm_max_addr: u32,
	mem_hwm_pages:   u32,
}

profile_data_destroy :: proc(p: ^Profile_Data) {
	delete(p.hot_defs)
	delete(p.data_hot_blocks)
	delete(p.block_hot_sites)
}

@(private="file")
find_or_append_type :: proc(types: ^[dynamic]Func_Type, raw: []u8) -> u32 {
	for t, i in types {
		if bytes.equal(t.raw, raw) {
			return u32(i)
		}
	}
	idx := u32(len(types))
	append(types, Func_Type{raw = raw})
	return idx
}

@(private="file")
emit_const_i32_fn :: proc(val: i32, allocator := context.allocator) -> []u8 {
	b := make([dynamic]u8, 0, 12, allocator)
	write_byte(&b, 0x00) // 0 locals
	write_byte(&b, 0x41) // i32.const
	write_sleb32(&b, val)
	write_byte(&b, 0x0B) // end
	return b[:]
}

// Emit `(word_idx: i32) -> i64` reading `global[base_gidx + word_idx]`.
// Uses flat `if` for <= 64 words and 2-level 64x64 `br_table` for larger tables (supports up to 4096 words, O(1) dispatch).
@(private="file")
emit_get_mask_fn :: proc(base_gidx: u32, n_words: int, allocator := context.allocator) -> []u8 {
	b := make([dynamic]u8, 0, max(n_words * 10 + 32, 32), allocator)
	write_byte(&b, 0x00) // 0 locals
	if n_words <= 64 {
		for w in 0 ..< n_words {
			write_byte(&b, 0x20); write_uleb32(&b, 0)
			write_byte(&b, 0x41); write_sleb32(&b, i32(w))
			write_byte(&b, 0x46) // i32.eq
			write_byte(&b, 0x04); write_byte(&b, 0x40)
			write_byte(&b, 0x23); write_uleb32(&b, base_gidx + u32(w))
			write_byte(&b, 0x0F) // return
			write_byte(&b, 0x0B) // end
		}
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
				write_byte(&b, 0x23); write_uleb32(&b, base_gidx + u32(start_w + j))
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

// Emit O(1) `$__ws_set_data_bit(blk: i32) -> ()` setting bit `(blk & 63)` in `global[base_gidx + (blk >> 6)]`.
// Uses 2-level 64x64 br_table dispatch (max nesting depth <= 130, supports up to 4096 globals = 262,144 blocks).
@(private="file")
emit_set_data_bit_fn :: proc(base_gidx: u32, n_words: int, allocator := context.allocator) -> []u8 {
	b := make([dynamic]u8, 0, max(n_words * 16 + 64, 64), allocator)
	// Locals: param 0 = blk (i32), local 1 = word (i32), local 2 = mask (i64)
	write_uleb32(&b, 2)
	write_uleb32(&b, 1); write_byte(&b, 0x7F) // local 1: i32
	write_uleb32(&b, 1); write_byte(&b, 0x7E) // local 2: i64

	// local 1 = blk >> 6
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x41); write_sleb32(&b, 6)
	write_byte(&b, 0x76) // i32.shr_u
	write_byte(&b, 0x21); write_uleb32(&b, 1)

	// local 2 = 1i64 << u64(blk & 63)
	write_byte(&b, 0x42); write_sleb64(&b, 1)
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x41); write_sleb32(&b, 63)
	write_byte(&b, 0x71) // i32.and
	write_byte(&b, 0xAD) // i64.extend_i32_u
	write_byte(&b, 0x86) // i64.shl
	write_byte(&b, 0x21); write_uleb32(&b, 2)

	emit_group :: proc(b: ^[dynamic]u8, base_gidx: u32, start_w: int, cnt: int, use_mask_63: bool) {
		write_byte(b, 0x02); write_byte(b, 0x40) // block $oob
		for _ in 0 ..< cnt {
			write_byte(b, 0x02); write_byte(b, 0x40)
		}
		write_byte(b, 0x20); write_uleb32(b, 1) // local.get word
		if use_mask_63 {
			write_byte(b, 0x41); write_sleb32(b, 63)
			write_byte(b, 0x71) // i32.and
		}
		write_byte(b, 0x0E) // br_table
		write_uleb32(b, u32(cnt))
		for j in 0 ..< cnt { write_uleb32(b, u32(j)) }
		write_uleb32(b, u32(cnt)) // default -> $oob
		for j in 0 ..< cnt {
			g := base_gidx + u32(start_w + j)
			write_byte(b, 0x0B) // end block j
			write_byte(b, 0x23); write_uleb32(b, g) // global.get g
			write_byte(b, 0x20); write_uleb32(b, 2) // local.get mask
			write_byte(b, 0x84)                     // i64.or
			write_byte(b, 0x24); write_uleb32(b, g) // global.set g
			write_byte(b, 0x0F)                     // return
		}
		write_byte(b, 0x0B) // end $oob
	}

	if n_words <= 64 {
		emit_group(&b, base_gidx, 0, n_words, false)
	} else {
		GROUP :: 64
		n_groups := (n_words + GROUP - 1) / GROUP
		write_byte(&b, 0x02); write_byte(&b, 0x40) // block $outer_oob
		for _ in 0 ..< n_groups {
			write_byte(&b, 0x02); write_byte(&b, 0x40)
		}
		write_byte(&b, 0x20); write_uleb32(&b, 1) // word
		write_byte(&b, 0x41); write_sleb32(&b, 6)
		write_byte(&b, 0x76) // i32.shr_u
		write_byte(&b, 0x0E) // br_table
		write_uleb32(&b, u32(n_groups))
		for g in 0 ..< n_groups { write_uleb32(&b, u32(g)) }
		write_uleb32(&b, u32(n_groups)) // default -> $outer_oob
		for g in 0 ..< n_groups {
			write_byte(&b, 0x0B) // end outer block g
			start_w := g * GROUP
			cnt := min(GROUP, n_words - start_w)
			emit_group(&b, base_gidx, start_w, cnt, true)
			write_byte(&b, 0x0F) // return
		}
		write_byte(&b, 0x0B) // end $outer_oob
	}
	write_byte(&b, 0x0B) // end func
	return b[:]
}

@(private="file")
emit_effective_data_min :: proc(b: ^[dynamic]u8, data_min: u32, has_base_global: bool, base_gidx: u32) {
	if !has_base_global {
		write_byte(b, 0x41); write_sleb32(b, i32(data_min))
		return
	}
	write_byte(b, 0x23); write_uleb32(b, base_gidx)
	if data_min != 0 {
		write_byte(b, 0x41); write_sleb32(b, i32(data_min))
		write_byte(b, 0x6A) // i32.add
	}
}

// Emit `$__ws_mark_data(ea: i32) -> ()` with O(1) range check and straddling-16B boundary handling.
@(private="file")
emit_mark_data_fn :: proc(
	data_min: u32,
	data_span: u32,
	block_size: u32,
	shift: u32,
	fn_set_bit: u32,
	has_base_global := false,
	base_gidx: u32 = 0,
	allocator := context.allocator,
) -> []u8 {
	b := make([dynamic]u8, 0, 108, allocator)
	// param 0 = ea (i32), local 1 = rel (i32), local 2 = rel2 (i32)
	write_uleb32(&b, 1)
	write_uleb32(&b, 2); write_byte(&b, 0x7F)

	// rel = ea - effective_data_min
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	emit_effective_data_min(&b, data_min, has_base_global, base_gidx)
	write_byte(&b, 0x6B) // i32.sub
	write_byte(&b, 0x22); write_uleb32(&b, 1) // local.tee 1

	// if u32(rel) >= data_span -> return
	write_byte(&b, 0x41); write_sleb32(&b, i32(data_span))
	write_byte(&b, 0x4F) // i32.ge_u
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x0F) // return
	write_byte(&b, 0x0B)

	// call $__ws_set_data_bit(rel >> shift)
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x41); write_sleb32(&b, i32(shift))
	write_byte(&b, 0x76) // i32.shr_u
	write_byte(&b, 0x10); write_uleb32(&b, fn_set_bit)

	// If within 16 bytes of block end (covers i64/f64/v128 straddling), also mark next block.
	if block_size >= 16 {
		write_byte(&b, 0x20); write_uleb32(&b, 1)
		write_byte(&b, 0x41); write_sleb32(&b, i32(block_size - 1))
		write_byte(&b, 0x71) // i32.and
		write_byte(&b, 0x41); write_sleb32(&b, i32(block_size - 16))
		write_byte(&b, 0x4F) // i32.ge_u
		write_byte(&b, 0x04); write_byte(&b, 0x40)
		// rel2 = rel + 16; if rel2 < data_span: call set_bit(rel2 >> shift)
		write_byte(&b, 0x20); write_uleb32(&b, 1)
		write_byte(&b, 0x41); write_sleb32(&b, 16)
		write_byte(&b, 0x6A) // i32.add
		write_byte(&b, 0x22); write_uleb32(&b, 2)
		write_byte(&b, 0x41); write_sleb32(&b, i32(data_span))
		write_byte(&b, 0x49) // i32.lt_u
		write_byte(&b, 0x04); write_byte(&b, 0x40)
		write_byte(&b, 0x20); write_uleb32(&b, 2)
		write_byte(&b, 0x41); write_sleb32(&b, i32(shift))
		write_byte(&b, 0x76) // i32.shr_u
		write_byte(&b, 0x10); write_uleb32(&b, fn_set_bit)
		write_byte(&b, 0x0B)
		write_byte(&b, 0x0B)
	}
	write_byte(&b, 0x0B) // end func
	return b[:]
}

// Emit `$__ws_mark_data_range(ptr: i32, len: i32) -> ()` for memory.copy & non-start memory.init.
@(private="file")
emit_mark_data_range_fn :: proc(
	data_min: u32,
	data_max: u32,
	shift: u32,
	fn_set_bit: u32,
	has_base_global := false,
	base_gidx: u32 = 0,
	allocator := context.allocator,
) -> []u8 {
	b := make([dynamic]u8, 0, 192, allocator)
	// params: 0 = ptr (i32), 1 = len (i32)
	// locals: 2 = b_cur (i32), 3 = b_end (i32), 4 = start64 (i64), 5 = end64 (i64), 6 = dmin64 (i64), 7 = dmax64 (i64)
	write_uleb32(&b, 2)
	write_uleb32(&b, 2); write_byte(&b, 0x7F) // locals 2, 3: i32
	write_uleb32(&b, 4); write_byte(&b, 0x7E) // locals 4..7: i64

	// if len == 0: return
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x45) // i32.eqz
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)

	// dmin64 = u64(effective_data_min), dmax64 = dmin64 + u64(data_max - data_min)
	emit_effective_data_min(&b, data_min, has_base_global, base_gidx)
	write_byte(&b, 0xAD) // i64.extend_i32_u
	write_byte(&b, 0x22); write_uleb32(&b, 6)
	write_byte(&b, 0x42); write_sleb64(&b, i64(data_max - data_min))
	write_byte(&b, 0x7C) // i64.add
	write_byte(&b, 0x21); write_uleb32(&b, 7)

	// start64 = u64(ptr), end64 = start64 + u64(len)
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0xAD) // i64.extend_i32_u
	write_byte(&b, 0x22); write_uleb32(&b, 4)
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0xAD) // i64.extend_i32_u
	write_byte(&b, 0x7C) // i64.add
	write_byte(&b, 0x21); write_uleb32(&b, 5)

	// if end64 <= dmin64 || start64 >= dmax64: return
	write_byte(&b, 0x20); write_uleb32(&b, 5)
	write_byte(&b, 0x20); write_uleb32(&b, 6)
	write_byte(&b, 0x57) // i64.le_u
	write_byte(&b, 0x20); write_uleb32(&b, 4)
	write_byte(&b, 0x20); write_uleb32(&b, 7)
	write_byte(&b, 0x59) // i64.ge_u
	write_byte(&b, 0x72) // i32.or
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)

	// clamp start64 = max(start64, dmin64)
	write_byte(&b, 0x20); write_uleb32(&b, 4)
	write_byte(&b, 0x20); write_uleb32(&b, 6)
	write_byte(&b, 0x54) // i64.lt_u
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x20); write_uleb32(&b, 6)
	write_byte(&b, 0x21); write_uleb32(&b, 4)
	write_byte(&b, 0x0B)

	// clamp end64 = min(end64, dmax64)
	write_byte(&b, 0x20); write_uleb32(&b, 5)
	write_byte(&b, 0x20); write_uleb32(&b, 7)
	write_byte(&b, 0x56) // i64.gt_u
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x20); write_uleb32(&b, 7)
	write_byte(&b, 0x21); write_uleb32(&b, 5)
	write_byte(&b, 0x0B)

	// b_cur = i32((start64 - dmin64) >> shift)
	write_byte(&b, 0x20); write_uleb32(&b, 4)
	write_byte(&b, 0x20); write_uleb32(&b, 6)
	write_byte(&b, 0x7D) // i64.sub
	write_byte(&b, 0x42); write_sleb64(&b, i64(shift))
	write_byte(&b, 0x88) // i64.shr_u
	write_byte(&b, 0xA7) // i32.wrap_i64
	write_byte(&b, 0x21); write_uleb32(&b, 2)

	// b_end = i32((end64 - 1 - dmin64) >> shift)
	write_byte(&b, 0x20); write_uleb32(&b, 5)
	write_byte(&b, 0x42); write_sleb64(&b, 1)
	write_byte(&b, 0x7D) // i64.sub
	write_byte(&b, 0x20); write_uleb32(&b, 6)
	write_byte(&b, 0x7D) // i64.sub
	write_byte(&b, 0x42); write_sleb64(&b, i64(shift))
	write_byte(&b, 0x88) // i64.shr_u
	write_byte(&b, 0xA7) // i32.wrap_i64
	write_byte(&b, 0x21); write_uleb32(&b, 3)

	// loop: call set_bit(b_cur); b_cur += 1; br_if 0 (b_cur <= b_end)
	write_byte(&b, 0x03); write_byte(&b, 0x40) // loop void
	write_byte(&b, 0x20); write_uleb32(&b, 2)
	write_byte(&b, 0x10); write_uleb32(&b, fn_set_bit)
	write_byte(&b, 0x20); write_uleb32(&b, 2)
	write_byte(&b, 0x41); write_sleb32(&b, 1)
	write_byte(&b, 0x6A) // i32.add
	write_byte(&b, 0x22); write_uleb32(&b, 2)
	write_byte(&b, 0x20); write_uleb32(&b, 3)
	write_byte(&b, 0x4D) // i32.le_u
	write_byte(&b, 0x0D); write_uleb32(&b, 0) // br_if 0
	write_byte(&b, 0x0B) // end loop
	write_byte(&b, 0x0B) // end func
	return b[:]
}

// Emit `$__ws_mark_data_cstr(ptr: i32) -> ()`: if `ptr` is inside `[dmin, dmax)`,
// marks `ptr`'s block and scans bytes via `i32.load8_u` until a null byte (up to 4096 B / dmax)
// so C-strings / structs in `.rodata` passed directly to JS imports (Embind / UTF8ToString) are marked!
@(private="file")
emit_mark_data_cstr_fn :: proc(
	data_min: u32,
	data_max: u32,
	block_size: u32,
	fn_mark_data: u32,
	has_base_global := false,
	base_gidx: u32 = 0,
	allocator := context.allocator,
) -> []u8 {
	b := make([dynamic]u8, 0, 168, allocator)
	// param 0 = ptr (i32), local 1 = p (i32), local 2 = limit (i32), local 3 = dmin (i32), local 4 = dmax (i32)
	write_uleb32(&b, 1)
	write_uleb32(&b, 4); write_byte(&b, 0x7F)

	// dmin = effective_data_min; dmax = dmin + (data_max - data_min)
	emit_effective_data_min(&b, data_min, has_base_global, base_gidx)
	write_byte(&b, 0x22); write_uleb32(&b, 3)
	write_byte(&b, 0x41); write_sleb32(&b, i32(data_max - data_min))
	write_byte(&b, 0x6A) // i32.add
	write_byte(&b, 0x21); write_uleb32(&b, 4)

	// if u32(ptr - dmin) >= (data_max - data_min): return
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x20); write_uleb32(&b, 3)
	write_byte(&b, 0x6B) // i32.sub
	write_byte(&b, 0x41); write_sleb32(&b, i32(data_max - data_min))
	write_byte(&b, 0x4F) // i32.ge_u
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)

	// mark starting block
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x10); write_uleb32(&b, fn_mark_data)

	// p = ptr; limit = min(dmax, ptr + 4096)
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x21); write_uleb32(&b, 1) // p = ptr

	// limit = dmax; if (dmax - ptr) > 4096 { limit = ptr + 4096 }
	write_byte(&b, 0x20); write_uleb32(&b, 4)
	write_byte(&b, 0x21); write_uleb32(&b, 2)
	write_byte(&b, 0x20); write_uleb32(&b, 4)
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x6B) // dmax - ptr
	write_byte(&b, 0x41); write_sleb32(&b, 4096)
	write_byte(&b, 0x4B) // i32.gt_u
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x41); write_sleb32(&b, 4096)
	write_byte(&b, 0x6A) // ptr + 4096
	write_byte(&b, 0x21); write_uleb32(&b, 2)
	write_byte(&b, 0x0B)

	// loop:
	//   if i32.load8_u(p) == 0: mark(p); return
	//   if ((p - dmin) & (block_size - 1)) == 0: mark(p)
	//   p += 1; br_if 0 (p < limit)
	write_byte(&b, 0x03); write_byte(&b, 0x40) // loop void
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x2D); write_uleb32(&b, 0); write_uleb32(&b, 0) // i32.load8_u align=0 offset=0
	write_byte(&b, 0x45) // i32.eqz
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x10); write_uleb32(&b, fn_mark_data)
	write_byte(&b, 0x0F) // return
	write_byte(&b, 0x0B)

	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x20); write_uleb32(&b, 3)
	write_byte(&b, 0x6B) // p - dmin
	write_byte(&b, 0x41); write_sleb32(&b, i32(block_size - 1))
	write_byte(&b, 0x71) // i32.and
	write_byte(&b, 0x45) // i32.eqz
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x10); write_uleb32(&b, fn_mark_data)
	write_byte(&b, 0x0B)

	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x41); write_sleb32(&b, 1)
	write_byte(&b, 0x6A) // p + 1
	write_byte(&b, 0x22); write_uleb32(&b, 1)
	write_byte(&b, 0x20); write_uleb32(&b, 2)
	write_byte(&b, 0x49) // i32.lt_u
	write_byte(&b, 0x0D); write_uleb32(&b, 0)
	write_byte(&b, 0x0B) // end loop
	write_byte(&b, 0x0B) // end func
	return b[:]
}

// Emit `$__ws_mark_data_slice(ptr: i32, len: i32) -> ()`: marks `[ptr, ptr+len)` when `ptr` is in `[dmin, dmax)`,
// `0 < len < 65536`, and `len` does not itself point inside `[dmin, dmax)`.
// Catches Rust/wasm-bindgen `(ptr, len)` `&'static str` passed to JS imports without confusing adjacent Embind pointers!
@(private="file")
emit_mark_data_slice_fn :: proc(
	data_min: u32,
	data_max: u32,
	fn_mark_data_range: u32,
	has_base_global := false,
	base_gidx: u32 = 0,
	allocator := context.allocator,
) -> []u8 {
	b := make([dynamic]u8, 0, 96, allocator)
	// params: 0 = ptr (i32), 1 = len (i32); local 2 = dmin (i32)
	write_uleb32(&b, 1)
	write_uleb32(&b, 1); write_byte(&b, 0x7F)
	emit_effective_data_min(&b, data_min, has_base_global, base_gidx)
	write_byte(&b, 0x21); write_uleb32(&b, 2)

	span := i32(data_max - data_min)
	max_slice := min(u32(65536), max(data_min, u32(256))) if !has_base_global else u32(65536)
	// if u32(ptr - dmin) < span && len > 0 && u32(len) < max_slice && u32(len - dmin) >= span:
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x20); write_uleb32(&b, 2)
	write_byte(&b, 0x6B)
	write_byte(&b, 0x41); write_sleb32(&b, span)
	write_byte(&b, 0x49) // i32.lt_u
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x41); write_sleb32(&b, 0)
	write_byte(&b, 0x4B) // i32.gt_u (len > 0)
	write_byte(&b, 0x71) // i32.and
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x41); write_sleb32(&b, i32(max_slice))
	write_byte(&b, 0x49) // i32.lt_u
	write_byte(&b, 0x71) // i32.and
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x20); write_uleb32(&b, 2)
	write_byte(&b, 0x6B)
	write_byte(&b, 0x41); write_sleb32(&b, span)
	write_byte(&b, 0x4F) // i32.ge_u (len not a .data ptr)
	write_byte(&b, 0x71) // i32.and
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x10); write_uleb32(&b, fn_mark_data_range)
	write_byte(&b, 0x0B)
	write_byte(&b, 0x0B)
	return b[:]
}

// Parse parameter valtype tags of a Func_Type (returns slice of first byte per param; 0x7F == i32).
@(private="file")
parse_param_tags :: proc(ft: Func_Type, allocator := context.allocator) -> ([]u8, Error) {
	if len(ft.raw) < 3 || ft.raw[0] != 0x60 { return nil, .Invalid_Type }
	r := reader_init(ft.raw[1:])
	np, err := read_uleb32(&r)
	if err != .None { return nil, err }
	if u64(np) > u64(reader_remaining(&r)) { return nil, .Unexpected_EOF }
	tags := make([]u8, int(np), allocator)
	for i in 0 ..< int(np) {
		if r.pos >= len(r.data) { delete(tags); return nil, .Unexpected_EOF }
		tags[i] = r.data[r.pos]
		if verr := skip_valtype(&r); verr != .None { delete(tags); return nil, verr }
	}
	return tags, .None
}

@(private="file")
Mem_Probe_Kind :: enum u8 {
	None = 0,
	Load,            // [addr]
	Store_I32,       // [addr, i32]
	Store_I64,       // [addr, i64]
	Store_F32,       // [addr, f32]
	Store_F64,       // [addr, f64]
	Store_V128,      // [addr, v128] (also v128.load*_lane / store*_lane)
	Cmpxchg_I32,     // [addr, i32, i32]
	Cmpxchg_I64,     // [addr, i64, i64] (also wait64)
	Wait32,          // [addr, i32, i64]
	Memory_Copy,     // [dst, src, len]
	Memory_Init,     // [dst, src_off, len]
	Memory_Fill,     // [dst, val, len]
}

@(private="file")
Mem_Op_Info :: struct {
	kind:    Mem_Probe_Kind,
	offset:  u32,
	copy_dst_m0: bool,
	copy_src_m0: bool,
}

@(private="file")
classify_mem_op :: proc(op: u8, imm_bytes: []u8, is_start_func: bool, start_passive_init: map[int]bool, inst_pos: int) -> Mem_Op_Info {
	switch op {
	case 0x28 ..= 0x35: // scalar loads
		r := reader_init(imm_bytes)
		ma, err := read_memarg(&r)
		if err == .None && ma.mem_idx == 0 && ma.offset <= 0xFFFFFFFF {
			return Mem_Op_Info{kind = .Load, offset = u32(ma.offset)}
		}
	case 0x36, 0x3A, 0x3B: // i32 stores
		r := reader_init(imm_bytes)
		ma, err := read_memarg(&r)
		if err == .None && ma.mem_idx == 0 && ma.offset <= 0xFFFFFFFF {
			return Mem_Op_Info{kind = .Store_I32, offset = u32(ma.offset)}
		}
	case 0x37, 0x3C, 0x3D, 0x3E: // i64 stores
		r := reader_init(imm_bytes)
		ma, err := read_memarg(&r)
		if err == .None && ma.mem_idx == 0 && ma.offset <= 0xFFFFFFFF {
			return Mem_Op_Info{kind = .Store_I64, offset = u32(ma.offset)}
		}
	case 0x38: // f32.store
		r := reader_init(imm_bytes)
		ma, err := read_memarg(&r)
		if err == .None && ma.mem_idx == 0 && ma.offset <= 0xFFFFFFFF {
			return Mem_Op_Info{kind = .Store_F32, offset = u32(ma.offset)}
		}
	case 0x39: // f64.store
		r := reader_init(imm_bytes)
		ma, err := read_memarg(&r)
		if err == .None && ma.mem_idx == 0 && ma.offset <= 0xFFFFFFFF {
			return Mem_Op_Info{kind = .Store_F64, offset = u32(ma.offset)}
		}
	case 0xFC: // bulk memory
		r := reader_init(imm_bytes)
		sub, err := read_uleb32(&r)
		if err != .None { return {} }
		if sub == 10 { // memory.copy dst_mem src_mem
			dst_m, e1 := read_uleb32(&r)
			src_m, e2 := read_uleb32(&r)
			if e1 == .None && e2 == .None && (dst_m == 0 || src_m == 0) {
				return Mem_Op_Info{kind = .Memory_Copy, copy_dst_m0 = dst_m == 0, copy_src_m0 = src_m == 0}
			}
		} else if sub == 8 { // memory.init dataidx memidx
			_, e1 := read_uleb32(&r)
			midx, e2 := read_uleb32(&r)
			if e1 == .None && e2 == .None && midx == 0 {
				if is_start_func && start_passive_init[inst_pos] {
					return {} // startup passive segment loading: do not mark as read!
				}
				return Mem_Op_Info{kind = .Memory_Init}
			}
		} else if sub == 11 { // memory.fill memidx
			midx, e1 := read_uleb32(&r)
			if e1 == .None && midx == 0 {
				return Mem_Op_Info{kind = .Memory_Fill}
			}
		}
	case 0xFD: // SIMD v128
		r := reader_init(imm_bytes)
		sub, err := read_uleb32(&r)
		if err != .None { return {} }
		switch sub {
		case 0x00 ..= 0x0A, 0x5C, 0x5D:
			ma, e := read_memarg(&r)
			if e == .None && ma.mem_idx == 0 && ma.offset <= 0xFFFFFFFF {
				return Mem_Op_Info{kind = .Load, offset = u32(ma.offset)}
			}
		case 0x0B, 0x54 ..= 0x5B: // v128.store, v128.load*_lane, v128.store*_lane
			ma, e := read_memarg(&r)
			if e == .None && ma.mem_idx == 0 && ma.offset <= 0xFFFFFFFF {
				return Mem_Op_Info{kind = .Store_V128, offset = u32(ma.offset)}
			}
		}
	case 0xFE: // Atomics / Threads
		r := reader_init(imm_bytes)
		sub, err := read_uleb32(&r)
		if err != .None || sub == 0x03 { return {} }
		ma, e := read_memarg(&r)
		if e != .None || ma.mem_idx != 0 || ma.offset > 0xFFFFFFFF { return {} }
		off := u32(ma.offset)
		switch sub {
		case 0x00: // memory.atomic.notify: [addr, count:i32]
			return Mem_Op_Info{kind = .Store_I32, offset = off}
		case 0x01: // memory.atomic.wait32: [addr, expected:i32, timeout:i64]
			return Mem_Op_Info{kind = .Wait32, offset = off}
		case 0x02: // memory.atomic.wait64: [addr, expected:i64, timeout:i64]
			return Mem_Op_Info{kind = .Cmpxchg_I64, offset = off}
		case 0x10 ..= 0x16: // atomic.load*
			return Mem_Op_Info{kind = .Load, offset = off}
		case 0x17, 0x19, 0x1A: // i32.atomic.store*
			return Mem_Op_Info{kind = .Store_I32, offset = off}
		case 0x18, 0x1B, 0x1C, 0x1D: // i64.atomic.store*
			return Mem_Op_Info{kind = .Store_I64, offset = off}
		case 0x1E ..= 0x47: // atomic.rmw.* (stride-7: +0,+2,+3 are i32; +1,+4,+5,+6 are i64)
			rel := (sub - 0x1E) % 7
			if rel == 0 || rel == 2 || rel == 3 {
				return Mem_Op_Info{kind = .Store_I32, offset = off}
			}
			return Mem_Op_Info{kind = .Store_I64, offset = off}
		case 0x48, 0x4A, 0x4B: // i32.atomic.rmw*.cmpxchg
			return Mem_Op_Info{kind = .Cmpxchg_I32, offset = off}
		case 0x49, 0x4C, 0x4D, 0x4E: // i64.atomic.rmw*.cmpxchg
			return Mem_Op_Info{kind = .Cmpxchg_I64, offset = off}
		}
	}
	return {}
}

@(private="file")
emit_mark_ea :: proc(buf: ^[dynamic]u8, l_addr: u32, offset: u32, do_data: bool, fn_mark_data: u32, do_hwm: bool, fn_track_hwm: u32) {
	write_byte(buf, 0x22); write_uleb32(buf, l_addr) // local.tee l_addr
	if offset != 0 {
		write_byte(buf, 0x41); write_sleb32(buf, i32(offset))
		write_byte(buf, 0x6A) // i32.add
	}
	if do_data && do_hwm {
		// Stack has ea; need it twice — pass via helper calls using local.get l_addr + offset twice.
		write_byte(buf, 0x10); write_uleb32(buf, fn_mark_data)
		write_byte(buf, 0x20); write_uleb32(buf, l_addr)
		if offset != 0 {
			write_byte(buf, 0x41); write_sleb32(buf, i32(offset))
			write_byte(buf, 0x6A)
		}
		write_byte(buf, 0x10); write_uleb32(buf, fn_track_hwm)
	} else if do_data {
		write_byte(buf, 0x10); write_uleb32(buf, fn_mark_data)
	} else if do_hwm {
		write_byte(buf, 0x10); write_uleb32(buf, fn_track_hwm)
	}
	write_byte(buf, 0x20); write_uleb32(buf, l_addr) // restore addr
}

@(private="file")
emit_track_hwm_fn :: proc(hwm_gidx: u32, allocator := context.allocator) -> []u8 {
	// (ea: i32) -> ()
	// Computes end = ea + 16 (saturated if wraparound); if u32(end) > u32(hwm) { hwm = end }
	b := make([dynamic]u8, 0, 48, allocator)
	write_uleb32(&b, 1)
	write_uleb32(&b, 1); write_byte(&b, 0x7F) // local 1 = end
	// local 1 = ea + 16
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x41); write_sleb32(&b, 16)
	write_byte(&b, 0x6A) // i32.add
	write_byte(&b, 0x22); write_uleb32(&b, 1) // local.tee 1
	// if u32(end) < u32(ea) -> overflow, use ea instead
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x49) // i32.lt_u
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x21); write_uleb32(&b, 1)
	write_byte(&b, 0x0B)
	// if u32(end) > u32(global.get hwm_gidx) -> global.set hwm_gidx end
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x23); write_uleb32(&b, hwm_gidx)
	write_byte(&b, 0x4B) // i32.gt_u
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x24); write_uleb32(&b, hwm_gidx)
	write_byte(&b, 0x0B)
	write_byte(&b, 0x0B)
	return b[:]
}

@(private="file")
emit_track_hwm_range_fn :: proc(hwm_gidx: u32, allocator := context.allocator) -> []u8 {
	// (addr: i32, len: i32) -> ()
	b := make([dynamic]u8, 0, 56, allocator)
	write_uleb32(&b, 1)
	write_uleb32(&b, 1); write_byte(&b, 0x7F) // local 2 = end
	// if len == 0 -> return
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x45) // i32.eqz
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x0F)
	write_byte(&b, 0x0B)
	// end = addr + len
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x20); write_uleb32(&b, 1)
	write_byte(&b, 0x6A) // i32.add
	write_byte(&b, 0x22); write_uleb32(&b, 2)
	// if u32(end) >= u32(addr) && u32(end) > u32(hwm) -> hwm = end
	write_byte(&b, 0x20); write_uleb32(&b, 0)
	write_byte(&b, 0x4F) // i32.ge_u
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x20); write_uleb32(&b, 2)
	write_byte(&b, 0x23); write_uleb32(&b, hwm_gidx)
	write_byte(&b, 0x4B) // i32.gt_u
	write_byte(&b, 0x04); write_byte(&b, 0x40)
	write_byte(&b, 0x20); write_uleb32(&b, 2)
	write_byte(&b, 0x24); write_uleb32(&b, hwm_gidx)
	write_byte(&b, 0x0B)
	write_byte(&b, 0x0B)
	write_byte(&b, 0x0B)
	return b[:]
}

@(private="file")
emit_get_hwm_fn :: proc(hwm_gidx: u32, allocator := context.allocator) -> []u8 {
	b := make([dynamic]u8, 0, 12, allocator)
	write_byte(&b, 0x00)
	write_byte(&b, 0x23); write_uleb32(&b, hwm_gidx)
	write_byte(&b, 0x0B)
	return b[:]
}

@(private="file")
emit_mem_pages_fn :: proc(allocator := context.allocator) -> []u8 {
	b := make([dynamic]u8, 0, 8, allocator)
	write_byte(&b, 0x00)
	write_byte(&b, 0x3F); write_byte(&b, 0x00) // memory.size 0
	write_byte(&b, 0x0B)
	return b[:]
}

instrument_module :: proc(
	m: ^Module,
	opts: Instrument_Options = {},
	allocator := context.allocator,
) -> ([]u8, Instrument_Report, Error) {
	context.allocator = allocator
	n_defs := len(m.codes)
	n_words := (n_defs + 63) / 64
	min_blk_func := opts.min_block_func if opts.min_block_func > 0 else DEFAULT_MIN_BLOCK_FUNC
	min_blk_arm := opts.min_block_arm if opts.min_block_arm > 0 else DEFAULT_MIN_BLOCK_ARM

	report := Instrument_Report{
		orig_bytes     = m.total_bytes,
		num_funcs      = n_defs,
		mask_words     = n_words,
		min_block_func = min_blk_func,
		min_block_arm  = min_blk_arm,
	}

	// Optional Pass A: analyze data layout.
	dl := analyze_data_layout(m)
	defer data_layout_destroy(&dl)

	do_trace_data := opts.trace_data && dl.has_data
	data_bs: u32 = 0
	data_shift: u32 = 0
	data_n_blocks := 0
	data_n_words := 0
	if do_trace_data {
		req_bs := opts.data_block_size if opts.data_block_size > 0 else DEFAULT_DATA_BLOCK_SIZE
		data_bs, data_shift, data_n_blocks, data_n_words = choose_data_block_params(dl.data_min, dl.data_max, req_bs)
		if data_n_blocks <= 0 || data_n_words <= 0 {
			do_trace_data = false
		} else {
			report.data_min = dl.data_min
			report.data_max = dl.data_max
			report.data_block_size = data_bs
			report.data_num_blocks = data_n_blocks
			report.data_mask_words = data_n_words
		}
	}

	// Build lookup set of start_func passive-init `memory.init` instruction offsets (so startup loading isn't marked as read).
	start_passive_init_pos := make(map[int]bool)
	defer delete(start_passive_init_pos)
	if do_trace_data && dl.start_def_idx >= 0 {
		for s in dl.start_init_sites {
			// `memory.init` is the last instruction inside [inst_start, inst_end).
			// Scan forward inside [inst_start, inst_end) to find exact offset of `0xFC`.
			sbody := m.codes[dl.start_def_idx]
			sexpr_off, _ := skip_locals(sbody)
			sr := reader_init(sbody[sexpr_off:])
			sr.pos = s.inst_start
			for sr.pos < s.inst_end {
				p := sr.pos
				op, _ := step_instruction(&sr)
				if op == 0xFC {
					start_passive_init_pos[p] = true
				}
			}
		}
	}

	// Optional Pass B: discover all block sites deterministically across defined functions >= min_blk_func.
	func_sites := make([][dynamic]Block_Site, n_defs)
	func_base_site := make([]int, n_defs)
	defer {
		for &fs in func_sites { delete(fs) }
		delete(func_sites)
		delete(func_base_site)
	}
	total_block_sites := 0
	if opts.trace_blocks {
		for di in 0 ..< n_defs {
			if di == dl.start_def_idx { continue } // keep start_func passive-init offsets pristine
			body := m.codes[di]
			if len(body) < min_blk_func { continue }
			expr_off, err := skip_locals(body)
			if err != .None { return nil, report, err }
			sites, serr := find_block_sites(body[expr_off:], min_blk_arm)
			if serr != .None { return nil, report, serr }
			func_base_site[di] = total_block_sites
			func_sites[di] = sites
			total_block_sites += len(sites)
		}
	}
	do_trace_blocks := opts.trace_blocks && total_block_sites > 0
	block_n_words := (total_block_sites + 63) / 64 if do_trace_blocks else 0
	report.block_sites = total_block_sites
	report.block_mask_words = block_n_words

	// Copy types and append helper signatures if not already present.
	new_types := make([dynamic]Func_Type, len(m.types))
	defer delete(new_types)
	copy(new_types[:], m.types[:])

	ty_void_i32_raw    := []u8{0x60, 0x00, 0x01, 0x7F}             // () -> (i32)
	ty_i32_i64_raw     := []u8{0x60, 0x01, 0x7F, 0x01, 0x7E}       // (i32) -> (i64)
	ty_void_void_raw   := []u8{0x60, 0x00, 0x00}                   // () -> ()
	ty_i32_void_raw    := []u8{0x60, 0x01, 0x7F, 0x00}             // (i32) -> ()
	ty_i32i32_void_raw := []u8{0x60, 0x02, 0x7F, 0x7F, 0x00}       // (i32, i32) -> ()

	do_trace_hwm := opts.trace_mem_hwm && (m.has_memory || m.n_memory_imports > 0)
	report.mem_hwm_enabled = do_trace_hwm

	ty_num_funcs := find_or_append_type(&new_types, ty_void_i32_raw)
	ty_get_mask  := find_or_append_type(&new_types, ty_i32_i64_raw)
	ty_reset     := find_or_append_type(&new_types, ty_void_void_raw)
	ty_i32_void: u32 = 0
	ty_i32i32_void: u32 = 0
	if do_trace_data || do_trace_hwm {
		ty_i32_void = find_or_append_type(&new_types, ty_i32_void_raw)
		ty_i32i32_void = find_or_append_type(&new_types, ty_i32i32_void_raw)
	}

	// Append mutable i64 globals: [func_masks..., data_masks..., block_masks...], plus optional i32 hwm global.
	base_func_gidx := m.n_global_imports + u32(len(m.globals))
	base_data_gidx := base_func_gidx + u32(n_words)
	base_block_gidx := base_data_gidx + u32(data_n_words)
	total_added_i64_globals := n_words + data_n_words + block_n_words
	hwm_gidx := base_func_gidx + u32(total_added_i64_globals)
	total_added_globals := total_added_i64_globals + (1 if do_trace_hwm else 0)

	new_globals := make([dynamic]Global_Def, len(m.globals) + total_added_globals)
	defer delete(new_globals)
	copy(new_globals[:len(m.globals)], m.globals[:])

	i64_valtype := []u8{0x7E}
	i64_zero_init := []u8{0x42, 0x00, 0x0B}
	for w in 0 ..< total_added_i64_globals {
		new_globals[len(m.globals) + w] = Global_Def{
			valtype   = i64_valtype,
			mutable   = 1,
			init_expr = i64_zero_init,
		}
	}
	i32_valtype := []u8{0x7F}
	i32_zero_init := []u8{0x41, 0x00, 0x0B}
	if do_trace_hwm {
		new_globals[len(m.globals) + total_added_i64_globals] = Global_Def{
			valtype   = i32_valtype,
			mutable   = 1,
			init_expr = i32_zero_init,
		}
	}

	// Pre-assign helper function indices so function bodies can call $__ws_mark_data / $__ws_mark_data_range
	// and redirect direct calls to JS imports with i32 args through `.rodata` pointer-marking wrappers.
	// Order of appended helper functions:
	//   [0] __wasmshake_num_funcs
	//   [1] __wasmshake_get_mask
	//   [2] __wasmshake_reset
	//   if do_trace_data:
	//     [3] $__ws_set_data_bit (internal)
	//     [4] $__ws_mark_data (internal)
	//     [5] $__ws_mark_data_range (internal)
	//     [6] $__ws_mark_data_cstr (internal)
	//     [7] $__ws_mark_data_slice (internal)
	//     [8] __wasmshake_data_min
	//     [9] __wasmshake_data_max
	//     [10] __wasmshake_data_block_size
	//     [11] __wasmshake_data_num_blocks
	//     [12] __wasmshake_get_data_mask
	//     [13..] JS-import .rodata pointer wrappers (only for func imports with >=1 i32 param)
	//     [..]   Exported i32-return .rodata pointer wrappers
	//   if do_trace_blocks:
	//     __wasmshake_num_blocks
	//     __wasmshake_block_min_func
	//     __wasmshake_block_min_arm
	//     __wasmshake_get_block_mask
	helper_base := m.n_func_imports + u32(n_defs)
	next_helper := helper_base + 3 // [0]=num_funcs, [1]=get_mask, [2]=reset
	fn_track_hwm: u32 = 0
	fn_track_hwm_range: u32 = 0
	if do_trace_hwm {
		fn_track_hwm = next_helper
		fn_track_hwm_range = next_helper + 1
		next_helper += 4 // track_hwm, track_hwm_range, get_hwm, mem_pages
	}
	fn_set_data_bit := next_helper
	fn_mark_data := next_helper + 1
	fn_mark_data_range := next_helper + 2
	fn_mark_data_cstr := next_helper + 3
	fn_mark_data_slice := next_helper + 4

	// Pre-assign wrapper indices for JS func imports taking any i32 parameter.
	imp_wrap_fidx := make([]u32, int(m.n_func_imports))
	defer delete(imp_wrap_fidx)
	imp_wrap_list := make([dynamic]u32)
	defer delete(imp_wrap_list)

	// Open-table `call_indirect` JS-callback wrappers (catches Emscripten `addFunction` callbacks
	// reading `.rodata` C-strings/slices via `UTF8ToString` directly from `HEAPU8`, e.g. PGlite `pgl_popen`).
	Ind_Wrap_Key :: struct {
		type_idx:  u32,
		table_idx: u32,
	}
	Ind_Wrap_Entry :: struct {
		key:         Ind_Wrap_Key,
		wrap_fidx:   u32,
		wrap_ty_idx: u32,
	}
	n_tables := int(m.n_table_imports) + len(m.tables)
	open_table := make([]bool, n_tables)
	defer delete(open_table)
	table_static_end := make([]u32, n_tables)
	defer delete(table_static_end)
	ind_wrap_map := make(map[Ind_Wrap_Key]u32)
	defer delete(ind_wrap_map)
	ind_wrap_list := make([dynamic]Ind_Wrap_Entry)
	defer delete(ind_wrap_list)
	owned_type_raws := make([dynamic][]u8)
	defer {
		for tr in owned_type_raws { delete(tr) }
		delete(owned_type_raws)
	}

	if do_trace_data {
		next_wrap := next_helper + 10
		for fi in 0 ..< int(m.n_func_imports) {
			ft := m.types[m.imp_func_types[fi]]
			ptags, perr := parse_param_tags(ft)
			if perr != .None { continue }
			has_i32 := false
			for t in ptags {
				if t == 0x7F { has_i32 = true; break }
			}
			delete(ptags)
			if has_i32 {
				imp_wrap_fidx[fi] = next_wrap
				append(&imp_wrap_list, u32(fi))
				next_wrap += 1
			}
		}

		// Identify open tables (imported or exported) and their statically initialized elem slot bound.
		if n_tables > 0 {
			for t in 0 ..< int(m.n_table_imports) {
				open_table[t] = true
			}
			for ex in m.exports {
				if ex.kind == .Table && int(ex.index) < n_tables {
					open_table[ex.index] = true
				}
			}
			has_dyn_off := make([]bool, n_tables)
			defer delete(has_dyn_off)
			for seg in m.elems {
				is_active := seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6
				if !is_active || int(seg.table_idx) >= n_tables { continue }
				t := int(seg.table_idx)
				if t < int(m.n_table_imports) {
					has_dyn_off[t] = true
					continue
				}
				off, ok := eval_const_i32_expr(seg.offset_expr)
				if !ok || off < 0 {
					has_dyn_off[t] = true
					continue
				}
				cnt := len(seg.func_indices) if seg.flags <= 3 else len(seg.exprs)
				end_slot := u32(off) + u32(cnt)
				if end_slot >= u32(off) && end_slot > table_static_end[t] {
					table_static_end[t] = end_slot
				}
			}
			for t in 0 ..< n_tables {
				if has_dyn_off[t] { table_static_end[t] = 0 }
			}

			// Discover distinct `(type_idx, table_idx)` `call_indirect` sites targeting open tables with >= 1 i32 param.
			for di in 0 ..< n_defs {
				orig_body := m.codes[di]
				expr_off, err := skip_locals(orig_body)
				if err != .None { return nil, report, err }
				sr := reader_init(orig_body[expr_off:])
				for reader_remaining(&sr) > 0 {
					ip := sr.pos
					op, serr := step_instruction(&sr)
					if serr != .None { return nil, report, serr }
					if op != 0x11 && op != 0x13 { continue }
					cr := reader_init(orig_body[expr_off + ip + 1 : expr_off + sr.pos])
					ti, e1 := read_uleb32(&cr)
					tbl, e2 := read_uleb32(&cr)
					if e1 != .None || e2 != .None { continue }
					if int(tbl) >= n_tables || !open_table[tbl] || int(ti) >= len(m.types) { continue }
					key := Ind_Wrap_Key{type_idx = ti, table_idx = tbl}
					if _, exists := ind_wrap_map[key]; exists { continue }

					ft := m.types[ti]
					ptags, perr := parse_param_tags(ft)
					if perr != .None { continue }
					has_i32 := false
					for pt in ptags {
						if pt == 0x7F { has_i32 = true; break }
					}
					np := u32(len(ptags))
					delete(ptags)
					if !has_i32 { continue }

					// Build wrapper type: `(params..., i32) -> (results...)`.
					tr := reader_init(ft.raw[1:])
					_, pe := read_uleb32(&tr)
					if pe != .None { continue }
					pstart := 1 + tr.pos
					bad_vt := false
					for _ in 0 ..< np {
						if skip_valtype(&tr) != .None { bad_vt = true; break }
					}
					if bad_vt { continue }
					rest_start := 1 + tr.pos

					tbuf := make([dynamic]u8, 0, len(ft.raw) + 4)
					write_byte(&tbuf, 0x60)
					write_uleb32(&tbuf, np + 1)
					write_bytes(&tbuf, ft.raw[pstart:rest_start])
					write_byte(&tbuf, 0x7F) // elem_idx: i32
					write_bytes(&tbuf, ft.raw[rest_start:])
					append(&owned_type_raws, tbuf[:])
					wrap_ty := find_or_append_type(&new_types, tbuf[:])

					ind_wrap_map[key] = next_wrap
					append(&ind_wrap_list, Ind_Wrap_Entry{
						key         = key,
						wrap_fidx   = next_wrap,
						wrap_ty_idx = wrap_ty,
					})
					next_wrap += 1
				}
			}
		}
	}

	new_func_types := make([dynamic]u32, 0, n_defs + 16)
	defer delete(new_func_types)
	new_codes := make([dynamic][]u8, 0, n_defs + 16)
	defer {
		for c in new_codes { delete(c) }
		delete(new_codes)
	}

	// For relocatable dylink.0 modules, skip memory-op tracing inside `__wasm_apply_data_relocs`
	// so startup relocation writes don't mark every untouched vtable/struct in `.data` as hot.
	reloc_def_idx := -1
	if do_trace_data && dl.has_base_global {
		for ex in m.exports {
			if ex.kind == .Func && ex.name == "__wasm_apply_data_relocs" && ex.index >= m.n_func_imports {
				reloc_def_idx = int(ex.index - m.n_func_imports)
				break
			}
		}
	}

	// Instrument every defined function body.
	for di in 0 ..< n_defs {
		append(&new_func_types, m.func_types[di])
		orig_body := m.codes[di]
		expr_off, err := skip_locals(orig_body)
		if err != .None {
			return nil, report, err
		}
		expr := orig_body[expr_off:]
		sites := func_sites[di][:]
		is_start := (di == dl.start_def_idx)
		trace_data_here := do_trace_data && (di != reloc_def_idx)

		word_gidx := base_func_gidx + u32(di / 64)
		bit_mask := i64(u64(1) << u32(di % 64))

		// Fast path when neither memory tracing nor block sites apply to this function.
		if !trace_data_here && !do_trace_hwm && len(sites) == 0 {
			buf := make([dynamic]u8, 0, len(orig_body) + 20)
			write_bytes(&buf, orig_body[:expr_off])
			write_byte(&buf, 0x23); write_uleb32(&buf, word_gidx)
			write_byte(&buf, 0x42); write_sleb64(&buf, bit_mask)
			write_byte(&buf, 0x84)
			write_byte(&buf, 0x24); write_uleb32(&buf, word_gidx)
			write_bytes(&buf, expr)
			append(&new_codes, buf[:])
			continue
		}

		// Pre-scan memory ops if `trace_data_here || do_trace_hwm` to allocate ONLY the scratch locals needed.
		need_addr, need_i32_a, need_i32_b := false, false, false
		need_i64_a, need_i64_b := false, false
		need_f32, need_f64, need_v128 := false, false, false

		if trace_data_here || do_trace_hwm {
			sr := reader_init(expr)
			for reader_remaining(&sr) > 0 {
				ip := sr.pos
				op, serr := step_instruction(&sr)
				if serr != .None { return nil, report, serr }
				info := classify_mem_op(op, expr[ip + 1 : sr.pos], is_start, start_passive_init_pos, ip)
				switch info.kind {
				case .None:
				case .Load:
					need_addr = true
				case .Store_I32:
					need_addr = true; need_i32_a = true
				case .Store_I64:
					need_addr = true; need_i64_a = true
				case .Store_F32:
					need_addr = true; need_f32 = true
				case .Store_F64:
					need_addr = true; need_f64 = true
				case .Store_V128:
					need_addr = true; need_v128 = true
				case .Cmpxchg_I32, .Memory_Copy, .Memory_Init, .Memory_Fill:
					need_addr = true; need_i32_a = true; need_i32_b = true
				case .Cmpxchg_I64:
					need_addr = true; need_i64_a = true; need_i64_b = true
				case .Wait32:
					need_addr = true; need_i32_a = true; need_i64_a = true
				}
			}
		}

		// Parse existing locals header and append scratch local groups if needed.
		l_addr, l_i32_a, l_i32_b, l_i64_a, l_i64_b, l_f32, l_f64, l_v128: u32
		buf := make([dynamic]u8, 0, len(orig_body) + len(sites) * 18 + 64)

		if need_addr {
			n_params, perr := func_param_count(m.types[m.func_types[di]])
			if perr != .None { delete(buf); return nil, report, perr }

			lr := reader_init(orig_body[:expr_off])
			n_groups, gerr := read_uleb32(&lr)
			if gerr != .None { delete(buf); return nil, report, gerr }
			groups_start := lr.pos
			n_decl: u32 = 0
			for _ in 0 ..< n_groups {
				cnt, cerr := read_uleb32(&lr)
				if cerr != .None { delete(buf); return nil, report, cerr }
				n_decl += cnt
				if verr := skip_valtype(&lr); verr != .None { delete(buf); return nil, report, verr }
			}

			next_local := n_params + n_decl
			add_i32: u32 = 1 // l_addr
			l_addr = next_local; next_local += 1
			if need_i32_a { l_i32_a = next_local; next_local += 1; add_i32 += 1 }
			if need_i32_b { l_i32_b = next_local; next_local += 1; add_i32 += 1 }
			add_i64: u32 = 0
			if need_i64_a { l_i64_a = next_local; next_local += 1; add_i64 += 1 }
			if need_i64_b { l_i64_b = next_local; next_local += 1; add_i64 += 1 }
			if need_f32  { l_f32  = next_local; next_local += 1 }
			if need_f64  { l_f64  = next_local; next_local += 1 }
			if need_v128 { l_v128 = next_local; next_local += 1 }

			added_groups := u32(1) // i32 group
			if add_i64 > 0 { added_groups += 1 }
			if need_f32    { added_groups += 1 }
			if need_f64    { added_groups += 1 }
			if need_v128   { added_groups += 1 }

			write_uleb32(&buf, n_groups + added_groups)
			write_bytes(&buf, orig_body[groups_start : expr_off])
			write_uleb32(&buf, add_i32); write_byte(&buf, 0x7F)
			if add_i64 > 0 { write_uleb32(&buf, add_i64); write_byte(&buf, 0x7E) }
			if need_f32    { write_uleb32(&buf, 1);       write_byte(&buf, 0x7D) }
			if need_f64    { write_uleb32(&buf, 1);       write_byte(&buf, 0x7C) }
			if need_v128   { write_uleb32(&buf, 1);       write_byte(&buf, 0x7B) }
		} else {
			write_bytes(&buf, orig_body[:expr_off])
		}

		// Function-entry hit bitmask probe.
		write_byte(&buf, 0x23); write_uleb32(&buf, word_gidx)
		write_byte(&buf, 0x42); write_sleb64(&buf, bit_mask)
		write_byte(&buf, 0x84)
		write_byte(&buf, 0x24); write_uleb32(&buf, word_gidx)

		// Single pass over `expr` emitting block-site probes and data-access probes.
		site_idx := 0
		base_sid := func_base_site[di]
		r := reader_init(expr)
		for reader_remaining(&r) > 0 {
			ip := r.pos

			// Block-site probe right BEFORE the instruction at `arm_start`.
			if site_idx < len(sites) && sites[site_idx].arm_start == ip {
				gid := base_sid + site_idx
				bg := base_block_gidx + u32(gid / 64)
				bm := i64(u64(1) << u32(gid % 64))
				write_byte(&buf, 0x23); write_uleb32(&buf, bg)
				write_byte(&buf, 0x42); write_sleb64(&buf, bm)
				write_byte(&buf, 0x84)
				write_byte(&buf, 0x24); write_uleb32(&buf, bg)
				site_idx += 1
			}

			op, serr := step_instruction(&r)
			if serr != .None {
				delete(buf)
				return nil, report, serr
			}

			if need_addr {
				info := classify_mem_op(op, expr[ip + 1 : r.pos], is_start, start_passive_init_pos, ip)
				switch info.kind {
				case .None:
				case .Load:
					emit_mark_ea(&buf, l_addr, info.offset, trace_data_here, fn_mark_data, do_trace_hwm, fn_track_hwm)
				case .Store_I32:
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_a)
					emit_mark_ea(&buf, l_addr, info.offset, trace_data_here, fn_mark_data, do_trace_hwm, fn_track_hwm)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_a)
				case .Store_I64:
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i64_a)
					emit_mark_ea(&buf, l_addr, info.offset, trace_data_here, fn_mark_data, do_trace_hwm, fn_track_hwm)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i64_a)
				case .Store_F32:
					write_byte(&buf, 0x21); write_uleb32(&buf, l_f32)
					emit_mark_ea(&buf, l_addr, info.offset, trace_data_here, fn_mark_data, do_trace_hwm, fn_track_hwm)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_f32)
				case .Store_F64:
					write_byte(&buf, 0x21); write_uleb32(&buf, l_f64)
					emit_mark_ea(&buf, l_addr, info.offset, trace_data_here, fn_mark_data, do_trace_hwm, fn_track_hwm)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_f64)
				case .Store_V128:
					write_byte(&buf, 0x21); write_uleb32(&buf, l_v128)
					emit_mark_ea(&buf, l_addr, info.offset, trace_data_here, fn_mark_data, do_trace_hwm, fn_track_hwm)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_v128)
				case .Cmpxchg_I32:
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_b)
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_a)
					emit_mark_ea(&buf, l_addr, info.offset, trace_data_here, fn_mark_data, do_trace_hwm, fn_track_hwm)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_a)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_b)
				case .Cmpxchg_I64:
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i64_b)
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i64_a)
					emit_mark_ea(&buf, l_addr, info.offset, trace_data_here, fn_mark_data, do_trace_hwm, fn_track_hwm)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i64_a)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i64_b)
				case .Wait32:
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i64_a)
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_a)
					emit_mark_ea(&buf, l_addr, info.offset, trace_data_here, fn_mark_data, do_trace_hwm, fn_track_hwm)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_a)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i64_a)
				case .Memory_Copy:
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_b) // len
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_a) // src
					write_byte(&buf, 0x21); write_uleb32(&buf, l_addr)  // dst
					if info.copy_src_m0 {
						if trace_data_here {
							write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_a)
							write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_b)
							write_byte(&buf, 0x10); write_uleb32(&buf, fn_mark_data_range)
						}
						if do_trace_hwm {
							write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_a)
							write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_b)
							write_byte(&buf, 0x10); write_uleb32(&buf, fn_track_hwm_range)
						}
					}
					if info.copy_dst_m0 {
						if trace_data_here {
							write_byte(&buf, 0x20); write_uleb32(&buf, l_addr)
							write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_b)
							write_byte(&buf, 0x10); write_uleb32(&buf, fn_mark_data_range)
						}
						if do_trace_hwm {
							write_byte(&buf, 0x20); write_uleb32(&buf, l_addr)
							write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_b)
							write_byte(&buf, 0x10); write_uleb32(&buf, fn_track_hwm_range)
						}
					}
					write_byte(&buf, 0x20); write_uleb32(&buf, l_addr)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_a)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_b)
				case .Memory_Init:
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_b) // len
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_a) // src_off
					write_byte(&buf, 0x21); write_uleb32(&buf, l_addr)  // dst
					if trace_data_here {
						write_byte(&buf, 0x20); write_uleb32(&buf, l_addr)
						write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_b)
						write_byte(&buf, 0x10); write_uleb32(&buf, fn_mark_data_range)
					}
					if do_trace_hwm {
						write_byte(&buf, 0x20); write_uleb32(&buf, l_addr)
						write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_b)
						write_byte(&buf, 0x10); write_uleb32(&buf, fn_track_hwm_range)
					}
					write_byte(&buf, 0x20); write_uleb32(&buf, l_addr)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_a)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_b)
				case .Memory_Fill:
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_b) // len
					write_byte(&buf, 0x21); write_uleb32(&buf, l_i32_a) // val
					write_byte(&buf, 0x21); write_uleb32(&buf, l_addr)  // dst
					if do_trace_hwm {
						write_byte(&buf, 0x20); write_uleb32(&buf, l_addr)
						write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_b)
						write_byte(&buf, 0x10); write_uleb32(&buf, fn_track_hwm_range)
					}
					write_byte(&buf, 0x20); write_uleb32(&buf, l_addr)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_a)
					write_byte(&buf, 0x20); write_uleb32(&buf, l_i32_b)
				}
			}

			if trace_data_here && (op == 0x10 || op == 0x12) {
				// Redirect direct call/return_call to JS func import through its .rodata pointer-marking wrapper!
				cr := reader_init(expr[ip + 1 : r.pos])
				callee, cerr := read_uleb32(&cr)
				if cerr == .None && callee < m.n_func_imports && imp_wrap_fidx[callee] != 0 {
					write_byte(&buf, op)
					write_uleb32(&buf, imp_wrap_fidx[callee])
					continue
				}
			}

			if trace_data_here && (op == 0x11 || op == 0x13) && len(ind_wrap_map) > 0 {
				// Redirect open-table call_indirect/return_call_indirect through its JS-callback .rodata wrapper!
				cr := reader_init(expr[ip + 1 : r.pos])
				ti, e1 := read_uleb32(&cr)
				tbl, e2 := read_uleb32(&cr)
				if e1 == .None && e2 == .None {
					if wf, ok := ind_wrap_map[Ind_Wrap_Key{type_idx = ti, table_idx = tbl}]; ok {
						write_byte(&buf, 0x10 if op == 0x11 else 0x12)
						write_uleb32(&buf, wf)
						continue
					}
				}
			}

			write_bytes(&buf, expr[ip : r.pos])
		}
		append(&new_codes, buf[:])
	}

	// Helper 0: __wasmshake_num_funcs() -> i32
	fn_num_funcs_idx := m.n_func_imports + u32(len(new_func_types))
	append(&new_func_types, ty_num_funcs)
	append(&new_codes, emit_const_i32_fn(i32(n_defs)))

	// Helper 1: __wasmshake_get_mask(word_idx: i32) -> i64
	fn_get_mask_idx := m.n_func_imports + u32(len(new_func_types))
	append(&new_func_types, ty_get_mask)
	append(&new_codes, emit_get_mask_fn(base_func_gidx, n_words))

	// Helper 2: __wasmshake_reset() -> () (resets func, data, block masks, AND mem HWM!)
	fn_reset_idx := m.n_func_imports + u32(len(new_func_types))
	append(&new_func_types, ty_reset)
	{
		b := make([dynamic]u8, 0, max(total_added_globals * 6 + 4, 8))
		write_byte(&b, 0x00)
		for w in 0 ..< total_added_i64_globals {
			write_byte(&b, 0x42); write_sleb64(&b, 0)
			write_byte(&b, 0x24); write_uleb32(&b, base_func_gidx + u32(w))
		}
		if do_trace_hwm {
			write_byte(&b, 0x41); write_sleb32(&b, 0)
			write_byte(&b, 0x24); write_uleb32(&b, hwm_gidx)
		}
		write_byte(&b, 0x0B)
		append(&new_codes, b[:])
	}

	// Preserve existing exports (filtering any prior __wasmshake_* exports).
	new_exports := make([dynamic]Export, 0, len(m.exports) + 16)
	defer delete(new_exports)
	for ex in m.exports {
		if strings.has_prefix(ex.name, "__wasmshake_") {
			continue
		}
		append(&new_exports, ex)
	}
	append(&new_exports, Export{name = "__wasmshake_num_funcs", kind = .Func, index = fn_num_funcs_idx})
	append(&new_exports, Export{name = "__wasmshake_get_mask", kind = .Func, index = fn_get_mask_idx})
	append(&new_exports, Export{name = "__wasmshake_reset", kind = .Func, index = fn_reset_idx})

	if do_trace_hwm {
		append(&new_func_types, ty_i32_void)
		append(&new_codes, emit_track_hwm_fn(hwm_gidx))
		append(&new_func_types, ty_i32i32_void)
		append(&new_codes, emit_track_hwm_range_fn(hwm_gidx))
		idx_hwm := m.n_func_imports + u32(len(new_func_types))
		append(&new_func_types, ty_num_funcs)
		append(&new_codes, emit_get_hwm_fn(hwm_gidx))
		idx_pages := m.n_func_imports + u32(len(new_func_types))
		append(&new_func_types, ty_num_funcs)
		append(&new_codes, emit_mem_pages_fn())
		append(&new_exports, Export{name = "__wasmshake_mem_hwm", kind = .Func, index = idx_hwm})
		append(&new_exports, Export{name = "__wasmshake_mem_pages", kind = .Func, index = idx_pages})
	}

	if do_trace_data {
		// [3] $__ws_set_data_bit
		append(&new_func_types, ty_i32_void)
		append(&new_codes, emit_set_data_bit_fn(base_data_gidx, data_n_words))
		// [4] $__ws_mark_data
		append(&new_func_types, ty_i32_void)
		append(&new_codes, emit_mark_data_fn(dl.data_min, dl.data_max - dl.data_min, data_bs, data_shift, fn_set_data_bit, dl.has_base_global, dl.base_global_idx))
		// [5] $__ws_mark_data_range
		append(&new_func_types, ty_i32i32_void)
		append(&new_codes, emit_mark_data_range_fn(dl.data_min, dl.data_max, data_shift, fn_set_data_bit, dl.has_base_global, dl.base_global_idx))
		// [6] $__ws_mark_data_cstr
		append(&new_func_types, ty_i32_void)
		append(&new_codes, emit_mark_data_cstr_fn(dl.data_min, dl.data_max, data_bs, fn_mark_data, dl.has_base_global, dl.base_global_idx))
		// [7] $__ws_mark_data_slice
		append(&new_func_types, ty_i32i32_void)
		append(&new_codes, emit_mark_data_slice_fn(dl.data_min, dl.data_max, fn_mark_data_range, dl.has_base_global, dl.base_global_idx))
		// [8..12] Introspection exports
		idx_dmin := m.n_func_imports + u32(len(new_func_types))
		append(&new_func_types, ty_num_funcs); append(&new_codes, emit_const_i32_fn(i32(dl.data_min)))
		idx_dmax := m.n_func_imports + u32(len(new_func_types))
		append(&new_func_types, ty_num_funcs); append(&new_codes, emit_const_i32_fn(i32(dl.data_max)))
		idx_dbs := m.n_func_imports + u32(len(new_func_types))
		append(&new_func_types, ty_num_funcs); append(&new_codes, emit_const_i32_fn(i32(data_bs)))
		idx_dnb := m.n_func_imports + u32(len(new_func_types))
		append(&new_func_types, ty_num_funcs); append(&new_codes, emit_const_i32_fn(i32(data_n_blocks)))
		idx_dgmask := m.n_func_imports + u32(len(new_func_types))
		append(&new_func_types, ty_get_mask); append(&new_codes, emit_get_mask_fn(base_data_gidx, data_n_words))

		append(&new_exports, Export{name = "__wasmshake_data_min", kind = .Func, index = idx_dmin})
		append(&new_exports, Export{name = "__wasmshake_data_max", kind = .Func, index = idx_dmax})
		append(&new_exports, Export{name = "__wasmshake_data_block_size", kind = .Func, index = idx_dbs})
		append(&new_exports, Export{name = "__wasmshake_data_num_blocks", kind = .Func, index = idx_dnb})
		append(&new_exports, Export{name = "__wasmshake_get_data_mask", kind = .Func, index = idx_dgmask})

		// [13..] Emit JS-import .rodata pointer-marking wrappers.
		for fi in imp_wrap_list {
			ti := m.imp_func_types[fi]
			ft := m.types[ti]
			ptags, perr := parse_param_tags(ft)
			if perr != .None { return nil, report, perr }
			defer delete(ptags)

			append(&new_func_types, ti)
			wb := make([dynamic]u8, 0, 32 + len(ptags) * 14)
			write_byte(&wb, 0x00) // 0 extra locals
			for k in 0 ..< len(ptags) {
				if ptags[k] == 0x7F {
					write_byte(&wb, 0x20); write_uleb32(&wb, u32(k))
					write_byte(&wb, 0x10); write_uleb32(&wb, fn_mark_data_cstr)
					if k + 1 < len(ptags) && ptags[k + 1] == 0x7F {
						write_byte(&wb, 0x20); write_uleb32(&wb, u32(k))
						write_byte(&wb, 0x20); write_uleb32(&wb, u32(k + 1))
						write_byte(&wb, 0x10); write_uleb32(&wb, fn_mark_data_slice)
					}
				}
			}
			for k in 0 ..< len(ptags) {
				write_byte(&wb, 0x20); write_uleb32(&wb, u32(k))
			}
			write_byte(&wb, 0x10); write_uleb32(&wb, fi)
			write_byte(&wb, 0x0B)
			append(&new_codes, wb[:])
		}

		// Emit open-table `call_indirect` JS-callback .rodata pointer-marking wrappers.
		for entry in ind_wrap_list {
			ft := m.types[entry.key.type_idx]
			ptags, perr := parse_param_tags(ft)
			if perr != .None { return nil, report, perr }
			defer delete(ptags)
			np := u32(len(ptags))
			static_end := table_static_end[entry.key.table_idx]

			append(&new_func_types, entry.wrap_ty_idx)
			wb := make([dynamic]u8, 0, 48 + len(ptags) * 14)
			write_byte(&wb, 0x00) // 0 extra locals
			if static_end > 0 {
				write_byte(&wb, 0x20); write_uleb32(&wb, np) // local.get elem_idx
				write_byte(&wb, 0x41); write_sleb32(&wb, i32(static_end))
				write_byte(&wb, 0x4F) // i32.ge_u
				write_byte(&wb, 0x04); write_byte(&wb, 0x40) // if void
			}
			for k in 0 ..< len(ptags) {
				if ptags[k] == 0x7F {
					write_byte(&wb, 0x20); write_uleb32(&wb, u32(k))
					write_byte(&wb, 0x10); write_uleb32(&wb, fn_mark_data_cstr)
					if k + 1 < len(ptags) && ptags[k + 1] == 0x7F {
						write_byte(&wb, 0x20); write_uleb32(&wb, u32(k))
						write_byte(&wb, 0x20); write_uleb32(&wb, u32(k + 1))
						write_byte(&wb, 0x10); write_uleb32(&wb, fn_mark_data_slice)
					}
				}
			}
			if static_end > 0 {
				write_byte(&wb, 0x0B) // end if
			}
			for k in 0 ..< np + 1 {
				write_byte(&wb, 0x20); write_uleb32(&wb, k)
			}
			write_byte(&wb, 0x11) // call_indirect
			write_uleb32(&wb, entry.key.type_idx)
			write_uleb32(&wb, entry.key.table_idx)
			write_byte(&wb, 0x0B)
			append(&new_codes, wb[:])
		}

		// Wrap exported functions that return a single i32 so returned .rodata pointers are marked too!
		for &ex in new_exports {
			if ex.kind != .Func || strings.has_prefix(ex.name, "__wasmshake_") { continue }
			ft_idx, ok := func_type_index(m, ex.index)
			if !ok { continue }
			ft := m.types[ft_idx]
			if len(ft.results) != 1 || ft.results[0] != 0x7F { continue }
			ptags, perr := parse_param_tags(ft)
			if perr != .None { continue }
			np := u32(len(ptags))
			delete(ptags)

			wrap_fidx := m.n_func_imports + u32(len(new_func_types))
			append(&new_func_types, ft_idx)
			wb := make([dynamic]u8, 0, 24 + int(np) * 3)
			write_uleb32(&wb, 1)
			write_uleb32(&wb, 1); write_byte(&wb, 0x7F) // local np = ret: i32
			for k in 0 ..< np {
				write_byte(&wb, 0x20); write_uleb32(&wb, k)
			}
			write_byte(&wb, 0x10); write_uleb32(&wb, ex.index)
			write_byte(&wb, 0x22); write_uleb32(&wb, np) // local.tee ret
			write_byte(&wb, 0x10); write_uleb32(&wb, fn_mark_data_cstr)
			write_byte(&wb, 0x20); write_uleb32(&wb, np) // return ret
			write_byte(&wb, 0x0B)
			append(&new_codes, wb[:])
			ex.index = wrap_fidx
		}
	}

	if do_trace_blocks {
		idx_bnum := m.n_func_imports + u32(len(new_func_types))
		append(&new_func_types, ty_num_funcs); append(&new_codes, emit_const_i32_fn(i32(total_block_sites)))
		idx_bmf := m.n_func_imports + u32(len(new_func_types))
		append(&new_func_types, ty_num_funcs); append(&new_codes, emit_const_i32_fn(i32(min_blk_func)))
		idx_bma := m.n_func_imports + u32(len(new_func_types))
		append(&new_func_types, ty_num_funcs); append(&new_codes, emit_const_i32_fn(i32(min_blk_arm)))
		idx_bgmask := m.n_func_imports + u32(len(new_func_types))
		append(&new_func_types, ty_get_mask); append(&new_codes, emit_get_mask_fn(base_block_gidx, block_n_words))

		append(&new_exports, Export{name = "__wasmshake_num_blocks", kind = .Func, index = idx_bnum})
		append(&new_exports, Export{name = "__wasmshake_block_min_func", kind = .Func, index = idx_bmf})
		append(&new_exports, Export{name = "__wasmshake_block_min_arm", kind = .Func, index = idx_bma})
		append(&new_exports, Export{name = "__wasmshake_get_block_mask", kind = .Func, index = idx_bgmask})
	}

	// Drop stale linking/reloc custom sections; keep all other custom sections (e.g. name) intact.
	new_customs := make([dynamic]Custom_Section)
	defer delete(new_customs)
	for c in m.customs {
		if c.name == "linking" || strings.has_prefix(c.name, "reloc.") {
			continue
		}
		append(&new_customs, c)
	}

	out_mod := m^
	out_mod.types = new_types
	out_mod.func_types = new_func_types
	out_mod.globals = new_globals
	out_mod.exports = new_exports
	out_mod.codes = new_codes
	out_mod.customs = new_customs
	out_mod.total_bytes = m.total_bytes + n_defs * 18 + total_block_sites * 18 + total_added_globals * 24 + 4096

	out_bytes := encode_module(&out_mod, allocator)
	report.out_bytes = len(out_bytes)
	return out_bytes, report, .None
}

// ============================================================================
// Profile JSON Parser (v0.3 + v0.4 data_trace + block_trace)
// ============================================================================

@(private="file")
find_json_subobject :: proc(src: string, key: string) -> (string, bool) {
	ki := strings.index(src, key)
	if ki < 0 { return "", false }
	rest := src[ki + len(key):]
	colon := strings.index_byte(rest, ':')
	if colon < 0 { return "", false }
	after := rest[colon + 1:]
	ob := strings.index_byte(after, '{')
	if ob < 0 { return "", false }
	depth := 0
	for i := ob; i < len(after); i += 1 {
		if after[i] == '{' { depth += 1 }
		else if after[i] == '}' {
			depth -= 1
			if depth == 0 {
				return after[ob : i + 1], true
			}
		}
	}
	return "", false
}

MAX_PROFILE_BLOCKS :: 1 << 20 // 1M blocks max (instrument_module caps at 262,144)
MAX_PROFILE_SITES  :: 1 << 20 // 1M block sites max
MAX_PROFILE_MASK   :: 1 << 22 // 4M entries hard ceiling for any profile mask

@(private="file")
parse_json_int_field :: proc(obj: string, key: string) -> (val: int, found: bool, overflow: bool) {
	ki := strings.index(obj, key)
	if ki < 0 { return 0, false, false }
	rest := obj[ki + len(key):]
	colon := strings.index_byte(rest, ':')
	if colon < 0 { return 0, false, false }
	s := strings.trim_left(rest[colon + 1:], " \t\r\n")
	if len(s) == 0 || s[0] < '0' || s[0] > '9' { return 0, false, false }
	i := 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		if val > 200_000_000 { return 0, true, true }
		val = val * 10 + int(s[i] - '0')
		i += 1
	}
	return val, true, false
}

@(private="file")
parse_json_int_array_into_mask :: proc(src: string, arr_start: int, mask_len: int, allocator := context.allocator) -> ([]bool, int, Error) {
	if mask_len < 0 || mask_len > MAX_PROFILE_MASK { return nil, 0, .Invalid_Profile }
	arr_end := strings.index_byte(src[arr_start:], ']')
	if arr_end < 0 { return nil, 0, .Invalid_Profile }
	inner := src[arr_start + 1 : arr_start + arr_end]

	mask := make([]bool, mask_len, allocator)
	count := 0
	i := 0
	for i < len(inner) {
		ch := inner[i]
		if ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n' || ch == ',' {
			i += 1
			continue
		}
		if ch < '0' || ch > '9' {
			delete(mask)
			return nil, 0, .Invalid_Profile
		}
		val := 0
		for i < len(inner) && inner[i] >= '0' && inner[i] <= '9' {
			if val > 100_000_000 {
				delete(mask)
				return nil, 0, .Invalid_Profile
			}
			val = val * 10 + int(inner[i] - '0')
			i += 1
		}
		if val < 0 || val >= mask_len {
			delete(mask)
			return nil, 0, .Invalid_Profile
		}
		if !mask[val] {
			mask[val] = true
			count += 1
		}
	}
	return mask, count, .None
}

@(private="file")
find_array_start_for_keys :: proc(src: string, keys: []string) -> int {
	for key in keys {
		ki := strings.index(src, key)
		if ki >= 0 {
			rest := src[ki + len(key):]
			colon := strings.index_byte(rest, ':')
			if colon >= 0 {
				after_colon := rest[colon + 1:]
				br := strings.index_byte(after_colon, '[')
				if br >= 0 {
					return ki + len(key) + colon + 1 + br
				}
			}
		}
	}
	return -1
}

parse_profile_data :: proc(
	data: []u8,
	num_defined_funcs: int,
	allocator := context.allocator,
) -> (Profile_Data, Error) {
	context.allocator = allocator
	p: Profile_Data
	src := strings.trim_space(string(data))
	if len(src) == 0 {
		return p, .Invalid_Profile
	}

	arr_start := -1
	if src[0] == '[' {
		arr_start = 0
	} else if src[0] == '{' {
		arr_start = find_array_start_for_keys(src, []string{`"executed_funcs"`, `"executedFuncs"`})
	}
	if arr_start < 0 {
		return p, .Invalid_Profile
	}

	hot_mask, hot_cnt, err := parse_json_int_array_into_mask(src, arr_start, num_defined_funcs, allocator)
	if err != .None {
		return p, err
	}
	p.hot_defs = hot_mask
	p.hot_count = hot_cnt

	// Optional v0.4.0 `data_trace` subobject.
	if dobj, ok := find_json_subobject(src, `"data_trace"`); ok {
		dmin, ok1, ov1 := parse_json_int_field(dobj, `"min"`)
		dmax, ok2, ov2 := parse_json_int_field(dobj, `"max"`)
		dbs, ok3, ov3 := parse_json_int_field(dobj, `"block_size"`)
		dnb, ok4, ov4 := parse_json_int_field(dobj, `"num_blocks"`)
		if ov1 || ov2 || ov3 || ov4 || (ok4 && dnb > MAX_PROFILE_BLOCKS) {
			profile_data_destroy(&p)
			return {}, .Invalid_Profile
		}
		darr := find_array_start_for_keys(dobj, []string{`"touched_blocks"`, `"touchedBlocks"`})
		if ok1 && ok2 && ok3 && ok4 && dbs > 0 && dnb > 0 && darr >= 0 {
			dmask, dcnt, derr := parse_json_int_array_into_mask(dobj, darr, dnb, allocator)
			if derr != .None {
				profile_data_destroy(&p)
				return p, derr
			}
			p.has_data = true
			p.data_min = u32(dmin)
			p.data_max = u32(dmax)
			p.data_block_size = u32(dbs)
			p.data_hot_blocks = dmask
			p.data_hot_count = dcnt
		}
	}

	// Optional v0.4.0 `block_trace` subobject.
	if bobj, ok := find_json_subobject(src, `"block_trace"`); ok {
		bmf, ok1, ov1 := parse_json_int_field(bobj, `"min_func"`)
		bma, ok2, ov2 := parse_json_int_field(bobj, `"min_arm"`)
		bns, ok3, ov3 := parse_json_int_field(bobj, `"num_sites"`)
		if ov1 || ov2 || ov3 || (ok3 && bns > MAX_PROFILE_SITES) {
			profile_data_destroy(&p)
			return {}, .Invalid_Profile
		}
		barr := find_array_start_for_keys(bobj, []string{`"executed_sites"`, `"executedSites"`})
		if ok1 && ok2 && ok3 && bns > 0 && barr >= 0 {
			bmask, bcnt, berr := parse_json_int_array_into_mask(bobj, barr, bns, allocator)
			if berr != .None {
				profile_data_destroy(&p)
				return p, berr
			}
			p.has_blocks = true
			p.min_block_func = bmf
			p.min_block_arm = bma
			p.block_hot_sites = bmask
			p.block_hot_count = bcnt
		}
	}

	// Optional v0.7.0 `mem_hwm` subobject.
	if hobj, ok := find_json_subobject(src, `"mem_hwm"`); ok {
		maddr, ok1, ov1 := parse_json_int_field(hobj, `"max_addr"`)
		mpages, _, ov2 := parse_json_int_field(hobj, `"mem_pages"`)
		if ov1 || ov2 {
			profile_data_destroy(&p)
			return {}, .Invalid_Profile
		}
		if ok1 {
			p.has_mem_hwm = true
			p.mem_hwm_max_addr = u32(maddr)
			p.mem_hwm_pages = u32(mpages)
		}
	}

	return p, .None
}

// Backward-compatible v0.3.0 helper.
parse_profile_json :: proc(
	data: []u8,
	num_defined_funcs: int,
	allocator := context.allocator,
) -> (hot_defs: []bool, hot_count: int, err: Error) {
	p, perr := parse_profile_data(data, num_defined_funcs, allocator)
	if perr != .None { return nil, 0, perr }
	delete(p.data_hot_blocks)
	delete(p.block_hot_sites)
	return p.hot_defs, p.hot_count, .None
}
