package wasm

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:math/bits"
import "core:mem"
import "core:strings"

// WSV1: Proof-Carrying Translation Validation Certificates (Plan 001).
//
// Extends fail-stop translation validation (`verify-shake`) beyond strict lockstep
// bytecode equality by verifying compact, self-contained proof certificates for:
//   1. `WSV1_REC_ICF_CLASS`    — `--icf=safe` identical code folding (re-normalizes
//                                every member body, checks byte equality to `rep`,
//                                and independently checks address-taken status;
//                                strictly REJECTS `--icf=all` folding address-taken funcs).
//   2. `WSV1_REC_DEVIRT_GUARD` — guarded `--devirt` (independently re-derives closed-table
//                                unique slot `match_slots == 1`, confirms `slot -> target`,
//                                and checks exact guarded `i32.const slot; i32.eq; if (type t)
//                                call $f else unreachable end` shape; strictly REJECTS
//                                `--devirt-unchecked`).
//   3. `WSV1_REC_OPT_PEEPHOLE` — closed audited enum of 7 sound peephole rewrite rules
//                                checked directly on `(orig_span, shaken_span)`.
//   4. `WSV1_REC_EGRAPH_DAG`   — FMCAD '22-style per-run proof DAG replayed step-by-step
//                                against a closed audited enum of two's-complement
//                                algebraic rules without trusting `eg_saturate`.
//
// Trust model: NEVER trust the optimizer or certificate producer. Every record is
// re-derived and checked directly against `(a, b)`'s raw module structures and bytes.

WSV1_SECTION_NAME :: "wasmshake/verify/v1"
WSV1_MAGIC        :: [4]u8{'W', 'S', 'V', '1'}
WSV1_VERSION      :: u16(1)

WSV1_REC_ICF_CLASS    :: u8(0x01)
WSV1_REC_DEVIRT_GUARD :: u8(0x02)
WSV1_REC_OPT_PEEPHOLE :: u8(0x03)
WSV1_REC_EGRAPH_DAG   :: u8(0x04)

Wsv1_Icf_Class :: struct {
	rep_orig_func:      u32,
	members_orig_funcs: []u32,
}

Wsv1_Devirt_Guard :: struct {
	orig_func:        u32,
	orig_off:         u32, // byte offset in original body expr (after locals)
	table_idx:        u32,
	type_idx:         u32,
	slot:             u32,
	target_orig_func: u32,
}

Wsv1_Peephole_Rule :: enum u8 {
	Tee_Drop_To_Set                       = 1,
	Drop_Const                            = 2,
	Identity_Add0_Or0_Xor0_Sub0_Shl0_Shr0 = 3,
	Identity_Mul1                         = 4,
	Void_Untargeted_Block_Collapse        = 5,
	Double_Eqz_Bool                       = 6,
	Local_Set_Get_To_Tee                  = 7,
}

Wsv1_Opt_Peephole :: struct {
	orig_func:    u32,
	orig_start:   u32,
	orig_end:     u32,
	shaken_start: u32,
	shaken_end:   u32,
	rule_id:      Wsv1_Peephole_Rule,
}

Wsv1_Egraph_Op :: enum u8 {
	Stack_Slot = 1,
	Local_Get  = 2,
	Global_Get = 3,
	I32_Const  = 4,
	I64_Const  = 5,
	// Unary
	I32_Eqz    = 10,
	I64_Eqz    = 11,
	I32_Clz    = 12,
	I32_Ctz    = 13,
	I32_Popcnt = 14,
	I64_Clz    = 15,
	I64_Ctz    = 16,
	I64_Popcnt = 17,
	// Binary i32
	I32_Add    = 20,
	I32_Sub    = 21,
	I32_Mul    = 22,
	I32_And    = 23,
	I32_Or     = 24,
	I32_Xor    = 25,
	I32_Shl    = 26,
	I32_Shr_S  = 27,
	I32_Shr_U  = 28,
	I32_Rotl   = 29,
	I32_Rotr   = 30,
	I32_Eq     = 31,
	I32_Ne     = 32,
	// Binary i64
	I64_Add    = 40,
	I64_Sub    = 41,
	I64_Mul    = 42,
	I64_And    = 43,
	I64_Or     = 44,
	I64_Xor    = 45,
	I64_Shl    = 46,
	I64_Shr_S  = 47,
	I64_Shr_U  = 48,
	I64_Rotl   = 49,
	I64_Rotr   = 50,
	I64_Eq     = 51,
	I64_Ne     = 52,
	// Ternary
	Select     = 60,
}

Wsv1_Egraph_Node :: struct {
	op:  Wsv1_Egraph_Op,
	a:   u32, // child 0 node index, or local/global index for Local_Get/Global_Get
	b:   u32, // child 1 node index
	c:   u32, // child 2 node index (Select cond)
	val: i64, // constant payload for I32_Const / I64_Const
}

Wsv1_Egraph_Rule :: enum u8 {
	Comm         = 1,
	Assoc        = 2,
	AddZero      = 3,
	SubZero      = 4,
	SubSelf      = 5,
	MulZero      = 6,
	MulOne       = 7,
	MulPow2ToShl = 8,
	AndZero      = 9,
	AndAllOnes   = 10,
	AndSelf      = 11,
	OrZero       = 12,
	OrSelf       = 13,
	XorZero      = 14,
	XorSelf      = 15,
	ShlZero      = 16,
	ShrZero      = 17,
	RotZero      = 18,
	ConstFold    = 19,
	SelectSame   = 20,
	SelectConst  = 21,
	Congruence   = 22,
}

Wsv1_Egraph_Step :: struct {
	rule: Wsv1_Egraph_Rule,
	lhs:  u32, // node index in Wsv1_Egraph_Dag.nodes
	rhs:  u32, // node index in Wsv1_Egraph_Dag.nodes
}

Wsv1_Egraph_Dag :: struct {
	orig_func:    u32,
	orig_start:   u32,
	orig_end:     u32,
	shaken_start: u32,
	shaken_end:   u32,
	nodes:        []Wsv1_Egraph_Node,
	orig_root:    u32,
	shaken_root:  u32,
	steps:        []Wsv1_Egraph_Step,
}

Wsv1_Cert :: struct {
	version:       u16,
	flags:         u16,
	icf_classes:   []Wsv1_Icf_Class,
	devirt_guards: []Wsv1_Devirt_Guard,
	opt_peepholes: []Wsv1_Opt_Peephole,
	egraph_dags:   []Wsv1_Egraph_Dag,
}

Wsv1_Verify_Report :: struct {
	kept_funcs:             int,
	stub_funcs:             int,
	imported_funcs:         int,
	globals:                int,
	table_slots:            int,
	emptied_slots:          int,
	memory_bytes:           int,
	pruned_bytes:           int,
	guard_sites:            int,
	icf_classes_verified:   int,
	icf_members_verified:   int,
	devirt_guards_verified: int,
	peepholes_verified:     int,
	egraph_dags_verified:   int,
	egraph_steps_verified:  int,
}

wsv1_cert_destroy :: proc(cert: ^Wsv1_Cert, allocator := context.allocator) {
	for c in cert.icf_classes {
		delete(c.members_orig_funcs, allocator)
	}
	delete(cert.icf_classes, allocator)
	delete(cert.devirt_guards, allocator)
	delete(cert.opt_peepholes, allocator)
	for d in cert.egraph_dags {
		delete(d.nodes, allocator)
		delete(d.steps, allocator)
	}
	delete(cert.egraph_dags, allocator)
	cert^ = {}
}

// ============================================================================
// Binary Codec: encode / decode / custom section attach & extract
// ============================================================================

@(private = "file")
wsv1_write_u16_le :: proc(buf: ^[dynamic]u8, v: u16) {
	write_byte(buf, u8(v & 0xFF))
	write_byte(buf, u8((v >> 8) & 0xFF))
}

@(private = "file")
wsv1_read_u16_le :: proc(r: ^Reader) -> (u16, Error) {
	b0, e0 := read_byte(r)
	if e0 != .None { return 0, e0 }
	b1, e1 := read_byte(r)
	if e1 != .None { return 0, e1 }
	return u16(b0) | (u16(b1) << 8), .None
}

@(private = "file")
wsv1_op_valid :: proc(op: Wsv1_Egraph_Op) -> bool {
	switch op {
	case .Stack_Slot, .Local_Get, .Global_Get, .I32_Const, .I64_Const,
	     .I32_Eqz, .I64_Eqz, .I32_Clz, .I32_Ctz, .I32_Popcnt, .I64_Clz, .I64_Ctz, .I64_Popcnt,
	     .I32_Add, .I32_Sub, .I32_Mul, .I32_And, .I32_Or, .I32_Xor,
	     .I32_Shl, .I32_Shr_S, .I32_Shr_U, .I32_Rotl, .I32_Rotr, .I32_Eq, .I32_Ne,
	     .I64_Add, .I64_Sub, .I64_Mul, .I64_And, .I64_Or, .I64_Xor,
	     .I64_Shl, .I64_Shr_S, .I64_Shr_U, .I64_Rotl, .I64_Rotr, .I64_Eq, .I64_Ne,
	     .Select:
		return true
	}
	return false
}

@(private = "file")
wsv1_op_arity :: proc(op: Wsv1_Egraph_Op) -> int {
	#partial switch op {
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

@(private = "file")
wsv1_peephole_rule_valid :: proc(r: Wsv1_Peephole_Rule) -> bool {
	switch r {
	case .Tee_Drop_To_Set, .Drop_Const, .Identity_Add0_Or0_Xor0_Sub0_Shl0_Shr0,
	     .Identity_Mul1, .Void_Untargeted_Block_Collapse, .Double_Eqz_Bool,
	     .Local_Set_Get_To_Tee:
		return true
	}
	return false
}

@(private = "file")
wsv1_egraph_rule_valid :: proc(r: Wsv1_Egraph_Rule) -> bool {
	switch r {
	case .Comm, .Assoc, .AddZero, .SubZero, .SubSelf, .MulZero, .MulOne,
	     .MulPow2ToShl, .AndZero, .AndAllOnes, .AndSelf, .OrZero, .OrSelf,
	     .XorZero, .XorSelf, .ShlZero, .ShrZero, .RotZero, .ConstFold,
	     .SelectSame, .SelectConst, .Congruence:
		return true
	}
	return false
}

encode_wsv1_certificate :: proc(cert: ^Wsv1_Cert, allocator := context.allocator) -> []u8 {
	out := make([dynamic]u8, 0, 64, allocator)
	magic := WSV1_MAGIC
	write_bytes(&out, magic[:])
	ver := cert.version if cert.version != 0 else WSV1_VERSION
	wsv1_write_u16_le(&out, ver)
	wsv1_write_u16_le(&out, cert.flags)

	total_recs := u32(len(cert.icf_classes) + len(cert.devirt_guards) + len(cert.opt_peepholes) + len(cert.egraph_dags))
	write_uleb32(&out, total_recs)

	rec := make([dynamic]u8, 0, 64, context.temp_allocator)

	emit_rec :: proc(out: ^[dynamic]u8, tag: u8, payload: []u8) {
		write_byte(out, tag)
		write_uleb32(out, u32(len(payload)))
		write_bytes(out, payload)
	}

	for cls in cert.icf_classes {
		clear(&rec)
		write_uleb32(&rec, cls.rep_orig_func)
		write_uleb32(&rec, u32(len(cls.members_orig_funcs)))
		for mf in cls.members_orig_funcs {
			write_uleb32(&rec, mf)
		}
		emit_rec(&out, WSV1_REC_ICF_CLASS, rec[:])
	}

	for dg in cert.devirt_guards {
		clear(&rec)
		write_uleb32(&rec, dg.orig_func)
		write_uleb32(&rec, dg.orig_off)
		write_uleb32(&rec, dg.table_idx)
		write_uleb32(&rec, dg.type_idx)
		write_uleb32(&rec, dg.slot)
		write_uleb32(&rec, dg.target_orig_func)
		emit_rec(&out, WSV1_REC_DEVIRT_GUARD, rec[:])
	}

	for pp in cert.opt_peepholes {
		clear(&rec)
		write_uleb32(&rec, pp.orig_func)
		write_uleb32(&rec, pp.orig_start)
		write_uleb32(&rec, pp.orig_end)
		write_uleb32(&rec, pp.shaken_start)
		write_uleb32(&rec, pp.shaken_end)
		write_byte(&rec, u8(pp.rule_id))
		emit_rec(&out, WSV1_REC_OPT_PEEPHOLE, rec[:])
	}

	for dag in cert.egraph_dags {
		clear(&rec)
		write_uleb32(&rec, dag.orig_func)
		write_uleb32(&rec, dag.orig_start)
		write_uleb32(&rec, dag.orig_end)
		write_uleb32(&rec, dag.shaken_start)
		write_uleb32(&rec, dag.shaken_end)
		write_uleb32(&rec, u32(len(dag.nodes)))
		for nd in dag.nodes {
			write_byte(&rec, u8(nd.op))
			ar := wsv1_op_arity(nd.op)
			if ar == 0 {
				#partial switch nd.op {
				case .Local_Get, .Global_Get:
					write_uleb32(&rec, nd.a)
				case .I32_Const:
					write_sleb32(&rec, i32(nd.val))
				case .I64_Const:
					write_sleb64(&rec, nd.val)
				}
			} else {
				if ar >= 1 { write_uleb32(&rec, nd.a) }
				if ar >= 2 { write_uleb32(&rec, nd.b) }
				if ar >= 3 { write_uleb32(&rec, nd.c) }
			}
		}
		write_uleb32(&rec, dag.orig_root)
		write_uleb32(&rec, dag.shaken_root)
		write_uleb32(&rec, u32(len(dag.steps)))
		for st in dag.steps {
			write_byte(&rec, u8(st.rule))
			write_uleb32(&rec, st.lhs)
			write_uleb32(&rec, st.rhs)
		}
		emit_rec(&out, WSV1_REC_EGRAPH_DAG, rec[:])
	}

	return out[:]
}

