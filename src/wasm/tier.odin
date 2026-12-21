package wasm

// Frontier 1 (v0.8.0): Multi-Target Adaptive Tiering (`wasmshake tier`).
//
// From a single `.wasm` binary, emits a complete zero-dependency adaptive bundle:
//   1. `app.wasm`             — shaken + --opt + --icf=safe + --trim-data-zeros + --reorder-funcs
//                               (+ --defrag-relocs when linking/reloc sections are present)
//   2. `app.csp.mjs`          — zero-Wasm synchronous pure-JS fallback (when MVP-compatible; skipped
//                               cleanly with reason in manifest if SIMD/EH/multi-memory-only)
//   3. `app.<gpu_func>.wgsl`  — WebGPU compute shader (when --gpu-func is supplied and liftable)
//   4. `loader.mjs` + `loader.d.ts` — tiny (~1.5 KB) zero-dep adaptive loader detecting
//                               `navigator.gpu` / `WebAssembly` / strict-CSP at runtime and returning
//                               a strictly typed unified handle `{ tier, exports, ... }`
//   5. `manifest.json`        — machine-readable tier bundle manifest

import "core:strings"

Tier_Options :: struct {
	exports:              []string,
	gpu_func:             string,
	closed_tables:        bool,
	strip_custom:         bool,
	has_profile:          bool,
	profile_hot_defs:     []bool,
	profile_data_min:     u32,
	profile_data_block:   u32,
	profile_hot_data:     []bool,
	profile_min_blk_func: int,
	profile_min_blk_arm:  int,
	profile_hot_blocks:   []bool,
	has_mem_hwm:          bool,
	profile_mem_hwm:      u32,
}

Tier_Report :: struct {
	orig_bytes:       int,
	wasm_bytes:       int,
	csp_js_bytes:     int,
	wgsl_bytes:       int,
	loader_mjs_bytes: int,
	loader_dts_bytes: int,
	has_csp_js:       bool,
	has_webgpu:       bool,
	relocs_defragged: bool,
	orig_funcs:       int,
	kept_funcs:       int,
	kept_exports:     int,
}

Tier_Output :: struct {
	wasm_bytes:    []u8,
	csp_js:        string,
	csp_skipped:   bool,
	csp_reason:    string,
	wgsl:          string,
	wgsl_file:     string,
	gpu_skipped:   bool,
	gpu_reason:    string,
	loader_mjs:    string,
	loader_dts:    string,
	manifest_json: string,
	report:        Tier_Report,
}

tier_output_destroy :: proc(o: ^Tier_Output) {
	delete(o.wasm_bytes)
	delete(o.csp_js)
	delete(o.csp_reason)
	delete(o.wgsl)
	delete(o.wgsl_file)
	delete(o.gpu_reason)
	delete(o.loader_mjs)
	delete(o.loader_dts)
	delete(o.manifest_json)
	o^ = {}
}

@(private="file")
tr_str :: proc(b: ^[dynamic]u8, s: string) {
	append(b, ..transmute([]u8)s)
}

@(private="file")
tr_int :: proc(b: ^[dynamic]u8, v: int) {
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
tr_quoted :: proc(b: ^[dynamic]u8, s: string) {
	append(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':  tr_str(b, `\"`)
		case '\\': tr_str(b, `\\`)
		case '\n': tr_str(b, `\n`)
		case '\r': tr_str(b, `\r`)
		case '\t': tr_str(b, `\t`)
		case:      append(b, ch)
		}
	}
	append(b, '"')
}

@(private="file")
has_linking_relocs :: proc(m: ^Module) -> bool {
	has_linking := false
	has_reloc := false
	for c in m.customs {
		if c.name == "linking" { has_linking = true }
		if c.name == "reloc.CODE" || c.name == "reloc.DATA" { has_reloc = true }
	}
	return has_linking && has_reloc
}

