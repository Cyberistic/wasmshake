package wasm

// Pure-Odin Union-Find E-Graph Algebraic Superoptimizer (`--superopt`).
//
// Operates over maximal pure expression runs inside WebAssembly basic blocks.
// Performs bounded equality saturation over sound two's-complement i32/i64
// algebraic identities, strength reductions, bit-hacks (rotl/rotr), constant
// reassociation, and pure select folding, followed by LEB128-aware minimum-byte
// extraction.
//
// Soundness invariants:
//   - Only pure, non-trapping Wasm instructions enter the E-Graph (no div/rem/load/call).
//   - Any side-effecting, trapping, local-writing, or control-flow instruction acts as
//     a barrier that flushes the expression stack.
//   - At most one pre-existing operand-stack slot (`Stack_Slot`) may be referenced per
//     pure run; a rewrite is committed iff `Stack_Slot` appears either (a) once as the
//     very first leftmost leaf of the bottom-most expression, or (b) zero times (with a
//     leading `drop` accounted for in the byte-cost check).
//   - A run is rewritten iff the extracted bytecode is strictly smaller than the original.

import "core:math/bits"

Superopt_Report :: struct {
	funcs_rewritten: int,
	runs_rewritten:  int,
	egraph_merges:   int,
	bytes_saved:     int,
}

@(private="file")
E_Kind :: enum u8 {
	Stack_Slot, // pre-existing value on Wasm stack (at most 1 per run)
	Local_Get,
	Global_Get,
	I32_Const,
	I64_Const,
	// Unary ops
	I32_Eqz,
	I64_Eqz,
	I32_Clz,
	I32_Ctz,
	I32_Popcnt,
	I64_Clz,
	I64_Ctz,
	I64_Popcnt,
	// Binary i32 ops
	I32_Add,
	I32_Sub,
	I32_Mul,
	I32_And,
	I32_Or,
	I32_Xor,
	I32_Shl,
	I32_Shr_S,
	I32_Shr_U,
	I32_Rotl,
	I32_Rotr,
	I32_Eq,
	I32_Ne,
	// Binary i64 ops
	I64_Add,
	I64_Sub,
	I64_Mul,
	I64_And,
	I64_Or,
	I64_Xor,
	I64_Shl,
	I64_Shr_S,
	I64_Shr_U,
	I64_Rotl,
	I64_Rotr,
	I64_Eq,
	I64_Ne,
	// Ternary
	Select,
}

@(private="file")
E_Node :: struct {
	kind: E_Kind,
	a:    u32, // child 0 e-class (or local/global idx for leaves)
	b:    u32, // child 1 e-class
	c:    u32, // child 2 e-class (Select cond)
	val:  i64, // constant payload for I32_Const / I64_Const
}

@(private="file")
E_Class :: struct {
	nodes:       [dynamic]int, // indices into E_Graph.nodes
	has_i32:     bool,
	i32_val:     i32,
	has_i64:     bool,
	i64_val:     i64,
	best_cost:   int,
	best_tie:    int,
	best_node:   int,
}

@(private="file")
E_Graph :: struct {
	parent:        [dynamic]u32,
	classes:       [dynamic]E_Class,
	nodes:         [dynamic]E_Node,
	hashcons:      map[E_Node]u32,
	merges:        int,
	hashcons_hits: int,
}

@(private="file")
MAX_ENODES_PER_RUN :: 512

@(private="file")
MAX_SAT_ITERS :: 6

@(private="file")
eg_destroy :: proc(g: ^E_Graph) {
	delete(g.parent)
	for &cl in g.classes {
		delete(cl.nodes)
	}
	delete(g.classes)
	delete(g.nodes)
	delete(g.hashcons)
}

@(private="file")
eg_reset :: proc(g: ^E_Graph) {
	clear(&g.parent)
	for &cl in g.classes {
		delete(cl.nodes)
	}
	clear(&g.classes)
	clear(&g.nodes)
	clear(&g.hashcons)
	g.hashcons_hits = 0
}

@(private="file")
eg_find :: proc(g: ^E_Graph, id: u32) -> u32 {
	x := id
	for g.parent[x] != x {
		g.parent[x] = g.parent[g.parent[x]]
		x = g.parent[x]
	}
	return x
}

@(private="file")
eg_kind_arity :: proc(k: E_Kind) -> int {
	#partial switch k {
	case .Stack_Slot, .Local_Get, .Global_Get, .I32_Const, .I64_Const:
		return 0
	case .I32_Eqz, .I64_Eqz, .I32_Clz, .I32_Ctz, .I32_Popcnt, .I64_Clz, .I64_Ctz, .I64_Popcnt:
		return 1
	case .Select:
		return 3
	case:
		return 2
	}
}

@(private="file")
eg_is_commutative :: proc(k: E_Kind) -> bool {
	#partial switch k {
	case .I32_Add, .I32_Mul, .I32_And, .I32_Or, .I32_Xor, .I32_Eq, .I32_Ne,
	     .I64_Add, .I64_Mul, .I64_And, .I64_Or, .I64_Xor, .I64_Eq, .I64_Ne:
		return true
	}
	return false
}

@(private="file")
eg_canon_node :: proc(g: ^E_Graph, n: E_Node) -> E_Node {
	res := n
	ar := eg_kind_arity(res.kind)
	if ar >= 1 { res.a = eg_find(g, res.a) }
	if ar >= 2 { res.b = eg_find(g, res.b) }
	if ar >= 3 { res.c = eg_find(g, res.c) }
	// Canonicalize commutative binary ops so constants sit on the right (`b`).
	if ar == 2 && eg_is_commutative(res.kind) {
		a_const := g.classes[res.a].has_i32 || g.classes[res.a].has_i64
		b_const := g.classes[res.b].has_i32 || g.classes[res.b].has_i64
		if a_const && !b_const {
			res.a, res.b = res.b, res.a
		}
	}
	return res
}

@(private="file")
eg_add :: proc(g: ^E_Graph, raw_n: E_Node) -> u32 {
	n := eg_canon_node(g, raw_n)
	if cid, ok := g.hashcons[n]; ok {
		g.hashcons_hits += 1
		return eg_find(g, cid)
	}
	if len(g.nodes) >= MAX_ENODES_PER_RUN {
		// Cap reached: still add as isolated class only if needed for initial build.
	}
	node_idx := len(g.nodes)
	append(&g.nodes, n)
	cid := u32(len(g.classes))
	append(&g.parent, cid)
	cl := E_Class{best_cost = 1 << 28, best_tie = 1 << 28, best_node = -1}
	append(&cl.nodes, node_idx)
	if n.kind == .I32_Const {
		cl.has_i32 = true
		cl.i32_val = i32(n.val)
	} else if n.kind == .I64_Const {
		cl.has_i64 = true
		cl.i64_val = n.val
	}
	append(&g.classes, cl)
	g.hashcons[n] = cid
	return cid
}

@(private="file")
eg_union :: proc(g: ^E_Graph, a, b: u32) -> bool {
	ra := eg_find(g, a)
	rb := eg_find(g, b)
	if ra == rb { return false }
	// Merge smaller node list into larger.
	if len(g.classes[ra].nodes) < len(g.classes[rb].nodes) {
		ra, rb = rb, ra
	}
	g.parent[rb] = ra
	for ni in g.classes[rb].nodes {
		append(&g.classes[ra].nodes, ni)
	}
	if g.classes[rb].has_i32 && !g.classes[ra].has_i32 {
		g.classes[ra].has_i32 = true
		g.classes[ra].i32_val = g.classes[rb].i32_val
	}
	if g.classes[rb].has_i64 && !g.classes[ra].has_i64 {
		g.classes[ra].has_i64 = true
		g.classes[ra].i64_val = g.classes[rb].i64_val
	}
	g.merges += 1
	return true
}