decode_wsv1_certificate :: proc(data: []u8, allocator := context.allocator) -> (cert: Wsv1_Cert, err: Error) {
	r := reader_init(data)
	magic, merr := read_bytes(&r, 4)
	if merr != .None { return {}, merr }
	want_magic := WSV1_MAGIC
	if !bytes.equal(magic, want_magic[:]) { return {}, .Invalid_Magic }

	ver, verr := wsv1_read_u16_le(&r)
	if verr != .None { return {}, verr }
	if ver != WSV1_VERSION { return {}, .Unsupported_Version }

	flags, ferr := wsv1_read_u16_le(&r)
	if ferr != .None { return {}, ferr }

	n_recs, rerr := read_uleb32(&r)
	if rerr != .None { return {}, rerr }
	// Strict OOM guard: every record takes at least 2 bytes (tag + payload_len).
	if u64(n_recs) > u64(bounded_cap(n_recs, reader_remaining(&r), 2)) {
		return {}, .Unexpected_EOF
	}

	icf_list := make([dynamic]Wsv1_Icf_Class, 0, 0, allocator)
	devirt_list := make([dynamic]Wsv1_Devirt_Guard, 0, 0, allocator)
	peep_list := make([dynamic]Wsv1_Opt_Peephole, 0, 0, allocator)
	dag_list := make([dynamic]Wsv1_Egraph_Dag, 0, 0, allocator)

	cleanup_lists :: proc(
		icf_list: ^[dynamic]Wsv1_Icf_Class,
		devirt_list: ^[dynamic]Wsv1_Devirt_Guard,
		peep_list: ^[dynamic]Wsv1_Opt_Peephole,
		dag_list: ^[dynamic]Wsv1_Egraph_Dag,
		allocator: mem.Allocator,
	) {
		for c in icf_list { delete(c.members_orig_funcs, allocator) }
		delete(icf_list^)
		delete(devirt_list^)
		delete(peep_list^)
		for d in dag_list {
			delete(d.nodes, allocator)
			delete(d.steps, allocator)
		}
		delete(dag_list^)
	}

	for _ in 0 ..< n_recs {
		tag, e1 := read_byte(&r)
		if e1 != .None { cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator); return {}, e1 }
		plen, e2 := read_uleb32(&r)
		if e2 != .None { cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator); return {}, e2 }
		if u64(plen) > u64(reader_remaining(&r)) {
			cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
			return {}, .Unexpected_EOF
		}
		payload, e3 := read_bytes(&r, int(plen))
		if e3 != .None { cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator); return {}, e3 }
		pr := reader_init(payload)

		switch tag {
		case WSV1_REC_ICF_CLASS:
			rep, re := read_uleb32(&pr)
			if re != .None { cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator); return {}, re }
			cnt, ce := read_uleb32(&pr)
			if ce != .None { cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator); return {}, ce }
			if cnt == 0 || u64(cnt) > u64(bounded_cap(cnt, reader_remaining(&pr), 1)) {
				cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
				return {}, .Unexpected_EOF
			}
			members := make([]u32, int(cnt), allocator)
			for i in 0 ..< int(cnt) {
				mf, me := read_uleb32(&pr)
				if me != .None {
					delete(members, allocator)
					cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
					return {}, me
				}
				members[i] = mf
			}
			if reader_remaining(&pr) != 0 {
				delete(members, allocator)
				cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
				return {}, .Section_Size_Mismatch
			}
			append(&icf_list, Wsv1_Icf_Class{rep_orig_func = rep, members_orig_funcs = members})

		case WSV1_REC_DEVIRT_GUARD:
			of, e_of := read_uleb32(&pr)
			oo, e_oo := read_uleb32(&pr)
			ti, e_ti := read_uleb32(&pr)
			ty, e_ty := read_uleb32(&pr)
			sl, e_sl := read_uleb32(&pr)
			tf, e_tf := read_uleb32(&pr)
			if e_of != .None || e_oo != .None || e_ti != .None || e_ty != .None || e_sl != .None || e_tf != .None {
				cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
				return {}, .Unexpected_EOF
			}
			if reader_remaining(&pr) != 0 {
				cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
				return {}, .Section_Size_Mismatch
			}
			append(&devirt_list, Wsv1_Devirt_Guard{
				orig_func        = of,
				orig_off         = oo,
				table_idx        = ti,
				type_idx         = ty,
				slot             = sl,
				target_orig_func = tf,
			})

		case WSV1_REC_OPT_PEEPHOLE:
			of, e_of := read_uleb32(&pr)
			os, e_os := read_uleb32(&pr)
			oe, e_oe := read_uleb32(&pr)
			ss, e_ss := read_uleb32(&pr)
			se, e_se := read_uleb32(&pr)
			rb, e_rb := read_byte(&pr)
			if e_of != .None || e_os != .None || e_oe != .None || e_ss != .None || e_se != .None || e_rb != .None {
				cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
				return {}, .Unexpected_EOF
			}
			rule := Wsv1_Peephole_Rule(rb)
			if !wsv1_peephole_rule_valid(rule) || os > oe || ss > se {
				cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
				return {}, .Verify_Failed
			}
			if reader_remaining(&pr) != 0 {
				cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
				return {}, .Section_Size_Mismatch
			}
			append(&peep_list, Wsv1_Opt_Peephole{
				orig_func    = of,
				orig_start   = os,
				orig_end     = oe,
				shaken_start = ss,
				shaken_end   = se,
				rule_id      = rule,
			})

		case WSV1_REC_EGRAPH_DAG:
			of, e_of := read_uleb32(&pr)
			os, e_os := read_uleb32(&pr)
			oe, e_oe := read_uleb32(&pr)
			ss, e_ss := read_uleb32(&pr)
			se, e_se := read_uleb32(&pr)
			nc, e_nc := read_uleb32(&pr)
			if e_of != .None || e_os != .None || e_oe != .None || e_ss != .None || e_se != .None || e_nc != .None {
				cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
				return {}, .Unexpected_EOF
			}
			if os > oe || ss > se || nc == 0 || u64(nc) > u64(bounded_cap(nc, reader_remaining(&pr), 1)) {
				cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
				return {}, .Unexpected_EOF
			}
			nodes := make([]Wsv1_Egraph_Node, int(nc), allocator)
			node_ok := true
			for i in 0 ..< int(nc) {
				op_b, oe1 := read_byte(&pr)
				if oe1 != .None { node_ok = false; break }
				op := Wsv1_Egraph_Op(op_b)
				if !wsv1_op_valid(op) { node_ok = false; break }
				nd := Wsv1_Egraph_Node{op = op}
				ar := wsv1_op_arity(op)
				if ar == 0 {
					#partial switch op {
					case .Local_Get, .Global_Get:
						v, ve := read_uleb32(&pr)
						if ve != .None { node_ok = false }
						nd.a = v
					case .I32_Const:
						v, ve := read_sleb32(&pr)
						if ve != .None { node_ok = false }
						nd.val = i64(v)
					case .I64_Const:
						v, ve := read_sleb64(&pr)
						if ve != .None { node_ok = false }
						nd.val = v
					}
				} else {
					if ar >= 1 {
						v, ve := read_uleb32(&pr)
						if ve != .None { node_ok = false }
						nd.a = v
					}
					if ar >= 2 && node_ok {
						v, ve := read_uleb32(&pr)
						if ve != .None { node_ok = false }
						nd.b = v
					}
					if ar >= 3 && node_ok {
						v, ve := read_uleb32(&pr)
						if ve != .None { node_ok = false }
						nd.c = v
					}
				}
				if !node_ok { break }
				nodes[i] = nd
			}
			if !node_ok {
				delete(nodes, allocator)
				cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
				return {}, .Verify_Failed
			}
			oroot, e_or := read_uleb32(&pr)
			sroot, e_sr := read_uleb32(&pr)
			nsteps, e_ns := read_uleb32(&pr)
			if e_or != .None || e_sr != .None || e_ns != .None ||
			   u64(nsteps) > u64(bounded_cap(nsteps, reader_remaining(&pr), 3)) {
				delete(nodes, allocator)
				cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
				return {}, .Unexpected_EOF
			}
			steps := make([]Wsv1_Egraph_Step, int(nsteps), allocator)
			step_ok := true
			for i in 0 ..< int(nsteps) {
				rb, e_r := read_byte(&pr)
				lhs, e_l := read_uleb32(&pr)
				rhs, e_rh := read_uleb32(&pr)
				if e_r != .None || e_l != .None || e_rh != .None || !wsv1_egraph_rule_valid(Wsv1_Egraph_Rule(rb)) {
					step_ok = false
					break
				}
				steps[i] = Wsv1_Egraph_Step{rule = Wsv1_Egraph_Rule(rb), lhs = lhs, rhs = rhs}
			}
			if !step_ok || reader_remaining(&pr) != 0 {
				delete(nodes, allocator)
				delete(steps, allocator)
				cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
				return {}, .Verify_Failed
			}
			append(&dag_list, Wsv1_Egraph_Dag{
				orig_func    = of,
				orig_start   = os,
				orig_end     = oe,
				shaken_start = ss,
				shaken_end   = se,
				nodes        = nodes,
				orig_root    = oroot,
				shaken_root  = sroot,
				steps        = steps,
			})

		case:
			cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
			return {}, .Unsupported_Section
		}
	}

	if reader_remaining(&r) != 0 {
		cleanup_lists(&icf_list, &devirt_list, &peep_list, &dag_list, allocator)
		return {}, .Section_Size_Mismatch
	}

	return Wsv1_Cert{
		version       = ver,
		flags         = flags,
		icf_classes   = icf_list[:],
		devirt_guards = devirt_list[:],
		opt_peepholes = peep_list[:],
		egraph_dags   = dag_list[:],
	}, .None
}

// Attach a WSV1 certificate to a WebAssembly binary as custom section "wasmshake/verify/v1".
attach_wsv1_section :: proc(wasm_bytes: []u8, cert: ^Wsv1_Cert, allocator := context.allocator) -> ([]u8, Error) {
	if len(wasm_bytes) < 8 { return nil, .Unexpected_EOF }
	if wasm_bytes[0] != 0x00 || wasm_bytes[1] != 0x61 || wasm_bytes[2] != 0x73 || wasm_bytes[3] != 0x6D {
		return nil, .Invalid_Magic
	}
	if wasm_bytes[4] != 0x01 || wasm_bytes[5] != 0x00 || wasm_bytes[6] != 0x00 || wasm_bytes[7] != 0x00 {
		return nil, .Unsupported_Version
	}

	cert_bytes := encode_wsv1_certificate(cert, context.temp_allocator)
	sec_payload := make([dynamic]u8, 0, len(WSV1_SECTION_NAME) + 4 + len(cert_bytes), context.temp_allocator)
	write_name(&sec_payload, WSV1_SECTION_NAME)
	write_bytes(&sec_payload, cert_bytes)

	out := make([dynamic]u8, 0, len(wasm_bytes) + len(sec_payload) + 8, allocator)
	write_bytes(&out, wasm_bytes)
	write_section(&out, SECTION_CUSTOM, sec_payload[:])
	return out[:], .None
}

// Extract and decode the "wasmshake/verify/v1" custom section from a parsed Module.
extract_wsv1_section :: proc(m: ^Module, allocator := context.allocator) -> (Wsv1_Cert, bool, Error) {
	for c in m.customs {
		if c.name == WSV1_SECTION_NAME {
			cert, err := decode_wsv1_certificate(c.payload, allocator)
			return cert, err == .None, err
		}
	}
	return {}, false, .None
}

// ============================================================================
// Certificate Producers: build_icf_safe_cert & build_devirt_guard_cert
// ============================================================================

@(private = "file")
wsv1_kept_export_names :: proc(shaken: ^Module, allocator := context.allocator) -> []string {
	names := make([]string, len(shaken.exports), allocator)
	for ex, i in shaken.exports {
		names[i] = ex.name
	}
	return names
}

// Build a WSV1 ICF certificate for `--icf=safe` from `(orig, shaken)`.
// Only ever emits `.Safe` classes (never folds address-taken members); the verifier
// independently re-checks all bodies and address-taken constraints.
build_icf_safe_cert :: proc(orig, shaken: ^Module, allocator := context.allocator) -> (Wsv1_Cert, Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	exp_names := wsv1_kept_export_names(shaken, context.temp_allocator)
	opts := Shake_Options{
		exports  = exp_names,
		icf_mode = .Safe,
	}
	rc, rerr := analyze_reachability(orig, opts)
	if rerr != .None { return {}, rerr }
	defer reachability_destroy(&rc)

	icf_res, ierr := compute_icf(orig, &rc, .Safe)
	if ierr != .None { return {}, ierr }
	defer icf_result_destroy(&icf_res)

	groups := make(map[u32][dynamic]u32, 8, context.temp_allocator)
	reps := make([dynamic]u32, 0, 8, context.temp_allocator)
	for fidx in orig.n_func_imports ..< total_func_count(orig) {
		rep := icf_res.canon_func[fidx]
		if rep == fidx { continue }
		if rep not_in groups {
			append(&reps, rep)
		}
		g := groups[rep]
		if g.allocator.procedure == nil {
			g = make([dynamic]u32, 0, 4, context.temp_allocator)
		}
		append(&g, fidx)
		groups[rep] = g
	}

	classes := make([]Wsv1_Icf_Class, len(reps), allocator)
	for rep, i in reps {
		g := groups[rep]
		mems := make([]u32, len(g), allocator)
		copy(mems, g[:])
		classes[i] = Wsv1_Icf_Class{
			rep_orig_func      = rep,
			members_orig_funcs = mems,
		}
	}

	return Wsv1_Cert{
		version     = WSV1_VERSION,
		icf_classes = classes,
	}, .None
}

// Build a WSV1 guarded-devirt certificate for `--devirt` from `(orig, shaken)`.
// Discovers closed tables in `orig` with unique live slot (`match_slots == 1`) per
// canonical signature and records every `call_indirect` / `return_call_indirect` site
// in live functions of `orig`.
build_devirt_guard_cert :: proc(orig, shaken: ^Module, allocator := context.allocator) -> (Wsv1_Cert, Error) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	exp_names := wsv1_kept_export_names(shaken, context.temp_allocator)
	opts := Shake_Options{
		exports = exp_names,
		devirt  = true,
	}
	rc, rerr := analyze_reachability(orig, opts)
	if rerr != .None { return {}, rerr }
	defer reachability_destroy(&rc)

	n_tables := int(orig.n_table_imports) + len(orig.tables)
	if n_tables == 0 || rc.n_canon_types == 0 {
		return Wsv1_Cert{version = WSV1_VERSION}, .None
	}

	table_has_init := make([]bool, n_tables, context.temp_allocator)
	for di in 0 ..< len(orig.codes) {
		fidx := orig.n_func_imports + u32(di)
		if !rc.live_func[fidx] { continue }
		for ti in rc.body_refs[di].table_inits {
			if int(ti.table_idx) < n_tables {
				table_has_init[ti.table_idx] = true
			}
		}
	}

	Single_Target :: struct {
		enabled: bool,
		slot:    u32,
		target:  u32,
	}
	targets := make([][]Single_Target, n_tables, context.temp_allocator)
	for t in 0 ..< n_tables {
		targets[t] = make([]Single_Target, rc.n_canon_types, context.temp_allocator)
		if rc.table_open[t] || !rc.any_indirect_on_table[t] || table_has_init[t] {
			continue
		}
		img, ireason, _ := wsv1_table_image(orig, u32(t), context.temp_allocator)
		if ireason != "" { continue }
		for cs in 0 ..< rc.n_canon_types {
			if !rc.called_sigs[t][cs] { continue }
			match_slots := 0
			only_slot: u32 = 0
			only_func: u32 = 0
			for fi, slot in img {
				if fi == VERIFY_UNSET { continue }
				if int(fi) >= len(rc.live_func) || !rc.live_func[fi] { continue }
				ft, ok := func_type_index(orig, fi)
				if !ok || int(ft) >= len(rc.canon_type) || int(rc.canon_type[ft]) != cs { continue }
				only_slot = u32(slot)
				only_func = fi
				match_slots += 1
			}
			if match_slots == 1 {
				targets[t][cs] = Single_Target{enabled = true, slot = only_slot, target = only_func}
			}
		}
	}

	guards := make([dynamic]Wsv1_Devirt_Guard, 0, 8, allocator)
	for di in 0 ..< len(orig.codes) {
		fidx := orig.n_func_imports + u32(di)
		if !rc.live_func[fidx] { continue }
		body := orig.codes[di]
		eoff, eerr := skip_locals(body)
		if eerr != .None {
			delete(guards)
			return {}, eerr
		}
		expr := body[eoff:]
		r := reader_init(expr)
		for reader_remaining(&r) > 0 {
			pos := r.pos
			op, serr := step_instruction(&r)
			if serr != .None {
				delete(guards)
				return {}, serr
			}
			if op != 0x11 && op != 0x13 { continue }
			ir := reader_init(expr[pos + 1 : r.pos])
			tidx, e1 := read_uleb32(&ir)
			tbl, e2 := read_uleb32(&ir)
			if e1 != .None || e2 != .None { continue }
			if int(tbl) >= n_tables || int(tidx) >= len(rc.canon_type) { continue }
			cs := rc.canon_type[tidx]
			if int(cs) < len(targets[tbl]) && targets[tbl][cs].enabled {
				st := targets[tbl][cs]
				append(&guards, Wsv1_Devirt_Guard{
					orig_func        = fidx,
					orig_off         = u32(pos),
					table_idx        = tbl,
					type_idx         = tidx,
					slot             = st.slot,
					target_orig_func = st.target,
				})
			}
		}
	}

	return Wsv1_Cert{
		version       = WSV1_VERSION,
		devirt_guards = guards[:],
	}, .None
}

// ============================================================================
// Independent Proof-Carrying Verifier: verify_shake_wsv1
// ============================================================================

@(private = "file")
Wsv1_Local_Map :: struct {
	ta, tb:     []string,
	np:         int,
	lmap, lrev: []u32,
}

@(private = "file")
Wsv1_Verifier :: struct {
	a, b:             ^Module,
	cert:             ^Wsv1_Cert,
	remap:            Index_Remap,
	ident:            Index_Remap,
	func_rev:         []u32,
	glob_rev:         []u32,
	tag_rev:          []u32,
	imps_a:           [Export_Kind][dynamic]^Import,
	imps_b:           [Export_Kind][dynamic]^Import,
	work:             [dynamic]u32,
	emptied:          []bool,
	escaped:          []bool,
	table_has_init:   []bool,
	table_devirted:   []bool,
	host_table_calls: bool,
	guard:            Data_Guard_Spec,
	guarded:          bool,
	cur_fa:           u32,
	cur_fb:           u32,
	// WSV1 independent state
	addr_taken:       []bool,
	icf_canon:        []u32, // orig func -> verified ICF canonical rep
	devirt_used:      []bool,
	peep_used:        []bool,
	dag_used:         []bool,
	report:           Wsv1_Verify_Report,
}

