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
