package wasm

// Cloudflare Workers Edge Deployment Compiler (`wasmshake edge`).
//
// Chains the full aggressive WasmShake pipeline:
//   1. Optional `preinit` (when `--preinit-snap` is supplied)
//   2. Aggressive `shake` (`--prune-indirect-by-sig --trim-data-zeros --icf=safe
//      --opt --superopt --reorder-funcs --strip-custom`, plus `--gc-data-profile`
//      and `--prune-cold-blocks` when a profile trace is provided)
//   3. `defrag` memory min-page tightening (`--shrink-memory-min=auto`)
//   4. Strict `.d.ts` generation (`shaken.d.ts`)
//   5. Static Cloudflare Workers compatibility contract verification:
//      - Total gzipped `.wasm` + `worker.ts` strictly under `--budget-kb` (default 1024 KiB)
//      - Initial linear memory `memory[0].min` strictly under 128 MiB
//      - Zero runtime `WebAssembly.compile` (uses static `CompiledWasm` module import)
//   6. Emits ready-to-deploy `wrangler.toml`, `shaken.wasm`, `shaken.d.ts`, `worker.ts`,
//      and `edge-manifest.json`.

import "core:encoding/endian"
import "core:hash"
import "core:strings"

CLOUDFLARE_FREE_BUDGET_KB :: 1024
CLOUDFLARE_RAM_LIMIT_BYTES :: 128 * 1024 * 1024 // 128 MiB