verify_shake_wsv1 :: proc(
	a, b: ^Module,
	cert: ^Wsv1_Cert,
	host_table_calls := false,
	allocator := context.allocator,
) -> (rep: Wsv1_Verify_Report, reason: string) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	defer free_all(context.temp_allocator)

	v := Wsv1_Verifier{
		a                = a,
		b                = b,
		cert             = cert,
		host_table_calls = host_table_calls,
	}
	unset :: proc(n: int) -> []u32 {
		m := make([]u32, n)
		for &x in m { x = VERIFY_UNSET }
		return m
	}
	ident :: proc(n: int) -> []u32 {
		m := make([]u32, n)
		for &x, i in m { x = u32(i) }
		return m
	}
	n_fa := int(total_func_count(a))
	n_fb := int(total_func_count(b))
	v.remap.func_map = unset(n_fa)
	v.remap.type_map = unset(len(a.types))
	v.remap.global_map = unset(int(a.n_global_imports) + len(a.globals))
	v.remap.tag_map = unset(int(a.n_tag_imports) + len(a.tags))
	v.remap.data_map = unset(len(a.datas))
	v.remap.elem_map = unset(len(a.elems))
	v.remap.mem_map = ident(int(a.n_memory_imports) + (1 if a.has_memory else 0))
	v.remap.table_map = ident(int(a.n_table_imports) + len(a.tables))

	v.ident = Index_Remap{
		func_map   = ident(n_fb),
		type_map   = ident(len(b.types)),
		global_map = ident(int(b.n_global_imports) + len(b.globals)),
		tag_map    = ident(int(b.n_tag_imports) + len(b.tags)),
		data_map   = ident(len(b.datas)),
		elem_map   = ident(len(b.elems)),
		mem_map    = ident(int(b.n_memory_imports) + (1 if b.has_memory else 0)),
		table_map  = ident(int(b.n_table_imports) + len(b.tables)),
	}
	v.func_rev = unset(n_fb)
	v.glob_rev = unset(int(b.n_global_imports) + len(b.globals))
	v.tag_rev = unset(int(b.n_tag_imports) + len(b.tags))
	for &imp in a.imports { append(&v.imps_a[imp.kind], &imp) }
	for &imp in b.imports { append(&v.imps_b[imp.kind], &imp) }
	n_tables := int(a.n_table_imports) + len(a.tables)
	v.emptied = make([]bool, n_tables)
	v.escaped = make([]bool, n_tables)
	v.table_has_init = make([]bool, n_tables)
	v.table_devirted = make([]bool, n_tables)
	v.addr_taken = make([]bool, n_fa)
	v.icf_canon = ident(n_fa)
	if cert != nil {
		v.devirt_used = make([]bool, len(cert.devirt_guards))
		v.peep_used = make([]bool, len(cert.opt_peepholes))
		v.dag_used = make([]bool, len(cert.egraph_dags))
	}

	r := wsv1_verify_all(&v)
	if r != "" {
		return v.report, fmt.aprint(r, allocator = allocator)
	}
	return v.report, ""
}

@(private = "file")
wsv1_verify_all :: proc(v: ^Wsv1_Verifier) -> string {
	a, b := v.a, v.b

	// 1. Tables and memories must match identically.
	if len(a.tables) != len(b.tables) { return "table count differs" }
	for t, i in a.tables {
		if string(t.raw) != string(b.tables[i].raw) { return fmt.tprintf("table %d definition differs", i) }
		if t.has_init { return "table initialiser expressions are not supported" }
	}
	if a.has_memory != b.has_memory || string(a.memory_raw) != string(b.memory_raw) { return "memory definition differs" }
	if r := wsv1_verify_import_kind(v, .Table); r != "" { return r }
	if r := wsv1_verify_import_kind(v, .Memory); r != "" { return r }

	// 2. Independently seed address-taken set from a.elems + a.globals (ref.func in kept code
	//    is also accumulated during pair_refs and re-checked after the worklist!).
	if r := wsv1_seed_addr_taken(v); r != "" { return r }

	// 3. Eagerly validate certificate records that are module-global or independently checkable:
	//    - ICF classes: disjoint, defined funcs, matching sigs, !addr_taken on folded members,
	//      coinductive byte-equality of re-normalized bodies!
	//    - Devirt guards: valid indices, closed tables, unique slot match_slots == 1!
	//    - Peephole & Egraph bounds & egraph proof DAG step soundness!
	if v.cert != nil {
		if r := wsv1_validate_icf_classes(v); r != "" { return r }
		if r := wsv1_prevalidate_devirt_guards(v); r != "" { return r }
		if r := wsv1_prevalidate_peepholes(v); r != "" { return r }
		if r := wsv1_prevalidate_egraph_dags(v); r != "" { return r }
	}

	// 4. Seeds: exports, start, tables, memory.
	a_exports := make(map[string]Export, len(a.exports))
	for ea in a.exports {
		if ea.name not_in a_exports { a_exports[ea.name] = ea }
	}
	for e in b.exports {
		ea, found := a_exports[e.name]
		if !found { return fmt.tprintf("export %q is not in the original", e.name) }
		if ea.kind != e.kind { return fmt.tprintf("export %q changed kind", e.name) }
		r := ""
		#partial switch e.kind {
		case .Func:   r = wsv1_pair_func(v, ea.index, e.index)
		case .Global: r = wsv1_pair_global(v, ea.index, e.index)
		case .Tag:    r = wsv1_pair_tag(v, ea.index, e.index)
		case:         if ea.index != e.index { r = fmt.tprintf("export %q changed index", e.name) }
		}
		if r != "" { return r }
	}
	if a.has_start != b.has_start { return "start function added or removed" }
	if a.has_start {
		if r := wsv1_pair_func(v, a.start_func, b.start_func); r != "" { return r }
	}
	if r := wsv1_verify_tables(v); r != "" { return r }

	spec, found, greason := detect_data_guard(b)
	if greason != "" { return greason }
	if found {
		v.guard, v.guarded = spec, true
		mb, pb, mr := verify_guarded_memory(a, b, &v.guard)
		if mr != "" { return mr }
		v.report.memory_bytes, v.report.pruned_bytes = mb, pb
	} else if r := wsv1_verify_memory(v); r != "" { return r }

	// 5. Worklist closure over all reachable functions.
	for len(v.work) > 0 {
		fa := pop(&v.work)
		if r := wsv1_check_func_scoped(v, fa, v.remap.func_map[fa]); r != "" { return r }
	}

	// 6. Post-worklist soundness checks:
	//    - No table with emptied slots or devirtualized call_indirects may be observable/escaped!
	for t in 0 ..< len(v.emptied) {
		if !v.emptied[t] && !v.table_devirted[t] { continue }
		if v.table_devirted[t] && v.table_has_init[t] {
			return fmt.tprintf("devirtualized table %d is mutated by table.init", t)
		}
		observed := v.escaped[t] || (!v.host_table_calls && t < int(a.n_table_imports))
		for e in b.exports {
			if e.kind == .Table && int(e.index) == t && !v.host_table_calls { observed = true }
		}
		if observed {
			return fmt.tprintf("table %d has emptied/devirtualized slots but its contents are observable", t)
		}
	}

	//    - Re-check ICF address-taken invariant now that every reachable `ref.func` is recorded!
	if v.cert != nil {
		for cls in v.cert.icf_classes {
			for mf in cls.members_orig_funcs {
				if mf == cls.rep_orig_func { continue }
				if v.addr_taken[mf] {
					return fmt.tprintf("ICF folds address-taken function %d into %d (forbidden under fail-stop)", mf, cls.rep_orig_func)
				}
			}
		}
	}

	return ""
}

// ============================================================================
// Step 2: Independent ICF Verification (`WSV1_REC_ICF_CLASS`)
// ============================================================================

@(private = "file")
wsv1_seed_addr_taken :: proc(v: ^Wsv1_Verifier) -> string {
	a := v.a
	n_fa := len(v.addr_taken)
	for seg in a.elems {
		if seg.flags <= 3 {
			for fi in seg.func_indices {
				if int(fi) < n_fa { v.addr_taken[fi] = true }
			}
		} else {
			for ex in seg.exprs {
				r := reader_init(ex)
				er: Expr_Refs
				defer expr_refs_destroy(&er)
				if walk_expr(&r, &er, nil, nil) == .None {
					for fi in er.ref_funcs {
						if int(fi) < n_fa { v.addr_taken[fi] = true }
					}
				}
			}
		}
	}
	for g in a.globals {
		r := reader_init(g.init_expr)
		er: Expr_Refs
		defer expr_refs_destroy(&er)
		if walk_expr(&r, &er, nil, nil) == .None {
			for fi in er.ref_funcs {
				if int(fi) < n_fa { v.addr_taken[fi] = true }
			}
		}
	}
	return ""
}

@(private = "file")
wsv1_validate_icf_classes :: proc(v: ^Wsv1_Verifier) -> string {
	a := v.a
	if len(v.cert.icf_classes) == 0 { return "" }
	n_fa := total_func_count(a)

	// Pass 1: validate indices, defined-func status, signature match, address-taken, and disjointness.
	is_rep := make([]bool, int(n_fa))
	is_member := make([]bool, int(n_fa))
	for cls, ci in v.cert.icf_classes {
		rep := cls.rep_orig_func
		if rep < a.n_func_imports || rep >= n_fa {
			return fmt.tprintf("ICF class %d: rep func %d is not a defined function", ci, rep)
		}
		if is_member[rep] {
			return fmt.tprintf("ICF class %d: rep func %d is already a folded member of another class", ci, rep)
		}
		is_rep[rep] = true
		ta_rep, ok_rep := func_type_index(a, rep)
		if !ok_rep { return fmt.tprintf("ICF class %d: rep func %d has no type", ci, rep) }

		for mf in cls.members_orig_funcs {
			if mf < a.n_func_imports || mf >= n_fa {
				return fmt.tprintf("ICF class %d: member func %d is not a defined function", ci, mf)
			}
			if mf == rep { continue }
			if is_rep[mf] || is_member[mf] {
				return fmt.tprintf("ICF class %d: member func %d appears in multiple ICF roles", ci, mf)
			}
			// Soundness rule: NEVER fold an address-taken function into another!
			if v.addr_taken[mf] {
				return fmt.tprintf("ICF class %d: member func %d is address-taken (cannot fold under --icf=safe)", ci, mf)
			}
			ta_mf, ok_mf := func_type_index(a, mf)
			if !ok_mf || !bytes.equal(a.types[ta_rep].raw, a.types[ta_mf].raw) {
				return fmt.tprintf("ICF class %d: member func %d signature differs from rep %d", ci, mf, rep)
			}
			is_member[mf] = true
			v.icf_canon[mf] = rep
		}
	}

	// Pass 2: Coinductive bisimulation check — independently re-normalize EVERY rep and EVERY
	// member body under (func_map = icf_canon, type_map = canon_type) and require byte equality!
	canon_type, _ := compute_canonical_types(a)
	remap := Index_Remap{
		func_map = v.icf_canon,
		type_map = canon_type,
	}

	for cls, ci in v.cert.icf_classes {
		rep := cls.rep_orig_func
		rep_norm, rerr := rewrite_code_body(a.codes[rep - a.n_func_imports], &remap)
		if rerr != .None {
			return fmt.tprintf("ICF class %d: failed to normalize rep func %d", ci, rep)
		}
		class_members := 0
		for mf in cls.members_orig_funcs {
			if mf == rep { continue }
			mf_norm, merr := rewrite_code_body(a.codes[mf - a.n_func_imports], &remap)
			if merr != .None {
				return fmt.tprintf("ICF class %d: failed to normalize member func %d", ci, mf)
			}
			if !bytes.equal(rep_norm, mf_norm) {
				return fmt.tprintf("ICF class %d: member func %d body differs from rep %d after normalization", ci, mf, rep)
			}
			class_members += 1
		}
		if class_members > 0 {
			v.report.icf_classes_verified += 1
			v.report.icf_members_verified += class_members
		}
	}

	return ""
}

// ============================================================================
// Step 3: Independent Guarded Devirt Verification (`WSV1_REC_DEVIRT_GUARD`)
// ============================================================================

@(private = "file")
wsv1_prevalidate_devirt_guards :: proc(v: ^Wsv1_Verifier) -> string {
	a := v.a
	if len(v.cert.devirt_guards) == 0 { return "" }
	n_fa := total_func_count(a)
	n_tables := a.n_table_imports + u32(len(a.tables))

	// Independently check every table's image & unique slot match for each declared guard.
	for dg, idx in v.cert.devirt_guards {
		if dg.orig_func < a.n_func_imports || dg.orig_func >= n_fa {
			return fmt.tprintf("devirt guard %d: invalid orig_func %d", idx, dg.orig_func)
		}
		if dg.table_idx >= n_tables {
			return fmt.tprintf("devirt guard %d: table %d out of range", idx, dg.table_idx)
		}
		if int(dg.type_idx) >= len(a.types) {
			return fmt.tprintf("devirt guard %d: type %d out of range", idx, dg.type_idx)
		}
		if dg.target_orig_func >= n_fa {
			return fmt.tprintf("devirt guard %d: target func %d out of range", idx, dg.target_orig_func)
		}
		// Table must be closed (neither imported nor exported unless host_table_calls; and wait:
		// for devirt soundness, imported/exported tables could be mutated by host table.set, so
		// reject imported/exported tables whenever !host_table_calls).
		if !v.host_table_calls {
			if dg.table_idx < a.n_table_imports {
				return fmt.tprintf("devirt guard %d: table %d is imported (not closed)", idx, dg.table_idx)
			}
			for ex in a.exports {
				if ex.kind == .Table && ex.index == dg.table_idx {
					return fmt.tprintf("devirt guard %d: table %d is exported (not closed)", idx, dg.table_idx)
				}
			}
		}

		// Re-derive static table image and verify match_slots == 1 for canonical signature `type_idx`.
		img, ireason, _ := wsv1_table_image(a, dg.table_idx)
		if ireason != "" {
			return fmt.tprintf("devirt guard %d: table %d image error: %s", idx, dg.table_idx, ireason)
		}
		want_raw := a.types[dg.type_idx].raw
		match_slots := 0
		found_slot: u32 = 0
		found_func: u32 = VERIFY_UNSET
		for fi, s in img {
			if fi == VERIFY_UNSET { continue }
			ft, ok := func_type_index(a, fi)
			if !ok || !bytes.equal(a.types[ft].raw, want_raw) { continue }
			found_slot = u32(s)
			found_func = fi
			match_slots += 1
		}
		if match_slots != 1 {
			return fmt.tprintf("devirt guard %d: table %d sig %d has %d matching slots (expected unique slot)", idx, dg.table_idx, dg.type_idx, match_slots)
		}
		if found_slot != dg.slot || found_func != dg.target_orig_func {
			return fmt.tprintf("devirt guard %d: claimed (slot=%d, target=%d) != table image (slot=%d, target=%d)",
				idx, dg.slot, dg.target_orig_func, found_slot, found_func)
		}
		v.table_devirted[dg.table_idx] = true
	}
	return ""
}

// Verify that `ia` is `call_indirect(tidx, tbl)` / `return_call_indirect(tidx, tbl)` matching `dg`,
// and that `rb` holds the exact guarded shape:
//   i32.const <slot>; i32.eq; if (type <tb>) (call|return_call) <fb> else unreachable end [unreachable]
@(private = "file")
wsv1_verify_devirt_site :: proc(v: ^Wsv1_Verifier, dg: ^Wsv1_Devirt_Guard, ia: []u8, opa: u8, rb: ^Reader) -> string {
	if opa != 0x11 && opa != 0x13 {
		return fmt.tprintf("devirt site at off %d: original op 0x%02X is not call_indirect/return_call_indirect", dg.orig_off, opa)
	}
	ir := reader_init(ia[1:])
	tidx, e1 := read_uleb32(&ir)
	tbl, e2 := read_uleb32(&ir)
	if e1 != .None || e2 != .None || ir.pos != len(ia) - 1 {
		return "devirt site: malformed call_indirect immediates"
	}
	if tidx != dg.type_idx || tbl != dg.table_idx {
		return fmt.tprintf("devirt site: orig (type=%d, table=%d) != cert (type=%d, table=%d)", tidx, tbl, dg.type_idx, dg.table_idx)
	}

	// Parse exact canonical guarded sequence from `rb`.
	// Rejects `--devirt-unchecked` (`drop; call $f`) because op0 != 0x41!
	r := rb^

	// 1. i32.const <slot>
	op0, eo0 := read_byte(&r)
	if eo0 != .None || op0 != 0x41 {
		return fmt.tprintf("devirt site: expected guarded i32.const (0x41), got 0x%02X (unchecked devirt rejected)", op0)
	}
	slot_val, es := read_sleb32(&r)
	if es != .None || slot_val != i32(dg.slot) {
		return fmt.tprintf("devirt site: guard slot %d != expected slot %d", slot_val, dg.slot)
	}

	// 2. i32.eq
	op1, eo1 := read_byte(&r)
	if eo1 != .None || op1 != 0x46 {
		return "devirt site: expected i32.eq (0x46) after slot const"
	}

	// 3. if (type <tb>)
	op2, eo2 := read_byte(&r)
	if eo2 != .None || op2 != 0x04 {
		return "devirt site: expected if (0x04) in devirt guard"
	}
	bt, ebt := read_sleb33(&r)
	if ebt != .None || bt < 0 {
		return "devirt site: expected positive type index blocktype on devirt guard if"
	}
	tb := u32(bt)

	// 4. call / return_call <fb>
	want_call_op := u8(0x10) if opa == 0x11 else u8(0x12)
	op3, eo3 := read_byte(&r)
	if eo3 != .None || op3 != want_call_op {
		return fmt.tprintf("devirt site: expected call op 0x%02X, got 0x%02X", want_call_op, op3)
	}
	fb, efb := read_uleb32(&r)
	if efb != .None {
		return "devirt site: malformed call target"
	}

	// 5. else; unreachable; end
	op4, eo4 := read_byte(&r)
	op5, eo5 := read_byte(&r)
	op6, eo6 := read_byte(&r)
	if eo4 != .None || eo5 != .None || eo6 != .None || op4 != 0x05 || op5 != 0x00 || op6 != 0x0B {
		return "devirt site: expected `else unreachable end` trap arm in devirt guard"
	}

	// 6. return_call_indirect also emits trailing `unreachable` to preserve stack polymorphism.
	if opa == 0x13 {
		op7, eo7 := read_byte(&r)
		if eo7 != .None || op7 != 0x00 {
			return "devirt site: expected trailing unreachable after return_call_indirect guard"
		}
	}

	// Pair type and target function through R!
	if rt := wsv1_pair_type(v, dg.type_idx, tb); rt != "" { return fmt.tprintf("devirt site: %s", rt) }
	if rf := wsv1_pair_func(v, dg.target_orig_func, fb); rf != "" { return fmt.tprintf("devirt site: %s", rf) }

	rb.pos = r.pos
	v.report.devirt_guards_verified += 1
	return ""
}

