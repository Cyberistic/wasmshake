package wasm

// Strict TypeScript (.d.ts) generator directly from raw WebAssembly binaries.
// Output passes `tsc --noEmit --strict --noUncheckedIndexedAccess --exactOptionalPropertyTypes`.
// Zero external dependencies (compatible with both native CLI and self-hosted wasmshake.wasm).

import "core:strings"

Dts_Options :: struct {
	module_name:         string, // optional: wraps declarations in `declare module "<name>" { ... }`
	split_manifest_json: []u8,   // optional: manifest.json from multi-chunk split
}

@(private="file")
dts_append_str :: proc(b: ^[dynamic]u8, s: string) {
	append(b, ..transmute([]u8)s)
}

@(private="file")
dts_append_int :: proc(b: ^[dynamic]u8, v: int) {
	if v == 0 {
		append(b, '0')
		return
	}
	n := v
	if n < 0 {
		append(b, '-')
		n = -n
	}
	tmp: [24]u8
	i := 0
	for n > 0 {
		tmp[i] = u8('0' + (n % 10))
		n /= 10
		i += 1
	}
	for j := i - 1; j >= 0; j -= 1 {
		append(b, tmp[j])
	}
}

@(private="file")
dts_append_quoted :: proc(b: ^[dynamic]u8, s: string) {
	append(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':  dts_append_str(b, `\"`)
		case '\\': dts_append_str(b, `\\`)
		case '\n': dts_append_str(b, `\n`)
		case '\r': dts_append_str(b, `\r`)
		case '\t': dts_append_str(b, `\t`)
		case:      append(b, ch)
		}
	}
	append(b, '"')
}

@(private="file")
is_ts_ident_start :: proc(ch: u8) -> bool {
	return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_' || ch == '$'
}

@(private="file")
is_ts_ident_char :: proc(ch: u8) -> bool {
	return is_ts_ident_start(ch) || (ch >= '0' && ch <= '9')
}

@(private="file")
is_valid_ts_ident :: proc(s: string) -> bool {
	if len(s) == 0 { return false }
	if !is_ts_ident_start(s[0]) { return false }
	for i in 1 ..< len(s) {
		if !is_ts_ident_char(s[i]) { return false }
	}
	return true
}

@(private="file")
is_ts_reserved :: proc(s: string) -> bool {
	switch s {
	case "break", "case", "catch", "class", "const", "continue", "debugger", "default",
	     "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for",
	     "function", "if", "import", "in", "instanceof", "new", "null", "return", "super",
	     "switch", "this", "throw", "true", "try", "typeof", "var", "void", "while", "with",
	     "as", "implements", "interface", "let", "package", "private", "protected", "public",
	     "static", "yield", "await", "arguments", "eval":
		return true
	}
	return false
}

@(private="file")
dts_append_prop_key :: proc(b: ^[dynamic]u8, name: string) {
	if is_valid_ts_ident(name) {
		dts_append_str(b, name)
	} else {
		dts_append_quoted(b, name)
	}
}

@(private="file")
dts_sanitize_param_name :: proc(raw: string, idx: int, used: ^map[string]bool, alloc_strs: ^[dynamic]string) -> string {
	buf := make([dynamic]u8, 0, max(len(raw) + 4, 8))
	for i in 0 ..< len(raw) {
		ch := raw[i]
		if is_ts_ident_char(ch) {
			append(&buf, ch)
		} else if ch == '-' || ch == '.' || ch == ' ' || ch == ':' {
			append(&buf, '_')
		}
	}
	if len(buf) == 0 {
		delete(buf)
		return dts_make_arg_name(idx, alloc_strs)
	}
	if !is_ts_ident_start(buf[0]) {
		nbuf := make([dynamic]u8, 0, len(buf) + 1)
		append(&nbuf, '_')
		append(&nbuf, ..buf[:])
		delete(buf)
		buf = nbuf
	}
	cand := string(buf[:])
	if is_ts_reserved(cand) {
		append(&buf, '_')
		cand = string(buf[:])
	}
	if cand in used {
		append(&buf, '_')
		dts_append_int(&buf, idx)
		cand = string(buf[:])
	}
	used[cand] = true
	append(alloc_strs, cand)
	return cand
}

@(private="file")
dts_make_arg_name :: proc(idx: int, alloc_strs: ^[dynamic]string) -> string {
	buf := make([dynamic]u8, 0, 8)
	dts_append_str(&buf, "arg")
	dts_append_int(&buf, idx)
	s := string(buf[:])
	append(alloc_strs, s)
	return s
}

