package wasm

// Cryptographic Provenance & Subset Attestation (`wasmshake attest` / `verify-attest` / `--attest`).
//
// Emits and verifies a deterministic SHA-256 attestation manifest (`wasmshake/attest/v1`)
// binding input bytes, output bytes, exact CLI shake options, optional profile trace,
// optional `leadin` formal verification receipt SHA-256, and structural subset proofs
// (zero unauthorized injected imports/exports + byte-for-byte deterministic reproducibility).

import "core:bytes"
import "core:crypto/hash"
import "core:encoding/json"
import "core:strings"

ATTEST_SCHEMA_V1 :: "wasmshake/attest/v1"
WASMSHAKE_VERSION :: "0.9.0"

Attest_Extra :: struct {
	profile_bytes:         []u8,
	leadin_receipt_sha256: string,
}

Attest_Subset_Proof :: struct {
	no_new_imports:    bool,
	no_new_exports:    bool,
	func_count_bounded: bool,
	orig_funcs:        int,
	kept_funcs:        int,
	pruned_funcs:      int,
	orig_imports:      int,
	kept_imports:      int,
	pruned_imports:    int,
	orig_globals:      int,
	kept_globals:      int,
	orig_data_bytes:   int,
	kept_data_bytes:   int,
	pruned_data_bytes: int,
}

Attest_Verify_Result :: struct {
	ok:                    bool,
	input_hash_match:      bool,
	output_hash_match:     bool,
	profile_hash_match:    bool,
	subset_verified:       bool,
	reproducible:          bool,
	computed_input_sha256: string,
	computed_output_sha256: string,
	regenerated_sha256:    string,
	reason:                string,
}

attest_verify_result_destroy :: proc(r: ^Attest_Verify_Result) {
	delete(r.computed_input_sha256)
	delete(r.computed_output_sha256)
	delete(r.regenerated_sha256)
	delete(r.reason)
	r^ = {}
}

sha256_hex :: proc(data: []u8, allocator := context.allocator) -> string {
	digest: [32]u8
	hash.hash_bytes_to_buffer(.SHA256, data, digest[:])
	hex_chars := "0123456789abcdef"
	out := make([]u8, 64, allocator)
	for b, i in digest {
		out[i * 2] = hex_chars[b >> 4]
		out[i * 2 + 1] = hex_chars[b & 0x0F]
	}
	return string(out)
}

@(private="file")
at_str :: proc(b: ^[dynamic]u8, s: string) {
	append(b, ..transmute([]u8)s)
}

@(private="file")
at_int :: proc(b: ^[dynamic]u8, v: int) {
	if v == 0 { append(b, '0'); return }
	n := v
	if n < 0 { append(b, '-'); n = -n }
	tmp: [24]u8
	i := 0
	for n > 0 {
		tmp[i] = u8('0' + (n % 10))
		n /= 10
		i += 1
	}
	for j := i - 1; j >= 0; j -= 1 { append(b, tmp[j]) }
}

@(private="file")
at_bool :: proc(b: ^[dynamic]u8, v: bool) {
	at_str(b, "true" if v else "false")
}

@(private="file")
at_quoted :: proc(b: ^[dynamic]u8, s: string) {
	append(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':  at_str(b, `\"`)
		case '\\': at_str(b, `\\`)
		case '\n': at_str(b, `\n`)
		case '\r': at_str(b, `\r`)
		case '\t': at_str(b, `\t`)
		case:      append(b, ch)
		}
	}
	append(b, '"')
}

@(private="file")
sum_module_data_bytes :: proc(m: ^Module) -> int {
	total := 0
	for d in m.datas { total += len(d.bytes) }
	return total
}

@(private="file")
icf_mode_str :: proc(mode: Icf_Mode) -> string {
	switch mode {
	case .None: return "none"
	case .Safe: return "safe"
	case .All:  return "all"
	}
	return "none"
}

@(private="file")
parse_icf_mode_str :: proc(s: string) -> Icf_Mode {
	if s == "safe" { return .Safe }
	if s == "all"  { return .All }
	return .None
}