// ============================================================================
// Step 4: Independent Opt Peephole Verification (`WSV1_REC_OPT_PEEPHOLE`)
// ============================================================================

@(private = "file")
Wsv1_Inst :: struct {
	raw:   []u8,
	op:    u8,
	start: int,
	end:   int,
}

@(private = "file")
wsv1_parse_span_insts :: proc(span: []u8, allocator := context.allocator) -> ([]Wsv1_Inst, bool) {
	list := make([dynamic]Wsv1_Inst, 0, max(len(span) / 2, 4), allocator)
	r := reader_init(span)
	for reader_remaining(&r) > 0 {
		s := r.pos
		op, err := step_instruction(&r)
		if err != .None { return nil, false }
		append(&list, Wsv1_Inst{raw = span[s:r.pos], op = op, start = s, end = r.pos})
	}
	return list[:], true
}

@(private = "file")
wsv1_is_pure_const_producer :: proc(v: ^Wsv1_Verifier, lm: ^Wsv1_Local_Map, inst: Wsv1_Inst) -> bool {
	switch inst.op {
	case 0x41, 0x42, 0x43, 0x44, 0xD0:
		return true
	case 0x20: // local.get
		r := reader_init(inst.raw[1:])
		idx, err := read_uleb32(&r)
		return err == .None && int(idx) < len(lm.ta)
	case 0x23: // global.get
		r := reader_init(inst.raw[1:])
		idx, err := read_uleb32(&r)
		return err == .None && int(idx) < len(v.remap.global_map)
	case 0xD2: // ref.func
		r := reader_init(inst.raw[1:])
		idx, err := read_uleb32(&r)
		return err == .None && idx < total_func_count(v.a)
	case 0xFD: // v128.const only
		r := reader_init(inst.raw[1:])
		sub, err := read_uleb32(&r)
		return err == .None && sub == 0x0C
	}
	return false
}

@(private = "file")
wsv1_is_bool_producer_op :: proc(op: u8) -> bool {
	switch op {
	case 0x45 ..= 0x66, 0xD1, 0xD3:
		return true
	}
	return false
}

@(private = "file")
wsv1_same_inst_or_local :: proc(v: ^Wsv1_Verifier, lm: ^Wsv1_Local_Map, ia: Wsv1_Inst, ib: Wsv1_Inst) -> bool {
	if ia.op == ib.op && (ia.op == 0x20 || ia.op == 0x21 || ia.op == 0x22) {
		x, y, ok := wsv1_local_imms(ia.raw, ib.raw)
		return ok && wsv1_pair_local(lm, x, y) == ""
	}
	return wsv1_same_inst(v, ia.raw, ia.op, ib.raw)
}

@(private = "file")
wsv1_read_i32_const :: proc(inst: Wsv1_Inst) -> (i32, bool) {
	if inst.op != 0x41 { return 0, false }
	r := reader_init(inst.raw[1:])
	val, err := read_sleb32(&r)
	return val, err == .None && r.pos == len(inst.raw) - 1
}

@(private = "file")
wsv1_read_i64_const :: proc(inst: Wsv1_Inst) -> (i64, bool) {
	if inst.op != 0x42 { return 0, false }
	r := reader_init(inst.raw[1:])
	val, err := read_sleb64(&r)
	return val, err == .None && r.pos == len(inst.raw) - 1
}

@(private = "file")
wsv1_prevalidate_peepholes :: proc(v: ^Wsv1_Verifier) -> string {
	a := v.a
	n_fa := total_func_count(a)
	for pp, i in v.cert.opt_peepholes {
		if !wsv1_peephole_rule_valid(pp.rule_id) {
			return fmt.tprintf("peephole %d: invalid rule id %d", i, u8(pp.rule_id))
		}
		if pp.orig_func < a.n_func_imports || pp.orig_func >= n_fa {
			return fmt.tprintf("peephole %d: orig_func %d is not a defined function", i, pp.orig_func)
		}
		body := a.codes[pp.orig_func - a.n_func_imports]
		eoff, err := skip_locals(body)
		if err != .None { return fmt.tprintf("peephole %d: bad orig body", i) }
		elen := u32(len(body) - eoff)
		if pp.orig_start > pp.orig_end || pp.orig_end > elen {
			return fmt.tprintf("peephole %d: orig span [%d..%d) out of range (len=%d)", i, pp.orig_start, pp.orig_end, elen)
		}
	}
	return ""
}

@(private = "file")
wsv1_is_control_op :: proc(op: u8) -> bool {
	switch op {
	case 0x00, 0x02 ..= 0x0F, 0x12, 0x13, 0x15, 0x18, 0x19, 0x1F, 0xD5, 0xD6:
		return true
	}
	return false
}

@(private = "file")
wsv1_is_scalar_zero_in_producer :: proc(v: ^Wsv1_Verifier, lm: ^Wsv1_Local_Map, inst: Wsv1_Inst) -> bool {
	switch inst.op {
	case 0x41, 0x42:
		return true
	case 0x20:
		r := reader_init(inst.raw[1:])
		idx, err := read_uleb32(&r)
		return err == .None && int(idx) < len(lm.ta)
	case 0x23:
		r := reader_init(inst.raw[1:])
		idx, err := read_uleb32(&r)
		return err == .None && int(idx) < len(v.remap.global_map)
	}
	return false
}

@(private = "file")
wsv1_verify_peephole_span :: proc(
	v: ^Wsv1_Verifier,
	lm: ^Wsv1_Local_Map,
	pp: ^Wsv1_Opt_Peephole,
	orig_span: []u8,
	shaken_span: []u8,
) -> string {
	oa, oka := wsv1_parse_span_insts(orig_span, context.temp_allocator)
	sb, okb := wsv1_parse_span_insts(shaken_span, context.temp_allocator)
	if !oka || !okb { return "peephole: malformed instruction span" }

	switch pp.rule_id {
	case .Tee_Drop_To_Set:
		// `local.tee $x; drop` -> `local.set $y` with pair_local(x, y)
		if len(oa) != 2 || len(sb) != 1 || oa[0].op != 0x22 || oa[1].op != 0x1A || sb[0].op != 0x21 {
			return "peephole Tee_Drop_To_Set: shape mismatch"
		}
		x, y, ok := wsv1_local_imms(oa[0].raw, sb[0].raw)
		if !ok { return "peephole Tee_Drop_To_Set: bad local index" }
		if r := wsv1_pair_local(lm, x, y); r != "" { return r }
		v.report.peepholes_verified += 1
		return ""

	case .Drop_Const:
		// `<pure 0-in producer>; drop` -> empty
		if len(oa) != 2 || len(sb) != 0 || oa[1].op != 0x1A {
			return "peephole Drop_Const: shape mismatch"
		}
		if !wsv1_is_pure_const_producer(v, lm, oa[0]) {
			return fmt.tprintf("peephole Drop_Const: op 0x%02X is not a pure 0-input producer", oa[0].op)
		}
		v.report.peepholes_verified += 1
		return ""

	case .Identity_Add0_Or0_Xor0_Sub0_Shl0_Shr0:
		// Right-identity suffix: `(i32.const 0; add|sub|or|xor|shl|shr_s|shr_u|rotl|rotr) -> empty`
		// or 3-inst: `<x>; const 0; op -> <x'>`, or commutative left-0: `const 0; <x>; add|or|xor -> <x'>`.
		is_right_zero_id :: proc(c_inst, op_inst: Wsv1_Inst) -> bool {
			if c32, ok := wsv1_read_i32_const(c_inst); ok {
				switch op_inst.op {
				case 0x6A, 0x6B, 0x72, 0x73: return c32 == 0
				case 0x74, 0x75, 0x76, 0x77, 0x78: return (u32(c32) & 31) == 0
				}
			}
			if c64, ok := wsv1_read_i64_const(c_inst); ok {
				switch op_inst.op {
				case 0x7C, 0x7D, 0x84, 0x85: return c64 == 0
				case 0x86, 0x87, 0x88, 0x89, 0x8A: return (u64(c64) & 63) == 0
				}
			}
			return false
		}
		is_left_zero_comm_id :: proc(c_inst, op_inst: Wsv1_Inst) -> bool {
			if c32, ok := wsv1_read_i32_const(c_inst); ok && c32 == 0 {
				return op_inst.op == 0x6A || op_inst.op == 0x72 || op_inst.op == 0x73
			}
			if c64, ok := wsv1_read_i64_const(c_inst); ok && c64 == 0 {
				return op_inst.op == 0x7C || op_inst.op == 0x84 || op_inst.op == 0x85
			}
			return false
		}
		if len(oa) == 2 && len(sb) == 0 && is_right_zero_id(oa[0], oa[1]) {
			v.report.peepholes_verified += 1
			return ""
		}
		if len(oa) == 3 && len(sb) == 1 {
			if is_right_zero_id(oa[1], oa[2]) && !wsv1_is_control_op(oa[0].op) && wsv1_same_inst_or_local(v, lm, oa[0], sb[0]) {
				v.report.peepholes_verified += 1
				return ""
			}
			if is_left_zero_comm_id(oa[0], oa[2]) && wsv1_is_scalar_zero_in_producer(v, lm, oa[1]) && wsv1_same_inst_or_local(v, lm, oa[1], sb[0]) {
				v.report.peepholes_verified += 1
				return ""
			}
		}
		return "peephole Identity_Add0_Or0_Xor0_Sub0_Shl0_Shr0: preconditions failed"

	case .Identity_Mul1:
		is_mul1 :: proc(c_inst, op_inst: Wsv1_Inst) -> bool {
			if c32, ok := wsv1_read_i32_const(c_inst); ok && c32 == 1 && op_inst.op == 0x6C { return true }
			if c64, ok := wsv1_read_i64_const(c_inst); ok && c64 == 1 && op_inst.op == 0x7E { return true }
			return false
		}
		if len(oa) == 2 && len(sb) == 0 && is_mul1(oa[0], oa[1]) {
			v.report.peepholes_verified += 1
			return ""
		}
		if len(oa) == 3 && len(sb) == 1 {
			if is_mul1(oa[1], oa[2]) && !wsv1_is_control_op(oa[0].op) && wsv1_same_inst_or_local(v, lm, oa[0], sb[0]) {
				v.report.peepholes_verified += 1
				return ""
			}
			if is_mul1(oa[0], oa[2]) && wsv1_is_scalar_zero_in_producer(v, lm, oa[1]) && wsv1_same_inst_or_local(v, lm, oa[1], sb[0]) {
				v.report.peepholes_verified += 1
				return ""
			}
		}
		return "peephole Identity_Mul1: preconditions failed"

	case .Void_Untargeted_Block_Collapse:
		return wsv1_verify_void_block_collapse(v, lm, oa, sb)

	case .Double_Eqz_Bool:
		// Sound cases ONLY:
		//   1) `<bool_producer>; i32.eqz; i32.eqz` -> `<matching bool_producer>`
		//   2) `i32.eqz; i32.eqz; i32.eqz`         -> `i32.eqz`
		//   3) `<int_cmp>; i32.eqz`                -> `<negated int_cmp>` (never floats due to NaN!)
		// Note: `local.get $x; i32.eqz; i32.eqz -> local.get $x` is UNSOUND and rejected!
		if len(oa) == 3 && len(sb) == 1 && oa[1].op == 0x45 && oa[2].op == 0x45 {
			if wsv1_is_bool_producer_op(oa[0].op) && wsv1_same_inst_or_local(v, lm, oa[0], sb[0]) {
				v.report.peepholes_verified += 1
				return ""
			}
		}
		if len(oa) == 2 && len(sb) == 1 && oa[1].op == 0x45 {
			neg_op: u8 = 0
			switch oa[0].op {
			case 0x46: neg_op = 0x47 // i32.eq <-> i32.ne
			case 0x47: neg_op = 0x46
			case 0x48: neg_op = 0x4E // i32.lt_s <-> i32.ge_s
			case 0x4E: neg_op = 0x48
			case 0x49: neg_op = 0x4F // i32.lt_u <-> i32.ge_u
			case 0x4F: neg_op = 0x49
			case 0x4A: neg_op = 0x4C // i32.gt_s <-> i32.le_s
			case 0x4C: neg_op = 0x4A
			case 0x4B: neg_op = 0x4D // i32.gt_u <-> i32.le_u
			case 0x4D: neg_op = 0x4B
			case 0x51: neg_op = 0x52 // i64.eq <-> i64.ne
			case 0x52: neg_op = 0x51
			case 0x53: neg_op = 0x59 // i64.lt_s <-> i64.ge_s
			case 0x59: neg_op = 0x53
			case 0x54: neg_op = 0x5A // i64.lt_u <-> i64.ge_u
			case 0x5A: neg_op = 0x54
			case 0x55: neg_op = 0x57 // i64.gt_s <-> i64.le_s
			case 0x57: neg_op = 0x55
			case 0x56: neg_op = 0x58 // i64.gt_u <-> i64.le_u
			case 0x58: neg_op = 0x56
			}
			if neg_op != 0 && sb[0].op == neg_op {
				v.report.peepholes_verified += 1
				return ""
			}
		}
		return "peephole Double_Eqz_Bool: operand is not provably boolean"

	case .Local_Set_Get_To_Tee:
		// `local.set $x; local.get $x` -> `local.tee $y` with x == x2 and pair_local(x, y)
		if len(oa) != 2 || len(sb) != 1 || oa[0].op != 0x21 || oa[1].op != 0x20 || sb[0].op != 0x22 {
			return "peephole Local_Set_Get_To_Tee: shape mismatch"
		}
		x1, x2, ok1 := wsv1_local_imms(oa[0].raw, oa[1].raw)
		_, y, ok2 := wsv1_local_imms(oa[0].raw, sb[0].raw)
		if !ok1 || !ok2 || x1 != x2 {
			return "peephole Local_Set_Get_To_Tee: local indices do not match"
		}
		if r := wsv1_pair_local(lm, x1, y); r != "" { return r }
		v.report.peepholes_verified += 1
		return ""
	}
	return "peephole: unknown rule"
}