@(private="file")
eg_rebuild :: proc(g: ^E_Graph) {
	// Re-canonicalize hashcons and merge newly equivalent nodes (congruence closure).
	for _ in 0 ..< 4 {
		merged := false
		clear(&g.hashcons)
		for ci in 0 ..< len(g.classes) {
			if eg_find(g, u32(ci)) != u32(ci) { continue }
			for ni in g.classes[ci].nodes {
				cn := eg_canon_node(g, g.nodes[ni])
				g.nodes[ni] = cn
				if prev, ok := g.hashcons[cn]; ok {
					if eg_union(g, u32(ci), prev) {
						merged = true
					}
				} else {
					g.hashcons[cn] = eg_find(g, u32(ci))
				}
			}
		}
		if !merged { break }
	}
}

@(private="file")
eg_add_i32 :: proc(g: ^E_Graph, v: i32) -> u32 {
	return eg_add(g, E_Node{kind = .I32_Const, val = i64(v)})
}

@(private="file")
eg_add_i64 :: proc(g: ^E_Graph, v: i64) -> u32 {
	return eg_add(g, E_Node{kind = .I64_Const, val = v})
}

@(private="file")
eval_i32_bin :: proc(k: E_Kind, a, b: i32) -> (i32, bool) {
	ua := u32(a)
	ub := u32(b)
	#partial switch k {
	case .I32_Add:   return i32(ua + ub), true
	case .I32_Sub:   return i32(ua - ub), true
	case .I32_Mul:   return i32(ua * ub), true
	case .I32_And:   return i32(ua & ub), true
	case .I32_Or:    return i32(ua | ub), true
	case .I32_Xor:   return i32(ua ~ ub), true
	case .I32_Shl:   return i32(ua << (ub & 31)), true
	case .I32_Shr_S: return a >> (ub & 31), true
	case .I32_Shr_U: return i32(ua >> (ub & 31)), true
	case .I32_Rotl:  return i32(bits.rotate_left32(ua, int(ub & 31))), true
	case .I32_Rotr:  return i32(bits.rotate_left32(ua, int((32 - (ub & 31)) & 31))), true
	case .I32_Eq:    return 1 if a == b else 0, true
	case .I32_Ne:    return 1 if a != b else 0, true
	}
	return 0, false
}

@(private="file")
eval_i64_bin :: proc(k: E_Kind, a, b: i64) -> (i64, bool, bool) {
	// returns (val, is_i32_result, ok)
	ua := u64(a)
	ub := u64(b)
	#partial switch k {
	case .I64_Add:   return i64(ua + ub), false, true
	case .I64_Sub:   return i64(ua - ub), false, true
	case .I64_Mul:   return i64(ua * ub), false, true
	case .I64_And:   return i64(ua & ub), false, true
	case .I64_Or:    return i64(ua | ub), false, true
	case .I64_Xor:   return i64(ua ~ ub), false, true
	case .I64_Shl:   return i64(ua << (ub & 63)), false, true
	case .I64_Shr_S: return a >> (ub & 63), false, true
	case .I64_Shr_U: return i64(ua >> (ub & 63)), false, true
	case .I64_Rotl:  return i64(bits.rotate_left64(ua, int(ub & 63))), false, true
	case .I64_Rotr:  return i64(bits.rotate_left64(ua, int((64 - (ub & 63)) & 63))), false, true
	case .I64_Eq:    return 1 if a == b else 0, true, true
	case .I64_Ne:    return 1 if a != b else 0, true, true
	}
	return 0, false, false
}

