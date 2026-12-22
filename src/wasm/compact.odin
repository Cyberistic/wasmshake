package wasm

import "core:bytes"

// Extreme v0.4.0 pure-Odin shrinking passes:
//   - Pass A helpers: Data_Layout (active + passive start-init memory.init recognition)
//     and profile-guided data block zeroing + passive start-init zero-run splitting.
//   - Pass B: Single-source-of-truth block/branch site discovery (`find_block_sites`),
//     cold-block pruning, cold-call -> unreachable folding, and unreachable-tail truncation.
//   - Pass C: Dead-local & `nop` compaction (`compact_code_body`).

DEFAULT_DATA_BLOCK_SIZE :: 256
DEFAULT_MIN_BLOCK_FUNC  :: 256
DEFAULT_MIN_BLOCK_ARM   :: 128
MAX_DATA_MASK_WORDS     :: 4096 // 4096 i64 globals = 262,144 blocks (16 MiB @ 64 B / 8 MiB @ 32 B)

func_param_count :: proc(ft: Func_Type) -> (u32, Error) {
	if len(ft.raw) < 3 || ft.raw[0] != 0x60 {
		return 0, .Invalid_Type
	}
	r := reader_init(ft.raw[1:])
	return read_uleb32(&r)
}

is_memory0_mem64 :: proc(m: ^Module) -> bool {
	if m.n_memory_imports > 0 {
		for imp in m.imports {
			if imp.kind == .Memory {
				return len(imp.raw_desc) > 0 && (imp.raw_desc[0] & 0x04) != 0
			}
		}
	}
	if m.has_memory && len(m.memory_raw) > 0 {
		r := reader_init(m.memory_raw)
		cnt, err := read_uleb32(&r)
		if err == .None && cnt > 0 {
			flags, _, _, _, lerr := read_limits(&r)
			if lerr == .None {
				return (flags & 0x04) != 0
			}
		}
	}
	return false
}

// ============================================================================
// Pass A: Data Layout Analysis (Active Segments + Constant Passive Start-Init)
// ============================================================================

Passive_Init_Site :: struct {
	seg_idx:    int,
	dst:        u32,
	inst_start: int, // byte offset within start body expr (at `i32.const <dst>`)
	inst_end:   int, // byte offset right after `memory.init <seg_idx> 0`
}

Data_Layout :: struct {
	has_data:          bool,
	has_base_global:   bool,
	base_global_idx:   u32,
	data_min:          u32,
	data_max:          u32,
	passive_dst:       []i64, // len == len(m.datas); >= 0 iff passive seg has unique const init in start
	start_init_sites:  [dynamic]Passive_Init_Site,
	start_def_idx:     int,   // defined func index of start_func, or -1
}

is_immutable_i32_global_import :: proc(m: ^Module, gidx: u32) -> bool {
	if gidx >= m.n_global_imports { return false }
	cur: u32 = 0
	for imp in m.imports {
		if imp.kind != .Global { continue }
		if cur == gidx {
			return len(imp.raw_desc) == 2 && imp.raw_desc[0] == 0x7F && imp.raw_desc[1] == 0x00
		}
		cur += 1
	}
	return false
}

data_layout_destroy :: proc(dl: ^Data_Layout) {
	delete(dl.passive_dst)
	delete(dl.start_init_sites)
}

@(private="file")
Const_Inst :: struct {
	pos:    int,
	is_i32: bool,
	val:    i32,
}

