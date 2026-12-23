package wasm

import "core:bytes"

// Pure-Odin Identical Code Folding (`--icf` / `--icf=safe` / `--icf=all`).
// Iterates to a fixed point: folding identical callees makes their callers identical too!
//
// Soundness rule:
//   - `--icf=safe` (default when `--icf` is passed): NEVER folds two distinct address-taken
//     functions (functions present in a live elem table or referenced via `ref.func`),
//     guaranteeing 100% function-pointer equality (`fn_a == fn_b`). Non-address-taken
//     clones ARE folded into the address-taken representative (or smallest funcidx).
//   - `--icf=all`: folds all identical equivalence classes regardless of address-taken status.

Icf_Mode :: enum u8 {
	None = 0,
	Safe = 1,
	All  = 2,
}

Icf_Result :: struct {
	canon_func:       []u32, // old funcidx -> canonical representative old funcidx
	folded_funcs:     int,
	saved_code_bytes: int,
}

icf_result_destroy :: proc(res: ^Icf_Result) {
	delete(res.canon_func)
}

@(private="file")
fnv1a_64 :: proc(seed: u64, data: []u8) -> u64 {
	h := seed
	for b in data {
		h ~= u64(b)
		h *= 1099511628211
	}
	return h
}

// Canonicalize non-parameter local indices (idx >= n_params) by first-use order in `body`,
// preserving parameter indices (0 ..< n_params) and exact canonical valtypes in the locals
// declaration header. Unreferenced non-parameter locals are omitted from the canonical key.
@(private="file")
canonicalize_locals_first_use :: proc(
	body: []u8,
	n_params: u32,
	canon_type: []u32,
	allocator := context.allocator,
) -> ([]u8, bool, Error) {
	r := reader_init(body)
	n_groups, gerr := read_uleb32(&r)
	if gerr != .None { return nil, false, gerr }
	if n_groups == 0 {
		return nil, false, .None
	}

	Vt_Span :: struct { off, size: int }
	vt_arena := make([dynamic]u8, 0, int(n_groups) * 2)
	defer delete(vt_arena)
	group_vts := make([dynamic]Vt_Span, 0, bounded_cap(n_groups, reader_remaining(&r), 2))
	defer delete(group_vts)
	local_group := make([dynamic]int)
	defer delete(local_group)

	for _ in 0 ..< n_groups {
		cnt, cerr := read_uleb32(&r)
		if cerr != .None { return nil, false, cerr }
		if int(cnt) > 1_000_000 || len(local_group) + int(cnt) > 1_000_000 {
			return nil, false, .LEB_Overflow
		}
		vt_start := r.pos
		b, berr := read_byte(&r)
		if berr != .None { return nil, false, berr }
		span_off := len(vt_arena)
		if b == 0x63 || b == 0x64 {
			ht, herr := read_sleb33(&r)
			if herr != .None { return nil, false, herr }
			write_byte(&vt_arena, b)
			if ht >= 0 && int(ht) < len(canon_type) {
				write_sleb33(&vt_arena, i64(canon_type[ht]))
			} else {
				write_sleb33(&vt_arena, ht)
			}
		} else {
			write_bytes(&vt_arena, body[vt_start:r.pos])
		}
		gidx := len(group_vts)
		append(&group_vts, Vt_Span{off = span_off, size = len(vt_arena) - span_off})
		for _ in 0 ..< cnt {
			append(&local_group, gidx)
		}
	}

	expr_off := r.pos
	n_decl := len(local_group)
	if n_decl == 0 {
		return nil, false, .None
	}

	UNSEEN :: max(u32)
	local_remap := make([]u32, n_decl)
	defer delete(local_remap)
	for i in 0 ..< n_decl {
		local_remap[i] = UNSEEN
	}

	canon_groups := make([dynamic]int, 0, min(n_decl, 64))
	defer delete(canon_groups)
	next_rank: u32 = 0

	sr := reader_init(body[expr_off:])
	for reader_remaining(&sr) > 0 {
		inst_pos := sr.pos
		op, serr := step_instruction(&sr)
		if serr != .None { return nil, false, serr }
		if op == 0x20 || op == 0x21 || op == 0x22 {
			lr := reader_init(sr.data[inst_pos + 1 : sr.pos])
			lidx, lerr := read_uleb32(&lr)
			if lerr != .None { return nil, false, lerr }
			if lidx >= n_params {
				decl_i := int(lidx - n_params)
				if decl_i >= n_decl {
					return nil, false, .None
				}
				if local_remap[decl_i] == UNSEEN {
					local_remap[decl_i] = n_params + next_rank
					next_rank += 1
					append(&canon_groups, local_group[decl_i])
				}
			}
		}
	}

	// Build canonical RLE locals header.
	Rle_Group :: struct { cnt: u32, span: Vt_Span }
	rle := make([dynamic]Rle_Group, 0, min(len(canon_groups), 32))
	defer delete(rle)
	for gidx in canon_groups {
		sp := group_vts[gidx]
		vt := vt_arena[sp.off : sp.off + sp.size]
		if len(rle) > 0 {
			prev_sp := rle[len(rle) - 1].span
			prev_vt := vt_arena[prev_sp.off : prev_sp.off + prev_sp.size]
			if bytes.equal(prev_vt, vt) {
				rle[len(rle) - 1].cnt += 1
				continue
			}
		}
		append(&rle, Rle_Group{cnt = 1, span = sp})
	}

	out := make([dynamic]u8, 0, len(body), allocator)
	write_uleb32(&out, u32(len(rle)))
	for grp in rle {
		write_uleb32(&out, grp.cnt)
		write_bytes(&out, vt_arena[grp.span.off : grp.span.off + grp.span.size])
	}

	// Emit expression with canonicalized non-parameter local indices.
	rr := reader_init(body[expr_off:])
	for reader_remaining(&rr) > 0 {
		inst_pos := rr.pos
		op, serr := step_instruction(&rr)
		if serr != .None {
			delete(out)
			return nil, false, serr
		}
		if op == 0x20 || op == 0x21 || op == 0x22 {
			lr := reader_init(rr.data[inst_pos + 1 : rr.pos])
			lidx, _ := read_uleb32(&lr)
			write_byte(&out, op)
			if lidx >= n_params {
				write_uleb32(&out, local_remap[int(lidx - n_params)])
			} else {
				write_uleb32(&out, lidx)
			}
		} else {
			write_bytes(&out, rr.data[inst_pos : rr.pos])
		}
	}

	return out[:], true, .None
}