@(private = "file")
wsv1_verify_void_block_collapse :: proc(v: ^Wsv1_Verifier, lm: ^Wsv1_Local_Map, oa, sb: []Wsv1_Inst) -> string {
	if len(oa) < 2 || oa[0].op != 0x02 || oa[len(oa) - 1].op != 0x0B {
		return "peephole Void_Untargeted_Block_Collapse: orig span is not `block ... end`"
	}
	// Verify void blocktype (-64 / 0x40).
	btr := reader_init(oa[0].raw[1:])
	bt, berr := read_sleb33(&btr)
	if berr != .None || bt != -64 || btr.pos != len(oa[0].raw) - 1 {
		return "peephole Void_Untargeted_Block_Collapse: block is not void"
	}
	inner := oa[1 : len(oa) - 1]
	if len(inner) != len(sb) {
		return "peephole Void_Untargeted_Block_Collapse: inner instruction count mismatch"
	}

	d := 0
	for k in 0 ..< len(inner) {
		ia, ib := inner[k], sb[k]
		// Reject legacy EH inside collapsed block.
		if ia.op == 0x06 || ia.op == 0x07 || ia.op == 0x09 || ia.op == 0x18 || ia.op == 0x19 {
			return "peephole Void_Untargeted_Block_Collapse: legacy EH not permitted"
		}
		if d == 0 && (ia.op == 0x00 || ia.op == 0x05) {
			return "peephole Void_Untargeted_Block_Collapse: direct unreachable or else inside block"
		}
		switch ia.op {
		case 0x0C, 0x0D, 0xD5, 0xD6:
			if ib.op != ia.op { return "peephole Void_Untargeted_Block_Collapse: branch op changed" }
			la, lb, ok := wsv1_local_imms(ia.raw, ib.raw)
			if !ok { return "peephole Void_Untargeted_Block_Collapse: bad branch label" }
			if int(la) == d { return "peephole Void_Untargeted_Block_Collapse: block is targeted by branch" }
			want := la - 1 if int(la) > d else la
			if lb != want { return "peephole Void_Untargeted_Block_Collapse: branch depth adjustment mismatch" }
		case 0x0E:
			if ib.op != 0x0E { return "peephole Void_Untargeted_Block_Collapse: br_table op changed" }
			r1, r2 := reader_init(ia.raw[1:]), reader_init(ib.raw[1:])
			n1, e1 := read_uleb32(&r1)
			n2, e2 := read_uleb32(&r2)
			if e1 != .None || e2 != .None || n1 != n2 { return "peephole Void_Untargeted_Block_Collapse: br_table mismatch" }
			for _ in 0 ..= n1 {
				la, ea := read_uleb32(&r1)
				lb, eb := read_uleb32(&r2)
				if ea != .None || eb != .None { return "peephole Void_Untargeted_Block_Collapse: bad br_table label" }
				if int(la) == d { return "peephole Void_Untargeted_Block_Collapse: block is targeted by br_table" }
				want := la - 1 if int(la) > d else la
				if lb != want { return "peephole Void_Untargeted_Block_Collapse: br_table depth mismatch" }
			}
		case 0x1F:
			if ib.op != 0x1F { return "peephole Void_Untargeted_Block_Collapse: try_table op changed" }
			r1, r2 := reader_init(ia.raw[1:]), reader_init(ib.raw[1:])
			bt1, e1 := read_sleb33(&r1)
			bt2, e2 := read_sleb33(&r2)
			if e1 != .None || e2 != .None { return "peephole Void_Untargeted_Block_Collapse: bad try_table blocktype" }
			if bt1 < 0 || bt2 < 0 {
				if bt1 != bt2 { return "peephole Void_Untargeted_Block_Collapse: try_table blocktype changed" }
			} else if r := wsv1_pair_type(v, u32(bt1), u32(bt2)); r != "" {
				return r
			}
			nc1, ec1 := read_uleb32(&r1)
			nc2, ec2 := read_uleb32(&r2)
			if ec1 != .None || ec2 != .None || nc1 != nc2 { return "peephole Void_Untargeted_Block_Collapse: try_table clauses mismatch" }
			for _ in 0 ..< nc1 {
				k1, ek1 := read_byte(&r1)
				k2, ek2 := read_byte(&r2)
				if ek1 != .None || ek2 != .None || k1 != k2 { return "peephole Void_Untargeted_Block_Collapse: try_table kind mismatch" }
				if k1 == 0x00 || k1 == 0x01 {
					tg1, et1 := read_uleb32(&r1)
					tg2, et2 := read_uleb32(&r2)
					if et1 != .None || et2 != .None { return "peephole Void_Untargeted_Block_Collapse: bad try_table tag" }
					if rt := wsv1_pair_tag(v, tg1, tg2); rt != "" { return rt }
				}
				la, ea := read_uleb32(&r1)
				lb, eb := read_uleb32(&r2)
				if ea != .None || eb != .None { return "peephole Void_Untargeted_Block_Collapse: bad try_table label" }
				if int(la) == d { return "peephole Void_Untargeted_Block_Collapse: block is targeted by try_table" }
				want := la - 1 if int(la) > d else la
				if lb != want { return "peephole Void_Untargeted_Block_Collapse: try_table label mismatch" }
			}
			d += 1
		case:
			if !wsv1_same_inst_or_local(v, lm, ia, ib) {
				return "peephole Void_Untargeted_Block_Collapse: inner instruction changed"
			}
			if ia.op == 0x02 || ia.op == 0x03 || ia.op == 0x04 {
				d += 1
			} else if ia.op == 0x0B {
				d -= 1
				if d < 0 { return "peephole Void_Untargeted_Block_Collapse: unbalanced end inside block" }
			}
		}
	}
	if d != 0 {
		return "peephole Void_Untargeted_Block_Collapse: unbalanced block nesting"
	}
	v.report.peepholes_verified += 1
	return ""
}

// ============================================================================
// Step 5: Independent E-Graph Proof DAG Replay (`WSV1_REC_EGRAPH_DAG`)
// ============================================================================

@(private = "file")
Wsv1_Val_Kind :: enum u8 {
	Unknown = 0,
	I32     = 1,
	I64     = 2,
}

@(private = "file")
Wsv1_Dag_UF :: struct {
	parent:  []u32,
	has_i32: []bool,
	i32_val: []i32,
	has_i64: []bool,
	i64_val: []i64,
}

@(private = "file")
wsv1_uf_find :: proc(uf: ^Wsv1_Dag_UF, id: u32) -> u32 {
	x := id
	for uf.parent[x] != x {
		uf.parent[x] = uf.parent[uf.parent[x]]
		x = uf.parent[x]
	}
	return x
}

@(private = "file")
wsv1_uf_union :: proc(uf: ^Wsv1_Dag_UF, a, b: u32) -> bool {
	ra := wsv1_uf_find(uf, a)
	rb := wsv1_uf_find(uf, b)
	if ra == rb { return true }
	// Defense-in-depth: sound rules can never equate two distinct constants!
	if uf.has_i32[ra] && uf.has_i32[rb] && uf.i32_val[ra] != uf.i32_val[rb] { return false }
	if uf.has_i64[ra] && uf.has_i64[rb] && uf.i64_val[ra] != uf.i64_val[rb] { return false }
	uf.parent[rb] = ra
	if uf.has_i32[rb] && !uf.has_i32[ra] {
		uf.has_i32[ra] = true
		uf.i32_val[ra] = uf.i32_val[rb]
	}
	if uf.has_i64[rb] && !uf.has_i64[ra] {
		uf.has_i64[ra] = true
		uf.i64_val[ra] = uf.i64_val[rb]
	}
	return true
}

@(private = "file")
wsv1_uf_get_i32 :: proc(uf: ^Wsv1_Dag_UF, id: u32) -> (i32, bool) {
	r := wsv1_uf_find(uf, id)
	return uf.i32_val[r], uf.has_i32[r]
}

@(private = "file")
wsv1_uf_get_i64 :: proc(uf: ^Wsv1_Dag_UF, id: u32) -> (i64, bool) {
	r := wsv1_uf_find(uf, id)
	return uf.i64_val[r], uf.has_i64[r]
}

@(private = "file")
wsv1_eval_i32_bin :: proc(op: Wsv1_Egraph_Op, a, b: i32) -> (i32, bool) {
	ua, ub := u32(a), u32(b)
	#partial switch op {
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

@(private = "file")
wsv1_eval_i64_bin :: proc(op: Wsv1_Egraph_Op, a, b: i64) -> (val: i64, is_i32_res: bool, ok: bool) {
	ua, ub := u64(a), u64(b)
	#partial switch op {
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

@(private = "file")
wsv1_is_comm_op :: proc(op: Wsv1_Egraph_Op) -> bool {
	#partial switch op {
	case .I32_Add, .I32_Mul, .I32_And, .I32_Or, .I32_Xor, .I32_Eq, .I32_Ne,
	     .I64_Add, .I64_Mul, .I64_And, .I64_Or, .I64_Xor, .I64_Eq, .I64_Ne:
		return true
	}
	return false
}

@(private = "file")
wsv1_is_assoc_op :: proc(op: Wsv1_Egraph_Op) -> bool {
	#partial switch op {
	case .I32_Add, .I32_Mul, .I32_And, .I32_Or, .I32_Xor,
	     .I64_Add, .I64_Mul, .I64_And, .I64_Or, .I64_Xor:
		return true
	}
	return false
}

// Check one direction `lhs -> rhs` for rule `rule` under current proven equivalences `uf`.
@(private = "file")
wsv1_match_egraph_rule_dir :: proc(
	nodes: []Wsv1_Egraph_Node,
	uf: ^Wsv1_Dag_UF,
	rule: Wsv1_Egraph_Rule,
	lhs_id, rhs_id: u32,
) -> bool {
	L := nodes[lhs_id]
	R := nodes[rhs_id]
	eq :: proc(uf: ^Wsv1_Dag_UF, x, y: u32) -> bool { return wsv1_uf_find(uf, x) == wsv1_uf_find(uf, y) }

	switch rule {
	case .Comm:
		return L.op == R.op && wsv1_is_comm_op(L.op) && eq(uf, L.a, R.b) && eq(uf, L.b, R.a)

	case .Assoc:
		// op(op(a, b), c) == op(a, op(b, c))
		if L.op != R.op || !wsv1_is_assoc_op(L.op) { return false }
		la := nodes[L.a]
		rb := nodes[R.b]
		return la.op == L.op && rb.op == L.op &&
		       eq(uf, la.a, R.a) && eq(uf, la.b, rb.a) && eq(uf, L.b, rb.b)

	case .AddZero:
		if L.op == .I32_Add {
			if c, ok := wsv1_uf_get_i32(uf, L.b); ok && c == 0 && eq(uf, L.a, rhs_id) { return true }
			if c, ok := wsv1_uf_get_i32(uf, L.a); ok && c == 0 && eq(uf, L.b, rhs_id) { return true }
		} else if L.op == .I64_Add {
			if c, ok := wsv1_uf_get_i64(uf, L.b); ok && c == 0 && eq(uf, L.a, rhs_id) { return true }
			if c, ok := wsv1_uf_get_i64(uf, L.a); ok && c == 0 && eq(uf, L.b, rhs_id) { return true }
		}
		return false

	case .SubZero:
		// ONLY x - 0 == x (0 - x != x!)
		if L.op == .I32_Sub {
			c, ok := wsv1_uf_get_i32(uf, L.b)
			return ok && c == 0 && eq(uf, L.a, rhs_id)
		} else if L.op == .I64_Sub {
			c, ok := wsv1_uf_get_i64(uf, L.b)
			return ok && c == 0 && eq(uf, L.a, rhs_id)
		}
		return false

	case .SubSelf:
		if L.op == .I32_Sub && eq(uf, L.a, L.b) {
			c, ok := wsv1_uf_get_i32(uf, rhs_id)
			return ok && c == 0
		} else if L.op == .I64_Sub && eq(uf, L.a, L.b) {
			c, ok := wsv1_uf_get_i64(uf, rhs_id)
			return ok && c == 0
		}
		return false

	case .MulZero:
		if L.op == .I32_Mul {
			rc, rok := wsv1_uf_get_i32(uf, rhs_id)
			if !rok || rc != 0 { return false }
			if c, ok := wsv1_uf_get_i32(uf, L.b); ok && c == 0 { return true }
			if c, ok := wsv1_uf_get_i32(uf, L.a); ok && c == 0 { return true }
		} else if L.op == .I64_Mul {
			rc, rok := wsv1_uf_get_i64(uf, rhs_id)
			if !rok || rc != 0 { return false }
			if c, ok := wsv1_uf_get_i64(uf, L.b); ok && c == 0 { return true }
			if c, ok := wsv1_uf_get_i64(uf, L.a); ok && c == 0 { return true }
		}
		return false

	case .MulOne:
		if L.op == .I32_Mul {
			if c, ok := wsv1_uf_get_i32(uf, L.b); ok && c == 1 && eq(uf, L.a, rhs_id) { return true }
			if c, ok := wsv1_uf_get_i32(uf, L.a); ok && c == 1 && eq(uf, L.b, rhs_id) { return true }
		} else if L.op == .I64_Mul {
			if c, ok := wsv1_uf_get_i64(uf, L.b); ok && c == 1 && eq(uf, L.a, rhs_id) { return true }
			if c, ok := wsv1_uf_get_i64(uf, L.a); ok && c == 1 && eq(uf, L.b, rhs_id) { return true }
		}
		return false

	case .MulPow2ToShl:
		if L.op == .I32_Mul && R.op == .I32_Shl {
			rk, rkok := wsv1_uf_get_i32(uf, R.b)
			if !rkok { return false }
			if c, ok := wsv1_uf_get_i32(uf, L.b); ok && eq(uf, L.a, R.a) {
				uv := u32(c)
				if uv != 0 && (uv & (uv - 1)) == 0 && (u32(rk) & 31) == u32(bits.count_trailing_zeros(uv)) {
					return true
				}
			}
			if c, ok := wsv1_uf_get_i32(uf, L.a); ok && eq(uf, L.b, R.a) {
				uv := u32(c)
				if uv != 0 && (uv & (uv - 1)) == 0 && (u32(rk) & 31) == u32(bits.count_trailing_zeros(uv)) {
					return true
				}
			}
		} else if L.op == .I64_Mul && R.op == .I64_Shl {
			rk, rkok := wsv1_uf_get_i64(uf, R.b)
			if !rkok { return false }
			if c, ok := wsv1_uf_get_i64(uf, L.b); ok && eq(uf, L.a, R.a) {
				uv := u64(c)
				if uv != 0 && (uv & (uv - 1)) == 0 && (u64(rk) & 63) == u64(bits.count_trailing_zeros(uv)) {
					return true
				}
			}
			if c, ok := wsv1_uf_get_i64(uf, L.a); ok && eq(uf, L.b, R.a) {
				uv := u64(c)
				if uv != 0 && (uv & (uv - 1)) == 0 && (u64(rk) & 63) == u64(bits.count_trailing_zeros(uv)) {
					return true
				}
			}
		}
		return false

	case .AndZero:
		if L.op == .I32_And {
			rc, rok := wsv1_uf_get_i32(uf, rhs_id)
			if !rok || rc != 0 { return false }
			if c, ok := wsv1_uf_get_i32(uf, L.b); ok && c == 0 { return true }
			if c, ok := wsv1_uf_get_i32(uf, L.a); ok && c == 0 { return true }
		} else if L.op == .I64_And {
			rc, rok := wsv1_uf_get_i64(uf, rhs_id)
			if !rok || rc != 0 { return false }
			if c, ok := wsv1_uf_get_i64(uf, L.b); ok && c == 0 { return true }
			if c, ok := wsv1_uf_get_i64(uf, L.a); ok && c == 0 { return true }
		}
		return false

	case .AndAllOnes:
		if L.op == .I32_And {
			if c, ok := wsv1_uf_get_i32(uf, L.b); ok && c == -1 && eq(uf, L.a, rhs_id) { return true }
			if c, ok := wsv1_uf_get_i32(uf, L.a); ok && c == -1 && eq(uf, L.b, rhs_id) { return true }
		} else if L.op == .I64_And {
			if c, ok := wsv1_uf_get_i64(uf, L.b); ok && c == -1 && eq(uf, L.a, rhs_id) { return true }
			if c, ok := wsv1_uf_get_i64(uf, L.a); ok && c == -1 && eq(uf, L.b, rhs_id) { return true }
		}
		return false

	case .AndSelf:
		return (L.op == .I32_And || L.op == .I64_And) && eq(uf, L.a, L.b) && eq(uf, L.a, rhs_id)

	case .OrZero:
		if L.op == .I32_Or {
			if c, ok := wsv1_uf_get_i32(uf, L.b); ok && c == 0 && eq(uf, L.a, rhs_id) { return true }
			if c, ok := wsv1_uf_get_i32(uf, L.a); ok && c == 0 && eq(uf, L.b, rhs_id) { return true }
		} else if L.op == .I64_Or {
			if c, ok := wsv1_uf_get_i64(uf, L.b); ok && c == 0 && eq(uf, L.a, rhs_id) { return true }
			if c, ok := wsv1_uf_get_i64(uf, L.a); ok && c == 0 && eq(uf, L.b, rhs_id) { return true }
		}
		return false

	case .OrSelf:
		return (L.op == .I32_Or || L.op == .I64_Or) && eq(uf, L.a, L.b) && eq(uf, L.a, rhs_id)

	case .XorZero:
		if L.op == .I32_Xor {
			if c, ok := wsv1_uf_get_i32(uf, L.b); ok && c == 0 && eq(uf, L.a, rhs_id) { return true }
			if c, ok := wsv1_uf_get_i32(uf, L.a); ok && c == 0 && eq(uf, L.b, rhs_id) { return true }
		} else if L.op == .I64_Xor {
			if c, ok := wsv1_uf_get_i64(uf, L.b); ok && c == 0 && eq(uf, L.a, rhs_id) { return true }
			if c, ok := wsv1_uf_get_i64(uf, L.a); ok && c == 0 && eq(uf, L.b, rhs_id) { return true }
		}
		return false

	case .XorSelf:
		if L.op == .I32_Xor && eq(uf, L.a, L.b) {
			c, ok := wsv1_uf_get_i32(uf, rhs_id)
			return ok && c == 0
		} else if L.op == .I64_Xor && eq(uf, L.a, L.b) {
			c, ok := wsv1_uf_get_i64(uf, rhs_id)
			return ok && c == 0
		}
		return false

	case .ShlZero:
		if L.op == .I32_Shl {
			c, ok := wsv1_uf_get_i32(uf, L.b)
			return ok && (u32(c) & 31) == 0 && eq(uf, L.a, rhs_id)
		} else if L.op == .I64_Shl {
			c, ok := wsv1_uf_get_i64(uf, L.b)
			return ok && (u64(c) & 63) == 0 && eq(uf, L.a, rhs_id)
		}
		return false

	case .ShrZero:
		if L.op == .I32_Shr_S || L.op == .I32_Shr_U {
			c, ok := wsv1_uf_get_i32(uf, L.b)
			return ok && (u32(c) & 31) == 0 && eq(uf, L.a, rhs_id)
		} else if L.op == .I64_Shr_S || L.op == .I64_Shr_U {
			c, ok := wsv1_uf_get_i64(uf, L.b)
			return ok && (u64(c) & 63) == 0 && eq(uf, L.a, rhs_id)
		}
		return false

	case .RotZero:
		if L.op == .I32_Rotl || L.op == .I32_Rotr {
			c, ok := wsv1_uf_get_i32(uf, L.b)
			return ok && (u32(c) & 31) == 0 && eq(uf, L.a, rhs_id)
		} else if L.op == .I64_Rotl || L.op == .I64_Rotr {
			c, ok := wsv1_uf_get_i64(uf, L.b)
			return ok && (u64(c) & 63) == 0 && eq(uf, L.a, rhs_id)
		}
		return false

	case .ConstFold:
		#partial switch L.op {
		case .I32_Eqz:
			va, ok := wsv1_uf_get_i32(uf, L.a)
			vr, rok := wsv1_uf_get_i32(uf, rhs_id)
			return ok && rok && vr == (1 if va == 0 else 0)
		case .I64_Eqz:
			va, ok := wsv1_uf_get_i64(uf, L.a)
			vr, rok := wsv1_uf_get_i32(uf, rhs_id)
			return ok && rok && vr == (1 if va == 0 else 0)
		case .I32_Clz, .I32_Ctz, .I32_Popcnt:
			va, ok := wsv1_uf_get_i32(uf, L.a)
			vr, rok := wsv1_uf_get_i32(uf, rhs_id)
			if !ok || !rok { return false }
			uv := u32(va)
			want: i32
			if L.op == .I32_Clz { want = i32(bits.count_leading_zeros(uv)) }
			else if L.op == .I32_Ctz { want = i32(bits.count_trailing_zeros(uv)) }
			else { want = i32(bits.count_ones(uv)) }
			return vr == want
		case .I64_Clz, .I64_Ctz, .I64_Popcnt:
			va, ok := wsv1_uf_get_i64(uf, L.a)
			vr, rok := wsv1_uf_get_i64(uf, rhs_id)
			if !ok || !rok { return false }
			uv := u64(va)
			want: i64
			if L.op == .I64_Clz { want = i64(bits.count_leading_zeros(uv)) }
			else if L.op == .I64_Ctz { want = i64(bits.count_trailing_zeros(uv)) }
			else { want = i64(bits.count_ones(uv)) }
			return vr == want
		case .I32_Add, .I32_Sub, .I32_Mul, .I32_And, .I32_Or, .I32_Xor,
		     .I32_Shl, .I32_Shr_S, .I32_Shr_U, .I32_Rotl, .I32_Rotr, .I32_Eq, .I32_Ne:
			va, oa := wsv1_uf_get_i32(uf, L.a)
			vb, ob := wsv1_uf_get_i32(uf, L.b)
			vr, rok := wsv1_uf_get_i32(uf, rhs_id)
			if !oa || !ob || !rok { return false }
			want, wok := wsv1_eval_i32_bin(L.op, va, vb)
			return wok && vr == want
		case .I64_Add, .I64_Sub, .I64_Mul, .I64_And, .I64_Or, .I64_Xor,
		     .I64_Shl, .I64_Shr_S, .I64_Shr_U, .I64_Rotl, .I64_Rotr, .I64_Eq, .I64_Ne:
			va, oa := wsv1_uf_get_i64(uf, L.a)
			vb, ob := wsv1_uf_get_i64(uf, L.b)
			if !oa || !ob { return false }
			want, is32, wok := wsv1_eval_i64_bin(L.op, va, vb)
			if !wok { return false }
			if is32 {
				vr, rok := wsv1_uf_get_i32(uf, rhs_id)
				return rok && vr == i32(want)
			}
			vr, rok := wsv1_uf_get_i64(uf, rhs_id)
			return rok && vr == want
		case .Select:
			vc, oc := wsv1_uf_get_i32(uf, L.c)
			if !oc { return false }
			chosen := L.a if vc != 0 else L.b
			return eq(uf, chosen, rhs_id)
		}
		return false

	case .SelectSame:
		return L.op == .Select && eq(uf, L.a, L.b) && eq(uf, L.a, rhs_id)

	case .SelectConst:
		if L.op != .Select { return false }
		vc, ok := wsv1_uf_get_i32(uf, L.c)
		if !ok { return false }
		chosen := L.a if vc != 0 else L.b
		return eq(uf, chosen, rhs_id)

	case .Congruence:
		if L.op != R.op { return false }
		ar := wsv1_op_arity(L.op)
		if ar == 0 {
			return L.a == R.a && L.val == R.val
		}
		if ar >= 1 && !eq(uf, L.a, R.a) { return false }
		if ar >= 2 && !eq(uf, L.b, R.b) { return false }
		if ar >= 3 && !eq(uf, L.c, R.c) { return false }
		return true
	}
	return false
}