analyze_data_layout :: proc(m: ^Module, allocator := context.allocator) -> Data_Layout {
	context.allocator = allocator
	dl := Data_Layout{
		data_min      = max(u32),
		data_max      = 0,
		passive_dst   = make([]i64, len(m.datas)),
		start_def_idx = -1,
	}
	for i in 0 ..< len(dl.passive_dst) {
		dl.passive_dst[i] = -1
	}

	if is_memory0_mem64(m) {
		return dl
	}

	// 1. Active data segments in memory 0.
	for seg in m.datas {
		if seg.flags == 0 || (seg.flags == 2 && seg.mem_idx == 0) {
			off, ok := eval_const_i32_expr(seg.offset_expr)
			if ok && off >= 0 && len(seg.bytes) > 0 {
				lo := u32(off)
				hi := lo + u32(len(seg.bytes))
				if hi >= lo {
					if lo < dl.data_min { dl.data_min = lo }
					if hi > dl.data_max { dl.data_max = hi }
					dl.has_data = true
				}
			}
		}
	}

	// 2. Passive data segments initialized once via constant `i32.const dst; i32.const 0; i32.const len; memory.init seg 0`
	//    inside the module's `start` function (standard Emscripten `-pthread` bulk-memory init).
	if m.has_start && m.start_func >= m.n_func_imports && len(m.datas) > 0 {
		start_di := int(m.start_func - m.n_func_imports)
		if start_di >= 0 && start_di < len(m.codes) {
			dl.start_def_idx = start_di

			// Count memory.init and data.drop references per segment across ALL functions.
			init_count_start := make([]int, len(m.datas))
			defer delete(init_count_start)
			init_count_other := make([]int, len(m.datas))
			defer delete(init_count_other)
			drop_count_other := make([]int, len(m.datas))
			defer delete(drop_count_other)

			for body, di in m.codes {
				expr_off, lerr := skip_locals(body)
				if lerr != .None { continue }
				r := reader_init(body[expr_off:])
				for reader_remaining(&r) > 0 {
					inst_pos := r.pos
					op, serr := step_instruction(&r)
					if serr != .None { break }
					if op == 0xFC {
						sr := reader_init(r.data[inst_pos + 1 : r.pos])
						sub, _ := read_uleb32(&sr)
						if sub == 8 { // memory.init dataidx memidx
							didx, _ := read_uleb32(&sr)
							if int(didx) < len(m.datas) {
								if di == start_di {
									init_count_start[didx] += 1
								} else {
									init_count_other[didx] += 1
								}
							}
						} else if sub == 9 { // data.drop dataidx
							didx, _ := read_uleb32(&sr)
							if int(didx) < len(m.datas) && di != start_di {
								drop_count_other[didx] += 1
							}
						}
					}
				}
			}

			// Scan start_func expr for exact 3-const + memory.init sequences.
			sbody := m.codes[start_di]
			sexpr_off, lerr := skip_locals(sbody)
			if lerr == .None {
				sr := reader_init(sbody[sexpr_off:])
				hist: [3]Const_Inst
				hist_len := 0

				for reader_remaining(&sr) > 0 {
					inst_pos := sr.pos
					op, serr := step_instruction(&sr)
					if serr != .None { break }

					if op == 0xFC && hist_len == 3 && hist[0].is_i32 && hist[1].is_i32 && hist[2].is_i32 {
						pr := reader_init(sr.data[inst_pos + 1 : sr.pos])
						sub, _ := read_uleb32(&pr)
						if sub == 8 {
							didx, _ := read_uleb32(&pr)
							midx, _ := read_uleb32(&pr)
							if midx == 0 && int(didx) < len(m.datas) && m.datas[didx].flags == 1 &&
							   init_count_start[didx] == 1 && init_count_other[didx] == 0 && drop_count_other[didx] == 0 {
								dst := hist[0].val
								src_off := hist[1].val
								copy_len := hist[2].val
								if dst >= 0 && src_off == 0 && int(copy_len) == len(m.datas[didx].bytes) && len(m.datas[didx].bytes) > 0 {
									lo := u32(dst)
									hi := lo + u32(copy_len)
									if hi >= lo {
										dl.passive_dst[didx] = i64(lo)
										append(&dl.start_init_sites, Passive_Init_Site{
											seg_idx    = int(didx),
											dst        = lo,
											inst_start = hist[0].pos,
											inst_end   = sr.pos,
										})
										if lo < dl.data_min { dl.data_min = lo }
										if hi > dl.data_max { dl.data_max = hi }
										dl.has_data = true
									}
								}
							}
						}
						hist_len = 0
						continue
					}

					ci := Const_Inst{pos = inst_pos}
					if op == 0x41 {
						vr := reader_init(sr.data[inst_pos + 1 : sr.pos])
						v, verr := read_sleb32(&vr)
						if verr == .None {
							ci.is_i32 = true
							ci.val = v
						}
					}
					if hist_len < 3 {
						hist[hist_len] = ci
						hist_len += 1
					} else {
						hist[0] = hist[1]
						hist[1] = hist[2]
						hist[2] = ci
					}
				}
			}
		}
	}

	if dl.has_data {
		// Align data_min down to 16 bytes so unaligned loads near data_min are covered.
		dl.data_min = dl.data_min & ~u32(15)
	} else {
		// 3. Relocatable `dylink.0` active segments in memory 0 relative to a single immutable
		//    i32 imported base global (e.g., Emscripten `env.__memory_base`).
		base_g: u32 = 0
		have_base := false
		all_match := true
		for seg in m.datas {
			if seg.flags != 0 && !(seg.flags == 2 && seg.mem_idx == 0) { continue }
			if len(seg.bytes) == 0 { continue }
			gidx, off, ok := eval_global_rel_i32_expr(seg.offset_expr)
			if !ok || off < 0 || !is_immutable_i32_global_import(m, gidx) {
				all_match = false
				break
			}
			if !have_base {
				base_g = gidx
				have_base = true
			} else if base_g != gidx {
				all_match = false
				break
			}
			lo := u32(off)
			hi := lo + u32(len(seg.bytes))
			if hi < lo {
				all_match = false
				break
			}
			if lo < dl.data_min { dl.data_min = lo }
			if hi > dl.data_max { dl.data_max = hi }
		}
		if all_match && have_base && dl.data_max > dl.data_min {
			dl.has_data = true
			dl.has_base_global = true
			dl.base_global_idx = base_g
			dl.data_min = dl.data_min & ~u32(15)
		}
	}
	return dl
}

