package wasm

import "core:bytes"
import "core:strings"

// Zero-source WebAssembly binary instrumentation for profile-guided tree-shaking.
//
// Injects ceil(N / 64) mutable i64 bitmask globals (zero linear-memory collision,
// zero JS imports, zero multi-memory requirement, ~1 ns prologue overhead per call)
// and 3 tiny introspection exports appended at the end of the index spaces:
//   - __wasmshake_num_funcs() -> i32
//   - __wasmshake_get_mask(word_idx: i32) -> i64
//   - __wasmshake_reset() -> ()

Instrument_Report :: struct {
	orig_bytes: int,
	out_bytes:  int,
	num_funcs:  int,
	mask_words: int,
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

instrument_module :: proc(
	m: ^Module,
	allocator := context.allocator,
) -> ([]u8, Instrument_Report, Error) {
	context.allocator = allocator
	n_defs := len(m.codes)
	n_words := (n_defs + 63) / 64
	report := Instrument_Report{
		orig_bytes = m.total_bytes,
		num_funcs  = n_defs,
		mask_words = n_words,
	}

	// Copy types and append helper signatures if not already present (zero shift to existing type indices).
	new_types := make([dynamic]Func_Type, len(m.types))
	defer delete(new_types)
	copy(new_types[:], m.types[:])

	ty_void_i32_raw := []u8{0x60, 0x00, 0x01, 0x7F}       // () -> (i32)
	ty_i32_i64_raw  := []u8{0x60, 0x01, 0x7F, 0x01, 0x7E} // (i32) -> (i64)
	ty_void_void_raw := []u8{0x60, 0x00, 0x00}            // () -> ()

	ty_num_funcs := find_or_append_type(&new_types, ty_void_i32_raw)
	ty_get_mask  := find_or_append_type(&new_types, ty_i32_i64_raw)
	ty_reset     := find_or_append_type(&new_types, ty_void_void_raw)

	// Append `n_words` mutable i64 globals initialized to 0 (zero shift to existing global indices).
	base_gidx := m.n_global_imports + u32(len(m.globals))
	new_globals := make([dynamic]Global_Def, len(m.globals) + n_words)
	defer delete(new_globals)
	copy(new_globals[:len(m.globals)], m.globals[:])

	i64_valtype := []u8{0x7E}
	i64_zero_init := []u8{0x42, 0x00, 0x0B}
	for w in 0 ..< n_words {
		new_globals[len(m.globals) + w] = Global_Def{
			valtype   = i64_valtype,
			mutable   = 1,
			init_expr = i64_zero_init,
		}
	}

	// Rewrite each defined function body: prepend 4 inline bitmask instructions right after locals.
	new_func_types := make([dynamic]u32, 0, n_defs + 3)
	defer delete(new_func_types)
	new_codes := make([dynamic][]u8, 0, n_defs + 3)
	defer {
		for c in new_codes { delete(c) }
		delete(new_codes)
	}

	for di in 0 ..< n_defs {
		append(&new_func_types, m.func_types[di])
		orig_body := m.codes[di]
		expr_off, err := skip_locals(orig_body)
		if err != .None {
			return nil, report, err
		}

		word_gidx := base_gidx + u32(di / 64)
		bit_mask := i64(u64(1) << u32(di % 64))

		buf := make([dynamic]u8, 0, len(orig_body) + 20)
		write_bytes(&buf, orig_body[:expr_off])
		write_byte(&buf, 0x23) // global.get
		write_uleb32(&buf, word_gidx)
		write_byte(&buf, 0x42) // i64.const
		write_sleb64(&buf, bit_mask)
		write_byte(&buf, 0x84) // i64.or
		write_byte(&buf, 0x24) // global.set
		write_uleb32(&buf, word_gidx)
		write_bytes(&buf, orig_body[expr_off:])
		append(&new_codes, buf[:])
	}

	// Helper 1: __wasmshake_num_funcs() -> i32
	fn_num_funcs_idx := m.n_func_imports + u32(len(new_func_types))
	append(&new_func_types, ty_num_funcs)
	{
		b := make([dynamic]u8, 0, 12)
		write_byte(&b, 0x00) // 0 local groups
		write_byte(&b, 0x41) // i32.const
		write_sleb32(&b, i32(n_defs))
		write_byte(&b, 0x0B) // end
		append(&new_codes, b[:])
	}

	// Helper 2: __wasmshake_get_mask(word_idx: i32) -> i64
	// Uses flat depth-1 `if` checks so even 1,000,000-function modules stay at nesting depth 1.
	fn_get_mask_idx := m.n_func_imports + u32(len(new_func_types))
	append(&new_func_types, ty_get_mask)
	{
		b := make([dynamic]u8, 0, max(n_words * 14 + 8, 16))
		write_byte(&b, 0x00) // 0 local groups
		for w in 0 ..< n_words {
			write_byte(&b, 0x20) // local.get 0
			write_uleb32(&b, 0)
			write_byte(&b, 0x41) // i32.const w
			write_sleb32(&b, i32(w))
			write_byte(&b, 0x46) // i32.eq
			write_byte(&b, 0x04) // if (empty)
			write_byte(&b, 0x40)
			write_byte(&b, 0x23) // global.get (base_gidx + w)
			write_uleb32(&b, base_gidx + u32(w))
			write_byte(&b, 0x0F) // return
			write_byte(&b, 0x0B) // end
		}
		write_byte(&b, 0x42) // i64.const 0 (out-of-range fallback)
		write_sleb64(&b, 0)
		write_byte(&b, 0x0B) // end
		append(&new_codes, b[:])
	}

	// Helper 3: __wasmshake_reset() -> ()
	fn_reset_idx := m.n_func_imports + u32(len(new_func_types))
	append(&new_func_types, ty_reset)
	{
		b := make([dynamic]u8, 0, max(n_words * 6 + 4, 8))
		write_byte(&b, 0x00) // 0 local groups
		for w in 0 ..< n_words {
			write_byte(&b, 0x42) // i64.const 0
			write_sleb64(&b, 0)
			write_byte(&b, 0x24) // global.set (base_gidx + w)
			write_uleb32(&b, base_gidx + u32(w))
		}
		write_byte(&b, 0x0B) // end
		append(&new_codes, b[:])
	}

	// Preserve existing exports and append the 3 wasmshake trace exports.
	new_exports := make([dynamic]Export, 0, len(m.exports) + 3)
	defer delete(new_exports)
	for ex in m.exports {
		if ex.name == "__wasmshake_num_funcs" || ex.name == "__wasmshake_get_mask" || ex.name == "__wasmshake_reset" {
			continue
		}
		append(&new_exports, ex)
	}
	append(&new_exports, Export{name = "__wasmshake_num_funcs", kind = .Func, index = fn_num_funcs_idx})
	append(&new_exports, Export{name = "__wasmshake_get_mask", kind = .Func, index = fn_get_mask_idx})
	append(&new_exports, Export{name = "__wasmshake_reset", kind = .Func, index = fn_reset_idx})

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
	out_mod.total_bytes = m.total_bytes + n_defs * 18 + n_words * 24 + 256

	out_bytes := encode_module(&out_mod, allocator)
	report.out_bytes = len(out_bytes)
	return out_bytes, report, .None
}

// Parse a trace profile JSON file into a boolean hot-mask of length `num_defined_funcs`.
// Accepts either:
//   - JSON array of defined function indices: `[0, 1, 5, ...]`
//   - JSON object containing `"executed_funcs": [...]` or `"executedFuncs": [...]`
parse_profile_json :: proc(
	data: []u8,
	num_defined_funcs: int,
	allocator := context.allocator,
) -> (hot_defs: []bool, hot_count: int, err: Error) {
	context.allocator = allocator
	src := strings.trim_space(string(data))
	if len(src) == 0 {
		return nil, 0, .Invalid_Profile
	}

	arr_start := -1
	if src[0] == '[' {
		arr_start = 0
	} else if src[0] == '{' {
		for key in ([?]string{`"executed_funcs"`, `"executedFuncs"`}) {
			ki := strings.index(src, key)
			if ki >= 0 {
				rest := src[ki + len(key):]
				colon := strings.index_byte(rest, ':')
				if colon >= 0 {
					after_colon := rest[colon + 1:]
					br := strings.index_byte(after_colon, '[')
					if br >= 0 {
						arr_start = ki + len(key) + colon + 1 + br
						break
					}
				}
			}
		}
	}
	if arr_start < 0 {
		return nil, 0, .Invalid_Profile
	}

	arr_end := strings.index_byte(src[arr_start:], ']')
	if arr_end < 0 {
		return nil, 0, .Invalid_Profile
	}
	inner := src[arr_start + 1 : arr_start + arr_end]

	mask := make([]bool, num_defined_funcs, allocator)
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
		if val < 0 || val >= num_defined_funcs {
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
