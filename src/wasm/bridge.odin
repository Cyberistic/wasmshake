package wasm

// Frontier 3 (v0.7.0): Zero-Copy Typed-Array Bridge Synthesizer (`wasmshake bridge`).
//
// Generates a minimal, zero-dependency ESM wrapper (`<bridge.mjs>`) + matching strict
// TypeScript declarations (`<bridge.d.ts>`) around any `.wasm` binary:
//   - Cached typed-array views (`u8()`, `i32()`, `u32()`, `f32()`, `f64()`) that refresh
//     automatically if `memory.buffer` detaches after `memory.grow`
//   - Zero-copy slice helpers (`writeBytes`, `readBytes`, `writeUtf8`, `readUtf8`,
//     `writeF32`, `readF32`)
//   - Auto-wired allocator helpers (`alloc`, `free`, `allocBytes`, `allocUtf8`, `allocF32`)
//     when `malloc`/`free`/`__wbindgen_malloc`/`__wbindgen_free`/`*_alloc` exports are present
//   - Strongly-typed exported function passthroughs matching `wasmshake dts`

import "core:strings"

Bridge_Options :: struct {
	wasm_path: string, // optional relative path for default `instantiate()` loader
}

Bridge_Report :: struct {
	orig_bytes:       int,
	out_mjs_bytes:    int,
	out_dts_bytes:    int,
	has_memory:       bool,
	memory_export:    string,
	alloc_export:     string,
	alloc_arity:      int,
	free_export:      string,
	free_arity:       int,
	ptr_exports:      int,
	func_passthroughs: int,
}

@(private="file")
br_str :: proc(b: ^[dynamic]u8, s: string) {
	append(b, ..transmute([]u8)s)
}

@(private="file")
br_quoted :: proc(b: ^[dynamic]u8, s: string) {
	append(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':  br_str(b, `\"`)
		case '\\': br_str(b, `\\`)
		case '\n': br_str(b, `\n`)
		case '\r': br_str(b, `\r`)
		case '\t': br_str(b, `\t`)
		case:      append(b, ch)
		}
	}
	append(b, '"')
}

@(private="file")
br_is_ident_start :: proc(ch: u8) -> bool {
	return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_' || ch == '$'
}

@(private="file")
br_is_ident_char :: proc(ch: u8) -> bool {
	return br_is_ident_start(ch) || (ch >= '0' && ch <= '9')
}

@(private="file")
br_is_valid_ident :: proc(s: string) -> bool {
	if len(s) == 0 || !br_is_ident_start(s[0]) { return false }
	for i in 1 ..< len(s) {
		if !br_is_ident_char(s[i]) { return false }
	}
	return true
}

@(private="file")
br_is_reserved_helper :: proc(name: string) -> bool {
	switch name {
	case "instance", "exports", "memory",
	     "u8", "i32", "u32", "f32", "f64",
	     "writeBytes", "readBytes", "writeUtf8", "readUtf8", "writeF32", "readF32",
	     "alloc", "free", "allocBytes", "allocUtf8", "allocF32",
	     "constructor", "prototype", "__proto__":
		return true
	}
	return false
}

@(private="file")
br_func_arity :: proc(m: ^Module, fidx: u32) -> (n_params: int, n_results: int, all_i32_params: bool, res_is_i32: bool, ok: bool) {
	ti, found := func_type_index(m, fidx)
	if !found || int(ti) >= len(m.types) { return 0, 0, false, false, false }
	ft := m.types[ti]
	all_i32 := true
	for p in ft.params {
		if p != 0x7F { all_i32 = false; break }
	}
	r_i32 := len(ft.results) == 1 && ft.results[0] == 0x7F
	return len(ft.params), len(ft.results), all_i32, r_i32, true
}