compute_structural_subset_proof :: proc(m_in, m_out: ^Module, opts: Shake_Options) -> Attest_Subset_Proof {
	proof: Attest_Subset_Proof
	proof.orig_funcs = len(m_in.codes)
	proof.kept_funcs = len(m_out.codes)
	proof.pruned_funcs = max(0, proof.orig_funcs - proof.kept_funcs)
	proof.orig_imports = len(m_in.imports)
	proof.kept_imports = len(m_out.imports)
	proof.pruned_imports = max(0, proof.orig_imports - proof.kept_imports)
	proof.orig_globals = len(m_in.globals)
	proof.kept_globals = len(m_out.globals)
	proof.orig_data_bytes = sum_module_data_bytes(m_in)
	proof.kept_data_bytes = sum_module_data_bytes(m_out)
	proof.pruned_data_bytes = max(0, proof.orig_data_bytes - proof.kept_data_bytes)

	// Verify every import in output existed in input with exact (module, field, kind).
	proof.no_new_imports = true
	for oimp in m_out.imports {
		found := false
		for iimp in m_in.imports {
			if iimp.kind == oimp.kind && iimp.module_name == oimp.module_name && iimp.field_name == oimp.field_name {
				found = true
				break
			}
		}
		if !found {
			proof.no_new_imports = false
			break
		}
	}

	// Verify every export in output existed in input with exact (name, kind).
	proof.no_new_exports = true
	for oexp in m_out.exports {
		found := false
		for iexp in m_in.exports {
			if iexp.kind == oexp.kind && iexp.name == oexp.name {
				found = true
				break
			}
		}
		if !found {
			proof.no_new_exports = false
			break
		}
	}

	// Synthetic function cap: at most 1 shared trap stub + per-sig cold stubs (<= len(m_in.types))
	// + inlined math imports (<= n_func_imports).
	synth_cap := 1 + len(m_in.types)
	if opts.inline_imports {
		synth_cap += int(m_in.n_func_imports)
	}
	proof.func_count_bounded = len(m_out.codes) <= len(m_in.codes) + synth_cap
	return proof
}