@(private="file")
eg_saturate :: proc(g: ^E_Graph) {
	Match_Union :: struct { lhs, rhs: u32 }
	pending := make([dynamic]Match_Union, 0, 32)
	defer delete(pending)

	for _ in 0 ..< MAX_SAT_ITERS {
		if len(g.nodes) >= MAX_ENODES_PER_RUN { break }
		clear(&pending)

		n_classes := len(g.classes)
		for ci in 0 ..< n_classes {
			if eg_find(g, u32(ci)) != u32(ci) { continue }
			n_in_class := len(g.classes[ci].nodes)
			for idx in 0 ..< n_in_class {
				if len(g.nodes) >= MAX_ENODES_PER_RUN { break }
				n := g.nodes[g.classes[ci].nodes[idx]]
				cid := u32(ci)

				#partial switch n.kind {
				// --- Unary folding & boolean simplifications ---
				case .I32_Eqz:
					ra := eg_find(g, n.a)
					if g.classes[ra].has_i32 {
						c := eg_add_i32(g, 1 if g.classes[ra].i32_val == 0 else 0)
						append(&pending, Match_Union{cid, c})
					}
					for ani in g.classes[ra].nodes {
						an := g.nodes[ani]
						if an.kind == .I32_Eq {
							append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Ne, a = an.a, b = an.b})})
						} else if an.kind == .I32_Ne {
							append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Eq, a = an.a, b = an.b})})
						} else if an.kind == .I64_Eq {
							append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Ne, a = an.a, b = an.b})})
						} else if an.kind == .I64_Ne {
							append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Eq, a = an.a, b = an.b})})
						}
					}

				case .I64_Eqz:
					ra := eg_find(g, n.a)
					if g.classes[ra].has_i64 {
						c := eg_add_i32(g, 1 if g.classes[ra].i64_val == 0 else 0)
						append(&pending, Match_Union{cid, c})
					}

				case .I32_Clz, .I32_Ctz, .I32_Popcnt:
					ra := eg_find(g, n.a)
					if g.classes[ra].has_i32 {
						uv := u32(g.classes[ra].i32_val)
						res: i32
						if n.kind == .I32_Clz { res = i32(bits.count_leading_zeros(uv)) }
						else if n.kind == .I32_Ctz { res = i32(bits.count_trailing_zeros(uv)) }
						else { res = i32(bits.count_ones(uv)) }
						append(&pending, Match_Union{cid, eg_add_i32(g, res)})
					}

				case .I64_Clz, .I64_Ctz, .I64_Popcnt:
					ra := eg_find(g, n.a)
					if g.classes[ra].has_i64 {
						uv := u64(g.classes[ra].i64_val)
						res: i64
						if n.kind == .I64_Clz { res = i64(bits.count_leading_zeros(uv)) }
						else if n.kind == .I64_Ctz { res = i64(bits.count_trailing_zeros(uv)) }
						else { res = i64(bits.count_ones(uv)) }
						append(&pending, Match_Union{cid, eg_add_i64(g, res)})
					}

				// --- Select ---
				case .Select:
					ra := eg_find(g, n.a)
					rb := eg_find(g, n.b)
					rc := eg_find(g, n.c)
					if ra == rb {
						append(&pending, Match_Union{cid, ra})
					} else if g.classes[rc].has_i32 {
						append(&pending, Match_Union{cid, ra if g.classes[rc].i32_val != 0 else rb})
					}

				// --- Binary i32 ops ---
				case .I32_Add, .I32_Sub, .I32_Mul, .I32_And, .I32_Or, .I32_Xor,
				     .I32_Shl, .I32_Shr_S, .I32_Shr_U, .I32_Rotl, .I32_Rotr, .I32_Eq, .I32_Ne:
					ra := eg_find(g, n.a)
					rb := eg_find(g, n.b)
					ca := g.classes[ra].has_i32
					cb := g.classes[rb].has_i32
					va := g.classes[ra].i32_val
					vb := g.classes[rb].i32_val

					// Constant fold
					if ca && cb {
						if fv, ok := eval_i32_bin(n.kind, va, vb); ok {
							append(&pending, Match_Union{cid, eg_add_i32(g, fv)})
							continue
						}
					}

					// Same-operand identities (x op x)
					if ra == rb {
						#partial switch n.kind {
						case .I32_Sub, .I32_Xor, .I32_Ne:
							append(&pending, Match_Union{cid, eg_add_i32(g, 0)})
						case .I32_Eq:
							append(&pending, Match_Union{cid, eg_add_i32(g, 1)})
						case .I32_And, .I32_Or:
							append(&pending, Match_Union{cid, ra})
						case .I32_Add:
							c1 := eg_add_i32(g, 1)
							append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Shl, a = ra, b = c1})})
						}
					}

					// Right-constant identities & strength reduction
					if cb {
						#partial switch n.kind {
						case .I32_Add:
							if vb == 0 { append(&pending, Match_Union{cid, ra}) }
							// Reassociate: (x + c1) + c2 -> x + (c1 + c2); (x - c1) + c2 -> x + (c2 - c1)
							for ani in g.classes[ra].nodes {
								an := g.nodes[ani]
								if an.kind == .I32_Add && g.classes[eg_find(g, an.b)].has_i32 {
									c1 := g.classes[eg_find(g, an.b)].i32_val
									sc := eg_add_i32(g, i32(u32(c1) + u32(vb)))
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Add, a = an.a, b = sc})})
								} else if an.kind == .I32_Sub && g.classes[eg_find(g, an.b)].has_i32 {
									c1 := g.classes[eg_find(g, an.b)].i32_val
									sc := eg_add_i32(g, i32(u32(vb) - u32(c1)))
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Add, a = an.a, b = sc})})
								}
							}
						case .I32_Sub:
							if vb == 0 { append(&pending, Match_Union{cid, ra}) }
							for ani in g.classes[ra].nodes {
								an := g.nodes[ani]
								if an.kind == .I32_Add && g.classes[eg_find(g, an.b)].has_i32 {
									c1 := g.classes[eg_find(g, an.b)].i32_val
									sc := eg_add_i32(g, i32(u32(c1) - u32(vb)))
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Add, a = an.a, b = sc})})
								} else if an.kind == .I32_Sub && g.classes[eg_find(g, an.b)].has_i32 {
									c1 := g.classes[eg_find(g, an.b)].i32_val
									sc := eg_add_i32(g, i32(u32(c1) + u32(vb)))
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Sub, a = an.a, b = sc})})
								}
							}
						case .I32_Mul:
							if vb == 0 {
								append(&pending, Match_Union{cid, eg_add_i32(g, 0)})
							} else if vb == 1 {
								append(&pending, Match_Union{cid, ra})
							} else {
								uv := u32(vb)
								if uv != 0 && (uv & (uv - 1)) == 0 {
									k := i32(bits.count_trailing_zeros(uv))
									ck := eg_add_i32(g, k)
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Shl, a = ra, b = ck})})
								}
							}
							for ani in g.classes[ra].nodes {
								an := g.nodes[ani]
								if an.kind == .I32_Mul && g.classes[eg_find(g, an.b)].has_i32 {
									c1 := g.classes[eg_find(g, an.b)].i32_val
									sc := eg_add_i32(g, i32(u32(c1) * u32(vb)))
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Mul, a = an.a, b = sc})})
								}
							}
						case .I32_And:
							if vb == 0 { append(&pending, Match_Union{cid, eg_add_i32(g, 0)}) }
							else if vb == -1 { append(&pending, Match_Union{cid, ra}) }
							for ani in g.classes[ra].nodes {
								an := g.nodes[ani]
								if an.kind == .I32_And && g.classes[eg_find(g, an.b)].has_i32 {
									c1 := g.classes[eg_find(g, an.b)].i32_val
									sc := eg_add_i32(g, c1 & vb)
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_And, a = an.a, b = sc})})
								}
							}
						case .I32_Or:
							if vb == 0 { append(&pending, Match_Union{cid, ra}) }
							else if vb == -1 { append(&pending, Match_Union{cid, eg_add_i32(g, -1)}) }
							for ani in g.classes[ra].nodes {
								an := g.nodes[ani]
								if an.kind == .I32_Or && g.classes[eg_find(g, an.b)].has_i32 {
									c1 := g.classes[eg_find(g, an.b)].i32_val
									sc := eg_add_i32(g, c1 | vb)
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Or, a = an.a, b = sc})})
								}
							}
						case .I32_Xor:
							if vb == 0 { append(&pending, Match_Union{cid, ra}) }
							for ani in g.classes[ra].nodes {
								an := g.nodes[ani]
								if an.kind == .I32_Xor && g.classes[eg_find(g, an.b)].has_i32 {
									c1 := g.classes[eg_find(g, an.b)].i32_val
									sc := eg_add_i32(g, c1 ~ vb)
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Xor, a = an.a, b = sc})})
								}
							}
						case .I32_Shl, .I32_Shr_S, .I32_Shr_U, .I32_Rotl, .I32_Rotr:
							k2 := u32(vb) & 31
							if k2 == 0 {
								append(&pending, Match_Union{cid, ra})
							} else if n.kind == .I32_Shl || n.kind == .I32_Shr_U {
								for ani in g.classes[ra].nodes {
									an := g.nodes[ani]
									if an.kind == n.kind && g.classes[eg_find(g, an.b)].has_i32 {
										k1 := u32(g.classes[eg_find(g, an.b)].i32_val) & 31
										if k1 + k2 < 32 {
											ck := eg_add_i32(g, i32(k1 + k2))
											append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = n.kind, a = an.a, b = ck})})
										} else {
											append(&pending, Match_Union{cid, eg_add_i32(g, 0)})
										}
									}
								}
							}
						case .I32_Eq:
							if vb == 0 {
								append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Eqz, a = ra})})
							}
						}
					}

					// Rotate synthesis: (x << k1) | (x >>> k2) -> rotl(x, k1) when k1 + k2 == 32 (and vice versa!)
					if n.kind == .I32_Or || n.kind == .I32_Xor {
						for ani in g.classes[ra].nodes {
							an := g.nodes[ani]
							if an.kind != .I32_Shl && an.kind != .I32_Shr_U { continue }
							ab := eg_find(g, an.b)
							if !g.classes[ab].has_i32 { continue }
							k1 := u32(g.classes[ab].i32_val) & 31
							if k1 == 0 { continue }
							ax := eg_find(g, an.a)
							want_kind: E_Kind = .I32_Shr_U if an.kind == .I32_Shl else .I32_Shl
							for bni in g.classes[rb].nodes {
								bn := g.nodes[bni]
								if bn.kind != want_kind { continue }
								if eg_find(g, bn.a) != ax { continue }
								bb := eg_find(g, bn.b)
								if !g.classes[bb].has_i32 { continue }
								k2 := u32(g.classes[bb].i32_val) & 31
								if k1 + k2 == 32 {
									rot_k := k1 if an.kind == .I32_Shl else k2
									ck := eg_add_i32(g, i32(rot_k))
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I32_Rotl, a = ax, b = ck})})
								}
							}
						}
					}

				// --- Binary i64 ops ---
				case .I64_Add, .I64_Sub, .I64_Mul, .I64_And, .I64_Or, .I64_Xor,
				     .I64_Shl, .I64_Shr_S, .I64_Shr_U, .I64_Rotl, .I64_Rotr, .I64_Eq, .I64_Ne:
					ra := eg_find(g, n.a)
					rb := eg_find(g, n.b)
					ca := g.classes[ra].has_i64
					cb := g.classes[rb].has_i64
					va := g.classes[ra].i64_val
					vb := g.classes[rb].i64_val

					if ca && cb {
						if fv, is32, ok := eval_i64_bin(n.kind, va, vb); ok {
							c := eg_add_i32(g, i32(fv)) if is32 else eg_add_i64(g, fv)
							append(&pending, Match_Union{cid, c})
							continue
						}
					}

					if ra == rb {
						#partial switch n.kind {
						case .I64_Sub, .I64_Xor:
							append(&pending, Match_Union{cid, eg_add_i64(g, 0)})
						case .I64_Ne:
							append(&pending, Match_Union{cid, eg_add_i32(g, 0)})
						case .I64_Eq:
							append(&pending, Match_Union{cid, eg_add_i32(g, 1)})
						case .I64_And, .I64_Or:
							append(&pending, Match_Union{cid, ra})
						case .I64_Add:
							c1 := eg_add_i64(g, 1)
							append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Shl, a = ra, b = c1})})
						}
					}

					if cb {
						#partial switch n.kind {
						case .I64_Add:
							if vb == 0 { append(&pending, Match_Union{cid, ra}) }
							for ani in g.classes[ra].nodes {
								an := g.nodes[ani]
								if an.kind == .I64_Add && g.classes[eg_find(g, an.b)].has_i64 {
									c1 := g.classes[eg_find(g, an.b)].i64_val
									sc := eg_add_i64(g, i64(u64(c1) + u64(vb)))
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Add, a = an.a, b = sc})})
								} else if an.kind == .I64_Sub && g.classes[eg_find(g, an.b)].has_i64 {
									c1 := g.classes[eg_find(g, an.b)].i64_val
									sc := eg_add_i64(g, i64(u64(vb) - u64(c1)))
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Add, a = an.a, b = sc})})
								}
							}
						case .I64_Sub:
							if vb == 0 { append(&pending, Match_Union{cid, ra}) }
							for ani in g.classes[ra].nodes {
								an := g.nodes[ani]
								if an.kind == .I64_Add && g.classes[eg_find(g, an.b)].has_i64 {
									c1 := g.classes[eg_find(g, an.b)].i64_val
									sc := eg_add_i64(g, i64(u64(c1) - u64(vb)))
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Add, a = an.a, b = sc})})
								} else if an.kind == .I64_Sub && g.classes[eg_find(g, an.b)].has_i64 {
									c1 := g.classes[eg_find(g, an.b)].i64_val
									sc := eg_add_i64(g, i64(u64(c1) + u64(vb)))
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Sub, a = an.a, b = sc})})
								}
							}
						case .I64_Mul:
							if vb == 0 {
								append(&pending, Match_Union{cid, eg_add_i64(g, 0)})
							} else if vb == 1 {
								append(&pending, Match_Union{cid, ra})
							} else {
								uv := u64(vb)
								if uv != 0 && (uv & (uv - 1)) == 0 {
									k := i64(bits.count_trailing_zeros(uv))
									ck := eg_add_i64(g, k)
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Shl, a = ra, b = ck})})
								}
							}
							for ani in g.classes[ra].nodes {
								an := g.nodes[ani]
								if an.kind == .I64_Mul && g.classes[eg_find(g, an.b)].has_i64 {
									c1 := g.classes[eg_find(g, an.b)].i64_val
									sc := eg_add_i64(g, i64(u64(c1) * u64(vb)))
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Mul, a = an.a, b = sc})})
								}
							}
						case .I64_And:
							if vb == 0 { append(&pending, Match_Union{cid, eg_add_i64(g, 0)}) }
							else if vb == -1 { append(&pending, Match_Union{cid, ra}) }
							for ani in g.classes[ra].nodes {
								an := g.nodes[ani]
								if an.kind == .I64_And && g.classes[eg_find(g, an.b)].has_i64 {
									c1 := g.classes[eg_find(g, an.b)].i64_val
									sc := eg_add_i64(g, c1 & vb)
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_And, a = an.a, b = sc})})
								}
							}
						case .I64_Or:
							if vb == 0 { append(&pending, Match_Union{cid, ra}) }
							else if vb == -1 { append(&pending, Match_Union{cid, eg_add_i64(g, -1)}) }
							for ani in g.classes[ra].nodes {
								an := g.nodes[ani]
								if an.kind == .I64_Or && g.classes[eg_find(g, an.b)].has_i64 {
									c1 := g.classes[eg_find(g, an.b)].i64_val
									sc := eg_add_i64(g, c1 | vb)
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Or, a = an.a, b = sc})})
								}
							}
						case .I64_Xor:
							if vb == 0 { append(&pending, Match_Union{cid, ra}) }
							for ani in g.classes[ra].nodes {
								an := g.nodes[ani]
								if an.kind == .I64_Xor && g.classes[eg_find(g, an.b)].has_i64 {
									c1 := g.classes[eg_find(g, an.b)].i64_val
									sc := eg_add_i64(g, c1 ~ vb)
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Xor, a = an.a, b = sc})})
								}
							}
						case .I64_Shl, .I64_Shr_S, .I64_Shr_U, .I64_Rotl, .I64_Rotr:
							k2 := u64(vb) & 63
							if k2 == 0 {
								append(&pending, Match_Union{cid, ra})
							} else if n.kind == .I64_Shl || n.kind == .I64_Shr_U {
								for ani in g.classes[ra].nodes {
									an := g.nodes[ani]
									if an.kind == n.kind && g.classes[eg_find(g, an.b)].has_i64 {
										k1 := u64(g.classes[eg_find(g, an.b)].i64_val) & 63
										if k1 + k2 < 64 {
											ck := eg_add_i64(g, i64(k1 + k2))
											append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = n.kind, a = an.a, b = ck})})
										} else {
											append(&pending, Match_Union{cid, eg_add_i64(g, 0)})
										}
									}
								}
							}
						case .I64_Eq:
							if vb == 0 {
								append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Eqz, a = ra})})
							}
						}
					}

					if n.kind == .I64_Or || n.kind == .I64_Xor {
						for ani in g.classes[ra].nodes {
							an := g.nodes[ani]
							if an.kind != .I64_Shl && an.kind != .I64_Shr_U { continue }
							ab := eg_find(g, an.b)
							if !g.classes[ab].has_i64 { continue }
							k1 := u64(g.classes[ab].i64_val) & 63
							if k1 == 0 { continue }
							ax := eg_find(g, an.a)
							want_kind: E_Kind = .I64_Shr_U if an.kind == .I64_Shl else .I64_Shl
							for bni in g.classes[rb].nodes {
								bn := g.nodes[bni]
								if bn.kind != want_kind { continue }
								if eg_find(g, bn.a) != ax { continue }
								bb := eg_find(g, bn.b)
								if !g.classes[bb].has_i64 { continue }
								k2 := u64(g.classes[bb].i64_val) & 63
								if k1 + k2 == 64 {
									rot_k := k1 if an.kind == .I64_Shl else k2
									ck := eg_add_i64(g, i64(rot_k))
									append(&pending, Match_Union{cid, eg_add(g, E_Node{kind = .I64_Rotl, a = ax, b = ck})})
								}
							}
						}
					}
				}
			}
		}

		changed := false
		for mu in pending {
			if eg_union(g, mu.lhs, mu.rhs) {
				changed = true
			}
		}
		if !changed { break }
		eg_rebuild(g)
	}
}