@(private = "file")
wsv1_replay_egraph_proof :: proc(dag: ^Wsv1_Egraph_Dag) -> (int, string) {
	n := len(dag.nodes)
	if n == 0 || n > 1024 { return 0, "egraph DAG: invalid node count" }
	if int(dag.orig_root) >= n || int(dag.shaken_root) >= n {
		return 0, "egraph DAG: root index out of bounds"
	}
	// Enforce strict DAG acyclicity (every child index < node index).
	for nd, i in dag.nodes {
		if !wsv1_op_valid(nd.op) { return 0, "egraph DAG: invalid op" }
		ar := wsv1_op_arity(nd.op)
		if ar >= 1 && int(nd.a) >= i { return 0, "egraph DAG: cyclic or out-of-range child a" }
		if ar >= 2 && int(nd.b) >= i { return 0, "egraph DAG: cyclic or out-of-range child b" }
		if ar >= 3 && int(nd.c) >= i { return 0, "egraph DAG: cyclic or out-of-range child c" }
	}

	uf := Wsv1_Dag_UF{
		parent  = make([]u32, n, context.temp_allocator),
		has_i32 = make([]bool, n, context.temp_allocator),
		i32_val = make([]i32, n, context.temp_allocator),
		has_i64 = make([]bool, n, context.temp_allocator),
		i64_val = make([]i64, n, context.temp_allocator),
	}
	for i in 0 ..< n {
		uf.parent[i] = u32(i)
		if dag.nodes[i].op == .I32_Const {
			uf.has_i32[i] = true
			uf.i32_val[i] = i32(dag.nodes[i].val)
		} else if dag.nodes[i].op == .I64_Const {
			uf.has_i64[i] = true
			uf.i64_val[i] = dag.nodes[i].val
		}
	}
	// Reflexivity: union structurally identical nodes.
	for i in 0 ..< n {
		for j in i + 1 ..< n {
			if dag.nodes[i] == dag.nodes[j] {
				if !wsv1_uf_union(&uf, u32(i), u32(j)) {
					return 0, "egraph DAG: contradictory constant union"
				}
			}
		}
	}

	for st, si in dag.steps {
		if !wsv1_egraph_rule_valid(st.rule) {
			return 0, fmt.tprintf("egraph DAG step %d: invalid rule %d", si, u8(st.rule))
		}
		if int(st.lhs) >= n || int(st.rhs) >= n {
			return 0, fmt.tprintf("egraph DAG step %d: node index out of range", si)
		}
		ok := wsv1_match_egraph_rule_dir(dag.nodes, &uf, st.rule, st.lhs, st.rhs) ||
		      wsv1_match_egraph_rule_dir(dag.nodes, &uf, st.rule, st.rhs, st.lhs)
		if !ok {
			return 0, fmt.tprintf("egraph DAG step %d: rule %v rejected on (%d, %d)", si, st.rule, st.lhs, st.rhs)
		}
		if !wsv1_uf_union(&uf, st.lhs, st.rhs) {
			return 0, fmt.tprintf("egraph DAG step %d: contradictory constant union", si)
		}
	}

	if wsv1_uf_find(&uf, dag.orig_root) != wsv1_uf_find(&uf, dag.shaken_root) {
		return 0, "egraph DAG: proof steps do not connect orig_root to shaken_root"
	}
	return len(dag.steps), ""
}

@(private = "file")
wsv1_prevalidate_egraph_dags :: proc(v: ^Wsv1_Verifier) -> string {
	a := v.a
	n_fa := total_func_count(a)
	for &dag, i in v.cert.egraph_dags {
		if dag.orig_func < a.n_func_imports || dag.orig_func >= n_fa {
			return fmt.tprintf("egraph DAG %d: orig_func %d is not a defined function", i, dag.orig_func)
		}
		body := a.codes[dag.orig_func - a.n_func_imports]
		eoff, err := skip_locals(body)
		if err != .None { return fmt.tprintf("egraph DAG %d: bad orig body", i) }
		elen := u32(len(body) - eoff)
		if dag.orig_start > dag.orig_end || dag.orig_end > elen {
			return fmt.tprintf("egraph DAG %d: orig span out of range", i)
		}
		if _, r := wsv1_replay_egraph_proof(&dag); r != "" {
			return fmt.tprintf("egraph DAG %d: %s", i, r)
		}
	}
	return ""
}

@(private = "file")
wsv1_wasm_op_to_egraph_op :: proc(op: u8) -> (Wsv1_Egraph_Op, bool) {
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

@(private = "file")
Wsv1_Parsed_Expr :: struct {
	nodes:          []Wsv1_Egraph_Node,
	root:           u32,
	slot_uses:      int,
	slot_was_first: bool,
}

@(private = "file")
wsv1_check_tree_slots :: proc(
	nodes: []Wsv1_Egraph_Node,
	id: u32,
	seen_leaf: ^bool,
	slot_uses: ^int,
	slot_was_first: ^bool,
	depth := 0,
) -> bool {
	if depth > 64 { return false }
	nd := nodes[id]
	ar := wsv1_op_arity(nd.op)
	if ar == 0 {
		if nd.op == .Stack_Slot {
			if !seen_leaf^ && slot_uses^ == 0 {
				slot_was_first^ = true
			}
			slot_uses^ += 1
		}
		seen_leaf^ = true
		return true
	}
	if ar >= 1 && !wsv1_check_tree_slots(nodes, nd.a, seen_leaf, slot_uses, slot_was_first, depth + 1) { return false }
	if ar >= 2 && !wsv1_check_tree_slots(nodes, nd.b, seen_leaf, slot_uses, slot_was_first, depth + 1) { return false }
	if ar >= 3 && !wsv1_check_tree_slots(nodes, nd.c, seen_leaf, slot_uses, slot_was_first, depth + 1) { return false }
	return true
}

@(private = "file")
wsv1_parse_pure_expr :: proc(span: []u8, allocator := context.allocator) -> (Wsv1_Parsed_Expr, bool) {
	insts, ok := wsv1_parse_span_insts(span, context.temp_allocator)
	if !ok || len(insts) == 0 { return {}, false }

	nodes := make([dynamic]Wsv1_Egraph_Node, 0, len(insts) + 1, allocator)
	stack := make([dynamic]u32, 0, 16, context.temp_allocator)
	parsed_slots := 0

	take_slot :: proc(nodes: ^[dynamic]Wsv1_Egraph_Node, parsed_slots: ^int) -> (u32, bool) {
		if parsed_slots^ >= 1 { return 0, false }
		parsed_slots^ += 1
		id := u32(len(nodes^))
		append(nodes, Wsv1_Egraph_Node{op = .Stack_Slot})
		return id, true
	}

	for inst in insts {
		op, wok := wsv1_wasm_op_to_egraph_op(inst.op)
		if !wok { return {}, false }
		ar := wsv1_op_arity(op)
		nd := Wsv1_Egraph_Node{op = op}

		if ar == 0 {
			ir := reader_init(inst.raw[1:])
			#partial switch op {
			case .Local_Get, .Global_Get:
				idx, e := read_uleb32(&ir)
				if e != .None { return {}, false }
				nd.a = idx
			case .I32_Const:
				val, e := read_sleb32(&ir)
				if e != .None { return {}, false }
				nd.val = i64(val)
			case .I64_Const:
				val, e := read_sleb64(&ir)
				if e != .None { return {}, false }
				nd.val = val
			}
		} else if ar == 1 {
			if len(stack) == 0 {
				sid, sok := take_slot(&nodes, &parsed_slots)
				if !sok { return {}, false }
				nd.a = sid
			} else {
				nd.a = pop(&stack)
			}
		} else if ar == 2 {
			if len(stack) == 0 { return {}, false }
			nd.b = pop(&stack)
			if len(stack) == 0 {
				sid, sok := take_slot(&nodes, &parsed_slots)
				if !sok { return {}, false }
				nd.a = sid
			} else {
				nd.a = pop(&stack)
			}
		} else if ar == 3 {
			if len(stack) < 2 { return {}, false }
			nd.c = pop(&stack)
			nd.b = pop(&stack)
			if len(stack) == 0 {
				sid, sok := take_slot(&nodes, &parsed_slots)
				if !sok { return {}, false }
				nd.a = sid
			} else {
				nd.a = pop(&stack)
			}
		}

		id := u32(len(nodes))
		append(&nodes, nd)
		append(&stack, id)
	}

	if len(stack) != 1 { return {}, false }
	seen_leaf := false
	slot_uses := 0
	slot_was_first := false
	if !wsv1_check_tree_slots(nodes[:], stack[0], &seen_leaf, &slot_uses, &slot_was_first) {
		return {}, false
	}
	return Wsv1_Parsed_Expr{
		nodes          = nodes[:],
		root           = stack[0],
		slot_uses      = slot_uses,
		slot_was_first = slot_was_first,
	}, true
}

@(private = "file")
wsv1_global_val_kind :: proc(v: ^Wsv1_Verifier, gidx: u32) -> (Wsv1_Val_Kind, bool) {
	a := v.a
	if gidx < a.n_global_imports {
		imp := wsv1_nth_import(&v.imps_a, .Global, gidx)
		if imp == nil || len(imp.raw_desc) < 1 { return .Unknown, false }
		if imp.raw_desc[0] == 0x7F { return .I32, true }
		if imp.raw_desc[0] == 0x7E { return .I64, true }
		return .Unknown, false
	}
	gi := int(gidx - a.n_global_imports)
	if gi >= len(a.globals) || len(a.globals[gi].valtype) != 1 { return .Unknown, false }
	if a.globals[gi].valtype[0] == 0x7F { return .I32, true }
	if a.globals[gi].valtype[0] == 0x7E { return .I64, true }
	return .Unknown, false
}