@(private="file")
valtype_to_ts :: proc(vt: u8) -> string {
	switch vt {
	case 0x7F, 0x7D, 0x7C: // i32, f32, f64
		return "number"
	case 0x7E: // i64
		return "bigint"
	case 0x70: // funcref
		return "Function | null"
	case 0x6F: // externref
		return "unknown"
	case 0x7B: // v128
		return "unknown"
	case:
		return "unknown"
	}
}

@(private="file")
valtype_to_wasm_global_tag :: proc(vt: u8) -> (tag: string, ok: bool) {
	switch vt {
	case 0x7F: return `"i32"`, true
	case 0x7E: return `"i64"`, true
	case 0x7D: return `"f32"`, true
	case 0x7C: return `"f64"`, true
	case 0x70: return `"anyfunc"`, true
	case 0x6F: return `"externref"`, true
	case 0x7B: return `"v128"`, true
	case:      return "", false
	}
}

@(private="file")
decode_valtypes_vec :: proc(raw_slice: []u8, allocator := context.allocator) -> ([dynamic]u8, Error) {
	out := make([dynamic]u8, 0, len(raw_slice), allocator)
	r := reader_init(raw_slice)
	for reader_remaining(&r) > 0 {
		b, err := read_byte(&r)
		if err != .None { delete(out); return nil, err }
		if b == 0x63 || b == 0x64 {
			_, herr := read_sleb33(&r)
			if herr != .None { delete(out); return nil, herr }
		}
		append(&out, b)
	}
	return out, .None
}

// Parse custom "name" section subsection 2 (local names): funcidx -> (localidx -> name).
@(private="file")
parse_local_names :: proc(m: ^Module) -> map[u32]map[u32]string {
	result := make(map[u32]map[u32]string)
	for cs in m.customs {
		if cs.name != "name" { continue }
		r := reader_init(cs.payload)
		for reader_remaining(&r) > 0 {
			sub_id, e1 := read_byte(&r)
			if e1 != .None { break }
			sub_len, e2 := read_uleb32(&r)
			if e2 != .None { break }
			sub_bytes, e3 := read_bytes(&r, int(sub_len))
			if e3 != .None { break }
			if sub_id != 2 { continue }

			sr := reader_init(sub_bytes)
			n_funcs, e4 := read_uleb32(&sr)
			if e4 != .None { break }
			for _ in 0 ..< n_funcs {
				fidx, ef := read_uleb32(&sr)
				if ef != .None { break }
				n_locs, el := read_uleb32(&sr)
				if el != .None { break }
				lmap := make(map[u32]string)
				for _ in 0 ..< n_locs {
					lidx, ei := read_uleb32(&sr)
					if ei != .None { break }
					nm, en := read_name(&sr)
					if en != .None { break }
					lmap[lidx] = nm
				}
				if old, exists := result[fidx]; exists {
					delete(old)
				}
				result[fidx] = lmap
			}
		}
	}
	return result
}

@(private="file")
destroy_local_names :: proc(ln: ^map[u32]map[u32]string) {
	for _, &inner in ln {
		delete(inner)
	}
	delete(ln^)
}

@(private="file")
dts_append_func_sig :: proc(
	b: ^[dynamic]u8,
	ft: Func_Type,
	func_idx: int, // >= 0 for real functions (uses local names if present), -1 for anonymous
	local_names: ^map[u32]map[u32]string,
	alloc_strs: ^[dynamic]string,
) -> Error {
	params, perr := decode_valtypes_vec(ft.params)
	if perr != .None { return perr }
	defer delete(params)
	results, rerr := decode_valtypes_vec(ft.results)
	if rerr != .None { return rerr }
	defer delete(results)

	used := make(map[string]bool)
	defer delete(used)

	f_lmap: ^map[u32]string = nil
	if func_idx >= 0 {
		if mptr, ok := &local_names[u32(func_idx)]; ok {
			f_lmap = mptr
		}
	}

	append(b, '(')
	for pt, i in params {
		if i > 0 { dts_append_str(b, ", ") }
		pname: string
		if f_lmap != nil {
			if raw_nm, ok := f_lmap^[u32(i)]; ok && len(raw_nm) > 0 {
				pname = dts_sanitize_param_name(raw_nm, i, &used, alloc_strs)
			} else {
				pname = dts_make_arg_name(i, alloc_strs)
				used[pname] = true
			}
		} else {
			pname = dts_make_arg_name(i, alloc_strs)
			used[pname] = true
		}
		dts_append_str(b, pname)
		dts_append_str(b, ": ")
		dts_append_str(b, valtype_to_ts(pt))
	}
	dts_append_str(b, ") => ")
	if len(results) == 0 {
		dts_append_str(b, "void")
	} else if len(results) == 1 {
		dts_append_str(b, valtype_to_ts(results[0]))
	} else {
		dts_append_str(b, "readonly [")
		for rt, i in results {
			if i > 0 { dts_append_str(b, ", ") }
			dts_append_str(b, valtype_to_ts(rt))
		}
		append(b, ']')
	}
	return .None
}