@(private="file")
sanitize_wgsl_filename :: proc(func_name: string, allocator := context.allocator) -> string {
	b := make([dynamic]u8, 0, len(func_name) + 12, allocator)
	tr_str(&b, "app.")
	for i in 0 ..< len(func_name) {
		ch := func_name[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-' {
			append(&b, ch)
		} else {
			append(&b, '_')
		}
	}
	tr_str(&b, ".wgsl")
	return string(b[:])
}

@(private="file")
generate_tier_loader_mjs :: proc(has_csp: bool, gpu_func: string, wgsl_file: string, allocator := context.allocator) -> string {
	b := make([dynamic]u8, 0, 1600, allocator)
	tr_str(&b, "// WasmShake adaptive tier loader (WebGPU -> Wasm -> JS-CSP)\nconst C=")
	tr_str(&b, "1" if has_csp else "0")
	tr_str(&b, ",G=")
	tr_quoted(&b, gpu_func)
	tr_str(&b, ",F=")
	tr_quoted(&b, wgsl_file)
	tr_str(&b, ";\n")

	tr_str(&b, `async function rd(p,bin){
if(typeof process<"u"&&process.versions?.node){const{readFile}=await import("node:fs/promises");const b=await readFile(typeof p=="string"&&!/^(\.|file:)/.test(p)?p:new URL(p,import.meta.url));return bin?b:b.toString("utf8");}
const r=await fetch(new URL(p,import.meta.url));if(!r.ok)throw Error("fetch "+p+": "+r.status);return bin?r.arrayBuffer():r.text();
}
async function mkW(imp,src){
const W=globalThis.WebAssembly;if(!W?.instantiate)return null;
try{
if(src instanceof W.Module){const i=await W.instantiate(src,imp);return{instance:i,exports:i.exports};}
const b=src===void 0?await rd("./app.wasm",1):typeof src=="string"||src instanceof URL?await rd(src,1):src;
const r=await W.instantiate(b,imp),i=r.instance??r;return{instance:i,exports:i.exports};
}catch{return null;}
}
const mkC=async imp=>C?{exports:(await import("./app.csp.mjs")).createInstance(imp).exports}:null;
async function mkG(){
const g=G&&typeof navigator<"u"?navigator?.gpu:null;if(!g?.requestAdapter)return null;
try{const a=await g.requestAdapter();return a?{funcName:G,wgslFile:F,wgsl:await rd("./"+F,0),adapter:a,device:await a.requestDevice()}:null;}catch{return null;}
}
export async function load(o){
const{imports:imp={},prefer:p="auto",wasmSource:s}=o??{};
if(p=="js-csp"){const c=await mkC(imp);if(!c)throw Error("JS-CSP unavailable");return{tier:"js-csp",exports:c.exports};}
if(p=="auto"||p=="webgpu"){
const gpu=await mkG();
if(gpu){const h=await mkW(imp,s)??await mkC(imp);if(h)return h.instance?{tier:"webgpu",exports:h.exports,instance:h.instance,gpu}:{tier:"webgpu",exports:h.exports,gpu};}
if(p=="webgpu")throw Error("WebGPU unavailable");
}
const w=await mkW(imp,s);if(w)return{tier:"wasm",exports:w.exports,instance:w.instance};
const c=await mkC(imp);if(c)return{tier:"js-csp",exports:c.exports};
throw Error("No supported tier available");
}
`)
	return string(b[:])
}