// Compute effective block_size (power of 2 >= req) and number of blocks/i64 words
// so total data mask globals stay <= MAX_DATA_MASK_WORDS (1024).
choose_data_block_params :: proc(data_min, data_max: u32, req_block_size: int) -> (block_size: u32, shift: u32, num_blocks: int, num_words: int) {
	if data_max <= data_min { return 0, 0, 0, 0 }
	bs: u32 = DEFAULT_DATA_BLOCK_SIZE
	if req_block_size >= (1 << 20) {
		bs = 1 << 20
	} else if req_block_size >= 16 {
		bs = u32(req_block_size)
	}
	// Round up to power of 2.
	p: u32 = 16
	sh: u32 = 4
	for p < bs && p < (1 << 20) {
		p <<= 1
		sh += 1
	}
	span := u64(data_max - data_min)
	for {
		nb := int((span + u64(p) - 1) / u64(p))
		nw := (nb + 63) / 64
		if nw <= MAX_DATA_MASK_WORDS || p >= (1 << 20) {
			return p, sh, nb, nw
		}
		p <<= 1
		sh += 1
	}
}

// Check whether byte offset `addr` in memory 0 belongs to a touched block in the data profile.
is_data_addr_hot :: proc(addr: u32, data_min: u32, block_size: u32, hot_blocks: []bool) -> bool {
	if block_size == 0 || len(hot_blocks) == 0 { return true }
	if addr < data_min { return true }
	blk := int((addr - data_min) / block_size)
	if blk < 0 || blk >= len(hot_blocks) { return true }
	return hot_blocks[blk]
}

// Zero every byte in `src` whose linear-memory address `[base_addr + i]` lies in an untouched data block.
// Returns a newly allocated slice (caller frees) and the number of non-zero bytes zeroed.
zero_untouched_segment :: proc(
	src: []u8,
	base_addr: u32,
	data_min: u32,
	block_size: u32,
	hot_blocks: []bool,
	allocator := context.allocator,
) -> (out: []u8, zeroed_nonzero: int) {
	out = make([]u8, len(src), allocator)
	copy(out, src)
	if block_size == 0 || len(hot_blocks) == 0 { return out, 0 }

	n := len(out)
	i := 0
	for i < n {
		addr := base_addr + u32(i)
		hot := is_data_addr_hot(addr, data_min, block_size, hot_blocks)
		// Advance to end of this block (or end of segment).
		rem_in_blk := int(block_size - ((addr - data_min) % block_size)) if addr >= data_min else int(data_min - addr)
		if rem_in_blk <= 0 { rem_in_blk = 1 }
		end := min(n, i + rem_in_blk)
		if !hot {
			for j in i ..< end {
				if out[j] != 0 {
					out[j] = 0
					zeroed_nonzero += 1
				}
			}
		}
		i = end
	}
	return out, zeroed_nonzero
}