@(private="file")
detect_bridge_exports :: proc(m: ^Module, rep: ^Bridge_Report) {
	// 1. Memory export.
	for ex in m.exports {
		if ex.kind == .Memory {
			if !rep.has_memory || ex.name == "memory" {
				rep.has_memory = true
				rep.memory_export = ex.name
			}
		}
	}

	// 2. Allocator & free export detection (priority order).
	alloc_prio := 99
	free_prio := 99
	for ex in m.exports {
		if ex.kind != .Func { continue }
		np, nr, all_i32, r_i32, ok := br_func_arity(m, ex.index)
		if !ok { continue }

		if np == 0 && r_i32 && (strings.has_suffix(ex.name, "_ptr") || ex.name == "ptr") {
			rep.ptr_exports += 1
		}

		// Allocator candidates: (i32) -> i32 or (i32, i32) -> i32
		if all_i32 && r_i32 && (np == 1 || np == 2) {
			prio := 99
			if ex.name == "malloc" { prio = 1 }
			else if ex.name == "__wbindgen_malloc" { prio = 2 }
			else if ex.name == "alloc" { prio = 3 }
			else if strings.has_suffix(ex.name, "_alloc") || strings.has_suffix(ex.name, "_malloc") || strings.contains(ex.name, "_alloc_") { prio = 4 }
			if prio < alloc_prio {
				alloc_prio = prio
				rep.alloc_export = ex.name
				rep.alloc_arity = np
			}
		}

		// Free candidates: (i32) -> () or (i32, i32) -> () or (i32, i32, i32) -> ()
		if all_i32 && nr == 0 && (np >= 1 && np <= 3) {
			prio := 99
			if ex.name == "free" { prio = 1 }
			else if ex.name == "__wbindgen_free" { prio = 2 }
			else if ex.name == "dealloc" { prio = 3 }
			else if strings.has_suffix(ex.name, "_free") || strings.has_suffix(ex.name, "_dealloc") { prio = 4 }
			if prio < free_prio {
				free_prio = prio
				rep.free_export = ex.name
				rep.free_arity = np
			}
		}
	}
}