@(private="file")
generate_tier_loader_dts :: proc(m: ^Module, allocator := context.allocator) -> (string, Error) {
	base_dts, derr := generate_dts(m, Dts_Options{}, allocator)
	if derr != .None { return "", derr }
	defer delete(base_dts)

	cut := strings.index(base_dts, "export function instantiate(")
	body := base_dts[:cut] if cut >= 0 else base_dts
	if idx := strings.index(body, "export "); idx >= 0 {
		body = body[idx:]
	}
	replaced, was_alloc := strings.replace_all(body, "WebAssembly.Memory", "TierMemory")
	defer if was_alloc { delete(replaced) }

	b := make([dynamic]u8, 0, len(replaced) + 1024, allocator)
	tr_str(&b, "// Auto-generated by WasmShake tier — strict TypeScript declarations\n")
	tr_str(&b, "// Verified for: strict, noUncheckedIndexedAccess, exactOptionalPropertyTypes\n\n")
	tr_str(&b, "export type TierKind = \"webgpu\" | \"wasm\" | \"js-csp\";\n\n")
	tr_str(&b, "export interface TierMemory {\n")
	tr_str(&b, "  readonly buffer: ArrayBuffer;\n")
	tr_str(&b, "  grow(delta: number): number;\n")
	tr_str(&b, "}\n\n")
	tr_str(&b, replaced)
	tr_str(&b, "export interface GpuTierHandle {\n")
	tr_str(&b, "  readonly funcName: string;\n")
	tr_str(&b, "  readonly wgslFile: string;\n")
	tr_str(&b, "  readonly wgsl: string;\n")
	tr_str(&b, "  readonly adapter: unknown;\n")
	tr_str(&b, "  readonly device: unknown;\n")
	tr_str(&b, "}\n\n")
	tr_str(&b, "export interface LoadOptions {\n")
	if len(m.imports) == 0 {
		tr_str(&b, "  readonly imports?: WasmImports | undefined;\n")
	} else {
		tr_str(&b, "  readonly imports: WasmImports;\n")
	}
	tr_str(&b, "  readonly prefer?: \"auto\" | TierKind | undefined;\n")
	tr_str(&b, "  readonly wasmSource?: BufferSource | WebAssembly.Module | URL | string | undefined;\n")
	tr_str(&b, "}\n\n")
	tr_str(&b, "export interface TierHandle {\n")
	tr_str(&b, "  readonly tier: TierKind;\n")
	tr_str(&b, "  readonly exports: WasmExports;\n")
	tr_str(&b, "  readonly instance?: WebAssembly.Instance | undefined;\n")
	tr_str(&b, "  readonly gpu?: GpuTierHandle | undefined;\n")
	tr_str(&b, "}\n\n")
	if len(m.imports) == 0 {
		tr_str(&b, "export function load(options?: LoadOptions | undefined): Promise<TierHandle>;\n")
	} else {
		tr_str(&b, "export function load(options: LoadOptions): Promise<TierHandle>;\n")
	}
	return string(b[:]), .None
}

@(private="file")
generate_tier_manifest :: proc(o: ^Tier_Output, gpu_func: string, allocator := context.allocator) -> string {
	b := make([dynamic]u8, 0, 512, allocator)
	tr_str(&b, "{\n")
	tr_str(&b, `  "version": "0.8.0",` + "\n")
	tr_str(&b, `  "origBytes": `); tr_int(&b, o.report.orig_bytes); tr_str(&b, ",\n")
	tr_str(&b, `  "relocsDefragged": `); tr_str(&b, "true" if o.report.relocs_defragged else "false"); tr_str(&b, ",\n")
	tr_str(&b, `  "origFuncs": `); tr_int(&b, o.report.orig_funcs); tr_str(&b, ",\n")
	tr_str(&b, `  "keptFuncs": `); tr_int(&b, o.report.kept_funcs); tr_str(&b, ",\n")
	tr_str(&b, `  "keptExports": `); tr_int(&b, o.report.kept_exports); tr_str(&b, ",\n")
	tr_str(&b, `  "targets": {` + "\n")
	tr_str(&b, `    "wasm": { "file": "app.wasm", "status": "emitted", "bytes": `); tr_int(&b, o.report.wasm_bytes); tr_str(&b, " },\n")
	if o.report.has_csp_js {
		tr_str(&b, `    "cspJs": { "file": "app.csp.mjs", "status": "emitted", "bytes": `); tr_int(&b, o.report.csp_js_bytes); tr_str(&b, " },\n")
	} else {
		tr_str(&b, `    "cspJs": { "file": null, "status": "skipped", "reason": `); tr_quoted(&b, o.csp_reason); tr_str(&b, " },\n")
	}
	if o.report.has_webgpu {
		tr_str(&b, `    "webgpu": { "file": `); tr_quoted(&b, o.wgsl_file)
		tr_str(&b, `, "func": `); tr_quoted(&b, gpu_func)
		tr_str(&b, `, "status": "emitted", "bytes": `); tr_int(&b, o.report.wgsl_bytes); tr_str(&b, " }\n")
	} else if len(gpu_func) > 0 {
		tr_str(&b, `    "webgpu": { "file": null, "func": `); tr_quoted(&b, gpu_func)
		tr_str(&b, `, "status": "skipped", "reason": `); tr_quoted(&b, o.gpu_reason); tr_str(&b, " }\n")
	} else {
		tr_str(&b, `    "webgpu": { "file": null, "status": "not_requested" }` + "\n")
	}
	tr_str(&b, "  },\n")
	tr_str(&b, `  "loader": { "mjs": "loader.mjs", "mjsBytes": `); tr_int(&b, o.report.loader_mjs_bytes)
	tr_str(&b, `, "dts": "loader.d.ts", "dtsBytes": `); tr_int(&b, o.report.loader_dts_bytes); tr_str(&b, " }\n")
	tr_str(&b, "}\n")
	return string(b[:])
}