compute_icf :: proc(
	m: ^Module,
	rc: ^Reachability,
	mode: Icf_Mode,
	allocator := context.allocator,
) -> (Icf_Result, Error) {
	context.allocator = allocator
	n_funcs := int(total_func_count(m))
	res: Icf_Result
	res.canon_func = make([]u32, n_funcs, allocator)
	for i in 0 ..< n_funcs {
		res.canon_func[i] = u32(i)
	}
	if mode == .None || len(m.codes) < 2 {
		return res, .None
	}

	// Mark address-taken functions (elem table entries + ref.func targets).
	addr_taken := make([]bool, n_funcs)
	defer delete(addr_taken)
	for i in 0 ..< n_funcs {
		if rc.ref_func_used[i] {
			addr_taken[i] = true
		}
	}
	for seg, ei in m.elems {
		is_active := (seg.flags == 0 || seg.flags == 2 || seg.flags == 4 || seg.flags == 6)
		if !is_active && !rc.live_elem[ei] { continue }
		if seg.flags <= 3 {
			for fi in seg.func_indices {
				if int(fi) < n_funcs && rc.live_func[fi] {
					if seg.flags == 0 && rc.reloc_table_applied && len(rc.table_open) > 0 && !rc.table_open[0] {
						if !rc.reloc_live_table_func[fi] { continue }
					}
					addr_taken[fi] = true
				}
			}
		} else {
			for ex in seg.exprs {
				r := reader_init(ex)
				er: Expr_Refs
				defer expr_refs_destroy(&er)
				if walk_expr(&r, &er, nil, nil) == .None {
					for fi in er.ref_funcs {
						if int(fi) < n_funcs && rc.live_func[fi] {
							addr_taken[fi] = true
						}
					}
				}
			}
		}
	}

	SELF_SENTINEL :: u32(0xFFFFFFFF)

	Norm_Item :: struct {
		fidx:     u32,
		def_idx:  int,
		canon_ty: u32,
		norm:     []u8,
	}

	MAX_ROUNDS :: 16
	for _ in 0 ..< MAX_ROUNDS {
		items := make([dynamic]Norm_Item)
		defer {
			for it in items { delete(it.norm) }
			delete(items)
		}
		buckets := make(map[u64][dynamic]int)
		defer {
			for _, &b in buckets { delete(b) }
			delete(buckets)
		}

		for di in 0 ..< len(m.codes) {
			fidx := m.n_func_imports + u32(di)
			if !rc.live_func[fidx] || (len(rc.cold_stub_func) > int(fidx) && rc.cold_stub_func[fidx]) || res.canon_func[fidx] != fidx {
				continue
			}

			// Normalize body with current canon_func + canonical type IDs,
			// mapping self-calls to SELF_SENTINEL so identical self-recursive clones fold.
			saved := res.canon_func[fidx]
			res.canon_func[fidx] = SELF_SENTINEL
			remap := Index_Remap{
				func_map = res.canon_func,
				type_map = rc.canon_type,
			}
			norm, rerr := rewrite_code_body(m.codes[di], &remap)
			res.canon_func[fidx] = saved
			if rerr != .None {
				icf_result_destroy(&res)
				return Icf_Result{}, rerr
			}

			// Canonicalize non-parameter local indices in first-use order so semantically
			// identical clones differing only in local numbering hash and compare equal.
			if di < len(m.func_types) && int(m.func_types[di]) < len(m.types) {
				if np, nperr := func_param_count(m.types[m.func_types[di]]); nperr == .None {
					cnorm, did_canon, cerr := canonicalize_locals_first_use(norm, np, rc.canon_type)
					if cerr != .None {
						delete(norm)
						icf_result_destroy(&res)
						return Icf_Result{}, cerr
					}
					if did_canon {
						delete(norm)
						norm = cnorm
					}
				}
			}

			cty := rc.canon_type[m.func_types[di]]
			h := u64(14695981039346656037)
			cty_bytes := [4]u8{u8(cty), u8(cty >> 8), u8(cty >> 16), u8(cty >> 24)}
			h = fnv1a_64(h, cty_bytes[:])
			h = fnv1a_64(h, norm)

			item_idx := len(items)
			append(&items, Norm_Item{
				fidx     = fidx,
				def_idx  = di,
				canon_ty = cty,
				norm     = norm,
			})
			b := buckets[h]
			append(&b, item_idx)
			buckets[h] = b
		}

		folded_this_round := 0
		for _, idxs in buckets {
			if len(idxs) < 2 { continue }
			used := make([]bool, len(idxs))
			defer delete(used)

			for a_i in 0 ..< len(idxs) {
				if used[a_i] { continue }
				ia := items[idxs[a_i]]
				group := make([dynamic]int)
				defer delete(group)
				append(&group, idxs[a_i])
				used[a_i] = true

				for b_i in a_i + 1 ..< len(idxs) {
					if used[b_i] { continue }
					ib := items[idxs[b_i]]
					if ia.canon_ty == ib.canon_ty && bytes.equal(ia.norm, ib.norm) {
						append(&group, idxs[b_i])
						used[b_i] = true
					}
				}
				if len(group) < 2 { continue }

				if mode == .All {
					// Pick an address-taken rep if present, else first member.
					rep_pos := 0
					for g_idx, pos in group {
						if addr_taken[items[g_idx].fidx] {
							rep_pos = pos
							break
						}
					}
					rep_fidx := items[group[rep_pos]].fidx
					for g_idx, pos in group {
						if pos == rep_pos { continue }
						it := items[g_idx]
						res.canon_func[it.fidx] = rep_fidx
						res.folded_funcs += 1
						res.saved_code_bytes += len(m.codes[it.def_idx])
						folded_this_round += 1
					}
				} else {
					// Safe mode: keep ALL address-taken members distinct; fold all non-address-taken
					// members into the first address-taken member (or first non-address-taken member).
					rep_fidx: u32 = 0
					has_rep := false
					for g_idx in group {
						f := items[g_idx].fidx
						if addr_taken[f] {
							rep_fidx = f
							has_rep = true
							break
						}
					}
					if !has_rep {
						rep_fidx = items[group[0]].fidx
					}
					for g_idx in group {
						it := items[g_idx]
						if it.fidx == rep_fidx { continue }
						if addr_taken[it.fidx] { continue } // preserve distinct address-taken function pointers!
						res.canon_func[it.fidx] = rep_fidx
						res.folded_funcs += 1
						res.saved_code_bytes += len(m.codes[it.def_idx])
						folded_this_round += 1
					}
				}
			}
		}

		if folded_this_round == 0 {
			break
		}

		// Path-compress canon_func so every folded function points directly to its root representative.
		for f in 0 ..< n_funcs {
			cur := res.canon_func[f]
			for res.canon_func[cur] != cur {
				cur = res.canon_func[cur]
			}
			res.canon_func[f] = cur
		}
	}

	return res, .None
}