@(private="file")
sleb32_len :: proc(val: i32) -> int {
	v := val
	n := 0
	for {
		b := u8(v & 0x7F)
		v >>= 7
		n += 1
		if (v == 0 && (b & 0x40) == 0) || (v == -1 && (b & 0x40) != 0) {
			return n
		}
	}
}

@(private="file")
sleb64_len :: proc(val: i64) -> int {
	v := val
	n := 0
	for {
		b := u8(v & 0x7F)
		v >>= 7
		n += 1
		if (v == 0 && (b & 0x40) == 0) || (v == -1 && (b & 0x40) != 0) {
			return n
		}
	}
}

@(private="file")
eg_uleb32_len :: proc(val: u32) -> int {
	v := val
	n := 1
	for v >= 0x80 {
		v >>= 7
		n += 1
	}
	return n
}

@(private="file")
eg_node_self_bytes :: proc(n: E_Node) -> int {
	#partial switch n.kind {
	case .Stack_Slot:
		return 0 // already on top of Wasm operand stack
	case .Local_Get, .Global_Get:
		return 1 + eg_uleb32_len(n.a)
	case .I32_Const:
		return 1 + sleb32_len(i32(n.val))
	case .I64_Const:
		return 1 + sleb64_len(n.val)
	case:
		return 1 // all supported unary/binary/select ops are 1-byte opcodes
	}
}