generate_bridge :: proc(
	m: ^Module,
	opts := Bridge_Options{},
	allocator := context.allocator,
) -> (mjs_out: string, dts_out: string, rep: Bridge_Report, err: Error) {
	context.allocator = allocator
	rep = Bridge_Report{orig_bytes = m.total_bytes}
	detect_bridge_exports(m, &rep)

	// =========================================================================
	// 1. Generate ESM Bridge (`<bridge.mjs>`)
	// =========================================================================
	js := make([dynamic]u8, 0, 4096, allocator)
	br_str(&js, "// Auto-generated by WasmShake bridge — Zero-Copy Typed-Array Wasm Bridge\n\n")
	if rep.has_memory {
		br_str(&js, "const _enc = new TextEncoder();\n")
		br_str(&js, "const _dec = new TextDecoder();\n\n")
	}

	br_str(&js, "export function wrapInstance(instance) {\n")
	br_str(&js, "  const exports = instance.exports;\n")

	if rep.has_memory {
		br_str(&js, "  const memory = exports["); br_quoted(&js, rep.memory_export); br_str(&js, "];\n")
		br_str(&js, `  let _buf = null;
  let _u8 = null;
  let _i32 = null;
  let _u32 = null;
  let _f32 = null;
  let _f64 = null;

  function _sync() {
    const b = memory.buffer;
    if (b !== _buf) {
      _buf = b;
      _u8 = new Uint8Array(b);
      _i32 = new Int32Array(b);
      _u32 = new Uint32Array(b);
      _f32 = new Float32Array(b);
      _f64 = new Float64Array(b);
    }
  }

  function u8() { _sync(); return _u8; }
  function i32() { _sync(); return _i32; }
  function u32() { _sync(); return _u32; }
  function f32() { _sync(); return _f32; }
  function f64() { _sync(); return _f64; }

  function writeBytes(ptr, data) {
    const src = data instanceof Uint8Array ? data : new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
    u8().set(src, ptr >>> 0);
    return src.byteLength;
  }

  function readBytes(ptr, len) {
    const p = ptr >>> 0;
    return u8().subarray(p, p + (len >>> 0));
  }

  function writeUtf8(ptr, text, maxBytes) {
    const p = ptr >>> 0;
    const view = maxBytes === undefined ? u8().subarray(p) : u8().subarray(p, p + (maxBytes >>> 0));
    const { written } = _enc.encodeInto(text, view);
    return written;
  }

  function readUtf8(ptr, len) {
    const p = ptr >>> 0;
    return _dec.decode(u8().subarray(p, p + (len >>> 0)));
  }

  function writeF32(ptr, data) {
    const idx = (ptr >>> 0) >>> 2;
    f32().set(data, idx);
    return data.length;
  }

  function readF32(ptr, count) {
    const idx = (ptr >>> 0) >>> 2;
    return f32().subarray(idx, idx + (count >>> 0));
  }
`)

		if len(rep.alloc_export) > 0 {
			br_str(&js, "\n  function alloc(size, align = 1) {\n")
			if rep.alloc_arity == 2 {
				br_str(&js, "    return exports["); br_quoted(&js, rep.alloc_export); br_str(&js, "](size | 0, align | 0) >>> 0;\n")
			} else {
				br_str(&js, "    void align;\n")
				br_str(&js, "    return exports["); br_quoted(&js, rep.alloc_export); br_str(&js, "](size | 0) >>> 0;\n")
			}
			br_str(&js, "  }\n")

			br_str(&js, "  function free(ptr, size = 0, align = 1) {\n")
			if len(rep.free_export) > 0 {
				if rep.free_arity == 3 {
					br_str(&js, "    exports["); br_quoted(&js, rep.free_export); br_str(&js, "](ptr | 0, size | 0, align | 0);\n")
				} else if rep.free_arity == 2 {
					br_str(&js, "    void align;\n")
					br_str(&js, "    exports["); br_quoted(&js, rep.free_export); br_str(&js, "](ptr | 0, size | 0);\n")
				} else {
					br_str(&js, "    void size; void align;\n")
					br_str(&js, "    exports["); br_quoted(&js, rep.free_export); br_str(&js, "](ptr | 0);\n")
				}
			} else {
				br_str(&js, "    void ptr; void size; void align;\n")
			}
			br_str(&js, "  }\n")

			br_str(&js, `  function allocBytes(data) {
    const src = data instanceof Uint8Array ? data : new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
    const ptr = alloc(src.byteLength, 1);
    writeBytes(ptr, src);
    return { ptr, len: src.byteLength, free: () => free(ptr, src.byteLength, 1) };
  }
  function allocUtf8(text) {
    const encoded = _enc.encode(text);
    const ptr = alloc(encoded.byteLength, 1);
    writeBytes(ptr, encoded);
    return { ptr, len: encoded.byteLength, free: () => free(ptr, encoded.byteLength, 1) };
  }
  function allocF32(data) {
    const byteLength = data.length * 4;
    const ptr = alloc(byteLength, 4);
    writeF32(ptr, data);
    return { ptr, count: data.length, byteLength, free: () => free(ptr, byteLength, 4) };
  }
`)
		}
	}

	br_str(&js, "\n  return {\n")
	br_str(&js, "    instance,\n")
	br_str(&js, "    exports,\n")
	if rep.has_memory {
		br_str(&js, "    memory,\n")
		br_str(&js, "    u8,\n    i32,\n    u32,\n    f32,\n    f64,\n")
		br_str(&js, "    writeBytes,\n    readBytes,\n    writeUtf8,\n    readUtf8,\n    writeF32,\n    readF32,\n")
		if len(rep.alloc_export) > 0 {
			br_str(&js, "    alloc,\n    free,\n    allocBytes,\n    allocUtf8,\n    allocF32,\n")
		}
	}

	for ex in m.exports {
		if ex.kind != .Func { continue }
		if br_is_reserved_helper(ex.name) { continue }
		rep.func_passthroughs += 1
		br_str(&js, "    ")
		if br_is_valid_ident(ex.name) {
			br_str(&js, ex.name)
		} else {
			br_quoted(&js, ex.name)
		}
		br_str(&js, ": exports["); br_quoted(&js, ex.name); br_str(&js, "],\n")
	}
	br_str(&js, "  };\n}\n\n")

	// instantiate() loader supporting BufferSource, WebAssembly.Module, URL, or default relative wasm_path.
	if len(opts.wasm_path) > 0 {
		br_str(&js, "export const DEFAULT_WASM_URL = new URL("); br_quoted(&js, opts.wasm_path); br_str(&js, ", import.meta.url);\n\n")
	}
	br_str(&js, "async function _loadBytes(source) {\n")
	br_str(&js, "  if (source instanceof WebAssembly.Module) return source;\n")
	br_str(&js, "  if (ArrayBuffer.isView(source) || source instanceof ArrayBuffer) return source;\n")
	br_str(&js, "  const url = source instanceof URL ? source : new URL(String(source), import.meta.url);\n")
	br_str(&js, `  if (url.protocol === "file:") {
    const fs = await import("node:fs/promises");
    return fs.readFile(url);
  }
  const resp = await fetch(url);
  if (!resp.ok) throw new Error("Failed to fetch Wasm module: " + resp.status);
  return resp.arrayBuffer();
}

export async function instantiate(source`)
	if len(opts.wasm_path) > 0 {
		br_str(&js, " = DEFAULT_WASM_URL")
	}
	br_str(&js, `, imports = {}) {
  const raw = await _loadBytes(source);
  const inst = raw instanceof WebAssembly.Module
    ? await WebAssembly.instantiate(raw, imports)
    : (await WebAssembly.instantiate(raw, imports)).instance;
  return wrapInstance(inst);
}
`)

	// =========================================================================
	// 2. Generate Matching Strict `.d.ts` (`<bridge.d.ts>`)
	// =========================================================================
	base_dts, derr := generate_dts(m, Dts_Options{}, allocator)
	if derr != .None {
		delete(js)
		return "", "", rep, derr
	}
	defer delete(base_dts)

	dts := make([dynamic]u8, 0, len(base_dts) + 1536, allocator)
	br_str(&dts, "// Auto-generated by WasmShake bridge — strict TypeScript declarations\n")
	br_str(&dts, "// Verified for: strict, noUncheckedIndexedAccess, exactOptionalPropertyTypes\n\n")

	cut := strings.index(base_dts, "export function instantiate(")
	body := base_dts[:cut] if cut >= 0 else base_dts
	if idx := strings.index(body, "export "); idx >= 0 {
		body = body[idx:]
	}
	br_str(&dts, body)

	if rep.has_memory && len(rep.alloc_export) > 0 {
		br_str(&dts, `export interface OwnedSlice {
  readonly ptr: number;
  readonly len: number;
  free(): void;
}

export interface OwnedF32Slice {
  readonly ptr: number;
  readonly count: number;
  readonly byteLength: number;
  free(): void;
}

`)
	}

	br_str(&dts, "export interface WasmBridge {\n")
	br_str(&dts, "  readonly instance: WebAssembly.Instance & { readonly exports: WasmExports };\n")
	br_str(&dts, "  readonly exports: WasmExports;\n")
	if rep.has_memory {
		br_str(&dts, `  readonly memory: WebAssembly.Memory;
  u8(): Uint8Array;
  i32(): Int32Array;
  u32(): Uint32Array;
  f32(): Float32Array;
  f64(): Float64Array;
  writeBytes(ptr: number, data: ArrayBufferView): number;
  readBytes(ptr: number, len: number): Uint8Array;
  writeUtf8(ptr: number, text: string, maxBytes?: number | undefined): number;
  readUtf8(ptr: number, len: number): string;
  writeF32(ptr: number, data: ArrayLike<number>): number;
  readF32(ptr: number, count: number): Float32Array;
`)
		if len(rep.alloc_export) > 0 {
			br_str(&dts, `  alloc(size: number, align?: number | undefined): number;
  free(ptr: number, size?: number | undefined, align?: number | undefined): void;
  allocBytes(data: ArrayBufferView): OwnedSlice;
  allocUtf8(text: string): OwnedSlice;
  allocF32(data: ArrayLike<number>): OwnedF32Slice;
`)
		}
	}

	// Strongly-typed function passthroughs referencing WasmExports["name"] for 100% exact parity!
	for ex in m.exports {
		if ex.kind != .Func { continue }
		if br_is_reserved_helper(ex.name) { continue }
		br_str(&dts, "  readonly ")
		if br_is_valid_ident(ex.name) {
			br_str(&dts, ex.name)
		} else {
			br_quoted(&dts, ex.name)
		}
		br_str(&dts, ": WasmExports["); br_quoted(&dts, ex.name); br_str(&dts, "];\n")
	}
	br_str(&dts, "}\n\n")

	if len(opts.wasm_path) > 0 {
		br_str(&dts, "export declare const DEFAULT_WASM_URL: URL;\n\n")
	}
	br_str(&dts, "export function wrapInstance(instance: WebAssembly.Instance): WasmBridge;\n\n")
	br_str(&dts, "export function instantiate(\n")
	if len(opts.wasm_path) > 0 && len(m.imports) == 0 {
		br_str(&dts, "  source?: BufferSource | WebAssembly.Module | URL | string | undefined,\n")
	} else if len(opts.wasm_path) > 0 {
		br_str(&dts, "  source: BufferSource | WebAssembly.Module | URL | string | undefined,\n")
	} else {
		br_str(&dts, "  source: BufferSource | WebAssembly.Module | URL | string,\n")
	}
	if len(m.imports) == 0 {
		br_str(&dts, "  imports?: WasmImports | undefined,\n")
	} else {
		br_str(&dts, "  imports: WasmImports,\n")
	}
	br_str(&dts, "): Promise<WasmBridge>;\n")

	rep.out_mjs_bytes = len(js)
	rep.out_dts_bytes = len(dts)
	return string(js[:]), string(dts[:]), rep, .None
}