@(private = "file")
wsv1_typecheck_dag :: proc(v: ^Wsv1_Verifier, lm: ^Wsv1_Local_Map, dag: ^Wsv1_Egraph_Dag) -> string {
	n := len(dag.nodes)
	tys := make([]Wsv1_Val_Kind, n, context.temp_allocator)
	compat :: proc(got, want: Wsv1_Val_Kind) -> bool { return got == .Unknown || got == want }

	for nd, i in dag.nodes {
		switch nd.op {
		case .Stack_Slot:
			tys[i] = .Unknown
		case .I32_Const:
			tys[i] = .I32
		case .I64_Const:
			tys[i] = .I64
		case .Local_Get:
			if int(nd.a) >= len(lm.ta) { return "egraph DAG: local index out of range" }
			if lm.ta[nd.a] == "\x7f" { tys[i] = .I32 }
			else if lm.ta[nd.a] == "\x7e" { tys[i] = .I64 }
			else { return "egraph DAG: non-integer local in integer DAG" }
		case .Global_Get:
			gk, ok := wsv1_global_val_kind(v, nd.a)
			if !ok { return "egraph DAG: invalid or non-integer global in integer DAG" }
			tys[i] = gk
		case .I32_Eqz, .I32_Clz, .I32_Ctz, .I32_Popcnt:
			if !compat(tys[nd.a], .I32) { return "egraph DAG: type mismatch on i32 unary op" }
			tys[i] = .I32
		case .I64_Eqz:
			if !compat(tys[nd.a], .I64) { return "egraph DAG: type mismatch on i64.eqz" }
			tys[i] = .I32
		case .I64_Clz, .I64_Ctz, .I64_Popcnt:
			if !compat(tys[nd.a], .I64) { return "egraph DAG: type mismatch on i64 unary op" }
			tys[i] = .I64
		case .I32_Add, .I32_Sub, .I32_Mul, .I32_And, .I32_Or, .I32_Xor,
		     .I32_Shl, .I32_Shr_S, .I32_Shr_U, .I32_Rotl, .I32_Rotr, .I32_Eq, .I32_Ne:
			if !compat(tys[nd.a], .I32) || !compat(tys[nd.b], .I32) { return "egraph DAG: type mismatch on i32 binary op" }
			tys[i] = .I32
		case .I64_Add, .I64_Sub, .I64_Mul, .I64_And, .I64_Or, .I64_Xor,
		     .I64_Shl, .I64_Shr_S, .I64_Shr_U, .I64_Rotl, .I64_Rotr:
			if !compat(tys[nd.a], .I64) || !compat(tys[nd.b], .I64) { return "egraph DAG: type mismatch on i64 binary op" }
			tys[i] = .I64
		case .I64_Eq, .I64_Ne:
			if !compat(tys[nd.a], .I64) || !compat(tys[nd.b], .I64) { return "egraph DAG: type mismatch on i64 cmp op" }
			tys[i] = .I32
		case .Select:
			if !compat(tys[nd.c], .I32) { return "egraph DAG: select cond must be i32" }
			if tys[nd.a] != .Unknown && tys[nd.b] != .Unknown && tys[nd.a] != tys[nd.b] {
				return "egraph DAG: select arms have mismatched types"
			}
			tys[i] = tys[nd.a] if tys[nd.a] != .Unknown else tys[nd.b]
		}
	}
	t_orig := tys[dag.orig_root]
	t_shaken := tys[dag.shaken_root]
	if t_orig != .Unknown && t_shaken != .Unknown && t_orig != t_shaken {
		return "egraph DAG: orig_root and shaken_root types differ"
	}
	return ""
}

@(private = "file")
wsv1_match_tree_orig :: proc(parsed: []Wsv1_Egraph_Node, pid: u32, dag_nodes: []Wsv1_Egraph_Node, did: u32, depth := 0) -> bool {
	if depth > 64 { return false }
	p := parsed[pid]
	d := dag_nodes[did]
	if p.op != d.op { return false }
	ar := wsv1_op_arity(p.op)
	if ar == 0 {
		#partial switch p.op {
		case .Local_Get, .Global_Get: return p.a == d.a
		case .I32_Const: return i32(p.val) == i32(d.val)
		case .I64_Const: return p.val == d.val
		case .Stack_Slot: return true
		}
		return false
	}
	if ar >= 1 && !wsv1_match_tree_orig(parsed, p.a, dag_nodes, d.a, depth + 1) { return false }
	if ar >= 2 && !wsv1_match_tree_orig(parsed, p.b, dag_nodes, d.b, depth + 1) { return false }
	if ar >= 3 && !wsv1_match_tree_orig(parsed, p.c, dag_nodes, d.c, depth + 1) { return false }
	return true
}

@(private = "file")
wsv1_match_tree_shaken :: proc(
	v: ^Wsv1_Verifier,
	lm: ^Wsv1_Local_Map,
	parsed: []Wsv1_Egraph_Node,
	pid: u32,
	dag_nodes: []Wsv1_Egraph_Node,
	did: u32,
	depth := 0,
) -> bool {
	if depth > 64 { return false }
	p := parsed[pid]
	d := dag_nodes[did]
	if p.op != d.op { return false }
	ar := wsv1_op_arity(p.op)
	if ar == 0 {
		#partial switch p.op {
		case .Local_Get:
			return wsv1_pair_local(lm, d.a, p.a) == ""
		case .Global_Get:
			return wsv1_pair_global(v, d.a, p.a) == ""
		case .I32_Const:
			return i32(p.val) == i32(d.val)
		case .I64_Const:
			return p.val == d.val
		case .Stack_Slot:
			return true
		}
		return false
	}
	if ar >= 1 && !wsv1_match_tree_shaken(v, lm, parsed, p.a, dag_nodes, d.a, depth + 1) { return false }
	if ar >= 2 && !wsv1_match_tree_shaken(v, lm, parsed, p.b, dag_nodes, d.b, depth + 1) { return false }
	if ar >= 3 && !wsv1_match_tree_shaken(v, lm, parsed, p.c, dag_nodes, d.c, depth + 1) { return false }
	return true
}

@(private = "file")
wsv1_verify_egraph_span :: proc(
	v: ^Wsv1_Verifier,
	lm: ^Wsv1_Local_Map,
	dag: ^Wsv1_Egraph_Dag,
	orig_span: []u8,
	shaken_span: []u8,
) -> string {
	// 1. Type-check the DAG against original function's locals & globals.
	if tr := wsv1_typecheck_dag(v, lm, dag); tr != "" { return tr }

	// 2. Independently re-parse orig_span into pure expression tree and match dag.orig_root.
	orig_expr, ok_orig := wsv1_parse_pure_expr(orig_span, context.temp_allocator)
	if !ok_orig { return "egraph DAG: orig span is not a pure single-result expression" }
	if !wsv1_match_tree_orig(orig_expr.nodes, orig_expr.root, dag.nodes, dag.orig_root) {
		return "egraph DAG: orig span does not match dag.orig_root"
	}

	// 3. Independently re-parse shaken_span (handling optional leading `drop` when Stack_Slot was eliminated).
	shaken_work := shaken_span
	has_leading_drop := false
	if len(shaken_work) > 0 && shaken_work[0] == 0x1A {
		if orig_expr.slot_uses != 1 {
			return "egraph DAG: leading drop in shaken span without pre-existing stack slot"
		}
		has_leading_drop = true
		shaken_work = shaken_work[1:]
	}
	shaken_expr, ok_shaken := wsv1_parse_pure_expr(shaken_work, context.temp_allocator)
	if !ok_shaken { return "egraph DAG: shaken span is not a pure single-result expression" }

	// Enforce Stack_Slot ordering invariant!
	if orig_expr.slot_uses == 0 {
		if shaken_expr.slot_uses != 0 { return "egraph DAG: shaken span introduces unexpected stack slot" }
	} else {
		if has_leading_drop {
			if shaken_expr.slot_uses != 0 { return "egraph DAG: shaken span uses stack slot after dropping it" }
		} else {
			if shaken_expr.slot_uses != 1 || !shaken_expr.slot_was_first {
				return "egraph DAG: shaken span violates leftmost Stack_Slot invariant"
			}
		}
	}

	if !wsv1_match_tree_shaken(v, lm, shaken_expr.nodes, shaken_expr.root, dag.nodes, dag.shaken_root) {
		return "egraph DAG: shaken span does not match dag.shaken_root"
	}

	// 4. Replay every algebraic rule step independently.
	n_steps, r := wsv1_replay_egraph_proof(dag)
	if r != "" { return r }

	v.report.egraph_dags_verified += 1
	v.report.egraph_steps_verified += n_steps
	return ""
}

// ============================================================================
// Core Translation Validation Engine (with WSV1 hooks)
// ============================================================================

@(private = "file")
wsv1_verify_import_kind :: proc(v: ^Wsv1_Verifier, kind: Export_Kind) -> string {
	ia, ib := v.imps_a[kind][:], v.imps_b[kind][:]
	if len(ia) != len(ib) { return fmt.tprintf("%v import count differs", kind) }
	for x, i in ia {
		y := ib[i]
		if x.module_name != y.module_name || x.field_name != y.field_name || string(x.raw_desc) != string(y.raw_desc) {
			return fmt.tprintf("%v import %d differs", kind, i)
		}
	}
	return ""
}

@(private = "file")
wsv1_nth_import :: proc(imps: ^[Export_Kind][dynamic]^Import, kind: Export_Kind, idx: u32) -> ^Import {
	list := imps[kind][:]
	if int(idx) >= len(list) { return nil }
	return list[idx]
}

@(private = "file")
wsv1_same_type :: proc(v: ^Wsv1_Verifier, ta, tb: u32) -> string {
	if int(ta) >= len(v.a.types) || int(tb) >= len(v.b.types) { return "type index out of range" }
	if string(v.a.types[ta].raw) != string(v.b.types[tb].raw) {
		return fmt.tprintf("type %d and %d are different signatures", ta, tb)
	}
	return ""
}

@(private = "file")
wsv1_set_map :: proc(m: []u32, x, y: u32, what: string) -> (fresh: bool, reason: string) {
	if int(x) >= len(m) { return false, fmt.tprintf("%s index %d out of range", what, x) }
	if m[x] == VERIFY_UNSET { m[x] = y; return true, "" }
	if m[x] != y { return false, fmt.tprintf("%s %d maps to both %d and %d", what, x, m[x], y) }
	return false, ""
}

@(private = "file")
wsv1_pair_type :: proc(v: ^Wsv1_Verifier, ta, tb: u32) -> string {
	if _, r := wsv1_set_map(v.remap.type_map, ta, tb, "type"); r != "" { return r }
	return wsv1_same_type(v, ta, tb)
}

@(private = "file")
wsv1_pair_func :: proc(v: ^Wsv1_Verifier, fa, fb: u32) -> string {
	if fb >= total_func_count(v.b) { return fmt.tprintf("shaken func %d out of range", fb) }
	fresh, r := wsv1_set_map(v.remap.func_map, fa, fb, "func")
	if r != "" { return r }
	if fresh { append(&v.work, fa) }
	return ""
}

@(private = "file")
wsv1_is_stub :: proc(body: []u8) -> bool {
	return len(body) == 3 && body[0] == 0x00 && body[1] == 0x00 && body[2] == 0x0B
}

@(private = "file")
wsv1_check_func_scoped :: proc(v: ^Wsv1_Verifier, fa, fb: u32) -> string {
	persist := context.allocator
	context.allocator = context.temp_allocator
	r := wsv1_check_func(v, fa, fb)
	if r != "" { r = strings.clone(r, persist) }
	free_all(context.temp_allocator)
	return r
}

@(private = "file")
wsv1_check_func :: proc(v: ^Wsv1_Verifier, fa, fb: u32) -> string {
	a, b := v.a, v.b
	ta, oka := func_type_index(a, fa)
	tb, okb := func_type_index(b, fb)
	if !oka || !okb { return fmt.tprintf("func %d/%d has no type", fa, fb) }
	if r := wsv1_same_type(v, ta, tb); r != "" { return fmt.tprintf("func %d -> %d: %s", fa, fb, r) }

	if fb >= b.n_func_imports && wsv1_is_stub(b.codes[fb - b.n_func_imports]) {
		v.report.stub_funcs += 1
		return ""
	}

	// Injectivity check: relaxed ONLY when `fa` and `prev` belong to the SAME verified WSV1 ICF class!
	if v.func_rev[fb] != VERIFY_UNSET && v.func_rev[fb] != fa {
		prev := v.func_rev[fb]
		if v.cert == nil || v.icf_canon[fa] != v.icf_canon[prev] {
			return fmt.tprintf("funcs %d and %d both became shaken func %d", prev, fa, fb)
		}
		// Double-check address-taken status: at most the rep may be address-taken!
		rep := v.icf_canon[fa]
		if (fa != rep && v.addr_taken[fa]) || (prev != rep && v.addr_taken[prev]) {
			return fmt.tprintf("ICF folded address-taken func (%d/%d -> %d)", prev, fa, fb)
		}
	} else {
		v.func_rev[fb] = fa
	}

	if fb < b.n_func_imports {
		if fa >= a.n_func_imports { return fmt.tprintf("func %d became an import", fa) }
		x, y := wsv1_nth_import(&v.imps_a, .Func, fa), wsv1_nth_import(&v.imps_b, .Func, fb)
		if x == nil || y == nil || x.module_name != y.module_name || x.field_name != y.field_name {
			return fmt.tprintf("imported func %d -> %d changed name", fa, fb)
		}
		v.report.imported_funcs += 1
		return ""
	}
	if fa < a.n_func_imports { return fmt.tprintf("imported func %d became a body", fa) }
	body_a := a.codes[fa - a.n_func_imports]
	body_b := b.codes[fb - b.n_func_imports]

	v.cur_fa, v.cur_fb = fa, fb
	if v.guarded {
		same :: proc(user_data: rawptr, ia: []u8, opa: u8, ib: []u8) -> bool {
			return wsv1_same_inst((^Wsv1_Verifier)(user_data), ia, opa, ib)
		}
		sites, r := verify_guarded_body(&v.guard, a.types[ta].params, body_a, body_b, v, same)
		if r != "" { return fmt.tprintf("func %d -> %d: %s", fa, fb, r) }
		v.report.guard_sites += sites
	} else if r := wsv1_check_body(v, a.types[ta].params, body_a, body_b); r != "" {
		return fmt.tprintf("func %d -> %d: %s", fa, fb, r)
	}
	v.report.kept_funcs += 1
	return ""
}

@(private = "file")
wsv1_find_peephole :: proc(v: ^Wsv1_Verifier, fa: u32, pa, pb: int) -> int {
	if v.cert == nil { return -1 }
	for pp, i in v.cert.opt_peepholes {
		if !v.peep_used[i] && pp.orig_func == fa && int(pp.orig_start) == pa && int(pp.shaken_start) == pb {
			return i
		}
	}
	return -1
}

@(private = "file")
wsv1_find_egraph :: proc(v: ^Wsv1_Verifier, fa: u32, pa, pb: int) -> int {
	if v.cert == nil { return -1 }
	for dag, i in v.cert.egraph_dags {
		if !v.dag_used[i] && dag.orig_func == fa && int(dag.orig_start) == pa && int(dag.shaken_start) == pb {
			return i
		}
	}
	return -1
}

@(private = "file")
wsv1_find_devirt :: proc(v: ^Wsv1_Verifier, fa: u32, pa: int) -> int {
	if v.cert == nil { return -1 }
	for dg, i in v.cert.devirt_guards {
		if !v.devirt_used[i] && dg.orig_func == fa && int(dg.orig_off) == pa {
			return i
		}
	}
	return -1
}

@(private = "file")
wsv1_check_body :: proc(v: ^Wsv1_Verifier, params, body_a, body_b: []u8) -> string {
	la, e1 := skip_locals(body_a)
	lb, e2 := skip_locals(body_b)
	if e1 != .None || e2 != .None { return "bad body" }
	ta, np, e3 := expand_locals(params, body_a)
	tb, _, e4 := expand_locals(params, body_b)
	if e3 != .None || e4 != .None { return "bad locals" }
	lm := Wsv1_Local_Map{ta = ta[:], tb = tb[:], np = np, lmap = make([]u32, len(ta)), lrev = make([]u32, len(tb))}
	for &x in lm.lmap { x = VERIFY_UNSET }
	for &x in lm.lrev { x = VERIFY_UNSET }

	expr_a := body_a[la:]
	expr_b := body_b[lb:]
	ra, rb := reader_init(expr_a), reader_init(expr_b)
	depth := 1
	for depth > 0 {
		// 1. Check for certified peephole span starting at (ra.pos, rb.pos).
		if pi := wsv1_find_peephole(v, v.cur_fa, ra.pos, rb.pos); pi >= 0 {
			pp := &v.cert.opt_peepholes[pi]
			if int(pp.orig_end) > len(expr_a) || int(pp.shaken_end) > len(expr_b) {
				return "peephole span out of bounds"
			}
			if r := wsv1_verify_peephole_span(v, &lm, pp, expr_a[pp.orig_start:pp.orig_end], expr_b[pp.shaken_start:pp.shaken_end]); r != "" {
				return r
			}
			v.peep_used[pi] = true
			ra.pos = int(pp.orig_end)
			rb.pos = int(pp.shaken_end)
			continue
		}

		// 2. Check for certified e-graph proof DAG span starting at (ra.pos, rb.pos).
		if di := wsv1_find_egraph(v, v.cur_fa, ra.pos, rb.pos); di >= 0 {
			dag := &v.cert.egraph_dags[di]
			if int(dag.orig_end) > len(expr_a) || int(dag.shaken_end) > len(expr_b) {
				return "egraph DAG span out of bounds"
			}
			if r := wsv1_verify_egraph_span(v, &lm, dag, expr_a[dag.orig_start:dag.orig_end], expr_b[dag.shaken_start:dag.shaken_end]); r != "" {
				return r
			}
			v.dag_used[di] = true
			ra.pos = int(dag.orig_end)
			rb.pos = int(dag.shaken_end)
			continue
		}

		// 3. Check for certified guarded devirt site at ra.pos.
		if dgi := wsv1_find_devirt(v, v.cur_fa, ra.pos); dgi >= 0 {
			dg := &v.cert.devirt_guards[dgi]
			pa_d := ra.pos
			opa_d, ea_d := step_instruction(&ra)
			if ea_d != .None { return "truncated body at devirt site" }
			ia_d := expr_a[pa_d:ra.pos]
			if r := wsv1_verify_devirt_site(v, dg, ia_d, opa_d, &rb); r != "" { return r }
			v.devirt_used[dgi] = true
			if opa_d == 0x13 {
				if wsv1_skip_arm(&ra) != .None || wsv1_skip_arm(&rb) != .None { return "truncated body" }
			}
			continue
		}

		// Skip `nop` (0x01) on either side independently (after checking exact-offset certs).
		if ra.pos < len(expr_a) && expr_a[ra.pos] == 0x01 {
			ra.pos += 1
			continue
		}
		if rb.pos < len(expr_b) && expr_b[rb.pos] == 0x01 {
			rb.pos += 1
			continue
		}

		pa := ra.pos
		pb := rb.pos
		opa, ea := step_instruction(&ra)
		opb, eb := step_instruction(&rb)
		if ea != .None || eb != .None { return "truncated body" }
		ia := expr_a[pa:ra.pos]
		ib := expr_b[pb:rb.pos]

		if opa == opb && (opa == 0x20 || opa == 0x21 || opa == 0x22) {
			x, y, ok := wsv1_local_imms(ia, ib)
			if !ok { return "bad local index" }
			if r := wsv1_pair_local(&lm, x, y); r != "" { return r }
			continue
		}
		if wsv1_same_inst(v, ia, opa, ib) {
			if opa == 0x02 || opa == 0x03 || opa == 0x04 || opa == 0x06 || opa == 0x1F { depth += 1 }
			if opa == 0x0B || opa == 0x18 { depth -= 1 }
			if !is_terminator(opa) { continue }
		} else if opb == 0x00 {
			ra.pos = pa
		} else {
			return fmt.tprintf("instruction changed beyond renaming (% x -> % x)", ia, ib)
		}
		if wsv1_skip_arm(&ra) != .None || wsv1_skip_arm(&rb) != .None { return "truncated body" }
	}
	if ra.pos != len(ra.data) || rb.pos != len(rb.data) { return "trailing bytes after end" }
	return ""
}