generate_attestation_json :: proc(
	in_bytes: []u8,
	out_bytes: []u8,
	opts: Shake_Options,
	extra := Attest_Extra{},
	allocator := context.allocator,
) -> (string, Error) {
	m_in, err1 := parse_module(in_bytes)
	if err1 != .None { return "", err1 }
	defer module_destroy(&m_in)

	m_out, err2 := parse_module(out_bytes)
	if err2 != .None { return "", err2 }
	defer module_destroy(&m_out)

	in_sha := sha256_hex(in_bytes)
	defer delete(in_sha)
	out_sha := sha256_hex(out_bytes)
	defer delete(out_sha)

	prof_sha := ""
	if len(extra.profile_bytes) > 0 {
		prof_sha = sha256_hex(extra.profile_bytes)
	}
	defer if len(prof_sha) > 0 { delete(prof_sha) }

	proof := compute_structural_subset_proof(&m_in, &m_out, opts)

	b := make([dynamic]u8, 0, 1536, allocator)
	at_str(&b, "{\n")
	at_str(&b, `  "schema": `); at_quoted(&b, ATTEST_SCHEMA_V1); at_str(&b, ",\n")
	at_str(&b, `  "wasmshake_version": `); at_quoted(&b, WASMSHAKE_VERSION); at_str(&b, ",\n")
	at_str(&b, `  "input_sha256": `); at_quoted(&b, in_sha); at_str(&b, ",\n")
	at_str(&b, `  "output_sha256": `); at_quoted(&b, out_sha); at_str(&b, ",\n")
	at_str(&b, `  "input_bytes": `); at_int(&b, len(in_bytes)); at_str(&b, ",\n")
	at_str(&b, `  "output_bytes": `); at_int(&b, len(out_bytes)); at_str(&b, ",\n")
	at_str(&b, `  "profile_sha256": `); at_quoted(&b, prof_sha); at_str(&b, ",\n")
	at_str(&b, `  "leadin_receipt_sha256": `); at_quoted(&b, extra.leadin_receipt_sha256); at_str(&b, ",\n")

	at_str(&b, `  "flags": {` + "\n")
	at_str(&b, `    "exports": [`)
	for ex, i in opts.exports {
		if i > 0 { at_str(&b, ", ") }
		at_quoted(&b, ex)
	}
	at_str(&b, "],\n")
	at_str(&b, `    "keep_funcs": [`)
	for kf, i in opts.keep_funcs {
		if i > 0 { at_str(&b, ", ") }
		at_int(&b, int(kf))
	}
	at_str(&b, "],\n")
	at_str(&b, `    "prune_indirect_by_sig": `); at_bool(&b, opts.prune_indirect_by_sig); at_str(&b, ",\n")
	at_str(&b, `    "closed_tables": `); at_bool(&b, opts.closed_tables); at_str(&b, ",\n")
	at_str(&b, `    "use_trap_stub": `); at_bool(&b, opts.use_trap_stub); at_str(&b, ",\n")
	at_str(&b, `    "trim_data_zeros": `); at_bool(&b, opts.trim_data_zeros); at_str(&b, ",\n")
	at_str(&b, `    "gc_data_relocs": `); at_bool(&b, opts.gc_data_relocs); at_str(&b, ",\n")
	at_str(&b, `    "icf_mode": `); at_quoted(&b, icf_mode_str(opts.icf_mode)); at_str(&b, ",\n")
	at_str(&b, `    "devirt": `); at_bool(&b, opts.devirt); at_str(&b, ",\n")
	at_str(&b, `    "devirt_unchecked": `); at_bool(&b, opts.devirt_unchecked); at_str(&b, ",\n")
	at_str(&b, `    "keep_imports": `); at_bool(&b, opts.keep_imports); at_str(&b, ",\n")
	at_str(&b, `    "keep_memory_export": `); at_bool(&b, opts.keep_memory_export); at_str(&b, ",\n")
	at_str(&b, `    "strip_custom": `); at_bool(&b, opts.strip_custom); at_str(&b, ",\n")
	at_str(&b, `    "strict_exports": `); at_bool(&b, opts.strict_exports); at_str(&b, ",\n")
	at_str(&b, `    "gc_data_profile": `); at_bool(&b, opts.gc_data_profile); at_str(&b, ",\n")
	at_str(&b, `    "prune_cold_blocks": `); at_bool(&b, opts.prune_cold_blocks); at_str(&b, ",\n")
	at_str(&b, `    "opt": `); at_bool(&b, opts.opt); at_str(&b, ",\n")
	at_str(&b, `    "superopt": `); at_bool(&b, opts.superopt); at_str(&b, ",\n")
	at_str(&b, `    "inline_imports": `); at_bool(&b, opts.inline_imports); at_str(&b, ",\n")
	at_str(&b, `    "reorder_funcs": `); at_bool(&b, opts.reorder_funcs); at_str(&b, "\n")
	at_str(&b, "  },\n")

	at_str(&b, `  "structural_subset_proof": {` + "\n")
	at_str(&b, `    "no_new_imports": `); at_bool(&b, proof.no_new_imports); at_str(&b, ",\n")
	at_str(&b, `    "no_new_exports": `); at_bool(&b, proof.no_new_exports); at_str(&b, ",\n")
	at_str(&b, `    "func_count_bounded": `); at_bool(&b, proof.func_count_bounded); at_str(&b, ",\n")
	at_str(&b, `    "orig_funcs": `); at_int(&b, proof.orig_funcs); at_str(&b, ",\n")
	at_str(&b, `    "kept_funcs": `); at_int(&b, proof.kept_funcs); at_str(&b, ",\n")
	at_str(&b, `    "pruned_funcs": `); at_int(&b, proof.pruned_funcs); at_str(&b, ",\n")
	at_str(&b, `    "orig_imports": `); at_int(&b, proof.orig_imports); at_str(&b, ",\n")
	at_str(&b, `    "kept_imports": `); at_int(&b, proof.kept_imports); at_str(&b, ",\n")
	at_str(&b, `    "pruned_imports": `); at_int(&b, proof.pruned_imports); at_str(&b, ",\n")
	at_str(&b, `    "orig_globals": `); at_int(&b, proof.orig_globals); at_str(&b, ",\n")
	at_str(&b, `    "kept_globals": `); at_int(&b, proof.kept_globals); at_str(&b, ",\n")
	at_str(&b, `    "orig_data_bytes": `); at_int(&b, proof.orig_data_bytes); at_str(&b, ",\n")
	at_str(&b, `    "kept_data_bytes": `); at_int(&b, proof.kept_data_bytes); at_str(&b, ",\n")
	at_str(&b, `    "pruned_data_bytes": `); at_int(&b, proof.pruned_data_bytes); at_str(&b, "\n")
	at_str(&b, "  }\n")
	at_str(&b, "}\n")

	return string(b[:]), .None
}