// Compression-aware tie-breaker score (smaller is preferred when byte costs tie):
// prefers canonical `eqz` idioms, constants, shifts/rotates, and lower local indices.
@(private="file")
eg_node_tie_score :: proc(n: E_Node) -> int {
	#partial switch n.kind {
	case .Stack_Slot:             return 0
	case .I32_Eqz, .I64_Eqz:      return 1
	case .I32_Const, .I64_Const:  return 2
	case .I32_Shl, .I64_Shl:      return 3
	case .I32_Rotl, .I64_Rotl:    return 4
	case .I32_Rotr, .I64_Rotr:    return 5
	case .Local_Get:              return 10 + min(int(n.a), 10000)
	case .Global_Get:             return 20000 + min(int(n.a), 10000)
	case:                         return 30 + int(n.kind)
	}
}

// Statically known Wasm value type for non-leaf, non-polymorphic e-nodes eligible for `local.tee` CSE.
@(private="file")
eg_node_result_valtype :: proc(k: E_Kind) -> (u8, bool) {
	#partial switch k {
	case .I32_Eqz, .I64_Eqz, .I32_Clz, .I32_Ctz, .I32_Popcnt,
	     .I32_Add, .I32_Sub, .I32_Mul, .I32_And, .I32_Or, .I32_Xor,
	     .I32_Shl, .I32_Shr_S, .I32_Shr_U, .I32_Rotl, .I32_Rotr,
	     .I32_Eq, .I32_Ne, .I64_Eq, .I64_Ne:
		return 0x7F, true // i32
	case .I64_Clz, .I64_Ctz, .I64_Popcnt,
	     .I64_Add, .I64_Sub, .I64_Mul, .I64_And, .I64_Or, .I64_Xor,
	     .I64_Shl, .I64_Shr_S, .I64_Shr_U, .I64_Rotl, .I64_Rotr:
		return 0x7E, true // i64
	}
	return 0, false
}

// Bottom-up fixed-point LEB128-aware minimum byte cost extraction with compression tie-breaker.
@(private="file")
eg_compute_costs :: proc(g: ^E_Graph) {
	INF :: 1 << 28
	for &cl in g.classes {
		cl.best_cost = INF
		cl.best_tie = INF
		cl.best_node = -1
	}
	for _ in 0 ..< 16 {
		changed := false
		for ci in 0 ..< len(g.classes) {
			if eg_find(g, u32(ci)) != u32(ci) { continue }
			for ni in g.classes[ci].nodes {
				n := g.nodes[ni]
				ar := eg_kind_arity(n.kind)
				cost := eg_node_self_bytes(n)
				tie := eg_node_tie_score(n)
				valid := true
				if ar >= 1 {
					cl_a := &g.classes[eg_find(g, n.a)]
					if cl_a.best_cost >= INF {
						valid = false
					} else {
						cost += cl_a.best_cost
						tie = min(tie + cl_a.best_tie, INF - 1)
					}
				}
				if valid && ar >= 2 {
					cl_b := &g.classes[eg_find(g, n.b)]
					if cl_b.best_cost >= INF {
						valid = false
					} else {
						cost += cl_b.best_cost
						tie = min(tie + cl_b.best_tie, INF - 1)
					}
				}
				if valid && ar >= 3 {
					cl_c := &g.classes[eg_find(g, n.c)]
					if cl_c.best_cost >= INF {
						valid = false
					} else {
						cost += cl_c.best_cost
						tie = min(tie + cl_c.best_tie, INF - 1)
					}
				}
				if valid && (cost < g.classes[ci].best_cost || (cost == g.classes[ci].best_cost && tie < g.classes[ci].best_tie)) {
					g.classes[ci].best_cost = cost
					g.classes[ci].best_tie = tie
					g.classes[ci].best_node = ni
					changed = true
				}
			}
		}
		if !changed { break }
	}
}

@(private="file")
eg_kind_opcode :: proc(k: E_Kind) -> u8 {
	#partial switch k {
	case .Local_Get:  return 0x20
	case .Global_Get: return 0x23
	case .I32_Const:  return 0x41
	case .I64_Const:  return 0x42
	case .I32_Eqz:    return 0x45
	case .I32_Eq:     return 0x46
	case .I32_Ne:     return 0x47
	case .I64_Eqz:    return 0x50
	case .I64_Eq:     return 0x51
	case .I64_Ne:     return 0x52
	case .I32_Clz:    return 0x67
	case .I32_Ctz:    return 0x68
	case .I32_Popcnt: return 0x69
	case .I32_Add:    return 0x6A
	case .I32_Sub:    return 0x6B
	case .I32_Mul:    return 0x6C
	case .I32_And:    return 0x71
	case .I32_Or:     return 0x72
	case .I32_Xor:    return 0x73
	case .I32_Shl:    return 0x74
	case .I32_Shr_S:  return 0x75
	case .I32_Shr_U:  return 0x76
	case .I32_Rotl:   return 0x77
	case .I32_Rotr:   return 0x78
	case .I64_Clz:    return 0x79
	case .I64_Ctz:    return 0x7A
	case .I64_Popcnt: return 0x7B
	case .I64_Add:    return 0x7C
	case .I64_Sub:    return 0x7D
	case .I64_Mul:    return 0x7E
	case .I64_And:    return 0x83
	case .I64_Or:     return 0x84
	case .I64_Xor:    return 0x85
	case .I64_Shl:    return 0x86
	case .I64_Shr_S:  return 0x87
	case .I64_Shr_U:  return 0x88
	case .I64_Rotl:   return 0x89
	case .I64_Rotr:   return 0x8A
	case .Select:     return 0x1B
	}
	return 0x01
}

@(private="file")
Emit_State :: struct {
	slot_uses:       int,
	slot_was_first:  bool,
	emitted_any:     bool,
	depth:           int,
	aborted:         bool,
}

@(private="file")
Dag_Share_Slot :: struct {
	rc:         u32,
	local_idx:  u32,
	valtype:    u8,
	emitted:    bool,
	get_count:  int,
}