// Extract ONLY the untouched (cold) bytes of `src` (setting hot bytes to 0) for secondary.wasm restoration.
extract_cold_segment_bytes :: proc(
	src: []u8,
	base_addr: u32,
	data_min: u32,
	block_size: u32,
	hot_blocks: []bool,
	allocator := context.allocator,
) -> (out: []u8, has_nonzero: bool) {
	out = make([]u8, len(src), allocator)
	if block_size == 0 || len(hot_blocks) == 0 { return out, false }

	n := len(src)
	i := 0
	for i < n {
		addr := base_addr + u32(i)
		hot := is_data_addr_hot(addr, data_min, block_size, hot_blocks)
		rem_in_blk := int(block_size - ((addr - data_min) % block_size)) if addr >= data_min else int(data_min - addr)
		if rem_in_blk <= 0 { rem_in_blk = 1 }
		end := min(n, i + rem_in_blk)
		if !hot {
			for j in i ..< end {
				if src[j] != 0 {
					out[j] = src[j]
					has_nonzero = true
				}
			}
		}
		i = end
	}
	return out, has_nonzero
}

// ============================================================================
// Pass B: Branch / Basic-Block Site Discovery & Pruning (Single Source of Truth)
// ============================================================================

Block_Site :: struct {
	arm_start: int, // byte offset within `expr` (after locals)
	arm_end:   int, // byte offset within `expr` of enclosing else/catch/catch_all/delegate/end
}

// Deterministically enumerate all branch/switch/post-end arm sites >= `min_arm_bytes`
// in `expr` (the instruction bytes after locals). Used by BOTH `instrument` and `shake`
// so site IDs match 100% identically!
find_block_sites :: proc(expr: []u8, min_arm_bytes: int, allocator := context.allocator) -> ([dynamic]Block_Site, Error) {
	context.allocator = allocator
	raw_sites := make([dynamic]Block_Site)
	defer delete(raw_sites)

	Frame :: struct {
		pending: [dynamic]int,
	}
	frames := make([dynamic]Frame, 0, 16)
	defer {
		for &f in frames { delete(f.pending) }
		delete(frames)
	}
	append(&frames, Frame{})

	r := reader_init(expr)
	for len(frames) > 0 && reader_remaining(&r) > 0 {
		inst_pos := r.pos
		op, err := step_instruction(&r)
		if err != .None {
			return nil, err
		}

		switch op {
		case 0x05, 0x07, 0x19, 0x18, 0x0B: // else, catch, catch_all, delegate, end
			top := &frames[len(frames) - 1]
			for sid in top.pending {
				raw_sites[sid].arm_end = inst_pos
			}
			clear(&top.pending)

			if op == 0x05 { // else: start of else-arm
				if r.pos < len(expr) {
					next_op := expr[r.pos]
					if next_op != 0x00 && next_op != 0x0B {
						sid := len(raw_sites)
						append(&raw_sites, Block_Site{arm_start = r.pos, arm_end = r.pos})
						append(&top.pending, sid)
					}
				}
			} else if op == 0x0B || op == 0x18 {
				delete(top.pending)
				pop(&frames)
				if op == 0x0B && len(frames) > 0 && r.pos < len(expr) {
					// Post-`end` continuation (captures ALL br_table switch arms and post-block continuations!)
					next_op := expr[r.pos]
					if next_op != 0x00 && next_op != 0x05 && next_op != 0x07 && next_op != 0x0B && next_op != 0x18 && next_op != 0x19 {
						sid := len(raw_sites)
						append(&raw_sites, Block_Site{arm_start = r.pos, arm_end = r.pos})
						append(&frames[len(frames) - 1].pending, sid)
					}
				}
			}

		case 0x02, 0x03, 0x04, 0x06, 0x1F: // block, loop, if, try, try_table
			append(&frames, Frame{})
			if op == 0x04 && r.pos < len(expr) { // if: start of then-arm
				next_op := expr[r.pos]
				if next_op != 0x00 && next_op != 0x05 && next_op != 0x0B {
					sid := len(raw_sites)
					append(&raw_sites, Block_Site{arm_start = r.pos, arm_end = r.pos})
					append(&frames[len(frames) - 1].pending, sid)
				}
			}
		}
	}

	out := make([dynamic]Block_Site, 0, len(raw_sites))
	for s in raw_sites {
		if s.arm_end - s.arm_start >= min_arm_bytes {
			append(&out, s)
		}
	}
	return out, .None
}