@(private="file")
json_get_string :: proc(obj: json.Object, key: string) -> (string, bool) {
	v, ok := obj[key]
	if !ok { return "", false }
	s, sok := v.(json.String)
	return s, sok
}

@(private="file")
json_get_bool :: proc(obj: json.Object, key: string, def := false) -> bool {
	v, ok := obj[key]
	if !ok { return def }
	b, bok := v.(json.Boolean)
	return b if bok else def
}

@(private="file")
json_get_int :: proc(obj: json.Object, key: string) -> (int, bool) {
	v, ok := obj[key]
	if !ok { return 0, false }
	if iv, iok := v.(json.Integer); iok { return int(iv), true }
	if fv, fok := v.(json.Float); fok { return int(fv), true }
	return 0, false
}

verify_attestation :: proc(
	attest_json: []u8,
	in_bytes: []u8,
	out_bytes: []u8,
	profile_bytes: []u8 = nil,
	allocator := context.allocator,
) -> Attest_Verify_Result {
	res: Attest_Verify_Result
	res.computed_input_sha256 = sha256_hex(in_bytes, allocator)
	res.computed_output_sha256 = sha256_hex(out_bytes, allocator)

	val, jerr := json.parse(attest_json)
	if jerr != .None {
		res.reason = strings.clone("invalid attestation JSON", allocator)
		return res
	}
	defer json.destroy_value(val)

	root, rok := val.(json.Object)
	if !rok {
		res.reason = strings.clone("attestation root is not a JSON object", allocator)
		return res
	}

	schema, sok := json_get_string(root, "schema")
	if !sok || schema != ATTEST_SCHEMA_V1 {
		res.reason = strings.clone("unsupported or missing attestation schema", allocator)
		return res
	}

	exp_in_sha, ok_in := json_get_string(root, "input_sha256")
	exp_out_sha, ok_out := json_get_string(root, "output_sha256")
	exp_in_len, ok_inl := json_get_int(root, "input_bytes")
	exp_out_len, ok_outl := json_get_int(root, "output_bytes")
	if !ok_in || !ok_out || !ok_inl || !ok_outl {
		res.reason = strings.clone("missing required hash or byte-length fields", allocator)
		return res
	}

	res.input_hash_match = (res.computed_input_sha256 == exp_in_sha) && (len(in_bytes) == exp_in_len)
	if !res.input_hash_match {
		res.reason = strings.clone("input SHA-256 or length mismatch (input tampered)", allocator)
		return res
	}

	res.output_hash_match = (res.computed_output_sha256 == exp_out_sha) && (len(out_bytes) == exp_out_len)
	if !res.output_hash_match {
		res.reason = strings.clone("output SHA-256 or length mismatch (output tampered)", allocator)
		return res
	}

	exp_prof_sha, _ := json_get_string(root, "profile_sha256")
	if len(exp_prof_sha) > 0 {
		if len(profile_bytes) == 0 {
			res.reason = strings.clone("attestation requires --profile=<trace.json> for reproducibility check", allocator)
			return res
		}
		got_psha := sha256_hex(profile_bytes)
		defer delete(got_psha)
		if got_psha != exp_prof_sha {
			res.reason = strings.clone("profile SHA-256 mismatch (profile tampered)", allocator)
			return res
		}
		res.profile_hash_match = true
	} else {
		res.profile_hash_match = true
	}

	// Parse input & output modules and verify structural subset proof.
	m_in, perr1 := parse_module(in_bytes)
	if perr1 != .None {
		res.reason = strings.clone("input is not a valid Wasm module", allocator)
		return res
	}
	defer module_destroy(&m_in)

	m_out, perr2 := parse_module(out_bytes)
	if perr2 != .None {
		res.reason = strings.clone("output is not a valid Wasm module", allocator)
		return res
	}
	defer module_destroy(&m_out)

	// Reconstruct Shake_Options from `flags`.
	flags_val, has_flags := root["flags"]
	if !has_flags {
		res.reason = strings.clone("missing flags object in attestation", allocator)
		return res
	}
	fobj, fok := flags_val.(json.Object)
	if !fok {
		res.reason = strings.clone("invalid flags object in attestation", allocator)
		return res
	}

	opts := Shake_Options{
		prune_indirect_by_sig = json_get_bool(fobj, "prune_indirect_by_sig"),
		closed_tables         = json_get_bool(fobj, "closed_tables"),
		use_trap_stub         = json_get_bool(fobj, "use_trap_stub"),
		trim_data_zeros       = json_get_bool(fobj, "trim_data_zeros"),
		gc_data_relocs        = json_get_bool(fobj, "gc_data_relocs"),
		devirt                = json_get_bool(fobj, "devirt"),
		devirt_unchecked      = json_get_bool(fobj, "devirt_unchecked"),
		keep_imports          = json_get_bool(fobj, "keep_imports"),
		keep_memory_export    = json_get_bool(fobj, "keep_memory_export", true),
		strip_custom          = json_get_bool(fobj, "strip_custom"),
		strict_exports        = json_get_bool(fobj, "strict_exports"),
		gc_data_profile       = json_get_bool(fobj, "gc_data_profile"),
		prune_cold_blocks     = json_get_bool(fobj, "prune_cold_blocks"),
		opt                   = json_get_bool(fobj, "opt"),
		superopt              = json_get_bool(fobj, "superopt"),
		inline_imports        = json_get_bool(fobj, "inline_imports"),
		reorder_funcs         = json_get_bool(fobj, "reorder_funcs"),
	}
	if icf_s, ok := json_get_string(fobj, "icf_mode"); ok {
		opts.icf_mode = parse_icf_mode_str(icf_s)
	}

	exp_list := make([dynamic]string)
	defer delete(exp_list)
	if ev, has_ev := fobj["exports"]; has_ev {
		if arr, aok := ev.(json.Array); aok {
			for item in arr {
				if s, is_s := item.(json.String); is_s { append(&exp_list, s) }
			}
		}
	}
	opts.exports = exp_list[:]

	kf_list := make([dynamic]u32)
	defer delete(kf_list)
	if kv, has_kv := fobj["keep_funcs"]; has_kv {
		if arr, aok := kv.(json.Array); aok {
			for item in arr {
				if iv, is_i := item.(json.Integer); is_i { append(&kf_list, u32(iv)) }
				else if fv, is_f := item.(json.Float); is_f { append(&kf_list, u32(fv)) }
			}
		}
	}
	opts.keep_funcs = kf_list[:]

	prof_data: Profile_Data
	defer profile_data_destroy(&prof_data)
	if len(profile_bytes) > 0 && len(exp_prof_sha) > 0 {
		pd, pderr := parse_profile_data(profile_bytes, len(m_in.codes))
		if pderr != .None {
			res.reason = strings.clone("failed to parse profile during verification", allocator)
			return res
		}
		prof_data = pd
		opts.has_profile = true
		opts.profile_hot_defs = prof_data.hot_defs
		if prof_data.has_data {
			opts.profile_data_min = prof_data.data_min
			opts.profile_data_block = prof_data.data_block_size
			opts.profile_hot_data = prof_data.data_hot_blocks
		}
		if prof_data.has_blocks {
			opts.profile_min_blk_func = prof_data.min_block_func
			opts.profile_min_blk_arm = prof_data.min_block_arm
			opts.profile_hot_blocks = prof_data.block_hot_sites
		}
	}

	proof := compute_structural_subset_proof(&m_in, &m_out, opts)
	res.subset_verified = proof.no_new_imports && proof.no_new_exports && proof.func_count_bounded
	if !res.subset_verified {
		res.reason = strings.clone("structural subset invariant violated (unauthorized import/export/func)", allocator)
		return res
	}

	// Deterministic re-execution check!
	regen, _, serr := shake_module(&m_in, opts)
	if serr != .None {
		res.reason = strings.clone("deterministic re-execution failed", allocator)
		return res
	}
	defer delete(regen)

	res.regenerated_sha256 = sha256_hex(regen, allocator)
	res.reproducible = bytes.equal(regen, out_bytes) && (res.regenerated_sha256 == res.computed_output_sha256)
	if !res.reproducible {
		res.reason = strings.clone("re-executed output does not match output.wasm byte-for-byte", allocator)
		return res
	}

	res.ok = true
	res.reason = strings.clone("REPRODUCIBLE & VERIFIED", allocator)
	return res
}