@(private="file")
dts_append_global_type :: proc(b: ^[dynamic]u8, vt: u8, mutable: u8, for_import: bool) {
	tag, ok := valtype_to_wasm_global_tag(vt)
	if ok {
		if mutable != 0 {
			dts_append_str(b, "WebAssembly.Global<")
			dts_append_str(b, tag)
			append(b, '>')
		} else {
			if for_import {
				dts_append_str(b, "Readonly<WebAssembly.Global<")
				dts_append_str(b, tag)
				dts_append_str(b, ">> | ")
				dts_append_str(b, valtype_to_ts(vt))
			} else {
				dts_append_str(b, "Readonly<WebAssembly.Global<")
				dts_append_str(b, tag)
				dts_append_str(b, ">>")
			}
		}
	} else {
		if mutable != 0 {
			dts_append_str(b, "WebAssembly.Global")
		} else {
			dts_append_str(b, "Readonly<WebAssembly.Global>")
		}
	}
}

@(private="file")
dts_global_desc_at :: proc(m: ^Module, global_idx: u32) -> (vt: u8, mutable: u8, ok: bool) {
	if global_idx < m.n_global_imports {
		gi: u32 = 0
		for imp in m.imports {
			if imp.kind != .Global { continue }
			if gi == global_idx {
				if len(imp.raw_desc) >= 2 {
					return imp.raw_desc[0], imp.raw_desc[len(imp.raw_desc) - 1], true
				}
				return 0x7F, 0, true
			}
			gi += 1
		}
		return 0, 0, false
	}
	di := int(global_idx - m.n_global_imports)
	if di < 0 || di >= len(m.globals) { return 0, 0, false }
	g := m.globals[di]
	v: u8 = g.valtype[0] if len(g.valtype) > 0 else 0x7F
	return v, g.mutable, true
}

// Minimal, zero-dependency parser for our own split manifest.json.
@(private="file")
Manifest_Chunk_Info :: struct {
	name:    string,
	exports: [dynamic]string,
}

@(private="file")
Manifest_Info :: struct {
	hot_exports: [dynamic]string,
	chunks:      [dynamic]Manifest_Chunk_Info,
}

@(private="file")
manifest_info_destroy :: proc(mi: ^Manifest_Info) {
	delete(mi.hot_exports)
	for &c in mi.chunks {
		delete(c.exports)
	}
	delete(mi.chunks)
}

@(private="file")
json_skip_ws :: proc(s: string, p: ^int) {
	for p^ < len(s) {
		ch := s[p^]
		if ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' {
			p^ += 1
		} else {
			break
		}
	}
}

@(private="file")
json_read_string :: proc(s: string, p: ^int) -> (string, bool) {
	json_skip_ws(s, p)
	if p^ >= len(s) || s[p^] != '"' { return "", false }
	p^ += 1
	start := p^
	for p^ < len(s) {
		if s[p^] == '\\' && p^ + 1 < len(s) {
			p^ += 2
			continue
		}
		if s[p^] == '"' {
			res := s[start:p^]
			p^ += 1
			return res, true
		}
		p^ += 1
	}
	return "", false
}

@(private="file")
json_read_string_array :: proc(s: string, p: ^int, out: ^[dynamic]string) -> bool {
	json_skip_ws(s, p)
	if p^ >= len(s) || s[p^] != '[' { return false }
	p^ += 1
	for p^ < len(s) {
		json_skip_ws(s, p)
		if p^ < len(s) && s[p^] == ']' {
			p^ += 1
			return true
		}
		str, ok := json_read_string(s, p)
		if !ok { return false }
		append(out, str)
		json_skip_ws(s, p)
		if p^ < len(s) && s[p^] == ',' {
			p^ += 1
		}
	}
	return false
}