// Advance `r` past all unreachable instructions in the current block until reaching
// the enclosing `else`/`catch`/`catch_all`/`delegate`/`end` at relative depth 0.
// Leaves `r.pos` pointing AT that delimiter so the caller processes it normally.
@(private="file")
skip_to_enclosing_delimiter :: proc(r: ^Reader) -> Error {
	skip_depth := 0
	for reader_remaining(r) > 0 {
		inst_pos := r.pos
		op, err := step_instruction(r)
		if err != .None { return err }
		switch op {
		case 0x02, 0x03, 0x04, 0x06, 0x1F:
			skip_depth += 1
		case 0x0B, 0x18:
			if skip_depth == 0 {
				r.pos = inst_pos
				return .None
			}
			skip_depth -= 1
		case 0x05, 0x07, 0x19:
			if skip_depth == 0 {
				r.pos = inst_pos
				return .None
			}
		}
	}
	return .Unexpected_EOF
}

Prune_Body_Stats :: struct {
	pruned_blocks:      int,
	folded_cold_calls:  int,
	truncated_tail_ops: int,
	bytes_saved:        int,
}

// Rewrite a single defined function body BEFORE reachability:
//   1. Prunes cold block arms (from `--prune-cold-blocks`) to 1-byte `unreachable`.
//   2. Folds direct `call $cold_def` / `return_call $cold_def` to `unreachable` (when `--on-cold=trap`).
//   3. Truncates unreachable dead tails after `unreachable`, `br`, `br_table`, `return`, `return_call`, `return_call_indirect`.
prune_code_body :: proc(
	body: []u8,
	n_func_imports: u32,
	profile_hot_defs: []bool,
	fold_cold_calls: bool,
	sites: []Block_Site,
	base_site_id: int,
	hot_blocks: []bool,
	stats: ^Prune_Body_Stats,
	allocator := context.allocator,
) -> ([]u8, bool, Error) {
	expr_off, err := skip_locals(body)
	if err != .None { return nil, false, err }
	expr := body[expr_off:]

	out := make([dynamic]u8, 0, len(body), allocator)
	write_bytes(&out, body[:expr_off])

	changed := false
	site_idx := 0
	r := reader_init(expr)
	depth := 1

	for depth > 0 && reader_remaining(&r) > 0 {
		inst_pos := r.pos

		// Check if a tracked block site begins at this exact instruction offset.
		for site_idx < len(sites) && sites[site_idx].arm_start < inst_pos {
			site_idx += 1
		}
		if site_idx < len(sites) && sites[site_idx].arm_start == inst_pos {
			gid := base_site_id + site_idx
			is_hot := gid < len(hot_blocks) && hot_blocks[gid]
			if !is_hot {
				write_byte(&out, 0x00) // unreachable
				r.pos = sites[site_idx].arm_end
				changed = true
				if stats != nil { stats.pruned_blocks += 1 }
				site_idx += 1
				continue
			}
			site_idx += 1
		}

		op, serr := step_instruction(&r)
		if serr != .None {
			delete(out)
			return nil, false, serr
		}

		// Fold direct call / return_call to a cold defined function -> `unreachable` + truncate tail!
		if fold_cold_calls && (op == 0x10 || op == 0x12) {
			cr := reader_init(expr[inst_pos + 1 : r.pos])
			callee, cerr := read_uleb32(&cr)
			if cerr == .None && callee >= n_func_imports {
				di := int(callee - n_func_imports)
				if di >= len(profile_hot_defs) || !profile_hot_defs[di] {
					write_byte(&out, 0x00) // unreachable
					before_skip := r.pos
					if sk_err := skip_to_enclosing_delimiter(&r); sk_err != .None {
						delete(out)
						return nil, false, sk_err
					}
					changed = true
					if stats != nil {
						stats.folded_cold_calls += 1
						if r.pos > before_skip { stats.truncated_tail_ops += 1 }
					}
					continue
				}
			}
		}

		// Copy instruction bytes normally.
		write_bytes(&out, expr[inst_pos : r.pos])

		switch op {
		case 0x02, 0x03, 0x04, 0x06, 0x1F:
			depth += 1
		case 0x0B, 0x18:
			depth -= 1
		case 0x00, 0x0C, 0x0E, 0x0F, 0x12, 0x13:
			// Unconditional control transfer: truncate any dead instructions before enclosing delimiter!
			before_skip := r.pos
			if sk_err := skip_to_enclosing_delimiter(&r); sk_err != .None {
				delete(out)
				return nil, false, sk_err
			}
			if r.pos > before_skip {
				changed = true
				if stats != nil { stats.truncated_tail_ops += 1 }
			}
		}
	}

	if !changed {
		delete(out)
		return nil, false, .None
	}
	if stats != nil && len(body) > len(out) {
		stats.bytes_saved += len(body) - len(out)
	}
	return out[:], true, .None
}