@(private="file")
eg_emit_class :: proc(g: ^E_Graph, cid: u32, out: ^[dynamic]u8, st: ^Emit_State, shares: []Dag_Share_Slot = nil) {
	if st.aborted { return }
	if st.depth > 64 { st.aborted = true; return }
	st.depth += 1
	defer st.depth -= 1

	rc := eg_find(g, cid)

	// If this e-class is materialized into a scratch local, reuse via `local.get` on subsequent visits.
	share_pos := -1
	for &sh, idx in shares {
		if sh.rc == rc {
			if sh.emitted {
				st.emitted_any = true
				write_byte(out, 0x20) // local.get
				write_uleb32(out, sh.local_idx)
				sh.get_count += 1
				return
			}
			share_pos = idx
			break
		}
	}

	ni := g.classes[rc].best_node
	if ni < 0 { st.aborted = true; return }
	n := g.nodes[ni]
	ar := eg_kind_arity(n.kind)

	if n.kind == .Stack_Slot {
		if !st.emitted_any && st.slot_uses == 0 {
			st.slot_was_first = true
		}
		st.slot_uses += 1
		st.emitted_any = true
		return
	}

	if ar >= 1 { eg_emit_class(g, n.a, out, st, shares) }
	if ar >= 2 { eg_emit_class(g, n.b, out, st, shares) }
	if ar >= 3 { eg_emit_class(g, n.c, out, st, shares) }
	if st.aborted { return }

	st.emitted_any = true
	op := eg_kind_opcode(n.kind)
	write_byte(out, op)
	#partial switch n.kind {
	case .Local_Get, .Global_Get:
		write_uleb32(out, n.a)
	case .I32_Const:
		write_sleb32(out, i32(n.val))
	case .I64_Const:
		write_sleb64(out, n.val)
	}

	if share_pos >= 0 {
		write_byte(out, 0x22) // local.tee
		write_uleb32(out, shares[share_pos].local_idx)
		shares[share_pos].emitted = true
	}
}

// O(V+E) topological DAG in-degree & Stack_Slot reachability analysis over `best_node` pointers.
@(private="file")
eg_analyze_dag :: proc(
	g: ^E_Graph,
	cid: u32,
	uses: []int,
	has_slot: []bool,
	depth: int,
	aborted: ^bool,
) -> bool {
	if aborted^ { return true }
	if depth > 64 { aborted^ = true; return true }

	rc := eg_find(g, cid)
	uses[rc] += 1
	if uses[rc] > 1 {
		return has_slot[rc]
	}

	ni := g.classes[rc].best_node
	if ni < 0 { aborted^ = true; return true }
	n := g.nodes[ni]
	if n.kind == .Stack_Slot {
		has_slot[rc] = true
		return true
	}

	ar := eg_kind_arity(n.kind)
	slot := false
	if ar >= 1 && eg_analyze_dag(g, n.a, uses, has_slot, depth + 1, aborted) { slot = true }
	if ar >= 2 && eg_analyze_dag(g, n.b, uses, has_slot, depth + 1, aborted) { slot = true }
	if ar >= 3 && eg_analyze_dag(g, n.c, uses, has_slot, depth + 1, aborted) { slot = true }
	has_slot[rc] = slot
	return slot
}

@(private="file")
Eg_Local_Group :: struct {
	cnt: u32,
	vt:  []u8,
}

@(private="file")
eg_parse_locals :: proc(body: []u8, groups: ^[dynamic]Eg_Local_Group) -> (n_decl: u32, expr_off: int, ok: bool) {
	r := reader_init(body)
	n_groups, gerr := read_uleb32(&r)
	if gerr != .None { return 0, 0, false }
	total: u64 = 0
	for _ in 0 ..< n_groups {
		cnt, cerr := read_uleb32(&r)
		if cerr != .None { return 0, 0, false }
		vt_start := r.pos
		if verr := skip_valtype(&r); verr != .None { return 0, 0, false }
		total += u64(cnt)
		if total > 1_000_000 { return 0, 0, false }
		append(groups, Eg_Local_Group{cnt = cnt, vt = body[vt_start:r.pos]})
	}
	return u32(total), r.pos, true
}

@(private="file")
eg_locals_header_bytes :: proc(orig_groups: []Eg_Local_Group, added: []u8) -> int {
	if len(added) == 0 {
		n := eg_uleb32_len(u32(len(orig_groups)))
		for grp in orig_groups {
			n += eg_uleb32_len(grp.cnt) + len(grp.vt)
		}
		return n
	}

	// Count RLE groups formed by orig_groups + added.
	total_groups := len(orig_groups)
	body_bytes := 0
	for grp, i in orig_groups {
		if i < len(orig_groups) - 1 {
			body_bytes += eg_uleb32_len(grp.cnt) + len(grp.vt)
		}
	}

	have_cur := false
	cur_cnt: u32 = 0
	cur_single: u8 = 0
	cur_is_single := false
	if len(orig_groups) > 0 {
		last := orig_groups[len(orig_groups) - 1]
		if len(last.vt) == 1 {
			have_cur = true
			cur_cnt = last.cnt
			cur_single = last.vt[0]
			cur_is_single = true
		} else {
			body_bytes += eg_uleb32_len(last.cnt) + len(last.vt)
		}
	}

	for vt_b in added {
		if have_cur && cur_is_single && cur_single == vt_b {
			cur_cnt += 1
		} else {
			if have_cur {
				body_bytes += eg_uleb32_len(cur_cnt) + 1
			}
			have_cur = true
			cur_is_single = true
			cur_single = vt_b
			cur_cnt = 1
			total_groups += 1
		}
	}
	if have_cur {
		body_bytes += eg_uleb32_len(cur_cnt) + 1
	}
	return eg_uleb32_len(u32(total_groups)) + body_bytes
}

@(private="file")
eg_write_locals_header :: proc(out: ^[dynamic]u8, orig_groups: []Eg_Local_Group, added: []u8) {
	if len(added) == 0 {
		write_uleb32(out, u32(len(orig_groups)))
		for grp in orig_groups {
			write_uleb32(out, grp.cnt)
			write_bytes(out, grp.vt)
		}
		return
	}

	Rle_Tail :: struct { cnt: u32, vt: u8 }
	tail := make([dynamic]Rle_Tail, 0, len(added) + 1)
	defer delete(tail)

	prefix_count := len(orig_groups)
	if len(orig_groups) > 0 && len(orig_groups[len(orig_groups) - 1].vt) == 1 {
		last := orig_groups[len(orig_groups) - 1]
		append(&tail, Rle_Tail{cnt = last.cnt, vt = last.vt[0]})
		prefix_count -= 1
	}
	for vt_b in added {
		if len(tail) > 0 && tail[len(tail) - 1].vt == vt_b {
			tail[len(tail) - 1].cnt += 1
		} else {
			append(&tail, Rle_Tail{cnt = 1, vt = vt_b})
		}
	}

	write_uleb32(out, u32(prefix_count + len(tail)))
	for i in 0 ..< prefix_count {
		write_uleb32(out, orig_groups[i].cnt)
		write_bytes(out, orig_groups[i].vt)
	}
	for t in tail {
		write_uleb32(out, t.cnt)
		write_byte(out, t.vt)
	}
}

@(private="file")
op_to_ekind :: proc(op: u8) -> (E_Kind, bool) {
	switch op {
	case 0x20: return .Local_Get, true
	case 0x23: return .Global_Get, true
	case 0x41: return .I32_Const, true
	case 0x42: return .I64_Const, true
	case 0x45: return .I32_Eqz, true
	case 0x46: return .I32_Eq, true
	case 0x47: return .I32_Ne, true
	case 0x50: return .I64_Eqz, true
	case 0x51: return .I64_Eq, true
	case 0x52: return .I64_Ne, true
	case 0x67: return .I32_Clz, true
	case 0x68: return .I32_Ctz, true
	case 0x69: return .I32_Popcnt, true
	case 0x6A: return .I32_Add, true
	case 0x6B: return .I32_Sub, true
	case 0x6C: return .I32_Mul, true
	case 0x71: return .I32_And, true
	case 0x72: return .I32_Or, true
	case 0x73: return .I32_Xor, true
	case 0x74: return .I32_Shl, true
	case 0x75: return .I32_Shr_S, true
	case 0x76: return .I32_Shr_U, true
	case 0x77: return .I32_Rotl, true
	case 0x78: return .I32_Rotr, true
	case 0x79: return .I64_Clz, true
	case 0x7A: return .I64_Ctz, true
	case 0x7B: return .I64_Popcnt, true
	case 0x7C: return .I64_Add, true
	case 0x7D: return .I64_Sub, true
	case 0x7E: return .I64_Mul, true
	case 0x83: return .I64_And, true
	case 0x84: return .I64_Or, true
	case 0x85: return .I64_Xor, true
	case 0x86: return .I64_Shl, true
	case 0x87: return .I64_Shr_S, true
	case 0x88: return .I64_Shr_U, true
	case 0x89: return .I64_Rotl, true
	case 0x8A: return .I64_Rotr, true
	case 0x1B: return .Select, true
	}
	return .Stack_Slot, false
}