@(private = "file")
wsv1_local_imms :: proc(ia, ib: []u8) -> (x, y: u32, ok: bool) {
	r1, r2 := reader_init(ia[1:]), reader_init(ib[1:])
	e1, e2: Error
	x, e1 = read_uleb32(&r1)
	y, e2 = read_uleb32(&r2)
	return x, y, e1 == .None && e2 == .None
}

@(private = "file")
wsv1_pair_local :: proc(lm: ^Wsv1_Local_Map, x, y: u32) -> string {
	if int(x) >= len(lm.ta) || int(y) >= len(lm.tb) { return "bad local index" }
	if lm.ta[x] != lm.tb[y] || (int(x) < lm.np) != (int(y) < lm.np) || (int(x) < lm.np && x != y) {
		return fmt.tprintf("local %d -> %d changes type or parameter", x, y)
	}
	if lm.lmap[x] == VERIFY_UNSET && lm.lrev[y] == VERIFY_UNSET { lm.lmap[x] = y; lm.lrev[y] = x }
	if lm.lmap[x] != y || lm.lrev[y] != x { return fmt.tprintf("local %d renamed inconsistently", x) }
	return ""
}

@(private = "file")
wsv1_skip_arm :: proc(r: ^Reader) -> Error {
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
wsv1_same_inst :: proc(v: ^Wsv1_Verifier, ia: []u8, opa: u8, ib: []u8) -> bool {
	switch opa {
	case 0x00, 0x01, 0x05, 0x0A, 0x0B, 0x0F, 0x19, 0x1A, 0x1B, 0xD1, 0xD3, 0xD4, 0x45 ..= 0xC4:
		return len(ia) == 1 && len(ib) == 1 && ia[0] == ib[0]
	case 0x09, 0x0C, 0x0D, 0x0E, 0x18, 0x41, 0x42, 0x43, 0x44, 0xD5, 0xD6:
		return bytes.equal(ia, ib)
	case 0x02, 0x03, 0x04, 0x06:
		if len(ia) == 2 && (ia[1] & 0xC0) == 0x40 {
			return bytes.equal(ia, ib)
		}
	case 0x28 ..= 0x40, 0xFD, 0xFE:
		if bytes.equal(ia, ib) { return true }
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	ends := 1
	if opa == 0x02 || opa == 0x03 || opa == 0x04 || opa == 0x06 || opa == 0x1F { ends = 2 }
	if opa == 0x0B || opa == 0x18 { ends = 0 }
	xa := make([dynamic]u8, 0, len(ia) + 2, context.temp_allocator)
	xb := make([dynamic]u8, 0, len(ib) + 2, context.temp_allocator)
	append(&xa, ..ia)
	append(&xb, ..ib)
	for _ in 0 ..< ends { append(&xa, 0x0B); append(&xb, 0x0B) }
	return wsv1_pair_const_expr(v, xa[:], xb[:]) == ""
}

@(private = "file")
wsv1_pair_refs :: proc(v: ^Wsv1_Verifier, ra, rb: ^Expr_Refs) -> string {
	if len(ra.calls) != len(rb.calls) || len(ra.ref_funcs) != len(rb.ref_funcs) ||
	   len(ra.indirect_calls) != len(rb.indirect_calls) || len(ra.type_refs) != len(rb.type_refs) ||
	   len(ra.globals) != len(rb.globals) || len(ra.tags) != len(rb.tags) ||
	   len(ra.data_refs) != len(rb.data_refs) || len(ra.elem_refs) != len(rb.elem_refs) ||
	   len(ra.table_escapes) != len(rb.table_escapes) {
		return "different instruction shape"
	}
	for x, i in ra.calls { if r := wsv1_pair_func(v, x, rb.calls[i]); r != "" { return r } }
	for x, i in ra.ref_funcs {
		if int(x) < len(v.addr_taken) { v.addr_taken[x] = true }
		if r := wsv1_pair_func(v, x, rb.ref_funcs[i]); r != "" { return r }
	}
	for x, i in ra.indirect_calls {
		y := rb.indirect_calls[i]
		if x.table_idx != y.table_idx { return "call_indirect table changed" }
		if r := wsv1_pair_type(v, x.type_idx, y.type_idx); r != "" { return r }
	}
	for x, i in ra.type_refs { if r := wsv1_pair_type(v, x, rb.type_refs[i]); r != "" { return r } }
	for x, i in ra.globals { if r := wsv1_pair_global(v, x, rb.globals[i]); r != "" { return r } }
	for x, i in ra.tags { if r := wsv1_pair_tag(v, x, rb.tags[i]); r != "" { return r } }
	for x, i in ra.data_refs { if r := wsv1_pair_data(v, x, rb.data_refs[i]); r != "" { return r } }
	for x, i in ra.elem_refs { if r := wsv1_pair_elem(v, x, rb.elem_refs[i]); r != "" { return r } }
	for ti in ra.table_inits {
		if int(ti.table_idx) < len(v.table_has_init) { v.table_has_init[ti.table_idx] = true }
	}
	for x, i in ra.table_escapes {
		if x != rb.table_escapes[i] { return "table operand changed" }
		if int(x) < len(v.escaped) { v.escaped[x] = true }
	}
	return ""
}

@(private = "file")
wsv1_pair_const_expr :: proc(v: ^Wsv1_Verifier, ea, eb: []u8) -> string {
	ra, rb: Expr_Refs
	r1, r2 := reader_init(ea), reader_init(eb)
	if walk_expr(&r1, &ra) != .None || walk_expr(&r2, &rb) != .None { return "bad constant expression" }
	if r := wsv1_pair_refs(v, &ra, &rb); r != "" { return r }
	renamed, err := rewrite_const_expr(ea, &v.remap)
	normal, err2 := rewrite_const_expr(eb, &v.ident)
	if err != .None || err2 != .None || string(renamed) != string(normal) { return "constant expression changed" }
	return ""
}

@(private = "file")
wsv1_pair_global :: proc(v: ^Wsv1_Verifier, ga, gb: u32) -> string {
	if int(gb) >= len(v.glob_rev) { return fmt.tprintf("shaken global %d out of range", gb) }
	fresh, r := wsv1_set_map(v.remap.global_map, ga, gb, "global")
	if r != "" || !fresh { return r }
	if v.glob_rev[gb] != VERIFY_UNSET { return fmt.tprintf("two globals became shaken global %d", gb) }
	v.glob_rev[gb] = ga
	v.report.globals += 1

	a, b := v.a, v.b
	imp_a, imp_b := ga < a.n_global_imports, gb < b.n_global_imports
	if imp_a != imp_b { return fmt.tprintf("global %d -> %d changed between import and definition", ga, gb) }
	if imp_a {
		x, y := wsv1_nth_import(&v.imps_a, .Global, ga), wsv1_nth_import(&v.imps_b, .Global, gb)
		if x == nil || y == nil || x.module_name != y.module_name || x.field_name != y.field_name ||
		   string(x.raw_desc) != string(y.raw_desc) {
			return fmt.tprintf("imported global %d -> %d differs", ga, gb)
		}
		return ""
	}
	x := a.globals[ga - a.n_global_imports]
	y := b.globals[gb - b.n_global_imports]
	if string(x.valtype) != string(y.valtype) || x.mutable != y.mutable {
		return fmt.tprintf("global %d -> %d changed type", ga, gb)
	}
	if e := wsv1_pair_const_expr(v, x.init_expr, y.init_expr); e != "" { return fmt.tprintf("global %d: %s", ga, e) }
	return ""
}

@(private = "file")
wsv1_pair_tag :: proc(v: ^Wsv1_Verifier, xa, xb: u32) -> string {
	if int(xb) >= len(v.tag_rev) { return fmt.tprintf("shaken tag %d out of range", xb) }
	fresh, r := wsv1_set_map(v.remap.tag_map, xa, xb, "tag")
	if r != "" || !fresh { return r }
	if v.tag_rev[xb] != VERIFY_UNSET { return fmt.tprintf("two tags became shaken tag %d", xb) }
	v.tag_rev[xb] = xa

	a, b := v.a, v.b
	imp_a, imp_b := xa < a.n_tag_imports, xb < b.n_tag_imports
	if imp_a != imp_b { return fmt.tprintf("tag %d -> %d changed between import and definition", xa, xb) }
	if imp_a {
		x, y := wsv1_nth_import(&v.imps_a, .Tag, xa), wsv1_nth_import(&v.imps_b, .Tag, xb)
		if x == nil || y == nil || x.module_name != y.module_name || x.field_name != y.field_name || x.tag_attr != y.tag_attr {
			return fmt.tprintf("imported tag %d -> %d differs", xa, xb)
		}
		return wsv1_same_type(v, x.type_idx, y.type_idx)
	}
	ja, jb := int(xa - a.n_tag_imports), int(xb - b.n_tag_imports)
	if ja >= len(a.tags) || jb >= len(b.tags) { return "tag out of range" }
	if a.tags[ja].attribute != b.tags[jb].attribute {
		return fmt.tprintf("tag %d -> %d changed attribute", xa, xb)
	}
	return wsv1_same_type(v, a.tags[ja].type_idx, b.tags[jb].type_idx)
}

@(private = "file")
wsv1_pair_data :: proc(v: ^Wsv1_Verifier, da, db: u32) -> string {
	fresh, r := wsv1_set_map(v.remap.data_map, da, db, "data segment")
	if r != "" || !fresh { return r }
	if int(db) >= len(v.b.datas) { return "shaken data segment out of range" }
	x, y := v.a.datas[da], v.b.datas[db]
	if (x.flags == 1) != (y.flags == 1) { return fmt.tprintf("data segment %d changed mode", da) }
	if x.flags == 1 && string(x.bytes) != string(y.bytes) { return fmt.tprintf("passive data segment %d changed", da) }
	return ""
}

@(private = "file")
wsv1_elem_len :: proc(e: ^Elem_Segment) -> int {
	return len(e.func_indices) if e.flags <= 3 else len(e.exprs)
}

@(private = "file")
wsv1_pair_elem :: proc(v: ^Wsv1_Verifier, ea, eb: u32) -> string {
	fresh, r := wsv1_set_map(v.remap.elem_map, ea, eb, "elem segment")
	if r != "" || !fresh { return r }
	if int(eb) >= len(v.b.elems) { return "shaken elem segment out of range" }
	x, y := &v.a.elems[ea], &v.b.elems[eb]
	if x.flags != y.flags || wsv1_elem_len(x) != wsv1_elem_len(y) { return fmt.tprintf("elem segment %d changed shape", ea) }
	if x.flags & 1 == 0 { return "" }
	for f, i in x.func_indices { if e := wsv1_pair_func(v, f, y.func_indices[i]); e != "" { return e } }
	for x_e, i in x.exprs { if e := wsv1_pair_const_expr(v, x_e, y.exprs[i]); e != "" { return e } }
	return ""
}

@(private = "file")
wsv1_table_image :: proc(m: ^Module, table: u32, allocator := context.allocator) -> (img: [dynamic]u32, reason: string, base: i64) {
	img = make([dynamic]u32, 0, 0, allocator)
	img_base: i64 = -2
	for &e in m.elems {
		if e.flags & 1 != 0 || e.table_idx != table { continue }
		so, sok := seg_offset(m, e.offset_expr)
		if !sok || so.off < 0 { return img, "element segment offset is not a constant", img_base }
		if img_base == -2 { img_base = so.base } else if img_base != so.base { return img, "element segments of one table use different bases", img_base }
		off := so.off
		n := wsv1_elem_len(&e)
		for len(img) < int(off) + n { append(&img, VERIFY_UNSET) }
		for i in 0 ..< n {
			f := VERIFY_UNSET
			if e.flags <= 3 {
				f = e.func_indices[i]
			} else {
				x := e.exprs[i]
				if len(x) >= 2 && x[0] == 0xD2 {
					r := reader_init(x[1:])
					idx, err := read_uleb32(&r)
					if err != .None { return img, "bad ref.func in element expression", img_base }
					f = idx
				} else if len(x) == 0 || x[0] != 0xD0 {
					return img, "unsupported element expression", img_base
				}
			}
			img[int(off) + i] = f
		}
	}
	return img, "", (img_base if img_base != -2 else -1)
}

@(private = "file")
wsv1_verify_tables :: proc(v: ^Wsv1_Verifier) -> string {
	n_tables := v.a.n_table_imports + u32(len(v.a.tables))
	for t in 0 ..< n_tables {
		ia, r1, base_a := wsv1_table_image(v.a, t)
		if r1 != "" { return r1 }
		ib, r2, base_b := wsv1_table_image(v.b, t)
		if r2 != "" { return r2 }
		if len(ia) > 0 && len(ib) > 0 && !same_base(v.a, v.b, base_a, base_b) {
			return fmt.tprintf("table %d segments are placed relative to different bases", t)
		}
		for i in 0 ..< max(len(ia), len(ib)) {
			fa := ia[i] if i < len(ia) else VERIFY_UNSET
			fb := ib[i] if i < len(ib) else VERIFY_UNSET
			if fb == VERIFY_UNSET || (fb >= v.b.n_func_imports && fb < total_func_count(v.b) && wsv1_is_stub(v.b.codes[fb - v.b.n_func_imports])) {
				if fa != VERIFY_UNSET { v.report.emptied_slots += 1; v.emptied[t] = true }
				continue
			}
			if fa == VERIFY_UNSET { return fmt.tprintf("table %d slot %d was empty and now holds func %d", t, i, fb) }
			if r := wsv1_pair_func(v, fa, fb); r != "" { return fmt.tprintf("table %d slot %d: %s", t, i, r) }
			v.report.table_slots += 1
		}
	}
	return ""
}

@(private = "file")
wsv1_memory_image :: proc(m: ^Module) -> (img: []u8, reason: string, base: i64) {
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
	img = make([]u8, size)
	for d in m.datas {
		if d.flags == 1 { continue }
		so, _ := seg_offset(m, d.offset_expr)
		copy(img[int(so.off):], d.bytes)
	}
	return img, "", base
}

@(private = "file")
wsv1_verify_memory :: proc(v: ^Wsv1_Verifier) -> string {
	ia, r1, base_a := wsv1_memory_image(v.a)
	if r1 != "" { return r1 }
	ib, r2, base_b := wsv1_memory_image(v.b)
	if r2 != "" { return r2 }
	if len(ia) > 0 && len(ib) > 0 && !same_base(v.a, v.b, base_a, base_b) {
		return "data segments are placed relative to different bases"
	}
	diff, first := 0, -1
	for i in 0 ..< max(len(ia), len(ib)) {
		x := ia[i] if i < len(ia) else 0
		y := ib[i] if i < len(ib) else 0
		if x != y {
			if first < 0 { first = i }
			diff += 1
		}
	}
	if diff > 0 {
		return fmt.tprintf("initial memory differs in %d bytes from address %d (data pruning is not fail-stop)", diff, first)
	}
	v.report.memory_bytes = max(len(ia), len(ib))
	return ""
}