// ============================================================================
// Pass C: Dead-Local & `nop` Compaction
// ============================================================================

Compact_Stats :: struct {
	nops_stripped:    int,
	locals_removed:   int,
	bytes_saved:      int,
}

compact_code_body :: proc(
	body: []u8,
	n_params: u32,
	stats: ^Compact_Stats,
	allocator := context.allocator,
) -> ([]u8, bool, Error) {
	// Parse locals header into flat list of valtype byte slices.
	r := reader_init(body)
	n_groups, gerr := read_uleb32(&r)
	if gerr != .None { return nil, false, gerr }

	local_types := make([dynamic][]u8)
	defer delete(local_types)
	for _ in 0 ..< n_groups {
		cnt, cerr := read_uleb32(&r)
		if cerr != .None { return nil, false, cerr }
		vt_start := r.pos
		if verr := skip_valtype(&r); verr != .None { return nil, false, verr }
		vt := body[vt_start:r.pos]
		// Sanity guard against corrupted counts.
		if int(cnt) > 1_000_000 { return nil, false, .LEB_Overflow }
		for _ in 0 ..< cnt {
			append(&local_types, vt)
		}
	}
	expr_off := r.pos
	n_decl := len(local_types)
	total_locals := int(n_params) + n_decl

	// Scan expression for used locals and nops.
	used_decl := make([]bool, n_decl)
	defer delete(used_decl)
	n_nops := 0

	sr := reader_init(body[expr_off:])
	for reader_remaining(&sr) > 0 {
		inst_pos := sr.pos
		op, serr := step_instruction(&sr)
		if serr != .None { return nil, false, serr }
		if op == 0x01 {
			n_nops += 1
		} else if op == 0x20 || op == 0x21 || op == 0x22 {
			lr := reader_init(sr.data[inst_pos + 1 : sr.pos])
			lidx, lerr := read_uleb32(&lr)
			if lerr != .None { return nil, false, lerr }
			if int(lidx) >= int(n_params) && int(lidx) < total_locals {
				used_decl[int(lidx) - int(n_params)] = true
			}
		}
	}

	dead_locals := 0
	for u in used_decl {
		if !u { dead_locals += 1 }
	}
	if dead_locals == 0 && n_nops == 0 {
		return nil, false, .None
	}

	// Build local index remap and new run-length-encoded locals header.
	local_map := make([]u32, total_locals)
	defer delete(local_map)
	for i in 0 ..< int(n_params) {
		local_map[i] = u32(i)
	}

	Local_Group :: struct { cnt: u32, vt: []u8 }
	new_groups := make([dynamic]Local_Group)
	defer delete(new_groups)

	next_l := n_params
	for i in 0 ..< n_decl {
		if !used_decl[i] { continue }
		local_map[int(n_params) + i] = next_l
		next_l += 1
		vt := local_types[i]
		if len(new_groups) > 0 && bytes.equal(new_groups[len(new_groups) - 1].vt, vt) {
			new_groups[len(new_groups) - 1].cnt += 1
		} else {
			append(&new_groups, Local_Group{cnt = 1, vt = vt})
		}
	}

	out := make([dynamic]u8, 0, len(body), allocator)
	write_uleb32(&out, u32(len(new_groups)))
	for grp in new_groups {
		write_uleb32(&out, grp.cnt)
		write_bytes(&out, grp.vt)
	}

	// Rewrite expression: drop `nop` (0x01) and remap `local.get`/`set`/`tee`.
	rr := reader_init(body[expr_off:])
	for reader_remaining(&rr) > 0 {
		inst_pos := rr.pos
		op, serr := step_instruction(&rr)
		if serr != .None {
			delete(out)
			return nil, false, serr
		}
		if op == 0x01 {
			continue
		}
		if dead_locals > 0 && (op == 0x20 || op == 0x21 || op == 0x22) {
			lr := reader_init(rr.data[inst_pos + 1 : rr.pos])
			lidx, _ := read_uleb32(&lr)
			write_byte(&out, op)
			if int(lidx) < len(local_map) {
				write_uleb32(&out, local_map[lidx])
			} else {
				write_uleb32(&out, lidx)
			}
		} else {
			write_bytes(&out, rr.data[inst_pos : rr.pos])
		}
	}

	if stats != nil {
		stats.nops_stripped += n_nops
		stats.locals_removed += dead_locals
		if len(body) > len(out) {
			stats.bytes_saved += len(body) - len(out)
		}
	}
	return out[:], true, .None
}