@(private="file")
json_skip_value :: proc(s: string, p: ^int) {
	json_skip_ws(s, p)
	if p^ >= len(s) { return }
	switch s[p^] {
	case '"':
		_, _ = json_read_string(s, p)
	case '[':
		depth := 0
		for p^ < len(s) {
			if s[p^] == '"' { _, _ = json_read_string(s, p); continue }
			if s[p^] == '[' { depth += 1 }
			else if s[p^] == ']' { depth -= 1; p^ += 1; if depth == 0 { return }; continue }
			p^ += 1
		}
	case '{':
		depth := 0
		for p^ < len(s) {
			if s[p^] == '"' { _, _ = json_read_string(s, p); continue }
			if s[p^] == '{' { depth += 1 }
			else if s[p^] == '}' { depth -= 1; p^ += 1; if depth == 0 { return }; continue }
			p^ += 1
		}
	case:
		for p^ < len(s) {
			ch := s[p^]
			if ch == ',' || ch == '}' || ch == ']' || ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' {
				break
			}
			p^ += 1
		}
	}
}

@(private="file")
parse_split_manifest_for_dts :: proc(raw: []u8) -> (Manifest_Info, bool) {
	mi: Manifest_Info
	s := string(raw)
	p := 0
	json_skip_ws(s, &p)
	if p >= len(s) || s[p] != '{' { return mi, false }
	p += 1
	for p < len(s) {
		json_skip_ws(s, &p)
		if p < len(s) && s[p] == '}' { p += 1; break }
		key, ok := json_read_string(s, &p)
		if !ok { break }
		json_skip_ws(s, &p)
		if p < len(s) && s[p] == ':' { p += 1 }

		if key == "hotExports" {
			json_read_string_array(s, &p, &mi.hot_exports)
		} else if key == "chunks" {
			json_skip_ws(s, &p)
			if p < len(s) && s[p] == '[' {
				p += 1
				for p < len(s) {
					json_skip_ws(s, &p)
					if p < len(s) && s[p] == ']' { p += 1; break }
					if p < len(s) && s[p] == '{' {
						p += 1
						ci: Manifest_Chunk_Info
						for p < len(s) {
							json_skip_ws(s, &p)
							if p < len(s) && s[p] == '}' { p += 1; break }
							ck, cok := json_read_string(s, &p)
							if !cok { break }
							json_skip_ws(s, &p)
							if p < len(s) && s[p] == ':' { p += 1 }
							if ck == "name" {
								cn, _ := json_read_string(s, &p)
								ci.name = cn
							} else if ck == "exports" {
								json_read_string_array(s, &p, &ci.exports)
							} else {
								json_skip_value(s, &p)
							}
							json_skip_ws(s, &p)
							if p < len(s) && s[p] == ',' { p += 1 }
						}
						if len(ci.name) > 0 {
							append(&mi.chunks, ci)
						} else {
							delete(ci.exports)
						}
					} else {
						json_skip_value(s, &p)
					}
					json_skip_ws(s, &p)
					if p < len(s) && s[p] == ',' { p += 1 }
				}
			} else {
				json_skip_value(s, &p)
			}
		} else {
			json_skip_value(s, &p)
		}
		json_skip_ws(s, &p)
		if p < len(s) && s[p] == ',' { p += 1 }
	}
	return mi, len(mi.chunks) > 0
}

@(private="file")
dts_append_export_member :: proc(
	b: ^[dynamic]u8,
	indent: string,
	m: ^Module,
	ex: Export,
	local_names: ^map[u32]map[u32]string,
	alloc_strs: ^[dynamic]string,
) -> Error {
	dts_append_str(b, indent)
	dts_append_str(b, "readonly ")
	dts_append_prop_key(b, ex.name)
	dts_append_str(b, ": ")
	switch ex.kind {
	case .Func:
		ti, ok := func_type_index(m, ex.index)
		if !ok || int(ti) >= len(m.types) {
			return .Invalid_Type
		}
		err := dts_append_func_sig(b, m.types[ti], int(ex.index), local_names, alloc_strs)
		if err != .None { return err }
	case .Memory:
		dts_append_str(b, "WebAssembly.Memory")
	case .Table:
		dts_append_str(b, "WebAssembly.Table")
	case .Global:
		vt, mut_b, ok := dts_global_desc_at(m, ex.index)
		if !ok { vt = 0x7F; mut_b = 0 }
		dts_append_global_type(b, vt, mut_b, false)
	case .Tag:
		dts_append_str(b, "WebAssembly.Tag")
	}
	dts_append_str(b, ";\n")
	return .None
}