tier_module :: proc(
	m: ^Module,
	opts := Tier_Options{},
	allocator := context.allocator,
) -> (out: Tier_Output, err: Error) {
	out.report.orig_bytes = m.total_bytes
	out.report.orig_funcs = len(m.codes)

	// Step 1: Produce optimized app.wasm (+ reloc defrag if relocs present).
	sopts := Shake_Options{
		exports               = opts.exports,
		prune_indirect_by_sig = true,
		closed_tables         = opts.closed_tables,
		trim_data_zeros       = true,
		icf_mode              = .Safe,
		opt                   = true,
		reorder_funcs         = true,
		strip_custom          = opts.strip_custom,
		keep_memory_export    = true,
		has_profile           = opts.has_profile,
		profile_hot_defs      = opts.profile_hot_defs,
		gc_data_profile       = opts.has_profile && len(opts.profile_hot_data) > 0,
		profile_data_min      = opts.profile_data_min,
		profile_data_block    = opts.profile_data_block,
		profile_hot_data      = opts.profile_hot_data,
		prune_cold_blocks     = opts.has_profile && len(opts.profile_hot_blocks) > 0,
		profile_min_blk_func  = opts.profile_min_blk_func,
		profile_min_blk_arm   = opts.profile_min_blk_arm,
		profile_hot_blocks    = opts.profile_hot_blocks,
	}

	shaken_bytes: []u8
	srep: Shake_Report
	if !opts.has_profile && has_linking_relocs(m) {
		dopts := Defrag_Options{
			defrag_relocs         = true,
			shrink_memory_min     = -1,
			exports               = opts.exports,
			prune_indirect_by_sig = true,
			closed_tables         = opts.closed_tables,
			trim_data_zeros       = true,
			opt                   = true,
			strip_custom          = opts.strip_custom,
		}
		defragged, drep, derr := defrag_module(m, dopts, allocator)
		if derr != .None { return out, derr }
		defer delete(defragged)
		out.report.relocs_defragged = drep.relocs_defragged

		dm, perr := parse_module(defragged)
		if perr != .None { return out, perr }
		defer module_destroy(&dm)

		sopts_post := sopts
		sopts_post.exports = nil // exports already filtered during defrag
		serr: Error
		shaken_bytes, srep, serr = shake_module(&dm, sopts_post, allocator)
		if serr != .None { return out, serr }
	} else {
		serr: Error
		shaken_bytes, srep, serr = shake_module(m, sopts, allocator)
		if serr != .None { return out, serr }
	}

	// Optional HWM memory min-page shrink when profile recorded mem_hwm.
	if opts.has_mem_hwm && opts.profile_mem_hwm > 0 {
		sm, perr := parse_module(shaken_bytes)
		if perr == .None {
			defer module_destroy(&sm)
			shrunk, drep2, derr2 := defrag_module(&sm, Defrag_Options{
				shrink_memory_min = 0,
				has_profile       = true,
				profile_mem_hwm   = opts.profile_mem_hwm,
			}, allocator)
			if derr2 == .None && drep2.mem_min_shrunk {
				delete(shaken_bytes)
				shaken_bytes = shrunk
			} else if derr2 == .None {
				delete(shrunk)
			}
		}
	}

	out.wasm_bytes = shaken_bytes
	out.report.wasm_bytes = len(shaken_bytes)
	out.report.kept_funcs = srep.kept_funcs
	out.report.kept_exports = srep.kept_exports

	// Parse app.wasm so CSP-JS, WebGPU, and loader.d.ts match the emitted binary exactly.
	app_mod, aerr := parse_module(out.wasm_bytes)
	if aerr != .None {
		tier_output_destroy(&out)
		return out, aerr
	}
	defer module_destroy(&app_mod)

	// Step 2: Emit zero-Wasm synchronous pure-JS fallback (`app.csp.mjs`) if MVP-compatible.
	js_str, js_rep, jerr := compile_module_to_js(&app_mod, To_Js_Options{tight_memory = true}, allocator)
	defer to_js_report_destroy(&js_rep)
	if jerr == .None {
		out.csp_js = js_str
		out.report.has_csp_js = true
		out.report.csp_js_bytes = len(js_str)
	} else {
		out.csp_skipped = true
		if len(js_rep.error_msg) > 0 {
			out.csp_reason = strings.clone(js_rep.error_msg, allocator)
		} else {
			out.csp_reason = strings.clone("module uses features unsupported by sync pure-JS compiler (e.g. SIMD/EH/multi-memory)", allocator)
		}
	}

	// Step 3: Emit WebGPU WGSL compute shader when `--gpu-func` is requested and liftable.
	active_gpu_func := ""
	if len(opts.gpu_func) > 0 {
		wgsl_str, ts_str, gpu_rep, gerr := lift_func_to_wgsl(&app_mod, opts.gpu_func, allocator)
		if gerr != .None && !out.report.relocs_defragged {
			gpu_lift_report_destroy(&gpu_rep)
			// Retry on pre-opt input module if --opt reshaped loop structure while keeping export intact.
			wgsl_str, ts_str, gpu_rep, gerr = lift_func_to_wgsl(m, opts.gpu_func, allocator)
		}
		defer gpu_lift_report_destroy(&gpu_rep)
		if gerr == .None {
			delete(ts_str)
			out.wgsl = wgsl_str
			out.wgsl_file = sanitize_wgsl_filename(opts.gpu_func, allocator)
			out.report.has_webgpu = true
			out.report.wgsl_bytes = len(wgsl_str)
			active_gpu_func = opts.gpu_func
		} else {
			out.gpu_skipped = true
			if len(gpu_rep.error_msg) > 0 {
				out.gpu_reason = strings.clone(gpu_rep.error_msg, allocator)
			} else {
				out.gpu_reason = strings.clone("function is not a liftable data-parallel loop kernel", allocator)
			}
		}
	}

	// Step 4: Emit adaptive `loader.mjs` + strict `loader.d.ts` + `manifest.json`.
	out.loader_mjs = generate_tier_loader_mjs(out.report.has_csp_js, active_gpu_func, out.wgsl_file, allocator)
	out.report.loader_mjs_bytes = len(out.loader_mjs)

	dts_str, dts_err := generate_tier_loader_dts(&app_mod, allocator)
	if dts_err != .None {
		tier_output_destroy(&out)
		return out, dts_err
	}
	out.loader_dts = dts_str
	out.report.loader_dts_bytes = len(dts_str)

	out.manifest_json = generate_tier_manifest(&out, opts.gpu_func, allocator)
	return out, .None
}