// ============================================================================
// Pass A Passive-Segment Start-Init Rewriter (Splits Zero Runs in Passive Data!)
// ============================================================================

Passive_Chunk_Plan :: struct {
	orig_seg:    int,
	dst:         u32,
	new_seg_ids: [dynamic]u32,
	chunk_offs:  [dynamic]u32, // offset from original segment start
	chunk_lens:  [dynamic]u32,
}

// Rewrite `start_func` body replacing:
//   - `i32.const dst; i32.const 0; i32.const len; memory.init old_seg 0` -> sequence of chunk `memory.init`s
//   - `data.drop old_seg` -> sequence of chunk `data.drop`s
// Note: runs AFTER standard index remapping (so non-split segments already have their final data indices,
// OR runs on already-remapped start body with `orig_to_new_single` + `split_plans`).
rewrite_start_passive_splits :: proc(
	start_body: []u8,
	sites: []Passive_Init_Site,
	plans: map[int]Passive_Chunk_Plan, // orig_seg -> plan (only for segments that were split/emptied)
	data_map: []u32,                    // orig_seg -> new_seg (for non-split segments)
	allocator := context.allocator,
) -> ([]u8, Error) {
	expr_off, err := skip_locals(start_body)
	if err != .None { return nil, err }
	expr := start_body[expr_off:]

	// Index sites by `inst_start` for O(1) lookup while walking.
	site_by_start := make(map[int]Passive_Init_Site, len(sites))
	defer delete(site_by_start)
	for s in sites {
		if s.seg_idx in plans {
			site_by_start[s.inst_start] = s
		}
	}

	out := make([dynamic]u8, 0, len(start_body) + 128, allocator)
	write_bytes(&out, start_body[:expr_off])

	r := reader_init(expr)
	for reader_remaining(&r) > 0 {
		inst_pos := r.pos
		if site, ok := site_by_start[inst_pos]; ok {
			plan := plans[site.seg_idx]
			for k in 0 ..< len(plan.new_seg_ids) {
				write_byte(&out, 0x41) // i32.const (dst + chunk_off)
				write_sleb32(&out, i32(plan.dst + plan.chunk_offs[k]))
				write_byte(&out, 0x41) // i32.const 0
				write_sleb32(&out, 0)
				write_byte(&out, 0x41) // i32.const chunk_len
				write_sleb32(&out, i32(plan.chunk_lens[k]))
				write_byte(&out, 0xFC) // memory.init new_seg 0
				write_uleb32(&out, 8)
				write_uleb32(&out, plan.new_seg_ids[k])
				write_uleb32(&out, 0)
			}
			r.pos = site.inst_end
			continue
		}

		op, serr := step_instruction(&r)
		if serr != .None {
			delete(out)
			return nil, serr
		}

		if op == 0xFC {
			sr := reader_init(expr[inst_pos + 1 : r.pos])
			sub, _ := read_uleb32(&sr)
			if sub == 8 { // non-split memory.init
				didx, _ := read_uleb32(&sr)
				midx, _ := read_uleb32(&sr)
				write_byte(&out, 0xFC)
				write_uleb32(&out, 8)
				write_uleb32(&out, data_map[didx] if int(didx) < len(data_map) else didx)
				write_uleb32(&out, midx)
				continue
			} else if sub == 9 { // data.drop
				didx, _ := read_uleb32(&sr)
				if plan, is_split := plans[int(didx)]; is_split {
					for nid in plan.new_seg_ids {
						write_byte(&out, 0xFC)
						write_uleb32(&out, 9)
						write_uleb32(&out, nid)
					}
					continue
				}
				write_byte(&out, 0xFC)
				write_uleb32(&out, 9)
				write_uleb32(&out, data_map[didx] if int(didx) < len(data_map) else didx)
				continue
			}
		}

		write_bytes(&out, expr[inst_pos : r.pos])
	}
	return out[:], .None
}