// Optimize a single function body using the E-Graph algebraic superoptimizer
// (including DAG-aware `local.tee` CSE when `n_params >= 0`).
superopt_code_body :: proc(
	body: []u8,
	stats: ^Superopt_Report = nil,
	allocator := context.allocator,
	n_params: i32 = -1,
) -> ([]u8, bool, Error) {
	orig_groups := make([dynamic]Eg_Local_Group)
	defer delete(orig_groups)

	eoff: int
	n_decl: u32 = 0
	can_cse := false
	if n_params >= 0 {
		nd, off, ok := eg_parse_locals(body, &orig_groups)
		if ok {
			n_decl = nd
			eoff = off
			can_cse = true
		} else {
			clear(&orig_groups)
			off2, eerr := skip_locals(body)
			if eerr != .None { return nil, false, eerr }
			eoff = off2
		}
	} else {
		off2, eerr := skip_locals(body)
		if eerr != .None { return nil, false, eerr }
		eoff = off2
	}
	base_new_local := u32(max(n_params, 0)) + n_decl
	expr := body[eoff:]

	Span :: struct { start, end: int, op: u8 }
	spans := make([dynamic]Span, 0, max(len(expr) / 3, 8))
	defer delete(spans)
	r := reader_init(expr)
	for reader_remaining(&r) > 0 {
		s := r.pos
		op, serr := step_instruction(&r)
		if serr != .None { return nil, false, serr }
		append(&spans, Span{start = s, end = r.pos, op = op})
	}
	if len(spans) < 2 { return nil, false, .None }

	g: E_Graph
	defer eg_destroy(&g)

	stack := make([dynamic]u32, 0, 16)
	defer delete(stack)

	cand_buf := make([dynamic]u8, 0, 64)
	defer delete(cand_buf)

	dag_buf := make([dynamic]u8, 0, 64)
	defer delete(dag_buf)

	added_locals := make([dynamic]u8)
	defer delete(added_locals)

	expr_out := make([dynamic]u8, 0, len(expr))
	defer delete(expr_out)

	run_start_byte := 0
	run_end_byte := 0
	in_run := false
	used_slot := false
	any_rewritten := false

	Cse_Cand :: struct {
		rc:       u32,
		uses:     int,
		cost:     int,
		vt:       u8,
		est_save: int,
	}

	eval_emit_valid :: proc(st: Emit_State, used_slot: bool) -> (valid: bool, needs_drop: bool) {
		if st.aborted { return false, false }
		if !used_slot { return true, false }
		if st.slot_uses == 1 && st.slot_was_first { return true, false }
		if st.slot_uses == 0 { return true, true }
		return false, false
	}

	assign_cse_slots :: proc(
		cands: []Cse_Cand,
		base_new_local: u32,
		added_locals: []u8,
		tent_added: ^[dynamic]u8,
		shares: ^[dynamic]Dag_Share_Slot,
	) {
		clear(tent_added)
		append(tent_added, ..added_locals)
		clear(shares)

		claimed := make([dynamic]bool, len(tent_added))
		defer delete(claimed)

		for c in cands {
			if len(shares) >= 4 { break }
			// Try reusing an unclaimed scratch local of the same valtype from earlier runs.
			found_pos := -1
			for vt, pos in tent_added {
				if !claimed[pos] && vt == c.vt {
					found_pos = pos
					break
				}
			}
			appended_new := false
			lidx: u32
			if found_pos >= 0 {
				lidx = base_new_local + u32(found_pos)
			} else {
				lidx = base_new_local + u32(len(tent_added))
				appended_new = true
			}
			lbytes := 1 + eg_uleb32_len(lidx)
			// Require local.tee + (uses-1)*local.get to strictly save bytecode over duplicating.
			if (c.uses - 1) * (c.cost - lbytes) - lbytes <= 0 {
				continue
			}
			if found_pos >= 0 {
				claimed[found_pos] = true
			} else if appended_new {
				append(tent_added, c.vt)
				append(&claimed, true)
			}
			append(shares, Dag_Share_Slot{
				rc        = c.rc,
				local_idx = lidx,
				valtype   = c.vt,
			})
		}
	}

	flush_run := proc(
		g: ^E_Graph,
		stack: ^[dynamic]u32,
		cand_buf: ^[dynamic]u8,
		dag_buf: ^[dynamic]u8,
		expr_out: ^[dynamic]u8,
		expr: []u8,
		run_start_byte: int,
		run_end_byte: int,
		used_slot: bool,
		can_cse: bool,
		base_new_local: u32,
		orig_groups: []Eg_Local_Group,
		added_locals: ^[dynamic]u8,
		any_rewritten: ^bool,
		stats: ^Superopt_Report,
	) {
		orig := expr[run_start_byte:run_end_byte]
		if len(orig) == 0 { return }

		rewrote := false
		if len(stack) > 0 && len(g.nodes) >= 2 && len(g.nodes) < MAX_ENODES_PER_RUN {
			prev_merges := g.merges
			eg_saturate(g)
			if g.merges > prev_merges || (can_cse && g.hashcons_hits > 0) {
				eg_compute_costs(g)

				// 1. Standard tree extraction candidate.
				clear(cand_buf)
				tree_st: Emit_State
				for cid in stack {
					eg_emit_class(g, cid, cand_buf, &tree_st)
				}
				tree_valid, tree_drop := eval_emit_valid(tree_st, used_slot)
				best_total := len(orig)
				pick_mode := 0 // 0 = orig, 1 = tree, 2 = dag
				if tree_valid {
					tree_total := len(cand_buf) + (1 if tree_drop else 0)
					if tree_total < best_total {
						best_total = tree_total
						pick_mode = 1
					}
				}

				// 2. DAG-aware `local.tee` CSE candidate for shared multi-use subexpressions.
				dag_drop := false
				tent_added := make([dynamic]u8)
				defer delete(tent_added)
				if can_cse {
					n_cls := len(g.classes)
					uses := make([]int, n_cls)
					defer delete(uses)
					has_slot := make([]bool, n_cls)
					defer delete(has_slot)
					dag_aborted := false
					for cid in stack {
						eg_analyze_dag(g, cid, uses, has_slot, 0, &dag_aborted)
					}
					if !dag_aborted {
						cands := make([dynamic]Cse_Cand, 0, 8)
						defer delete(cands)
						for ci in 0 ..< n_cls {
							if eg_find(g, u32(ci)) != u32(ci) { continue }
							if uses[ci] < 2 || has_slot[ci] { continue }
							ni := g.classes[ci].best_node
							if ni < 0 || g.classes[ci].best_cost < 4 { continue }
							vt, vtok := eg_node_result_valtype(g.nodes[ni].kind)
							if !vtok { continue }
							append(&cands, Cse_Cand{
								rc       = u32(ci),
								uses     = uses[ci],
								cost     = g.classes[ci].best_cost,
								vt       = vt,
								est_save = (uses[ci] - 1) * g.classes[ci].best_cost,
							})
						}
						if len(cands) > 0 {
							// Sort by descending estimated savings (deterministic tie-break by rc).
							for i in 1 ..< len(cands) {
								key := cands[i]
								j := i - 1
								for j >= 0 && (cands[j].est_save < key.est_save || (cands[j].est_save == key.est_save && cands[j].rc > key.rc)) {
									cands[j + 1] = cands[j]
									j -= 1
								}
								cands[j + 1] = key
							}

							shares := make([dynamic]Dag_Share_Slot, 0, 4)
							defer delete(shares)
							assign_cse_slots(cands[:], base_new_local, added_locals[:], &tent_added, &shares)

							if len(shares) > 0 {
								clear(dag_buf)
								dag_st: Emit_State
								for cid in stack {
									eg_emit_class(g, cid, dag_buf, &dag_st, shares[:])
								}

								// Drop any shared slot that ended up with 0 `local.get` reuses
								// (e.g. subsumed by a shared enclosing parent) and re-emit cleanly.
								if !dag_st.aborted {
									had_unused := false
									for sh in shares {
										if sh.get_count == 0 { had_unused = true; break }
									}
									if had_unused {
										kept_cands := make([dynamic]Cse_Cand, 0, len(shares))
										defer delete(kept_cands)
										for sh in shares {
											if sh.get_count == 0 { continue }
											for c in cands {
												if c.rc == sh.rc {
													append(&kept_cands, c)
													break
												}
											}
										}
										assign_cse_slots(kept_cands[:], base_new_local, added_locals[:], &tent_added, &shares)
										clear(dag_buf)
										dag_st = Emit_State{}
										if len(shares) > 0 {
											for cid in stack {
												eg_emit_class(g, cid, dag_buf, &dag_st, shares[:])
											}
										}
									}
								}

								if len(shares) > 0 {
									dv, dd := eval_emit_valid(dag_st, used_slot)
									if dv {
										hdr_delta := eg_locals_header_bytes(orig_groups, tent_added[:]) - eg_locals_header_bytes(orig_groups, added_locals[:])
										dag_total := len(dag_buf) + (1 if dd else 0) + hdr_delta
										if dag_total < best_total {
											best_total = dag_total
											dag_drop = dd
											pick_mode = 2
										}
									}
								}
							}
						}
					}
				}

				if pick_mode == 2 {
					clear(added_locals)
					append(added_locals, ..tent_added[:])
					if dag_drop { write_byte(expr_out, 0x1A) }
					write_bytes(expr_out, dag_buf[:])
					rewrote = true
					any_rewritten^ = true
					if stats != nil {
						stats.runs_rewritten += 1
						stats.egraph_merges += g.merges - prev_merges
						stats.bytes_saved += len(orig) - best_total
					}
				} else if pick_mode == 1 {
					if tree_drop { write_byte(expr_out, 0x1A) }
					write_bytes(expr_out, cand_buf[:])
					rewrote = true
					any_rewritten^ = true
					if stats != nil {
						stats.runs_rewritten += 1
						stats.egraph_merges += g.merges - prev_merges
						stats.bytes_saved += len(orig) - best_total
					}
				}
			}
		}

		if !rewrote {
			write_bytes(expr_out, orig)
		}
		eg_reset(g)
		clear(stack)
	}

	for sp in spans {
		kind, ok := op_to_ekind(sp.op)
		if !ok {
			if in_run {
				flush_run(&g, &stack, &cand_buf, &dag_buf, &expr_out, expr, run_start_byte, run_end_byte, used_slot, can_cse, base_new_local, orig_groups[:], &added_locals, &any_rewritten, stats)
				in_run = false
				used_slot = false
			}
			write_bytes(&expr_out, expr[sp.start:sp.end])
			continue
		}

		ar := eg_kind_arity(kind)
		// Check if we would need a pre-existing operand-stack slot.
		need_slots := ar - len(stack)
		if need_slots > 1 || (need_slots == 1 && used_slot) || len(g.nodes) >= MAX_ENODES_PER_RUN - 8 {
			if in_run {
				flush_run(&g, &stack, &cand_buf, &dag_buf, &expr_out, expr, run_start_byte, run_end_byte, used_slot, can_cse, base_new_local, orig_groups[:], &added_locals, &any_rewritten, stats)
				in_run = false
				used_slot = false
			}
			// If this single op still needs > 1 pre-existing stack slots, emit it directly as a barrier.
			if ar > 1 {
				write_bytes(&expr_out, expr[sp.start:sp.end])
				continue
			}
		}

		if !in_run {
			run_start_byte = sp.start
			in_run = true
			used_slot = false
		}

		node := E_Node{kind = kind}
		if ar == 0 {
			ir := reader_init(expr[sp.start + 1 : sp.end])
			#partial switch kind {
			case .Local_Get, .Global_Get:
				idx, _ := read_uleb32(&ir)
				node.a = idx
			case .I32_Const:
				v, _ := read_sleb32(&ir)
				node.val = i64(v)
			case .I64_Const:
				v, _ := read_sleb64(&ir)
				node.val = v
			}
		} else if ar == 1 {
			if len(stack) == 0 {
				node.a = eg_add(&g, E_Node{kind = .Stack_Slot})
				used_slot = true
			} else {
				node.a = pop(&stack)
			}
		} else if ar == 2 {
			node.b = pop(&stack)
			if len(stack) == 0 {
				node.a = eg_add(&g, E_Node{kind = .Stack_Slot})
				used_slot = true
			} else {
				node.a = pop(&stack)
			}
		} else if ar == 3 {
			node.c = pop(&stack)
			node.b = pop(&stack)
			if len(stack) == 0 {
				node.a = eg_add(&g, E_Node{kind = .Stack_Slot})
				used_slot = true
			} else {
				node.a = pop(&stack)
			}
		}

		cid := eg_add(&g, node)
		append(&stack, cid)
		run_end_byte = sp.end
	}

	if in_run {
		flush_run(&g, &stack, &cand_buf, &dag_buf, &expr_out, expr, run_start_byte, run_end_byte, used_slot, can_cse, base_new_local, orig_groups[:], &added_locals, &any_rewritten, stats)
	}

	if !any_rewritten {
		return nil, false, .None
	}

	final_out := make([dynamic]u8, 0, len(body), allocator)
	if len(added_locals) > 0 {
		eg_write_locals_header(&final_out, orig_groups[:], added_locals[:])
	} else {
		write_bytes(&final_out, body[:eoff])
	}
	write_bytes(&final_out, expr_out[:])

	if len(final_out) >= len(body) {
		delete(final_out)
		return nil, false, .None
	}
	if stats != nil { stats.funcs_rewritten += 1 }
	return final_out[:], true, .None
}

// Run E-Graph algebraic superoptimization across all defined functions in `m`.
superopt_module :: proc(m: ^Module, allocator := context.allocator) -> ([]u8, Superopt_Report, Error) {
	context.allocator = allocator
	rep: Superopt_Report

	work := m^
	work.codes = make([dynamic][]u8, len(m.codes))
	defer delete(work.codes)
	copy(work.codes[:], m.codes[:])

	owned := make([dynamic][]u8)
	defer {
		for b in owned { delete(b) }
		delete(owned)
	}

	for di in 0 ..< len(work.codes) {
		n_params: i32 = -1
		if di < len(m.func_types) && int(m.func_types[di]) < len(m.types) {
			if np, nperr := func_param_count(m.types[m.func_types[di]]); nperr == .None {
				n_params = i32(np)
			}
		}
		nb, did, err := superopt_code_body(work.codes[di], &rep, context.allocator, n_params)
		if err != .None { return nil, rep, err }
		if did {
			append(&owned, nb)
			work.codes[di] = nb
		}
	}

	out_bytes := encode_module(&work, allocator)
	return out_bytes, rep, .None
}