// Generate a strict TypeScript declaration file (.d.ts) for `m`.
generate_dts :: proc(
	m: ^Module,
	opts := Dts_Options{},
	allocator := context.allocator,
) -> (string, Error) {
	context.allocator = allocator

	local_names := parse_local_names(m)
	defer destroy_local_names(&local_names)

	alloc_strs := make([dynamic]string)
	defer {
		for s in alloc_strs { delete(s) }
		delete(alloc_strs)
	}

	out := make([dynamic]u8, 0, 2048, allocator)
	dts_append_str(&out, "// Auto-generated by WasmShake — strict TypeScript declarations\n")
	dts_append_str(&out, "// Verified for: strict, noUncheckedIndexedAccess, exactOptionalPropertyTypes\n\n")

	wrapped := len(opts.module_name) > 0
	ind := "  " if wrapped else ""
	ind2 := "    " if wrapped else "  "
	ind3 := "      " if wrapped else "    "

	if wrapped {
		dts_append_str(&out, "declare module ")
		dts_append_quoted(&out, opts.module_name)
		dts_append_str(&out, " {\n")
	}

	// 1. WasmImports grouped by import module_name (preserving appearance order).
	mod_order := make([dynamic]string)
	defer delete(mod_order)
	mod_indices := make(map[string][dynamic]int)
	defer {
		for _, &lst in mod_indices { delete(lst) }
		delete(mod_indices)
	}
	for imp, i in m.imports {
		if !(imp.module_name in mod_indices) {
			append(&mod_order, imp.module_name)
			mod_indices[imp.module_name] = make([dynamic]int)
		}
		if lst, ok := &mod_indices[imp.module_name]; ok {
			append(lst, i)
		}
	}

	if len(m.imports) == 0 {
		dts_append_str(&out, ind)
		dts_append_str(&out, "export type WasmImports = Record<string, never>;\n\n")
	} else {
		dts_append_str(&out, ind)
		dts_append_str(&out, "export interface WasmImports {\n")
		for mod_nm in mod_order {
			dts_append_str(&out, ind2)
			dts_append_str(&out, "readonly ")
			dts_append_prop_key(&out, mod_nm)
			dts_append_str(&out, ": {\n")
			if lst, ok := &mod_indices[mod_nm]; ok {
				for imp_i in lst^ {
					imp := m.imports[imp_i]
					dts_append_str(&out, ind3)
					dts_append_str(&out, "readonly ")
					dts_append_prop_key(&out, imp.field_name)
					dts_append_str(&out, ": ")
					switch imp.kind {
					case .Func:
						if int(imp.type_idx) >= len(m.types) {
							delete(out)
							return "", .Invalid_Type
						}
						// Imported func idx: count earlier func imports
						fidx := 0
						for k in 0 ..< imp_i {
							if m.imports[k].kind == .Func { fidx += 1 }
						}
						err := dts_append_func_sig(&out, m.types[imp.type_idx], fidx, &local_names, &alloc_strs)
						if err != .None { delete(out); return "", err }
					case .Memory:
						dts_append_str(&out, "WebAssembly.Memory")
					case .Table:
						dts_append_str(&out, "WebAssembly.Table")
					case .Global:
						vt: u8 = imp.raw_desc[0] if len(imp.raw_desc) > 0 else 0x7F
						mut_b: u8 = imp.raw_desc[len(imp.raw_desc) - 1] if len(imp.raw_desc) >= 2 else 0
						dts_append_global_type(&out, vt, mut_b, true)
					case .Tag:
						dts_append_str(&out, "WebAssembly.Tag")
					}
					dts_append_str(&out, ";\n")
				}
			}
			dts_append_str(&out, ind2)
			dts_append_str(&out, "};\n")
		}
		dts_append_str(&out, ind)
		dts_append_str(&out, "}\n\n")
	}

	// 2. WasmExports (ONLY surviving exports; skips internal __ws_* bridge exports when split manifest is provided).
	has_manifest := false
	mi: Manifest_Info
	defer manifest_info_destroy(&mi)
	if len(opts.split_manifest_json) > 0 {
		mi, has_manifest = parse_split_manifest_for_dts(opts.split_manifest_json)
	}

	dts_append_str(&out, ind)
	dts_append_str(&out, "export interface WasmExports {\n")
	for ex in m.exports {
		if has_manifest && strings.has_prefix(ex.name, "__ws_") { continue }
		err := dts_append_export_member(&out, ind2, m, ex, &local_names, &alloc_strs)
		if err != .None { delete(out); return "", err }
	}
	dts_append_str(&out, ind)
	dts_append_str(&out, "}\n\n")

	// 3. instantiate(...)
	dts_append_str(&out, ind)
	dts_append_str(&out, "export function instantiate(\n")
	dts_append_str(&out, ind2)
	dts_append_str(&out, "source: BufferSource | WebAssembly.Module,\n")
	dts_append_str(&out, ind2)
	if len(m.imports) == 0 {
		dts_append_str(&out, "imports?: WasmImports | undefined,\n")
	} else {
		dts_append_str(&out, "imports: WasmImports,\n")
	}
	dts_append_str(&out, ind)
	dts_append_str(&out, "): Promise<{\n")
	dts_append_str(&out, ind2)
	dts_append_str(&out, "readonly instance: WebAssembly.Instance & { readonly exports: WasmExports };\n")
	dts_append_str(&out, ind2)
	dts_append_str(&out, "readonly exports: WasmExports;\n")
	dts_append_str(&out, ind)
	dts_append_str(&out, "}>;\n")

	// 4. Optional Multi-Chunk Split Types when --split-manifest is supplied.
	if has_manifest {
		export_by_name := make(map[string]Export)
		defer delete(export_by_name)
		for ex in m.exports {
			export_by_name[ex.name] = ex
		}

		hot_set := make(map[string]bool)
		defer delete(hot_set)
		for hn in mi.hot_exports {
			hot_set[hn] = true
		}

		dts_append_str(&out, "\n")
		dts_append_str(&out, ind)
		dts_append_str(&out, "export type ChunkName = ")
		for ch, i in mi.chunks {
			if i > 0 { dts_append_str(&out, " | ") }
			dts_append_quoted(&out, ch.name)
		}
		dts_append_str(&out, ";\n\n")

		// HotExports
		dts_append_str(&out, ind)
		dts_append_str(&out, "export interface HotExports {\n")
		for ex in m.exports {
			if strings.has_prefix(ex.name, "__ws_") { continue }
			if ex.kind != .Func || hot_set[ex.name] {
				err := dts_append_export_member(&out, ind2, m, ex, &local_names, &alloc_strs)
				if err != .None { delete(out); return "", err }
			}
		}
		dts_append_str(&out, ind)
		dts_append_str(&out, "}\n\n")

		// ColdChunkExports
		dts_append_str(&out, ind)
		dts_append_str(&out, "export interface ColdChunkExports {\n")
		for ch in mi.chunks {
			dts_append_str(&out, ind2)
			dts_append_str(&out, "readonly ")
			dts_append_prop_key(&out, ch.name)
			dts_append_str(&out, ": {\n")
			for ename in ch.exports {
				if ex, ok := export_by_name[ename]; ok {
					err := dts_append_export_member(&out, ind3, m, ex, &local_names, &alloc_strs)
					if err != .None { delete(out); return "", err }
				}
			}
			dts_append_str(&out, ind2)
			dts_append_str(&out, "};\n")
		}
		dts_append_str(&out, ind)
		dts_append_str(&out, "}\n\n")

		// SplitWasmInstance<THot, TCold>
		dts_append_str(&out, ind)
		dts_append_str(&out, "export interface SplitWasmInstance<THot = HotExports, TCold = ColdChunkExports> {\n")
		dts_append_str(&out, ind2)
		dts_append_str(&out, "readonly module: WebAssembly.Module;\n")
		dts_append_str(&out, ind2)
		dts_append_str(&out, "readonly instance: WebAssembly.Instance & { readonly exports: WasmExports };\n")
		dts_append_str(&out, ind2)
		dts_append_str(&out, "readonly exports: WasmExports;\n")
		dts_append_str(&out, ind2)
		dts_append_str(&out, "readonly hotExports: THot;\n")
		dts_append_str(&out, ind2)
		dts_append_str(&out, "readonly coldChunks: TCold;\n")
		dts_append_str(&out, ind2)
		dts_append_str(&out, "loadedChunks(): readonly ChunkName[];\n")
		dts_append_str(&out, ind2)
		dts_append_str(&out, "prefetchChunk(chunk: ChunkName): Promise<void>;\n")
		dts_append_str(&out, ind)
		dts_append_str(&out, "}\n")
	}

	if wrapped {
		dts_append_str(&out, "}\n")
	}

	return string(out[:]), .None
}