Edge_Options :: struct {
	exports:              []string,
	worker_name:          string,
	budget_kb:            int, // default 1024 KiB
	closed_tables:        bool,
	inline_imports:       bool,
	preinit_snap:         []u8,
	preinit_noop:         []string,
	preinit_drop_start:   bool,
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

Edge_Report :: struct {
	orig_bytes:           int,
	shaken_wasm_bytes:    int,
	shaken_wasm_gz_bytes: int,
	worker_ts_bytes:      int,
	worker_ts_gz_bytes:   int,
	total_gz_bytes:       int,
	budget_bytes:         int,
	budget_ok:            bool,
	initial_mem_pages:    u64,
	initial_mem_bytes:    u64,
	ram_ok:               bool,
	orig_funcs:           int,
	kept_funcs:           int,
	kept_exports:         int,
	preinit_applied:      bool,
	superopt_saved_bytes: int,
}

Edge_Output :: struct {
	wasm_bytes:    []u8,
	dts:           string,
	worker_ts:     string,
	wrangler_toml: string,
	manifest_json: string,
	report:        Edge_Report,
	fail_reason:   string,
}

edge_output_destroy :: proc(o: ^Edge_Output) {
	delete(o.wasm_bytes)
	delete(o.dts)
	delete(o.worker_ts)
	delete(o.wrangler_toml)
	delete(o.manifest_json)
	delete(o.fail_reason)
	o^ = {}
}

// --- Compact Pure-Odin RFC 1952 Gzip Encoder (LZ77 + Fixed Huffman DEFLATE, zero deps) ---

@(private="file")
Bit_Writer :: struct {
	buf:   [dynamic]u8,
	acc:   u64,
	nbits: u32,
}

@(private="file")
bw_put :: proc(bw: ^Bit_Writer, val: u32, count: u32) {
	bw.acc |= u64(val) << bw.nbits
	bw.nbits += count
	for bw.nbits >= 8 {
		append(&bw.buf, u8(bw.acc & 0xFF))
		bw.acc >>= 8
		bw.nbits -= 8
	}
}

@(private="file")
bw_put_rev :: proc(bw: ^Bit_Writer, code: u32, count: u32) {
	rev: u32 = 0
	for i in 0 ..< count {
		rev = (rev << 1) | ((code >> i) & 1)
	}
	bw_put(bw, rev, count)
}

@(private="file")
bw_emit_fixed_lit :: proc(bw: ^Bit_Writer, sym: u32) {
	if sym <= 143 {
		bw_put_rev(bw, 0x30 + sym, 8)
	} else if sym <= 255 {
		bw_put_rev(bw, 0x190 + (sym - 144), 9)
	} else if sym <= 279 {
		bw_put_rev(bw, sym - 256, 7)
	} else {
		bw_put_rev(bw, 0xC0 + (sym - 280), 8)
	}
}

@(private="file")
gzip_compress_fixed :: proc(data: []u8, allocator := context.allocator) -> []u8 {
	len_base := [29]u32{
		3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31,
		35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258,
	}
	len_extra := [29]u32{
		0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2,
		3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0,
	}
	dist_base := [30]u32{
		1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193,
		257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
	}
	dist_extra := [30]u32{
		0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6,
		7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13,
	}

	bw: Bit_Writer
	bw.buf = make([dynamic]u8, 0, len(data) / 2 + 64, allocator)
	// RFC 1952 Gzip header (10 bytes)
	append(&bw.buf, 0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF)

	// Single final fixed-Huffman DEFLATE block: BFINAL=1, BTYPE=01
	bw_put(&bw, 1, 1)
	bw_put(&bw, 1, 2)

	HASH_SIZE :: 1 << 14
	HASH_MASK :: HASH_SIZE - 1
	head := make([]int, HASH_SIZE)
	defer delete(head)
	for i in 0 ..< HASH_SIZE { head[i] = -1 }

	n := len(data)
	pos := 0
	for pos < n {
		best_len := 0
		best_dist := 0
		if pos + 3 <= n {
			h := (u32(data[pos]) * 2654435761 ~ u32(data[pos + 1]) * 40503 ~ u32(data[pos + 2]) * 12289) & HASH_MASK
			prev := head[h]
			head[h] = pos
			if prev >= 0 && pos - prev <= 32768 {
				mlen := 0
				max_l := min(258, n - pos)
				for mlen < max_l && data[prev + mlen] == data[pos + mlen] {
					mlen += 1
				}
				if mlen >= 3 {
					best_len = mlen
					best_dist = pos - prev
				}
			}
		}

		if best_len >= 3 {
			// Emit length code (257..285)
			lcode := 28
			for i in 0 ..< 28 {
				if u32(best_len) < len_base[i + 1] { lcode = i; break }
			}
			bw_emit_fixed_lit(&bw, u32(257 + lcode))
			if len_extra[lcode] > 0 {
				bw_put(&bw, u32(best_len) - len_base[lcode], len_extra[lcode])
			}
			// Emit distance code (0..29, 5-bit reversed)
			dcode := 29
			for i in 0 ..< 29 {
				if u32(best_dist) < dist_base[i + 1] { dcode = i; break }
			}
			bw_put_rev(&bw, u32(dcode), 5)
			if dist_extra[dcode] > 0 {
				bw_put(&bw, u32(best_dist) - dist_base[dcode], dist_extra[dcode])
			}
			// Insert skipped positions into hash table for better ratio
			limit := min(pos + best_len, n - 2)
			for p := pos + 1; p < limit; p += 1 {
				h := (u32(data[p]) * 2654435761 ~ u32(data[p + 1]) * 40503 ~ u32(data[p + 2]) * 12289) & HASH_MASK
				head[h] = p
			}
			pos += best_len
		} else {
			bw_emit_fixed_lit(&bw, u32(data[pos]))
			pos += 1
		}
	}

	bw_emit_fixed_lit(&bw, 256) // EOB
	if bw.nbits > 0 {
		append(&bw.buf, u8(bw.acc & 0xFF))
	}

	// RFC 1952 trailer: CRC32 + ISIZE (little-endian)
	crc := hash.crc32(data)
	trailer: [8]u8
	endian.put_u32(trailer[0:4], .Little, crc)
	endian.put_u32(trailer[4:8], .Little, u32(len(data)))
	append(&bw.buf, ..trailer[:])
	return bw.buf[:]
}

@(private="file")
ed_str :: proc(b: ^[dynamic]u8, s: string) {
	append(b, ..transmute([]u8)s)
}

@(private="file")
ed_int :: proc(b: ^[dynamic]u8, v: int) {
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
ed_quoted :: proc(b: ^[dynamic]u8, s: string) {
	append(b, '"')
	for i in 0 ..< len(s) {
		ch := s[i]
		switch ch {
		case '"':  ed_str(b, `\"`)
		case '\\': ed_str(b, `\\`)
		case '\n': ed_str(b, `\n`)
		case:      append(b, ch)
		}
	}
	append(b, '"')
}

@(private="file")
module_initial_mem0_pages :: proc(m: ^Module) -> u64 {
	// Check imported memory[0] first, then defined memory[0].
	for imp in m.imports {
		if imp.kind == .Memory && len(imp.raw_desc) > 0 {
			r := reader_init(imp.raw_desc)
			_, min_p, _, _, err := read_limits(&r)
			if err == .None { return min_p }
			return 0
		}
	}
	if m.has_memory && len(m.memory_raw) > 0 {
		r := reader_init(m.memory_raw)
		cnt, cerr := read_uleb32(&r)
		if cerr == .None && cnt > 0 {
			_, min_p, _, _, err := read_limits(&r)
			if err == .None { return min_p }
		}
	}
	return 0
}

@(private="file")
generate_edge_worker_ts :: proc(m: ^Module, worker_name: string, allocator := context.allocator) -> string {
	b := make([dynamic]u8, 0, 2048, allocator)
	ed_str(&b, "// Auto-generated by WasmShake v0.9.0 `wasmshake edge`\n")
	ed_str(&b, "// Cloudflare Workers Free-Tier compatible: static CompiledWasm import,\n")
	ed_str(&b, "// ZERO runtime Wasm compilation, ZERO Node.js polyfills, caches.default ready.\n\n")
	ed_str(&b, "import wasmModule from './shaken.wasm';\n")
	ed_str(&b, "import type { WasmExports")
	if len(m.imports) > 0 { ed_str(&b, ", WasmImports") }
	ed_str(&b, " } from './shaken';\n\n")

	ed_str(&b, "export interface Env {\n")
	ed_str(&b, "  readonly ALLOWED_ORIGINS?: string;\n")
	ed_str(&b, "}\n\n")
	ed_str(&b, "export interface WorkerExecutionContext {\n")
	ed_str(&b, "  waitUntil(promise: Promise<unknown>): void;\n")
	ed_str(&b, "}\n\n")
	ed_str(&b, "interface EdgeCache {\n")
	ed_str(&b, "  match(req: Request | string): Promise<Response | undefined>;\n")
	ed_str(&b, "  put(req: Request | string, res: Response): Promise<void>;\n")
	ed_str(&b, "}\n\n")
	ed_str(&b, "let cachedInstance: WebAssembly.Instance | null = null;\n\n")
	if len(m.imports) == 0 {
		ed_str(&b, "export async function getWasmExports(): Promise<WasmExports> {\n")
		ed_str(&b, "  if (cachedInstance === null) {\n")
		ed_str(&b, "    cachedInstance = await WebAssembly.instantiate(wasmModule, {});\n")
		ed_str(&b, "  }\n")
		ed_str(&b, "  const inst = cachedInstance;\n")
		ed_str(&b, "  return inst.exports as unknown as WasmExports;\n")
		ed_str(&b, "}\n\n")
	} else {
		ed_str(&b, "export async function getWasmExports(imports: WasmImports): Promise<WasmExports> {\n")
		ed_str(&b, "  if (cachedInstance === null) {\n")
		ed_str(&b, "    cachedInstance = await WebAssembly.instantiate(wasmModule, imports as unknown as WebAssembly.Imports);\n")
		ed_str(&b, "  }\n")
		ed_str(&b, "  const inst = cachedInstance;\n")
		ed_str(&b, "  return inst.exports as unknown as WasmExports;\n")
		ed_str(&b, "}\n\n")
	}

	ed_str(&b, "function getDefaultCache(): EdgeCache | null {\n")
	ed_str(&b, "  const g = globalThis as unknown as { caches?: { default?: EdgeCache } };\n")
	ed_str(&b, "  return g.caches?.default ?? null;\n")
	ed_str(&b, "}\n\n")

	ed_str(&b, "export default {\n")
	ed_str(&b, "  async fetch(request: Request, _env: Env, ctx: WorkerExecutionContext): Promise<Response> {\n")
	ed_str(&b, "    const url = new URL(request.url);\n")
	ed_str(&b, "    if (url.pathname === '/healthz') {\n")
	ed_str(&b, "      return new Response(JSON.stringify({ ok: true, worker: ")
	ed_quoted(&b, worker_name)
	ed_str(&b, ", exports: [")
	for ex, i in m.exports {
		if i > 0 { ed_str(&b, ", ") }
		ed_quoted(&b, ex.name)
	}
	ed_str(&b, "] }), {\n")
	ed_str(&b, "        headers: { 'content-type': 'application/json; charset=utf-8' },\n")
	ed_str(&b, "      });\n")
	ed_str(&b, "    }\n\n")
	ed_str(&b, "    const cache = getDefaultCache();\n")
	ed_str(&b, "    if (cache !== null && request.method === 'GET') {\n")
	ed_str(&b, "      const hit = await cache.match(request);\n")
	ed_str(&b, "      if (hit !== undefined) return hit;\n")
	ed_str(&b, "    }\n\n")
	if len(m.imports) == 0 {
		ed_str(&b, "    const wasm = await getWasmExports();\n")
		ed_str(&b, "    const exportNames = Object.keys(wasm);\n")
	} else {
		ed_str(&b, "    const exportNames: readonly string[] = [")
		for ex, i in m.exports {
			if i > 0 { ed_str(&b, ", ") }
			ed_quoted(&b, ex.name)
		}
		ed_str(&b, "];\n")
	}
	ed_str(&b, "    const resp = new Response(JSON.stringify({ ok: true, worker: ")
	ed_quoted(&b, worker_name)
	ed_str(&b, ", exportCount: exportNames.length }), {\n")
	ed_str(&b, "      headers: {\n")
	ed_str(&b, "        'content-type': 'application/json; charset=utf-8',\n")
	ed_str(&b, "        'cache-control': 'public, max-age=60',\n")
	ed_str(&b, "      },\n")
	ed_str(&b, "    });\n")
	ed_str(&b, "    if (cache !== null && request.method === 'GET') {\n")
	ed_str(&b, "      ctx.waitUntil(cache.put(request, resp.clone()));\n")
	ed_str(&b, "    }\n")
	ed_str(&b, "    return resp;\n")
	ed_str(&b, "  },\n")
	ed_str(&b, "};\n")
	return string(b[:])
}

@(private="file")
generate_edge_wrangler_toml :: proc(worker_name: string, allocator := context.allocator) -> string {
	b := make([dynamic]u8, 0, 256, allocator)
	ed_str(&b, "name = "); ed_quoted(&b, worker_name); ed_str(&b, "\n")
	ed_str(&b, "main = \"worker.ts\"\n")
	ed_str(&b, "compatibility_date = \"2026-01-01\"\n\n")
	ed_str(&b, "[[rules]]\n")
	ed_str(&b, "type = \"CompiledWasm\"\n")
	ed_str(&b, "globs = [\"**/*.wasm\"]\n")
	ed_str(&b, "fallthrough = true\n")
	return string(b[:])
}

@(private="file")
generate_edge_manifest :: proc(rep: ^Edge_Report, worker_name: string, allocator := context.allocator) -> string {
	b := make([dynamic]u8, 0, 512, allocator)
	ed_str(&b, "{\n")
	ed_str(&b, `  "version": "0.9.0",` + "\n")
	ed_str(&b, `  "target": "cloudflare-workers",` + "\n")
	ed_str(&b, `  "workerName": `); ed_quoted(&b, worker_name); ed_str(&b, ",\n")
	ed_str(&b, `  "origBytes": `); ed_int(&b, rep.orig_bytes); ed_str(&b, ",\n")
	ed_str(&b, `  "shakenWasmBytes": `); ed_int(&b, rep.shaken_wasm_bytes); ed_str(&b, ",\n")
	ed_str(&b, `  "shakenWasmGzipBytes": `); ed_int(&b, rep.shaken_wasm_gz_bytes); ed_str(&b, ",\n")
	ed_str(&b, `  "workerTsBytes": `); ed_int(&b, rep.worker_ts_bytes); ed_str(&b, ",\n")
	ed_str(&b, `  "workerTsGzipBytes": `); ed_int(&b, rep.worker_ts_gz_bytes); ed_str(&b, ",\n")
	ed_str(&b, `  "totalGzipBytes": `); ed_int(&b, rep.total_gz_bytes); ed_str(&b, ",\n")
	ed_str(&b, `  "budgetBytes": `); ed_int(&b, rep.budget_bytes); ed_str(&b, ",\n")
	ed_str(&b, `  "budgetOk": `); ed_str(&b, "true" if rep.budget_ok else "false"); ed_str(&b, ",\n")
	ed_str(&b, `  "initialMemoryPages": `); ed_int(&b, int(rep.initial_mem_pages)); ed_str(&b, ",\n")
	ed_str(&b, `  "initialMemoryBytes": `); ed_int(&b, int(rep.initial_mem_bytes)); ed_str(&b, ",\n")
	ed_str(&b, `  "ramLimitBytes": `); ed_int(&b, CLOUDFLARE_RAM_LIMIT_BYTES); ed_str(&b, ",\n")
	ed_str(&b, `  "ramOk": `); ed_str(&b, "true" if rep.ram_ok else "false"); ed_str(&b, ",\n")
	ed_str(&b, `  "origFuncs": `); ed_int(&b, rep.orig_funcs); ed_str(&b, ",\n")
	ed_str(&b, `  "keptFuncs": `); ed_int(&b, rep.kept_funcs); ed_str(&b, ",\n")
	ed_str(&b, `  "keptExports": `); ed_int(&b, rep.kept_exports); ed_str(&b, ",\n")
	ed_str(&b, `  "preinitApplied": `); ed_str(&b, "true" if rep.preinit_applied else "false"); ed_str(&b, ",\n")
	ed_str(&b, `  "superoptSavedBytes": `); ed_int(&b, rep.superopt_saved_bytes); ed_str(&b, "\n")
	ed_str(&b, "}\n")
	return string(b[:])
}

edge_bundle_module :: proc(
	m: ^Module,
	opts := Edge_Options{},
	allocator := context.allocator,
) -> (out: Edge_Output, err: Error) {
	worker_name := opts.worker_name if len(opts.worker_name) > 0 else "wasmshake-edge-worker"
	budget_kb := opts.budget_kb if opts.budget_kb > 0 else CLOUDFLARE_FREE_BUDGET_KB

	out.report.orig_bytes = m.total_bytes
	out.report.orig_funcs = len(m.codes)
	out.report.budget_bytes = budget_kb * 1024

	// Step 1: Optional preinit snapshot application.
	work_mod := m
	preinit_bytes: []u8
	preinit_mod: Module
	has_preinit := false
	defer {
		if has_preinit {
			module_destroy(&preinit_mod)
			delete(preinit_bytes)
		}
	}
	if len(opts.preinit_snap) > 0 {
		pb, _, perr := preinit_module(m, Preinit_Options{
			snapshot_bytes = opts.preinit_snap,
			noop_funcs     = opts.preinit_noop,
			drop_start     = opts.preinit_drop_start,
		})
		if perr != .None { return out, perr }
		pm, pmerr := parse_module(pb)
		if pmerr != .None { delete(pb); return out, pmerr }
		preinit_bytes = pb
		preinit_mod = pm
		has_preinit = true
		work_mod = &preinit_mod
		out.report.preinit_applied = true
	}

	// Step 2: Aggressive shake + --opt + --superopt + --icf=safe + --trim-data-zeros + --reorder-funcs.
	sopts := Shake_Options{
		exports               = opts.exports,
		prune_indirect_by_sig = true,
		closed_tables         = opts.closed_tables,
		trim_data_zeros       = true,
		icf_mode              = .Safe,
		opt                   = true,
		superopt              = true,
		inline_imports        = opts.inline_imports,
		reorder_funcs         = true,
		strip_custom          = true,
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

	shaken_bytes, srep, serr := shake_module(work_mod, sopts, allocator)
	if serr != .None { return out, serr }
	out.report.kept_funcs = srep.kept_funcs
	out.report.kept_exports = srep.kept_exports
	out.report.superopt_saved_bytes = srep.superopt_bytes_saved

	// Step 3: Defrag memory min-page tightening (`shrink_memory_min = 0` auto).
	sm, smerr := parse_module(shaken_bytes)
	if smerr == .None {
		defer module_destroy(&sm)
		dopts := Defrag_Options{
			shrink_memory_min = 0,
			has_profile       = opts.has_mem_hwm && opts.profile_mem_hwm > 0,
			profile_mem_hwm   = opts.profile_mem_hwm,
		}
		shrunk, drep, derr := defrag_module(&sm, dopts, allocator)
		if derr == .None && drep.mem_min_shrunk {
			delete(shaken_bytes)
			shaken_bytes = shrunk
		} else if derr == .None {
			delete(shrunk)
		}
	}

	out.wasm_bytes = shaken_bytes
	out.report.shaken_wasm_bytes = len(shaken_bytes)

	// Step 4: Parse final module for strict .d.ts + worker.ts + memory budget check.
	fm, fmerr := parse_module(out.wasm_bytes)
	if fmerr != .None {
		edge_output_destroy(&out)
		return out, fmerr
	}
	defer module_destroy(&fm)

	dts_str, derr := generate_dts(&fm, Dts_Options{}, allocator)
	if derr != .None {
		edge_output_destroy(&out)
		return out, derr
	}
	out.dts = dts_str

	out.worker_ts = generate_edge_worker_ts(&fm, worker_name, allocator)
	out.wrangler_toml = generate_edge_wrangler_toml(worker_name, allocator)
	out.report.worker_ts_bytes = len(out.worker_ts)

	// Step 5: Verify Cloudflare Workers static compatibility contract!
	wasm_gz := gzip_compress_fixed(out.wasm_bytes)
	defer delete(wasm_gz)
	ts_gz := gzip_compress_fixed(transmute([]u8)out.worker_ts)
	defer delete(ts_gz)

	out.report.shaken_wasm_gz_bytes = len(wasm_gz)
	out.report.worker_ts_gz_bytes = len(ts_gz)
	out.report.total_gz_bytes = len(wasm_gz) + len(ts_gz)
	out.report.budget_ok = out.report.total_gz_bytes < out.report.budget_bytes

	out.report.initial_mem_pages = module_initial_mem0_pages(&fm)
	out.report.initial_mem_bytes = out.report.initial_mem_pages * 65536
	out.report.ram_ok = out.report.initial_mem_bytes < CLOUDFLARE_RAM_LIMIT_BYTES

	out.manifest_json = generate_edge_manifest(&out.report, worker_name, allocator)

	if !out.report.budget_ok {
		out.fail_reason = strings.clone("gzipped bundle exceeds Cloudflare Workers budget", allocator)
	} else if !out.report.ram_ok {
		out.fail_reason = strings.clone("initial linear memory exceeds 128 MiB Cloudflare Workers RAM limit", allocator)
	}

	return out, .None
}
