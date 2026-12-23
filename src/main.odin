package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import wasm "./wasm"

print_usage :: proc() {
	fmt.println(`wasmshake — zero-dependency WebAssembly tree-shaker in Odin

Usage:
  wasmshake inspect        <in.wasm> [--top=N] [--per-export]
  wasmshake bloat          <in.wasm> [--exports=a,b] [--top=20] [--prune-indirect-by-sig] [--closed-tables] [--gc-relocs]
  wasmshake instrument     <in.wasm> -o <inst.wasm> [--trace-data] [--data-block=256] [--trace-blocks] [--min-block-func=256] [--min-block-arm=128] [--trace-mem-hwm] [--quiet] [--report-json]
  wasmshake defrag         <in.wasm> -o <out.wasm> [--defrag-relocs] [--shrink-memory-min=<pages|auto>] [--profile=<trace.json>] [--stack-size=<bytes>] [--data-base=<addr>] [--exports=a,b] [--prune-indirect-by-sig] [--closed-tables] [--trim-data-zeros] [--opt] [--strip-custom] [--quiet] [--report-json]
  wasmshake to-js          <in.wasm> -o <out.mjs> [--dts-out=<out.d.ts>] [--no-tight-memory] [--quiet] [--report-json]
  wasmshake bridge         <in.wasm> -o <bridge.mjs> [--dts-out=<bridge.d.ts>] [--wasm-path=<rel.wasm>] [--quiet] [--report-json]
  wasmshake gpu-lift       <in.wasm> --func=<export_name> -o <shader.wgsl> [--ts-out=<launcher.ts>] [--quiet] [--report-json]
  wasmshake tier           <in.wasm> -o <out_dir> [--exports=a,b] [--gpu-func=<name>] [--profile=<trace.json>] [--closed-tables] [--keep-custom] [--quiet] [--report-json]
  wasmshake edge           <in.wasm> -o <out_dir> [--profile=<trace.json>] [--preinit-snap=<snap.bin>] [--exports=a,b] [--worker-name=<name>] [--budget-kb=1024] [--cf-trampolines[=spec]] [--no-cf-trampolines] [--host-table-calls] [--opt] [--shrink-memory] [--closed-tables] [--inline-imports] [--quiet] [--report-json]
  wasmshake component      <in.wasm> -o <out.wasm> [--exports=a,b] [--opt] [--superopt] [--icf=safe] [--trim-data-zeros] [--reorder-funcs] [--strip-custom] [--quiet] [--report-json]
  wasmshake attest         <in.wasm> -o <out.wasm> --attest=<attest.json> [shake options...] [--leadin-receipt=<file>]
  wasmshake verify-attest  <attest.json> --input=<in.wasm> --output=<out.wasm> [--profile=<trace.json>] [--report-json] [--quiet]
  wasmshake expose-globals <in.wasm> -o <exposed.wasm> [--quiet] [--report-json]
  wasmshake preinit        <in.wasm> --snapshot=<snap.bin> [--noop=fn1,fn2,...] [--drop-start] -o <preinit.wasm> [--quiet] [--report-json]
  wasmshake dts            <in.wasm> [-o <out.d.ts>] [--module-name=<name>] [--split-manifest=<manifest.json>] [--quiet]
  wasmshake specialize     <in.wasm> --spec=<exp>:<idx>=<val>[,...] [--keep-signature] -o <out.wasm> [--dts-out=<out.d.ts>] [--no-opt] [--strip-custom] [--quiet] [--report-json]
  wasmshake split          <in.wasm> --profile=<hot.json> [--clusters=<K>] [--cluster-traces=a.json,b.json,...] --split-dir=<dir> [-o <dir>/primary.wasm] [--dts-out=<out.d.ts>]
  wasmshake fuse           <a.wasm> <b.wasm> [<c.wasm>...] [--prefixes=a_,b_,...] -o <fused.wasm> [--dts-out=<out.d.ts>] [--no-opt] [--strip-custom] [--quiet] [--report-json]
  wasmshake shake          <in.wasm> -o <out.wasm> [options]
  wasmshake check          <in.wasm>
  wasmshake verify-shake   <orig.wasm> <shaken.wasm> [--secondary=<sec.wasm>] [--host-table-calls]   (prove the shaken binary is fail-stop: same result or trap)
  wasmshake heal           <orig.wasm> <shaken.wasm> --trace=<trace.json> --logs=<file> [--secondary=<sec.wasm>] [-o <out.json>] [--dry-run] [--exact]   (add the functions behind logged traps or cold loads, and their callees, to the profile)
  wasmshake shrink-repro   <in.wasm> -o <min.wasm> --cmd="<cmd with {wasm}>" [--max-iters=400] [--wasm-tools] [--quiet] [--report-json]

Shake options:
  --exports=a,b,c           Comma-separated Wasm export names to retain (omit = keep all exports)
  --from-js=<entry.js>      Statically extract required Wasm exports from a JS/TS file
  --static-only             Only remove code no input can reach: --profile, --gc-data-profile, --prune-cold-blocks,
                            --split-* and --keep-funcs become hard errors
  --profile=<trace.json>    Profile-guided tree-shaking from an execution trace (from 'wasmshake instrument')
  --on-cold=trap|split      Cold-function policy for --profile (default: trap; split emits primary + secondary/chunks)
  --split-out=<sec.wasm>    Output path for 2-way lazy-loaded secondary module when --on-cold=split
  --split-dir=<dir>         Output directory for multi-chunk lazy split (primary + chunks + manifest.json)
  --clusters=<K>            Automatic call-graph community clustering into K lazy chunks
  --cluster-traces=a,b,...  Explicit feature trace JSONs defining named lazy chunks (+ chunk_shared/chunk_rest)
  --dts-out=<out.d.ts>      Emit strict TypeScript declarations for the output .wasm
  --gc-data-profile         Prune untouched linear-memory .data blocks using data_trace from --profile
  --prune-cold-blocks       Replace cold if/else/switch arms with 1B unreachable using block_trace from --profile
  --opt                     Post-shake bytecode optimizer (peephole/CFG cleanup, DAE, size-guarded leaf inlining)
  --superopt                Pure-Odin union-find E-Graph algebraic superoptimizer (i32/i64 identities, rotl/rotr, bit-hacks)
  --inline-imports          Replace imported pure Math.* functions with compact pure-Wasm implementations
  --cf-trampolines[=spec]   Inject pre-compiled Cloudflare Workers callback trampoline pool (default ON in 'edge')
  --keep-funcs=i1,i2,...    Force defined function indices hot under --profile (emitted by 'wasmshake bisect')
  --attest=<out.json>       Emit deterministic SHA-256 provenance & subset attestation manifest (wasmshake/attest/v1)
  --leadin-receipt=<file>   Attach SHA-256 of a formal verification receipt to --attest
  --reorder-funcs           Call-graph & hot-LEB function reordering (smaller raw; can grow gzip, measure)
  --prune-indirect-by-sig   Signature-filtered call_indirect table pruning on closed tables
  --closed-tables           Treat imported/exported tables as closed (Emscripten/wasm-bindgen)
  --closed-table=<idx>      Treat specific table index as closed (repeatable)
  --trim-data-zeros         Losslessly strip/split zero runs (>=16B) in active data segments
  --gc-relocs               Coupled 3-way CODE<->DATA<->TABLE reloc GC via --emit-relocs (alias: --gc-data-relocs)
  --icf[=safe|all]          Identical Code Folding (default: safe, preserves fn-ptr equality; all folds all)
  --devirt                  Devirtualize single-target call_indirect (guarded, trap-preserving)
  --devirt-unchecked        Devirtualize single-target call_indirect (unchecked: drop; call)
  --trap-stub               Use shared unreachable trap stub instead of sparse active elem splitting
  --keep-imports            Do not drop unused function/tag imports
  --strip-custom            Strip all custom sections (name, producers, debug, etc.)
  --strict-exports          Error if any requested export name is not found in the module
  --report-json             Emit machine-readable JSON shake + metadce report to stdout
  --quiet                   Suppress summary report`)
}

cmd_inspect :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: inspect requires <in.wasm>")
		return 2
	}
	path := args[0]
	opts := wasm.Inspect_Options{top_n = 15, show_per_export = false}
	for arg in args[1:] {
		if strings.has_prefix(arg, "--top=") {
			if n, ok := strconv.parse_int(arg[len("--top="):]); ok {
				opts.top_n = n
			}
		} else if arg == "--per-export" {
			opts.show_per_export = true
		} else {
			fmt.eprintf("error: unknown inspect option: %s\n", arg)
			return 2
		}
	}

	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		fmt.eprintf("error: failed to read %s: %v\n", path, rerr)
		return 1
	}
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None {
		fmt.eprintf("error: failed to parse %s: %v\n", path, perr)
		return 1
	}
	defer wasm.module_destroy(&m)

	ierr := wasm.inspect_module(&m, path, opts)
	if ierr != .None {
		fmt.eprintf("error: inspect failed on %s: %v\n", path, ierr)
		return 1
	}
	return 0
}

cmd_bloat :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: bloat requires <in.wasm>")
		return 2
	}
	path := ""
	opts := wasm.Bloat_Options{
		top_n = 20,
		shake = wasm.Shake_Options{keep_memory_export = true},
	}
	exports_list := make([dynamic]string)
	defer delete(exports_list)

	for arg in args {
		if strings.has_prefix(arg, "--top=") {
			if n, ok := strconv.parse_int(arg[len("--top="):]); ok {
				opts.top_n = n
			}
		} else if strings.has_prefix(arg, "--exports=") {
			raw := arg[len("--exports="):]
			for part in strings.split_iterator(&raw, ",") {
				t := strings.trim_space(part)
				if len(t) > 0 { append(&exports_list, t) }
			}
		} else if arg == "--prune-indirect-by-sig" {
			opts.shake.prune_indirect_by_sig = true
		} else if arg == "--closed-tables" {
			opts.shake.closed_tables = true
		} else if arg == "--gc-relocs" || arg == "--gc-data-relocs" {
			opts.shake.gc_data_relocs = true
		} else if !strings.has_prefix(arg, "-") && path == "" {
			path = arg
		} else {
			fmt.eprintf("error: unknown bloat option: %s\n", arg)
			return 2
		}
	}
	if path == "" {
		fmt.eprintln("error: bloat requires <in.wasm>")
		return 2
	}
	opts.shake.exports = exports_list[:]

	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		fmt.eprintf("error: failed to read %s: %v\n", path, rerr)
		return 1
	}
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None {
		fmt.eprintf("error: failed to parse %s: %v\n", path, perr)
		return 1
	}
	defer wasm.module_destroy(&m)

	berr := wasm.print_bloat_report(&m, path, opts)
	if berr != .None {
		fmt.eprintf("error: bloat failed on %s: %v\n", path, berr)
		return 1
	}
	return 0
}

cmd_check :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: check requires <in.wasm>")
		return 2
	}
	path := args[0]
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		fmt.eprintf("error: failed to read %s: %v\n", path, rerr)
		return 1
	}
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None {
		fmt.eprintf("FAIL %s: parse error %v\n", path, perr)
		return 1
	}
	defer wasm.module_destroy(&m)

	for body, i in m.codes {
		refs: wasm.Expr_Refs
		defer wasm.expr_refs_destroy(&refs)
		berr := wasm.scan_code_body(body, &refs)
		if berr != .None {
			fmt.eprintf("FAIL %s: bytecode error %v in defined func %d\n", path, berr, i)
			return 1
		}
	}
	fmt.printf("OK %s (%d B, %d types, %d imports, %d funcs, %d exports, %d elems, %d datas)\n",
		path, len(data), len(m.types), len(m.imports), len(m.codes), len(m.exports), len(m.elems), len(m.datas))
	return 0
}

cmd_verify_shake :: proc(args: []string) -> int {
	paths: [dynamic]string
	defer delete(paths)
	host_table_calls := false
	secondary_path := ""
	for arg in args {
		if arg == "--host-table-calls" { host_table_calls = true }
		else if strings.has_prefix(arg, "--secondary=") { secondary_path = arg[len("--secondary="):] }
		else { append(&paths, arg) }
	}
	if len(paths) != 2 {
		fmt.eprintln("error: verify-shake requires <orig.wasm> <shaken.wasm> [--secondary=<sec.wasm>] [--host-table-calls]")
		return 2
	}
	mods: [2]wasm.Module
	for path, i in paths {
		data, rerr := os.read_entire_file(path, context.allocator)
		if rerr != nil {
			fmt.eprintf("error: failed to read %s: %v\n", path, rerr)
			return 2
		}
		m, perr := wasm.parse_module(data)
		if perr != .None {
			fmt.eprintf("error: failed to parse %s: %v\n", path, perr)
			return 2
		}
		mods[i] = m
	}
	defer for &m in mods { wasm.module_destroy(&m) }

	// --on-cold=split: link primary + secondary into one module, then verify that. (When nothing
	// was cold the secondary is empty and the primary is verified alone.)
	if secondary_path != "" {
		sdata, serr := os.read_entire_file(secondary_path, context.allocator)
		if serr != nil { fmt.eprintf("error: failed to read %s: %v\n", secondary_path, serr); return 2 }
		sm, sperr := wasm.parse_module(sdata)
		if sperr != .None { fmt.eprintf("error: failed to parse %s: %v\n", secondary_path, sperr); return 2 }
		defer wasm.module_destroy(&sm)
		merged, srep, mreason := wasm.merge_split_pair(&mods[1], &sm)
		if mreason != "" { fmt.printf("FAIL %s + %s: %s\n", paths[1], secondary_path, mreason); return 1 }
		if merged != nil {
			mm, mperr := wasm.parse_module(merged)
			if mperr != .None { fmt.printf("FAIL %s + %s: merged module does not parse (%v)\n", paths[1], secondary_path, mperr); return 1 }
			wasm.module_destroy(&mods[1])
			mods[1] = mm
			fmt.printf("split pair linked: %d trampolines -> direct calls, %d secondary functions\n", srep.trampolines, srep.secondary_funcs)
		}
	}

	rep, reason := wasm.verify_shake(&mods[0], &mods[1], host_table_calls)
	if reason != "" {
		fmt.printf("FAIL %s: %s\n", paths[1], reason)
		delete(reason)
		return 1
	}
	fmt.printf("OK %s is fail-stop w.r.t. %s: %d kept, %d trap stubs, %d imports, %d globals, %d table slots (%d emptied), %d B memory image identical\n",
		paths[1], paths[0], rep.kept_funcs, rep.stub_funcs, rep.imported_funcs, rep.globals, rep.table_slots, rep.emptied_slots, rep.memory_bytes)
	return 0
}

// wasmshake heal: turn production trap stacks into profile additions. Each trap stack names the
// shaken function and byte offset (`wasm-function[N]:0x<off>`); verify-shake maps that site back
// to the original instruction, and the function it calls is added to the trace, so the next build
// keeps it. A trap inside a shared stub is attributed to its caller's call site.
cmd_heal :: proc(args: []string) -> int {
	orig_path, shaken_path, trace_path, logs_path, out_path, secondary_path := "", "", "", "", "", ""
	dry_run, host_table_calls, exact := false, false, false
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		switch {
		case strings.has_prefix(arg, "--trace="): trace_path = arg[len("--trace="):]
		case strings.has_prefix(arg, "--logs="):  logs_path = arg[len("--logs="):]
		case strings.has_prefix(arg, "--out="):   out_path = arg[len("--out="):]
		case strings.has_prefix(arg, "--secondary="): secondary_path = arg[len("--secondary="):]
		case arg == "-o" && i + 1 < len(args):     i += 1; out_path = args[i]
		case arg == "--dry-run":                  dry_run = true
		case arg == "--host-table-calls":         host_table_calls = true
		case arg == "--exact":                    exact = true
		case !strings.has_prefix(arg, "-") && orig_path == "":   orig_path = arg
		case !strings.has_prefix(arg, "-") && shaken_path == "": shaken_path = arg
		case:
			fmt.eprintf("error: unknown heal option: %s\n", arg)
			return 2
		}
	}
	if orig_path == "" || shaken_path == "" || trace_path == "" || logs_path == "" {
		fmt.eprintln("error: heal requires <orig.wasm> <shaken.wasm> --trace=<trace.json> --logs=<file> [--secondary=<sec.wasm>] [-o <out.json>] [--dry-run] [--exact] [--host-table-calls]")
		return 2
	}
	if out_path == "" { out_path = trace_path }

	read :: proc(path: string) -> ([]u8, bool) {
		data, err := os.read_entire_file(path, context.allocator)
		if err != nil { fmt.eprintf("error: failed to read %s: %v\n", path, err); return nil, false }
		return data, true
	}
	orig_data, ok1 := read(orig_path)
	shaken_data, ok2 := read(shaken_path)
	trace_data, ok3 := read(trace_path)
	logs_data, ok4 := read(logs_path)
	if !(ok1 && ok2 && ok3 && ok4) { return 2 }
	a, aerr := wasm.parse_module(orig_data)
	b, berr := wasm.parse_module(shaken_data)
	if aerr != .None || berr != .None { fmt.eprintln("error: failed to parse the wasm inputs"); return 2 }
	defer { wasm.module_destroy(&a); wasm.module_destroy(&b) }

	// --on-cold=split: there are no traps; the worker logs a stack when a trampoline loads the
	// secondary. Map each logged trampoline to the original cold function it forwards to and keep it.
	split_targets: [dynamic]u32 // original defined-function indices behind logged trampolines
	defer delete(split_targets)
	split_arms: [dynamic]wasm.Verify_Probe // logged loads of outlined cold arms
	defer delete(split_arms)
	if secondary_path != "" {
		sdata, ok5 := read(secondary_path)
		if !ok5 { return 2 }
		sm, sperr := wasm.parse_module(sdata)
		if sperr != .None { fmt.eprintln("error: failed to parse the secondary"); return 2 }
		defer wasm.module_destroy(&sm)
		merged, srep, mreason := wasm.merge_split_pair(&b, &sm)
		if mreason != "" || merged == nil { fmt.printf("FAIL split pair: %s\n", mreason); return 1 }
		mm, mperr := wasm.parse_module(merged)
		if mperr != .None { fmt.eprintln("error: merged module does not parse"); return 1 }
		defer wasm.module_destroy(&mm)
		// Logged trampolines -> the merged functions they forward to.
		targets: [dynamic]u32
		defer delete(targets)
		ls := string(logs_data)
		split_stack_emitted := false
		for line in strings.split_lines_iterator(&ls) {
			trimmed := strings.trim_left_space(line)
			is_stack_frame := strings.has_prefix(trimmed, "at ")
			if !is_stack_frame {
				split_stack_emitted = false
			} else if split_stack_emitted {
				continue
			}
			rest := line
			for {
				k := strings.index(rest, "wasm-function[")
				if k < 0 { break }
				rest = rest[k + len("wasm-function["):]
				e := strings.index(rest, "]")
				if e < 0 { break }
				f, okf := strconv.parse_int(rest[:e])
				if !okf || f < 0 || f >= len(srep.alias) || srep.alias[f] == u32(f) { continue }
				// The first trampoline frame is the cold entry point; frames above it (the shared cold-half
				// loader) are not trampolines.
				dup := false
				for t in targets { if t == srep.alias[f] { dup = true } }
				if !dup { append(&targets, srep.alias[f]) }
				if is_stack_frame { split_stack_emitted = true }
				break
			}
		}
		// An outlined cold arm (--prune-cold-blocks) has no original function of its own: probe its body,
		// which verify_shake maps to the arm's start in the hot function it came from.
		for t in targets {
			if t < mm.n_func_imports { continue }
			body := mm.codes[t - mm.n_func_imports]
			append(&split_arms, wasm.Verify_Probe{func = t, offset = int(uintptr(raw_data(body)) - uintptr(raw_data(merged)))})
		}
		pairs: []u32
		_, vreason := wasm.verify_shake(&a, &mm, host_table_calls, split_arms[:], merged, &pairs)
		if vreason != "" { fmt.printf("FAIL %s + %s is not a verified split of %s: %s\n", shaken_path, secondary_path, orig_path, vreason); return 1 }
		for t in targets {
			for x, orig in pairs {
				if x != t || u32(orig) < a.n_func_imports { continue }
				d := u32(orig) - a.n_func_imports
				dup := false
				for y in split_targets { if y == d { dup = true } }
				if !dup {
					append(&split_targets, d)
					fmt.printf("  trampoline -> original func %d %s\n", orig, a.func_names[u32(orig)] or_else "")
				}
			}
		}
	}

	// One probe per trap event: group contiguous V8/CF `at ...` stack-trace lines into a single
	// trap event and probe ONLY its first (innermost) Wasm frame, preventing ancestor
	// `call_indirect` frames (e.g. Go's `wasm_pc_f_loop`) from expanding a single trap across all
	// cold functions of that signature. Non-`at ` lines (error headers, blank lines, single-line
	// logs/JSON) start a new event; single-line `wasm-function[N]:0x...` logs remain 1 event each.
	probes: [dynamic]wasm.Verify_Probe
	defer delete(probes)
	stub_hits: [dynamic]u32
	defer delete(stub_hits)
	logs := string(logs_data)
	stack_emitted := false
	for line in strings.split_lines_iterator(&logs) {
		trimmed := strings.trim_left_space(line)
		is_stack_frame := strings.has_prefix(trimmed, "at ")
		if !is_stack_frame {
			stack_emitted = false
		} else if stack_emitted {
			continue
		}
		frames: [dynamic][2]int
		defer delete(frames)
		rest := line
		for {
			k := strings.index(rest, "wasm-function[")
			if k < 0 { break }
			rest = rest[k + len("wasm-function["):]
			e := strings.index(rest, "]:0x")
			if e < 0 { break }
			fidx, okf := strconv.parse_int(rest[:e])
			hex := rest[e + 4:]
			n := 0
			for n < len(hex) && strings.index_byte("0123456789abcdefABCDEF", hex[n]) >= 0 { n += 1 }
			off, oko := strconv.parse_int(hex[:n], 16)
			if okf && oko { append(&frames, [2]int{fidx, off}) }
		}
		if len(frames) == 0 { continue }
		if is_stack_frame { stack_emitted = true }
		site := frames[0]
		f := u32(site[0])
		if f >= b.n_func_imports && int(f - b.n_func_imports) < len(b.codes) {
			body := b.codes[f - b.n_func_imports]
			if len(body) == 3 && body[0] == 0 && body[1] == 0 && body[2] == 0x0B {
				// A trap stub. Its table slots name the functions it replaced (the only way to find the
				// target when it was reached through a function pointer from the host).
				// The stub itself names what it replaced (per-function stubs), so the caller is not
				// probed: a call_indirect caller would stand for every function of its signature.
				sdup := false
				for x in stub_hits { if x == f { sdup = true } }
				if !sdup { append(&stub_hits, f) }
				continue
			}
		}
		dup := false
		for p in probes { if p.func == u32(site[0]) && p.offset == site[1] { dup = true } }
		if !dup { append(&probes, wasm.Verify_Probe{func = u32(site[0]), offset = site[1]}) }
	}
	if secondary_path != "" {
		clear(&probes)
		for p in split_arms { if p.found { append(&probes, p) } }
	}
	if len(probes) == 0 && len(split_targets) == 0 && len(stub_hits) == 0 {
		fmt.println("heal: no wasm trap or cold-load stacks (wasm-function[N]:0x...) found in the logs")
		return 0
	}

	reason := ""
	if (len(probes) > 0 || len(stub_hits) > 0) && secondary_path == "" { _, reason = wasm.verify_shake(&a, &b, host_table_calls, probes[:], shaken_data) }
	if reason != "" {
		fmt.printf("FAIL %s is not a verified shake of %s: %s\n", shaken_path, orig_path, reason)
		return 1
	}

	prof, perr := wasm.parse_profile_data(trace_data, len(a.codes))
	if perr != .None { fmt.eprintf("error: invalid trace %s: %v\n", trace_path, perr); return 2 }
	defer wasm.profile_data_destroy(&prof)
	added: [dynamic]u32
	defer delete(added)
	added_sites: [dynamic]int
	defer delete(added_sites)
	tbl: wasm.Block_Site_Table
	tbl_ok := false
	if prof.has_blocks { tbl, tbl_ok = wasm.block_site_table(&a, prof.min_block_func, prof.min_block_arm) }
	defer if prof.has_blocks { wasm.block_site_table_destroy(&tbl) }
	add_site :: proc(out: ^[dynamic]int, hot: []bool, s: int) {
		if s < len(hot) && hot[s] { return }
		for x in out { if x == s { return } }
		append(out, s)
	}
	for d in split_targets {
		if int(d) < len(prof.hot_defs) && prof.hot_defs[d] { continue }
		append(&added, d)
	}
	for s in stub_hits {
		cands := wasm.stub_table_candidates(&a, &b, s)
		defer delete(cands)
		fresh := 0
		for c in cands {
			known := int(c) < len(prof.hot_defs) && prof.hot_defs[c]
			for x in added { if x == c { known = true } }
			if !known { append(&added, c); fresh += 1 }
		}
		if len(cands) == 1 {
			fmt.printf("  trap stub wasm-function[%d] -> original func %d %s (reached from the host): keep %d\n", s, cands[0] + a.n_func_imports, a.func_names[cands[0] + a.n_func_imports] or_else "", fresh)
		} else if len(cands) > 1 {
			fmt.printf("  trap stub wasm-function[%d] stands in for %d original functions (shared stub): keep %d\n", s, len(cands), fresh)
		}
	}
	for p in probes {
		if !p.found {
			fmt.printf("  wasm-function[%d]:0x%x: not a site in this binary (another module?), skipped\n", p.func, p.offset)
			continue
		}
		name := a.func_names[p.orig_func] or_else ""
		cands := wasm.heal_candidates(&a, p) if !p.outlined else nil
		defer delete(cands)
		if len(cands) == 0 && (p.orig_op == 0x10 || p.orig_op == 0x12) && p.imm0 < a.n_func_imports {
			fmt.printf("  wasm-function[%d]:0x%x -> original func %d %s calls host import %d (the host called back into a trap stub, resolved above)\n", p.func, p.offset, p.orig_func, name, p.imm0)
			continue
		}
		if len(cands) == 0 {
			// A pruned branch: mark its arm (and every arm nested in it) executed in the block trace,
			// and keep what the arm calls.
			def := int(p.orig_func) - int(a.n_func_imports)
			k, sok := -1, false
			if prof.has_blocks && tbl_ok { k, sok = wasm.innermost_arm(&tbl, def, p.orig_off) }
			if !sok {
				fmt.printf("  wasm-function[%d]:0x%x -> original func %d %s (op 0x%02x): not a call and not a traced branch; rebuild without --prune-cold-blocks to cover it\n", p.func, p.offset, p.orig_func, name, p.orig_op)
				continue
			}
			arm := tbl.sites[def][k]
			site := tbl.base[def] + k
			dup := (site < len(prof.block_hot_sites) && prof.block_hot_sites[site])
			for s, i in tbl.sites[def] {
				if s.arm_start >= arm.arm_start && s.arm_end <= arm.arm_end { add_site(&added_sites, prof.block_hot_sites, tbl.base[def] + i) }
			}
			body := a.codes[p.orig_func - a.n_func_imports]
			eoff, _ := wasm.skip_locals(body)
			ar := wasm.reader_init(body[eoff + arm.arm_start:eoff + arm.arm_end])
			fresh := 0
			for ar.pos < len(ar.data) {
				ist := ar.pos
				op, serr := wasm.step_instruction(&ar)
				if serr != .None { break }
				if op != 0x10 && op != 0x12 { continue }
				cr := wasm.reader_init(ar.data[ist + 1:ar.pos])
				c, _ := wasm.read_uleb32(&cr)
				if c < a.n_func_imports { continue }
				d := c - a.n_func_imports
				known := int(d) < len(prof.hot_defs) && prof.hot_defs[d]
				for x in added { if x == d { known = true } }
				if !known { append(&added, d); fresh += 1 }
			}
			fmt.printf("  wasm-function[%d]:0x%x -> original func %d %s: pruned branch, block site %d%s; keep %d function(s) it calls\n",
				p.func, p.offset, p.orig_func, name, site, dup ? " (already traced)" : "", fresh)
			continue
		}
		fresh := 0
		for c in cands {
			already := int(c) < len(prof.hot_defs) && prof.hot_defs[c]
			for x in added { if x == c { already = true } }
			if !already { append(&added, c); fresh += 1 }
		}
		callee := ""
		if p.orig_op == 0x10 || p.orig_op == 0x12 { callee = a.func_names[p.imm0] or_else "" }
		fmt.printf("  wasm-function[%d]:0x%x -> original func %d %s calls %s%s: keep %d function(s)\n",
			p.func, p.offset, p.orig_func, name, p.orig_op == 0x11 || p.orig_op == 0x13 ? "indirect " : "", callee, fresh)
	}
	// By default also keep what the healed functions call directly, transitively: a trap only reveals
	// the first cold function on a path, and keeping its callees fixes the whole path in one rebuild
	// instead of one rebuild per level. In a large program the transitive closure of a new feature can
	// be thousands of functions (most of them error paths), which undoes the shake, so past
	// HEAL_CLOSURE_CAP new functions only the direct callees are kept. --exact keeps neither.
	HEAL_CLOSURE_CAP :: 256
	if !exact {
		in_set := make([]bool, len(a.codes))
		defer delete(in_set)
		for d in added { if int(d) < len(in_set) { in_set[d] = true } }
		for d, i in prof.hot_defs { if d && i < len(in_set) { in_set[i] = true } }
		seeds := len(added)
		closure := make([dynamic]u32)
		defer delete(closure)
		append(&closure, ..added[:])
		direct := 0 // closure entries [seeds, direct) are direct callees of the seeds
		for i := 0; i < len(closure); i += 1 {
			if i == seeds { direct = len(closure) }
			refs: wasm.Expr_Refs
			defer wasm.expr_refs_destroy(&refs)
			if wasm.scan_code_body(a.codes[closure[i]], &refs) != .None { continue }
			for c in refs.calls {
				if c < a.n_func_imports { continue }
				d := c - a.n_func_imports
				if int(d) >= len(in_set) || in_set[d] { continue }
				in_set[d] = true
				append(&closure, d)
			}
		}
		if seeds >= len(closure) { direct = len(closure) }
		if len(closure) - seeds <= HEAL_CLOSURE_CAP {
			for d in closure[seeds:] { append(&added, d) }
		} else {
			for d in closure[seeds:direct] { append(&added, d) }
			fmt.printf("  call closure would add %d function(s) (> %d): keeping the %d direct callee(s) only\n", len(closure) - seeds, HEAL_CLOSURE_CAP, direct - seeds)
		}
	}
	// A kept function restores whole: its branch arms were never traced either, so mark them all
	// executed, or the rebuild would prune them again and trap one branch deeper.
	if prof.has_blocks && tbl_ok {
		for d in added {
			if int(d) >= len(tbl.sites) { continue }
			for _, i in tbl.sites[d] { add_site(&added_sites, prof.block_hot_sites, tbl.base[d] + i) }
		}
	}
	if (len(added) == 0 && len(added_sites) == 0) || dry_run {
		fmt.printf("heal: %d trap site(s), %d function(s) and %d branch(es) to add%s\n", len(probes), len(added), len(added_sites), dry_run ? " (dry run, trace unchanged)" : "")
		return 0
	}

	// Insert the new defined-function indices at the front of executed_funcs and the new block
	// sites at the front of block_trace's executed_sites, keeping every other byte of the trace.
	src := string(trace_data)
	if len(added_sites) > 0 {
		sat := -1
		for key in ([]string{`"executed_sites":[`, `"executedSites":[`}) {
			if k := strings.index(src, key); k >= 0 { sat = k + len(key); break }
		}
		if sat < 0 { fmt.eprintln("error: trace has no block_trace executed_sites array"); return 2 }
		sbs := strings.builder_make(context.temp_allocator)
		strings.write_string(&sbs, src[:sat])
		for x, i in added_sites {
			if i > 0 { strings.write_byte(&sbs, ',') }
			strings.write_int(&sbs, x)
		}
		if sat < len(src) && src[sat] != ']' { strings.write_byte(&sbs, ',') }
		strings.write_string(&sbs, src[sat:])
		src = strings.to_string(sbs)
	}
	at := -1
	for key in ([]string{`"executed_funcs":[`, `"executedFuncs":[`}) {
		if k := strings.index(src, key); k >= 0 { at = k + len(key); break }
	}
	if at < 0 && len(src) > 0 && src[0] == '[' { at = 1 }
	if at < 0 { fmt.eprintln("error: trace has no executed_funcs array"); return 2 }
	sb := strings.builder_make()
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, src[:at])
	for x, i in added {
		if i > 0 { strings.write_byte(&sb, ',') }
		strings.write_u64(&sb, u64(x))
	}
	if len(added) > 0 && at < len(src) && src[at] != ']' { strings.write_byte(&sb, ',') }
	strings.write_string(&sb, src[at:])
	if werr := os.write_entire_file(out_path, transmute([]u8)strings.to_string(sb)); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
		return 1
	}
	fmt.printf("heal: %d trap site(s) -> +%d function(s), +%d branch(es) in %s; rebuild with --profile=%s\n", len(probes), len(added), len(added_sites), out_path, out_path)
	return 0
}

cmd_instrument :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: instrument requires <in.wasm> -o <inst.wasm>")
		return 2
	}
	in_path := ""
	out_path := ""
	quiet := false
	report_json := false
	inst_opts := wasm.Instrument_Options{
		data_block_size = wasm.DEFAULT_DATA_BLOCK_SIZE,
		min_block_func  = wasm.DEFAULT_MIN_BLOCK_FUNC,
		min_block_arm   = wasm.DEFAULT_MIN_BLOCK_ARM,
	}

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) {
				fmt.eprintln("error: -o requires an output path")
				return 2
			}
			out_path = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") {
			out_path = arg[3:]
		} else if strings.has_prefix(arg, "--out=") {
			out_path = arg[6:]
		} else if arg == "--trace-data" {
			inst_opts.trace_data = true
		} else if strings.has_prefix(arg, "--data-block=") {
			if n, ok := strconv.parse_int(arg[len("--data-block="):]); ok && n > 0 {
				inst_opts.data_block_size = n
			} else {
				fmt.eprintf("error: invalid --data-block value: %s\n", arg)
				return 2
			}
		} else if arg == "--trace-blocks" {
			inst_opts.trace_blocks = true
		} else if strings.has_prefix(arg, "--min-block-func=") {
			if n, ok := strconv.parse_int(arg[len("--min-block-func="):]); ok && n > 0 {
				inst_opts.min_block_func = n
			} else {
				fmt.eprintf("error: invalid --min-block-func value: %s\n", arg)
				return 2
			}
		} else if strings.has_prefix(arg, "--min-block-arm=") {
			if n, ok := strconv.parse_int(arg[len("--min-block-arm="):]); ok && n > 0 {
				inst_opts.min_block_arm = n
			} else {
				fmt.eprintf("error: invalid --min-block-arm value: %s\n", arg)
				return 2
			}
		} else if arg == "--trace-mem-hwm" {
			inst_opts.trace_mem_hwm = true
		} else if arg == "--quiet" {
			quiet = true
		} else if arg == "--report-json" {
			report_json = true
		} else if !strings.has_prefix(arg, "-") && in_path == "" {
			in_path = arg
		} else {
			fmt.eprintf("error: unknown instrument option: %s\n", arg)
			return 2
		}
		i += 1
	}

	if in_path == "" || out_path == "" {
		fmt.eprintln("error: instrument requires <in.wasm> and -o <inst.wasm>")
		return 2
	}

	t0 := time.now()
	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil {
		fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr)
		return 1
	}
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None {
		fmt.eprintf("error: failed to parse %s: %v\n", in_path, perr)
		return 1
	}
	defer wasm.module_destroy(&m)

	out_bytes, rep, ierr := wasm.instrument_module(&m, inst_opts)
	if ierr != .None {
		fmt.eprintf("error: instrument failed: %v\n", ierr)
		return 1
	}
	defer delete(out_bytes)

	werr := os.write_entire_file(out_path, out_bytes)
	if werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
		return 1
	}
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	if report_json {
		fmt.print("{")
		fmt.printf(
			`"origBytes":%d,"outBytes":%d,"numFuncs":%d,"maskWords":%d,"dataMin":%d,"dataMax":%d,"dataBlockSize":%d,"dataNumBlocks":%d,"dataMaskWords":%d,"blockSites":%d,"blockMaskWords":%d,"memHwmEnabled":%v,"elapsedMs":%.2f`,
			rep.orig_bytes, rep.out_bytes, rep.num_funcs, rep.mask_words,
			rep.data_min, rep.data_max, rep.data_block_size, rep.data_num_blocks, rep.data_mask_words,
			rep.block_sites, rep.block_mask_words, rep.mem_hwm_enabled, elapsed_ms,
		)
		fmt.println("}")
	} else if !quiet {
		fmt.printf("wasmshake instrument: %s -> %s in %.2f ms\n", in_path, out_path, elapsed_ms)
		fmt.printf("  Size:       %d B -> %d B (+%d B)\n", rep.orig_bytes, rep.out_bytes, rep.out_bytes - rep.orig_bytes)
		fmt.printf("  Probes:     %d defined functions (%d packed i64 bitmask globals)\n", rep.num_funcs, rep.mask_words)
		if rep.data_num_blocks > 0 {
			fmt.printf("  Data-Trace: [%d, %d) @ %d B/block (%d blocks, %d i64 globals)\n",
				rep.data_min, rep.data_max, rep.data_block_size, rep.data_num_blocks, rep.data_mask_words)
		}
		if rep.block_sites > 0 {
			fmt.printf("  Blk-Trace:  %d branch/switch arms >= %d B in funcs >= %d B (%d i64 globals)\n",
				rep.block_sites, rep.min_block_arm, rep.min_block_func, rep.block_mask_words)
		}
		fmt.println("  Exports:    __wasmshake_num_funcs(), __wasmshake_get_mask(word), __wasmshake_reset()")
	}
	return 0
}

cmd_shake :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: shake requires <in.wasm> -o <out.wasm>")
		return 2
	}

	in_path := ""
	out_path := ""
	from_js_path := ""
	profile_path := ""
	split_out_path := ""
	split_dir := ""
	static_only := false
	dts_out_path := ""
	attest_out_path := ""
	leadin_receipt_path := ""
	leadin_receipt_sha256 := ""
	clusters := 0
	cluster_trace_paths := make([dynamic]string)
	defer delete(cluster_trace_paths)
	quiet := false
	report_json := false
	cf_trampolines := false
	cf_trampolines_spec := ""
	opts := wasm.Shake_Options{keep_memory_export = true}
	exports_list := make([dynamic]string)
	defer delete(exports_list)
	closed_table_list := make([dynamic]u32)
	defer delete(closed_table_list)
	keep_funcs_list := make([dynamic]u32)
	defer delete(keep_funcs_list)
	keep_patterns_list := make([dynamic]string)
	defer delete(keep_patterns_list)
	has_keep_runtime := false
	has_keep_pattern := false

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) {
				fmt.eprintln("error: -o requires an output path")
				return 2
			}
			out_path = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") {
			out_path = arg[3:]
		} else if strings.has_prefix(arg, "--out=") {
			out_path = arg[6:]
		} else if strings.has_prefix(arg, "--exports=") {
			raw := arg[len("--exports="):]
			for part in strings.split_iterator(&raw, ",") {
				t := strings.trim_space(part)
				if len(t) > 0 { append(&exports_list, t) }
			}
		} else if strings.has_prefix(arg, "--from-js=") {
			from_js_path = arg[len("--from-js="):]
		} else if strings.has_prefix(arg, "--profile=") {
			profile_path = arg[len("--profile="):]
		} else if arg == "--on-cold=trap" {
			opts.cold_policy = .Trap
		} else if arg == "--on-cold=split" {
			opts.cold_policy = .Split
		} else if strings.has_prefix(arg, "--split-out=") {
			split_out_path = arg[len("--split-out="):]
		} else if strings.has_prefix(arg, "--split-dir=") {
			split_dir = arg[len("--split-dir="):]
		} else if strings.has_prefix(arg, "--clusters=") {
			if n, ok := strconv.parse_int(arg[len("--clusters="):]); ok && n >= 1 {
				clusters = n
			} else {
				fmt.eprintf("error: invalid --clusters value: %s\n", arg)
				return 2
			}
		} else if strings.has_prefix(arg, "--cluster-traces=") {
			raw := arg[len("--cluster-traces="):]
			for part in strings.split_iterator(&raw, ",") {
				t := strings.trim_space(part)
				if len(t) > 0 { append(&cluster_trace_paths, t) }
			}
		} else if strings.has_prefix(arg, "--dts-out=") {
			dts_out_path = arg[len("--dts-out="):]
		} else if arg == "--static-only" {
			static_only = true
		} else if arg == "--gc-data-profile" || arg == "--gc-data-profile=unguarded" {
			opts.gc_data_profile = true
		} else if arg == "--gc-data-profile=guarded" {
			opts.gc_data_profile = true
			opts.gc_data_profile_guarded = true
		} else if arg == "--prune-cold-blocks" {
			opts.prune_cold_blocks = true
		} else if arg == "--opt" {
			opts.opt = true
		} else if arg == "--superopt" {
			opts.superopt = true
		} else if arg == "--inline-imports" {
			opts.inline_imports = true
		} else if arg == "--cf-trampolines" {
			cf_trampolines = true
		} else if strings.has_prefix(arg, "--cf-trampolines=") {
			cf_trampolines = true
			cf_trampolines_spec = arg[len("--cf-trampolines="):]
		} else if strings.has_prefix(arg, "--keep-funcs=") {
			raw := arg[len("--keep-funcs="):]
			for part in strings.split_iterator(&raw, ",") {
				t := strings.trim_space(part)
				if len(t) == 0 { continue }
				if n, ok := strconv.parse_uint(t); ok {
					append(&keep_funcs_list, u32(n))
				} else {
					fmt.eprintf("error: invalid func index %q in %s\n", t, arg)
					return 2
				}
			}
		} else if strings.has_prefix(arg, "--keep-pattern=") {
			pat := arg[len("--keep-pattern="):]
			if len(pat) == 0 {
				fmt.eprintln("error: --keep-pattern requires a non-empty regex")
				return 2
			}
			append(&keep_patterns_list, pat)
			has_keep_pattern = true
		} else if strings.has_prefix(arg, "--keep-runtime=") {
			rt := arg[len("--keep-runtime="):]
			pat, ok := wasm.keep_runtime_pattern(rt)
			if !ok {
				fmt.eprintf("error: unknown --keep-runtime preset %q (supported: go)\n", rt)
				return 2
			}
			append(&keep_patterns_list, pat)
			has_keep_runtime = true
		} else if strings.has_prefix(arg, "--attest=") {
			attest_out_path = arg[len("--attest="):]
		} else if strings.has_prefix(arg, "--leadin-receipt=") {
			leadin_receipt_path = arg[len("--leadin-receipt="):]
		} else if strings.has_prefix(arg, "--leadin-receipt-sha256=") {
			leadin_receipt_sha256 = arg[len("--leadin-receipt-sha256="):]
		} else if arg == "--reorder-funcs" {
			opts.reorder_funcs = true
		} else if arg == "--prune-indirect-by-sig" {
			opts.prune_indirect_by_sig = true
		} else if arg == "--closed-tables" {
			opts.closed_tables = true
		} else if strings.has_prefix(arg, "--closed-table=") {
			if n, ok := strconv.parse_uint(arg[len("--closed-table="):]); ok {
				append(&closed_table_list, u32(n))
			} else {
				fmt.eprintf("error: invalid table index in %s\n", arg)
				return 2
			}
		} else if arg == "--trim-data-zeros" {
			opts.trim_data_zeros = true
		} else if arg == "--gc-data-relocs" || arg == "--gc-relocs" {
			opts.gc_data_relocs = true
		} else if arg == "--icf" || arg == "--icf=safe" {
			opts.icf_mode = .Safe
		} else if arg == "--icf=all" {
			opts.icf_mode = .All
		} else if arg == "--icf=none" {
			opts.icf_mode = .None
		} else if arg == "--devirt" {
			opts.devirt = true
		} else if arg == "--devirt-unchecked" {
			opts.devirt_unchecked = true
		} else if arg == "--trap-stub" {
			opts.use_trap_stub = true
		} else if arg == "--keep-imports" {
			opts.keep_imports = true
		} else if arg == "--strip-custom" {
			opts.strip_custom = true
		} else if arg == "--strict-exports" {
			opts.strict_exports = true
		} else if arg == "--report-json" {
			report_json = true
		} else if arg == "--quiet" {
			quiet = true
		} else if !strings.has_prefix(arg, "-") && in_path == "" {
			in_path = arg
		} else {
			fmt.eprintf("error: unknown option: %s\n", arg)
			return 2
		}
		i += 1
	}

	if in_path == "" || out_path == "" {
		fmt.eprintln("error: shake requires <in.wasm> and -o <out.wasm>")
		return 2
	}
	// --static-only: remove only code no input can reach. Anything profile-guided is a hard error.
	if static_only {
		bad := ""
		if profile_path != "" { bad = "--profile" }
		else if opts.gc_data_profile { bad = "--gc-data-profile" }
		else if opts.prune_cold_blocks { bad = "--prune-cold-blocks" }
		else if split_out_path != "" || split_dir != "" { bad = "--split-out/--split-dir" }
		else if len(keep_funcs_list) > 0 { bad = "--keep-funcs" }
		else if has_keep_pattern { bad = "--keep-pattern" }
		else if has_keep_runtime { bad = "--keep-runtime" }
		if bad != "" {
			fmt.eprintf("error: --static-only forbids %s (profile-guided removal)\n", bad)
			return 2
		}
	}

	t0 := time.now()
	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil {
		fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr)
		return 1
	}
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None {
		fmt.eprintf("error: failed to parse %s: %v\n", in_path, perr)
		return 1
	}
	defer wasm.module_destroy(&m)

	js_data: []u8
	defer delete(js_data)
	if from_js_path != "" {
		jerr: os.Error
		js_data, jerr = os.read_entire_file(from_js_path, context.allocator)
		if jerr != nil {
			fmt.eprintf("error: failed to read JS file %s: %v\n", from_js_path, jerr)
			return 1
		}
		jres := wasm.extract_exports_from_js(string(js_data), &m)
		defer wasm.js_extract_result_destroy(&jres)
		if jres.failed_open && !quiet {
			fmt.eprintf("warning: --from-js failed open (%s); keeping all exports\n", jres.fail_open_reason)
		}
		for ex in jres.exports {
			append(&exports_list, ex)
		}
	}

	if len(keep_patterns_list) > 0 {
		matched_defs, merr := wasm.match_keep_patterns(&m, keep_patterns_list[:])
		if merr != "" {
			fmt.eprintf("error: %s\n", merr)
			return 2
		}
		defer delete(matched_defs)
		for d in matched_defs {
			append(&keep_funcs_list, d)
		}
	}

	opts.exports = exports_list[:]
	opts.closed_table_indices = closed_table_list[:]
	opts.keep_funcs = keep_funcs_list[:]

	prof_data: wasm.Profile_Data
	defer wasm.profile_data_destroy(&prof_data)
	raw_prof_bytes: []u8
	defer delete(raw_prof_bytes)
	if profile_path != "" {
		pdata, pferr := os.read_entire_file(profile_path, context.allocator)
		if pferr != nil {
			fmt.eprintf("error: failed to read profile %s: %v\n", profile_path, pferr)
			return 1
		}
		raw_prof_bytes = pdata
		pserr: wasm.Error
		prof_data, pserr = wasm.parse_profile_data(pdata, len(m.codes))
		if pserr != .None {
			fmt.eprintf("error: invalid profile %s: %v\n", profile_path, pserr)
			return 1
		}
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
	} else if opts.cold_policy == .Split {
		fmt.eprintln("error: --on-cold=split requires --profile=<trace.json>")
		return 2
	}

	if opts.has_profile && opts.cold_policy == .Split {
		is_multi := clusters > 0 || len(cluster_trace_paths) > 0 || split_dir != ""
		if is_multi {
			if split_dir == "" {
				fmt.eprintln("error: multi-chunk split requires --split-dir=<dir>")
				return 2
			}
			_ = os.make_directory_all(split_dir)

			// Parse optional explicit feature trace files.
			ct_profs := make([dynamic]wasm.Profile_Data)
			defer {
				for &p in ct_profs { wasm.profile_data_destroy(&p) }
				delete(ct_profs)
			}
			ct_inputs := make([dynamic]wasm.Cluster_Trace_Input)
			defer delete(ct_inputs)
			ct_names := make([dynamic]string)
			defer {
				for nm in ct_names { delete(nm) }
				delete(ct_names)
			}
			for tpath in cluster_trace_paths {
				tdata, terr := os.read_entire_file(tpath, context.allocator)
				if terr != nil {
					fmt.eprintf("error: failed to read cluster trace %s: %v\n", tpath, terr)
					return 1
				}
				pd, pderr := wasm.parse_profile_data(tdata, len(m.codes))
				delete(tdata)
				if pderr != .None {
					fmt.eprintf("error: invalid cluster trace %s: %v\n", tpath, pderr)
					return 1
				}
				append(&ct_profs, pd)
				cname := derive_chunk_name_from_path(tpath)
				append(&ct_names, cname)
				append(&ct_inputs, wasm.Cluster_Trace_Input{
					name            = cname,
					hot_defs        = ct_profs[len(ct_profs) - 1].hot_defs,
					data_hot_blocks = ct_profs[len(ct_profs) - 1].data_hot_blocks,
				})
			}

			// Extract basename of out_path for manifest.json primary field.
			prim_base := "primary.wasm"
			if out_path != "" {
				slash := strings.last_index_any(out_path, "/\\")
				if slash >= 0 && slash + 1 < len(out_path) {
					prim_base = out_path[slash + 1:]
				} else {
					prim_base = out_path
				}
			}

			ms_out, mserr := wasm.split_module_multi(&m, wasm.Multi_Split_Options{
				shake          = opts,
				clusters       = clusters,
				cluster_traces = ct_inputs[:],
				primary_name   = prim_base,
			})
			if mserr != .None {
				fmt.eprintf("error: multi-chunk split failed: %v\n", mserr)
				return 1
			}
			defer wasm.multi_split_output_destroy(&ms_out)

			if werr := os.write_entire_file(out_path, ms_out.primary_bytes); werr != nil {
				fmt.eprintf("error: failed to write primary %s: %v\n", out_path, werr)
				return 1
			}
			for ch in ms_out.chunks {
				cpath := fmt.tprintf("%s/%s", split_dir, ch.file)
				if werr := os.write_entire_file(cpath, ch.bytes); werr != nil {
					fmt.eprintf("error: failed to write chunk %s: %v\n", cpath, werr)
					return 1
				}
			}
			manifest_path := fmt.tprintf("%s/manifest.json", split_dir)
			if werr := os.write_entire_file(manifest_path, ms_out.manifest_json); werr != nil {
				fmt.eprintf("error: failed to write manifest %s: %v\n", manifest_path, werr)
				return 1
			}
			if dts_out_path != "" {
				pm, perr2 := wasm.parse_module(ms_out.primary_bytes)
				if perr2 != .None {
					fmt.eprintf("error: failed to parse primary for dts: %v\n", perr2)
					return 1
				}
				defer wasm.module_destroy(&pm)
				dts_str, derr := wasm.generate_dts(&pm, wasm.Dts_Options{split_manifest_json = ms_out.manifest_json})
				if derr != .None {
					fmt.eprintf("error: dts generation failed: %v\n", derr)
					return 1
				}
				defer delete(dts_str)
				if werr := os.write_entire_file(dts_out_path, transmute([]u8)dts_str); werr != nil {
					fmt.eprintf("error: failed to write dts %s: %v\n", dts_out_path, werr)
					return 1
				}
			}

			elapsed_ms := time.duration_milliseconds(time.since(t0))
			if report_json {
				fmt.println(string(ms_out.manifest_json))
			} else if !quiet {
				saved := ms_out.orig_bytes - len(ms_out.primary_bytes)
				pct := 100.0 * f64(saved) / f64(ms_out.orig_bytes) if ms_out.orig_bytes > 0 else 0.0
				fmt.printf("wasmshake (multi-split, %d chunks): %s -> %s (+ %s/manifest.json) in %.2f ms\n",
					len(ms_out.chunks), in_path, out_path, split_dir, elapsed_ms)
				fmt.printf("  Primary:    %d B -> %d B (initial saved %d B, -%.2f%%)\n",
					ms_out.orig_bytes, len(ms_out.primary_bytes), saved, pct)
				for ch in ms_out.chunks {
					fmt.printf("  %-14s %d B (%d funcs, %d trampolines)\n", ch.file, len(ch.bytes), ch.func_count, ch.trampoline_count)
				}
			}
			return 0
		}

		if split_out_path == "" {
			fmt.eprintln("error: --on-cold=split requires --split-out=<secondary.wasm> or --split-dir=<dir>")
			return 2
		}
		sout, serr := wasm.split_module(&m, opts)
		if serr != .None {
			fmt.eprintf("error: split failed: %v\n", serr)
			return 1
		}
		defer wasm.split_output_destroy(&sout)

		if werr := os.write_entire_file(out_path, sout.primary_bytes); werr != nil {
			fmt.eprintf("error: failed to write primary %s: %v\n", out_path, werr)
			return 1
		}
		if werr := os.write_entire_file(split_out_path, sout.secondary_bytes); werr != nil {
			fmt.eprintf("error: failed to write secondary %s: %v\n", split_out_path, werr)
			return 1
		}
		elapsed_ms := time.duration_milliseconds(time.since(t0))
		srep := sout.report
		if report_json {
			fmt.print("{")
			fmt.printf(
				`"mode":"split","origBytes":%d,"primaryBytes":%d,"secondaryBytes":%d,"origFuncs":%d,"hotFuncs":%d,"entryColdFuncs":%d,"secColdFuncs":%d,"deadFuncs":%d,"hotExportsForSecondary":%d,"coldDataMovedBytes":%d,"outlinedRegions":%d,"outlinedBytes":%d,"elapsedMs":%.2f`,
				srep.orig_bytes, srep.primary_bytes, srep.secondary_bytes,
				srep.orig_funcs, srep.hot_funcs, srep.entry_cold_funcs, srep.sec_cold_funcs,
				srep.dead_funcs, srep.hot_exports_sec, srep.cold_data_moved_bytes, srep.outlined_regions, srep.outlined_bytes, elapsed_ms,
			)
			fmt.println("}")
		} else if !quiet {
			saved := srep.orig_bytes - srep.primary_bytes
			pct := 0.0
			if srep.orig_bytes > 0 { pct = 100.0 * f64(saved) / f64(srep.orig_bytes) }
			fmt.printf("wasmshake (profile-split): %s -> %s + %s in %.2f ms\n", in_path, out_path, split_out_path, elapsed_ms)
			fmt.printf("  Primary:    %d B -> %d B (initial saved %d B, -%.2f%%)\n", srep.orig_bytes, srep.primary_bytes, saved, pct)
			fmt.printf("  Secondary:  %d B (lazy-loaded on first cold call; cold data moved=%d B)\n", srep.secondary_bytes, srep.cold_data_moved_bytes)
			fmt.printf("  Funcs:      %d total -> %d hot, %d entry-cold trampolines, %d secondary cold, %d dead\n",
				srep.orig_funcs, srep.hot_funcs, srep.entry_cold_funcs, srep.sec_cold_funcs, srep.dead_funcs)
			if srep.outlined_regions > 0 {
				fmt.printf("  Outlined:   %d cold arms of hot functions (%d B) moved to the secondary\n", srep.outlined_regions, srep.outlined_bytes)
			}
		}
		return 0
	}

	out_bytes, rep, serr := wasm.shake_module(&m, opts)
	if serr != .None {
		fmt.eprintf("error: shake failed: %v\n", serr)
		return 1
	}
	defer delete(out_bytes)

	trep: wasm.Cf_Trampoline_Report
	defer wasm.cf_trampoline_report_destroy(&trep)
	if cf_trampolines {
		tm, tmerr := wasm.parse_module(out_bytes)
		if tmerr != .None {
			fmt.eprintf("error: failed to parse shaken output for --cf-trampolines: %v\n", tmerr)
			return 1
		}
		tbytes, tr, terr := wasm.inject_cf_trampolines(&tm, wasm.Cf_Trampoline_Options{
			spec               = cf_trampolines_spec,
			force_create_table = true,
		})
		wasm.module_destroy(&tm)
		if terr != .None {
			wasm.cf_trampoline_report_destroy(&tr)
			fmt.eprintf("error: --cf-trampolines failed: %v\n", terr)
			return 1
		}
		trep = tr
		if trep.applied {
			delete(out_bytes)
			out_bytes = tbytes
			rep.out_bytes = len(out_bytes)
		} else {
			delete(tbytes)
		}
	}

	werr := os.write_entire_file(out_path, out_bytes)
	if werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
		return 1
	}
	if dts_out_path != "" {
		om, oerr2 := wasm.parse_module(out_bytes)
		if oerr2 != .None {
			fmt.eprintf("error: failed to parse output for dts: %v\n", oerr2)
			return 1
		}
		defer wasm.module_destroy(&om)
		dts_str, derr := wasm.generate_dts(&om)
		if derr != .None {
			fmt.eprintf("error: dts generation failed: %v\n", derr)
			return 1
		}
		defer delete(dts_str)
		if werr2 := os.write_entire_file(dts_out_path, transmute([]u8)dts_str); werr2 != nil {
			fmt.eprintf("error: failed to write dts %s: %v\n", dts_out_path, werr2)
			return 1
		}
	}
	if attest_out_path != "" {
		lr_sha := leadin_receipt_sha256
		lr_sha_owned := false
		defer if lr_sha_owned { delete(lr_sha) }
		if leadin_receipt_path != "" && lr_sha == "" {
			lr_bytes, lerr := os.read_entire_file(leadin_receipt_path, context.allocator)
			if lerr != nil {
				fmt.eprintf("error: failed to read leadin receipt %s: %v\n", leadin_receipt_path, lerr)
				return 1
			}
			lr_sha = wasm.sha256_hex(lr_bytes)
			lr_sha_owned = true
			delete(lr_bytes)
		}
		att_json, aerr := wasm.generate_attestation_json(data, out_bytes, opts, wasm.Attest_Extra{
			profile_bytes         = raw_prof_bytes,
			leadin_receipt_sha256 = lr_sha,
		})
		if aerr != .None {
			fmt.eprintf("error: attestation generation failed: %v\n", aerr)
			return 1
		}
		defer delete(att_json)
		if werr3 := os.write_entire_file(attest_out_path, transmute([]u8)att_json); werr3 != nil {
			fmt.eprintf("error: failed to write attestation %s: %v\n", attest_out_path, werr3)
			return 1
		}
	}
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	if report_json {
		// Re-parse output imports to report exact kept & pruned imports for JS<->Wasm metadce.
		m_out, oerr := wasm.parse_module(out_bytes)
		defer if oerr == .None { wasm.module_destroy(&m_out) }
		kept_imp_set := make(map[string]bool)
		defer delete(kept_imp_set)
		if oerr == .None {
			for imp in m_out.imports {
				kept_imp_set[fmt.tprintf("%s\x00%s", imp.module_name, imp.field_name)] = true
			}
		}
		fmt.print("{")
		fmt.printf(
			`"origBytes":%d,"outBytes":%d,"origFuncs":%d,"keptFuncs":%d,"origFuncImports":%d,"keptFuncImports":%d,"origTags":%d,"keptTags":%d,"origTypes":%d,"keptTypes":%d,"origGlobals":%d,"keptGlobals":%d,"origExports":%d,"keptExports":%d,"origTableSlots":%d,"liveTableSlots":%d,"prunedTableSlots":%d,"origDataBytes":%d,"keptDataBytes":%d,"dataZeroBytesTrimmed":%d,"relocTableApplied":%v,"relocDeadDataSyms":%d,"relocZeroedDataBytes":%d,"icfFoldedFuncs":%d,"icfSavedCodeBytes":%d,"devirtSigs":%d,"devirtSites":%d,"profileApplied":%v,"profileHotFuncs":%d,"profileColdFuncs":%d,"profileColdStubs":%d,"profileDataZeroedBytes":%d,"profilePrunedBlocks":%d,"profileFoldedColdCalls":%d,"profileTruncatedTails":%d,"compactNopsStripped":%d,"compactLocalsRemoved":%d,"optPeepholeEdits":%d,"optDaeFuncs":%d,"optDaeParams":%d,"optInlinedFuncs":%d,"optInlinedSites":%d,"optBytesSaved":%d,"superoptRuns":%d,"superoptBytesSaved":%d,"inlinedMathImports":%d,"reorderedFuncs":%v,"elapsedMs":%.2f,"prunedImports":[`,
			rep.orig_bytes, rep.out_bytes,
			rep.orig_funcs, rep.kept_funcs,
			rep.orig_func_imports, rep.kept_func_imports,
			rep.orig_tags, rep.kept_tags,
			rep.orig_types, rep.kept_types,
			rep.orig_globals, rep.kept_globals,
			rep.orig_exports, rep.kept_exports,
			rep.orig_table_slots, rep.live_table_slots, rep.pruned_table_slots,
			rep.orig_data_bytes, rep.kept_data_bytes, rep.data_zero_bytes_trimmed,
			rep.reloc_table_applied, rep.reloc_dead_data_syms, rep.reloc_zeroed_data_bytes,
			rep.icf_folded_funcs, rep.icf_saved_code_bytes,
			rep.devirt_sigs, rep.devirt_sites,
			rep.profile_applied, rep.profile_hot_funcs, rep.profile_cold_funcs, rep.profile_cold_stubs,
			rep.profile_data_zeroed_bytes, rep.profile_pruned_blocks, rep.profile_folded_cold_calls,
			rep.profile_truncated_tails, rep.compact_nops_stripped, rep.compact_locals_removed,
			rep.opt_peephole_edits, rep.opt_dae_funcs, rep.opt_dae_params,
			rep.opt_inlined_funcs, rep.opt_inlined_sites, rep.opt_bytes_saved,
			rep.superopt_runs, rep.superopt_bytes_saved, rep.inlined_math_imports, rep.reordered_funcs,
			elapsed_ms,
		)
		first := true
		for imp in m.imports {
			if imp.kind != .Func && imp.kind != .Tag { continue }
			key := fmt.tprintf("%s\x00%s", imp.module_name, imp.field_name)
			if !kept_imp_set[key] {
				if !first { fmt.print(",") }
				first = false
				fmt.print("{")
				fmt.printf(`"module":%q,"name":%q`, imp.module_name, imp.field_name)
				fmt.print("}")
			}
		}
		if trep.applied {
			tbuf := make([dynamic]u8, 0, 256)
			defer delete(tbuf)
			wasm.write_trampolines_json(&tbuf, &trep)
			fmt.printf(`],"trampolines":%s}` + "\n", string(tbuf[:]))
		} else {
			fmt.println("]}")
		}
	} else if !quiet {
		saved := rep.orig_bytes - rep.out_bytes
		pct := 0.0
		if rep.orig_bytes > 0 { pct = 100.0 * f64(saved) / f64(rep.orig_bytes) }
		mode := "sig-filtered" if opts.prune_indirect_by_sig else "conservative"
		slot_mode := "trap-stub" if rep.used_trap_stub else "sparse-elem"
		fmt.printf("wasmshake (%s, %s): %s -> %s in %.2f ms\n", mode, slot_mode, in_path, out_path, elapsed_ms)
		fmt.printf("  Size:       %d B -> %d B (saved %d B, -%.2f%%)\n", rep.orig_bytes, rep.out_bytes, saved, pct)
		fmt.printf("  Code:       %d B -> %d B\n", rep.orig_code_bytes, rep.kept_code_bytes)
		fmt.printf("  Data:       %d B -> %d B (%d -> %d segs, zeros trimmed=%d B)\n",
			rep.orig_data_bytes, rep.kept_data_bytes, rep.orig_datas, rep.kept_datas, rep.data_zero_bytes_trimmed)
		fmt.printf("  Funcs:      %d -> %d defined | imports %d -> %d\n",
			rep.orig_funcs, rep.kept_funcs, rep.orig_func_imports, rep.kept_func_imports)
		fmt.printf("  Types:      %d -> %d | Globals: %d -> %d | Tags: %d -> %d | Exports: %d -> %d\n",
			rep.orig_types, rep.kept_types, rep.orig_globals, rep.kept_globals,
			rep.orig_tags, rep.kept_tags, rep.orig_exports, rep.kept_exports)
		fmt.printf("  Table:      %d slots -> %d live, %d pruned (sparse segs=%d, stub=%v)\n",
			rep.orig_table_slots, rep.live_table_slots, rep.pruned_table_slots, rep.sparse_elem_segments, rep.used_trap_stub)
		if rep.reloc_dead_data_syms > 0 || rep.reloc_table_applied {
			fmt.printf("  Reloc-GC:   3-way table=%v | %d dead DATA symbols zeroed (%d non-zero bytes reclaimed)\n",
				rep.reloc_table_applied, rep.reloc_dead_data_syms, rep.reloc_zeroed_data_bytes)
		}
		if rep.icf_folded_funcs > 0 {
			fmt.printf("  ICF:        %d identical functions folded (%d code bytes saved)\n",
				rep.icf_folded_funcs, rep.icf_saved_code_bytes)
		}
		if rep.profile_applied {
			fmt.printf("  Profile:    %d hot funcs kept | %d cold refs collapsed into %d per-sig 3B trap stubs\n",
				rep.profile_hot_funcs, rep.profile_cold_funcs, rep.profile_cold_stubs)
			if rep.profile_data_zeroed_bytes > 0 || rep.profile_pruned_blocks > 0 || rep.profile_folded_cold_calls > 0 {
				fmt.printf("  Extreme:    %d B cold .data zeroed | %d cold blocks pruned | %d cold calls folded | %d tails truncated\n",
					rep.profile_data_zeroed_bytes, rep.profile_pruned_blocks, rep.profile_folded_cold_calls, rep.profile_truncated_tails)
			}
		}
		if rep.compact_nops_stripped > 0 || rep.compact_locals_removed > 0 {
			fmt.printf("  Compact:    %d nops stripped | %d dead locals removed\n",
				rep.compact_nops_stripped, rep.compact_locals_removed)
		}
		if rep.opt_peephole_edits > 0 || rep.opt_dae_funcs > 0 || rep.opt_inlined_funcs > 0 {
			fmt.printf("  Opt:        %d peephole edits | %d DAE funcs (-%d params) | %d leaves inlined (%d sites) | -%d B\n",
				rep.opt_peephole_edits, rep.opt_dae_funcs, rep.opt_dae_params,
				rep.opt_inlined_funcs, rep.opt_inlined_sites, rep.opt_bytes_saved)
		}
		if rep.superopt_runs > 0 {
			fmt.printf("  Superopt:   %d E-Graph runs rewritten (-%d B)\n", rep.superopt_runs, rep.superopt_bytes_saved)
		}
		if rep.inlined_math_imports > 0 {
			fmt.printf("  MathInline: %d pure Math.* imports replaced with pure-Wasm bodies\n", rep.inlined_math_imports)
		}
		if rep.reordered_funcs {
			fmt.println("  Reorder:    DFS call-graph + hot-LEB function ordering applied")
		}
		if rep.devirt_sigs > 0 {
			fmt.printf("  Devirt:     %d single-target sigs (%d call_indirect sites rewritten)\n",
				rep.devirt_sigs, rep.devirt_sites)
		}
		if trep.applied {
			fmt.printf("  CF-Tramp:   %d pre-compiled callback slots at table[0]+%d (%d sigs, +%d B, 0 WebAssembly.Module())\n",
				trep.total_slots, trep.base_slot, trep.added_imports, trep.out_bytes - trep.orig_bytes)
		}
	}
	return 0
}

cmd_expose_globals :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: expose-globals requires <in.wasm> -o <exposed.wasm>")
		return 2
	}
	in_path := ""
	out_path := ""
	quiet := false
	report_json := false

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) { fmt.eprintln("error: -o requires an output path"); return 2 }
			out_path = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") { out_path = arg[3:] }
		else if strings.has_prefix(arg, "--out=") { out_path = arg[6:] }
		else if arg == "--quiet" { quiet = true }
		else if arg == "--report-json" { report_json = true }
		else if !strings.has_prefix(arg, "-") && in_path == "" { in_path = arg }
		else { fmt.eprintf("error: unknown expose-globals option: %s\n", arg); return 2 }
		i += 1
	}
	if in_path == "" || out_path == "" {
		fmt.eprintln("error: expose-globals requires <in.wasm> and -o <exposed.wasm>")
		return 2
	}

	t0 := time.now()
	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil { fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr); return 1 }
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None { fmt.eprintf("error: failed to parse %s: %v\n", in_path, perr); return 1 }
	defer wasm.module_destroy(&m)

	out_bytes, rep, eerr := wasm.expose_globals_module(&m)
	if eerr != .None { fmt.eprintf("error: expose-globals failed: %v\n", eerr); return 1 }
	defer delete(out_bytes)

	if werr := os.write_entire_file(out_path, out_bytes); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
		return 1
	}
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	if report_json {
		fmt.print("{")
		fmt.printf(`"origBytes":%d,"outBytes":%d,"exposedGlobals":%d,"exposedMemory":%v,"elapsedMs":%.2f`,
			rep.orig_bytes, rep.out_bytes, rep.exposed_globals, rep.exposed_memory, elapsed_ms)
		fmt.println("}")
	} else if !quiet {
		fmt.printf("wasmshake expose-globals: %s -> %s in %.2f ms (%d mutable globals + mem=%v exported)\n",
			in_path, out_path, elapsed_ms, rep.exposed_globals, rep.exposed_memory)
	}
	return 0
}

cmd_preinit :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: preinit requires <in.wasm> --snapshot=<snap.bin> -o <preinit.wasm>")
		return 2
	}
	in_path := ""
	out_path := ""
	snap_path := ""
	drop_start := false
	quiet := false
	report_json := false
	noop_list := make([dynamic]string)
	defer delete(noop_list)

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) { fmt.eprintln("error: -o requires an output path"); return 2 }
			out_path = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") { out_path = arg[3:] }
		else if strings.has_prefix(arg, "--out=") { out_path = arg[6:] }
		else if strings.has_prefix(arg, "--snapshot=") { snap_path = arg[len("--snapshot="):] }
		else if strings.has_prefix(arg, "--noop=") {
			raw := arg[len("--noop="):]
			for part in strings.split_iterator(&raw, ",") {
				t := strings.trim_space(part)
				if len(t) > 0 { append(&noop_list, t) }
			}
		} else if arg == "--drop-start" { drop_start = true }
		else if arg == "--quiet" { quiet = true }
		else if arg == "--report-json" { report_json = true }
		else if !strings.has_prefix(arg, "-") && in_path == "" { in_path = arg }
		else { fmt.eprintf("error: unknown preinit option: %s\n", arg); return 2 }
		i += 1
	}
	if in_path == "" || out_path == "" || snap_path == "" {
		fmt.eprintln("error: preinit requires <in.wasm>, --snapshot=<snap.bin>, and -o <preinit.wasm>")
		return 2
	}

	t0 := time.now()
	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil { fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr); return 1 }
	defer delete(data)

	snap_data, serr := os.read_entire_file(snap_path, context.allocator)
	if serr != nil { fmt.eprintf("error: failed to read snapshot %s: %v\n", snap_path, serr); return 1 }
	defer delete(snap_data)

	m, perr := wasm.parse_module(data)
	if perr != .None { fmt.eprintf("error: failed to parse %s: %v\n", in_path, perr); return 1 }
	defer wasm.module_destroy(&m)

	out_bytes, rep, prerr := wasm.preinit_module(&m, wasm.Preinit_Options{
		snapshot_bytes = snap_data,
		noop_funcs     = noop_list[:],
		drop_start     = drop_start,
	})
	if prerr != .None { fmt.eprintf("error: preinit failed: %v\n", prerr); return 1 }
	defer delete(out_bytes)

	if werr := os.write_entire_file(out_path, out_bytes); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
		return 1
	}
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	if report_json {
		fmt.print("{")
		fmt.printf(`"origBytes":%d,"outBytes":%d,"memPages":%d,"patchedGlobals":%d,"noopedFuncs":%d,"droppedStart":%v,"dataSegments":%d,"dataBytes":%d,"elapsedMs":%.2f`,
			rep.orig_bytes, rep.out_bytes, rep.mem_pages, rep.patched_globals, rep.nooped_funcs,
			rep.dropped_start, rep.data_segments, rep.data_bytes, elapsed_ms)
		fmt.println("}")
	} else if !quiet {
		fmt.printf("wasmshake preinit: %s -> %s in %.2f ms\n", in_path, out_path, elapsed_ms)
		fmt.printf("  Memory:     %d pages | %d active data segments (%d B non-zero)\n", rep.mem_pages, rep.data_segments, rep.data_bytes)
		fmt.printf("  Patched:    %d globals | %d no-op funcs | drop-start=%v\n", rep.patched_globals, rep.nooped_funcs, rep.dropped_start)
	}
	return 0
}

derive_chunk_name_from_path :: proc(path: string, allocator := context.allocator) -> string {
	base := path
	if slash := strings.last_index_any(base, "/\\"); slash >= 0 {
		base = base[slash + 1:]
	}
	if dot := strings.last_index_byte(base, '.'); dot > 0 {
		base = base[:dot]
	}
	buf := make([dynamic]u8, 0, len(base) + 8, allocator)
	if !strings.has_prefix(base, "chunk_") {
		append(&buf, ..transmute([]u8)string("chunk_"))
	}
	for i in 0 ..< len(base) {
		ch := base[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' {
			append(&buf, ch)
		} else {
			append(&buf, '_')
		}
	}
	return string(buf[:])
}

cmd_dts :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: dts requires <in.wasm> [-o <out.d.ts>]")
		return 2
	}
	in_path := ""
	out_path := ""
	mod_name := ""
	manifest_path := ""
	quiet := false

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) { fmt.eprintln("error: -o requires an output path"); return 2 }
			out_path = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") { out_path = arg[3:] }
		else if strings.has_prefix(arg, "--out=") { out_path = arg[6:] }
		else if strings.has_prefix(arg, "--module-name=") { mod_name = arg[len("--module-name="):] }
		else if strings.has_prefix(arg, "--split-manifest=") { manifest_path = arg[len("--split-manifest="):] }
		else if arg == "--quiet" { quiet = true }
		else if !strings.has_prefix(arg, "-") && in_path == "" { in_path = arg }
		else { fmt.eprintf("error: unknown dts option: %s\n", arg); return 2 }
		i += 1
	}
	if in_path == "" {
		fmt.eprintln("error: dts requires <in.wasm>")
		return 2
	}

	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil { fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr); return 1 }
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None { fmt.eprintf("error: failed to parse %s: %v\n", in_path, perr); return 1 }
	defer wasm.module_destroy(&m)

	manifest_bytes: []u8
	defer delete(manifest_bytes)
	if manifest_path != "" {
		merr: os.Error
		manifest_bytes, merr = os.read_entire_file(manifest_path, context.allocator)
		if merr != nil { fmt.eprintf("error: failed to read manifest %s: %v\n", manifest_path, merr); return 1 }
	}

	dts_str, derr := wasm.generate_dts(&m, wasm.Dts_Options{
		module_name         = mod_name,
		split_manifest_json = manifest_bytes,
	})
	if derr != .None { fmt.eprintf("error: dts failed: %v\n", derr); return 1 }
	defer delete(dts_str)

	if out_path == "" {
		fmt.print(dts_str)
	} else {
		if werr := os.write_entire_file(out_path, transmute([]u8)dts_str); werr != nil {
			fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
			return 1
		}
		if !quiet {
			fmt.printf("wasmshake dts: %s -> %s (%d B, %d imports, %d exports)\n",
				in_path, out_path, len(dts_str), len(m.imports), len(m.exports))
		}
	}
	return 0
}

cmd_specialize :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: specialize requires <in.wasm> --spec=<export>:<argIdx>=<val>[,...] -o <out.wasm>")
		return 2
	}
	in_path := ""
	out_path := ""
	dts_out_path := ""
	keep_sig := false
	run_opt := true
	closed_tables := false
	strip_custom := false
	quiet := false
	report_json := false

	raw_specs := make([dynamic]string)
	defer delete(raw_specs)

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) { fmt.eprintln("error: -o requires an output path"); return 2 }
			out_path = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") { out_path = arg[3:] }
		else if strings.has_prefix(arg, "--out=") { out_path = arg[6:] }
		else if strings.has_prefix(arg, "--spec=") { append(&raw_specs, arg[len("--spec="):]) }
		else if arg == "--keep-signature" { keep_sig = true }
		else if arg == "--no-opt" { run_opt = false }
		else if arg == "--closed-tables" { closed_tables = true }
		else if arg == "--strip-custom" { strip_custom = true }
		else if strings.has_prefix(arg, "--dts-out=") { dts_out_path = arg[len("--dts-out="):] }
		else if arg == "--quiet" { quiet = true }
		else if arg == "--report-json" { report_json = true }
		else if !strings.has_prefix(arg, "-") && in_path == "" { in_path = arg }
		else { fmt.eprintf("error: unknown specialize option: %s\n", arg); return 2 }
		i += 1
	}

	if in_path == "" || out_path == "" || len(raw_specs) == 0 {
		fmt.eprintln("error: specialize requires <in.wasm>, at least one --spec=<exp>:<idx>=<val>, and -o <out.wasm>")
		return 2
	}

	targets := make([dynamic]wasm.Spec_Target)
	defer {
		for t in targets { delete(t.args) }
		delete(targets)
	}
	for rs in raw_specs {
		colon := strings.index_byte(rs, ':')
		if colon <= 0 || colon + 1 >= len(rs) {
			fmt.eprintf("error: invalid --spec format %q (expected <export>:<argIdx>=<val>[,...])\n", rs)
			return 2
		}
		exp_name := rs[:colon]
		rest_s := rs[colon + 1:]
		sargs := make([dynamic]wasm.Spec_Arg)
		for part in strings.split_iterator(&rest_s, ",") {
			t := strings.trim_space(part)
			if len(t) == 0 { continue }
			eq := strings.index_byte(t, '=')
			if eq <= 0 || eq + 1 >= len(t) {
				delete(sargs)
				fmt.eprintf("error: invalid binding %q in --spec=%s\n", t, rs)
				return 2
			}
			aidx, ok := strconv.parse_uint(t[:eq])
			if !ok {
				delete(sargs)
				fmt.eprintf("error: invalid arg index %q in --spec=%s\n", t[:eq], rs)
				return 2
			}
			append(&sargs, wasm.Spec_Arg{arg_idx = u32(aidx), raw_val = t[eq + 1:]})
		}
		if len(sargs) == 0 {
			delete(sargs)
			fmt.eprintf("error: empty bindings in --spec=%s\n", rs)
			return 2
		}
		append(&targets, wasm.Spec_Target{export_name = exp_name, args = sargs[:]})
	}

	t0 := time.now()
	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil { fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr); return 1 }
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None { fmt.eprintf("error: failed to parse %s: %v\n", in_path, perr); return 1 }
	defer wasm.module_destroy(&m)

	out_bytes, rep, serr := wasm.specialize_module(&m, wasm.Specialize_Options{
		targets        = targets[:],
		keep_signature = keep_sig,
		run_opt        = run_opt,
		closed_tables  = closed_tables,
		strip_custom   = strip_custom,
	})
	if serr != .None { fmt.eprintf("error: specialize failed: %v\n", serr); return 1 }
	defer delete(out_bytes)

	if werr := os.write_entire_file(out_path, out_bytes); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
		return 1
	}

	if dts_out_path != "" {
		om, oerr := wasm.parse_module(out_bytes)
		if oerr != .None { fmt.eprintf("error: failed to parse output for dts: %v\n", oerr); return 1 }
		defer wasm.module_destroy(&om)
		dts_str, derr := wasm.generate_dts(&om)
		if derr != .None { fmt.eprintf("error: dts generation failed: %v\n", derr); return 1 }
		defer delete(dts_str)
		if werr := os.write_entire_file(dts_out_path, transmute([]u8)dts_str); werr != nil {
			fmt.eprintf("error: failed to write dts %s: %v\n", dts_out_path, werr)
			return 1
		}
	}

	elapsed_ms := time.duration_milliseconds(time.since(t0))
	if report_json {
		fmt.print("{")
		fmt.printf(
			`"origBytes":%d,"outBytes":%d,"origFuncs":%d,"keptFuncs":%d,"targetsSpecialized":%d,"clonesCreated":%d,"constantsFolded":%d,"loadsFolded":%d,"ifsFolded":%d,"switchesFolded":%d,"deadArmsEliminated":%d,"roMemoryEnabled":%v,"elapsedMs":%.2f`,
			rep.orig_bytes, rep.out_bytes, rep.orig_funcs, rep.kept_funcs,
			rep.targets_specialized, rep.clones_created, rep.constants_folded, rep.loads_folded,
			rep.ifs_folded, rep.switches_folded, rep.dead_arms_eliminated, rep.ro_memory_enabled, elapsed_ms,
		)
		fmt.println("}")
	} else if !quiet {
		saved := rep.orig_bytes - rep.out_bytes
		pct := 100.0 * f64(saved) / f64(rep.orig_bytes) if rep.orig_bytes > 0 else 0.0
		fmt.printf("wasmshake specialize: %s -> %s in %.2f ms\n", in_path, out_path, elapsed_ms)
		fmt.printf("  Size:       %d B -> %d B (saved %d B, -%.2f%%)\n", rep.orig_bytes, rep.out_bytes, saved, pct)
		fmt.printf("  Funcs:      %d -> %d | clones=%d | ro_mem=%v\n", rep.orig_funcs, rep.kept_funcs, rep.clones_created, rep.ro_memory_enabled)
		fmt.printf("  Folded:     %d consts | %d loads | %d ifs | %d switches | %d dead arms\n",
			rep.constants_folded, rep.loads_folded, rep.ifs_folded, rep.switches_folded, rep.dead_arms_eliminated)
	}
	return 0
}

cmd_split :: proc(args: []string) -> int {
	// Convenience alias: injects `--on-cold=split` and defaults `-o <split-dir>/primary.wasm` if `-o` omitted!
	forwarded := make([dynamic]string, 0, len(args) + 3)
	defer delete(forwarded)
	has_on_cold := false
	has_out := false
	split_dir := ""
	for a in args {
		if strings.has_prefix(a, "--on-cold=") { has_on_cold = true }
		if a == "-o" || a == "--out" || strings.has_prefix(a, "-o=") || strings.has_prefix(a, "--out=") { has_out = true }
		if strings.has_prefix(a, "--split-dir=") { split_dir = a[len("--split-dir="):] }
		append(&forwarded, a)
	}
	if !has_on_cold { append(&forwarded, "--on-cold=split") }
	auto_out := ""
	if !has_out && split_dir != "" {
		auto_out = fmt.tprintf("-o=%s/primary.wasm", split_dir)
		append(&forwarded, auto_out)
	}
	return cmd_shake(forwarded[:])
}

cmd_fuse :: proc(args: []string) -> int {
	if len(args) < 2 {
		fmt.eprintln("error: fuse requires <a.wasm> <b.wasm> [<c.wasm>...] -o <fused.wasm>")
		return 2
	}
	in_paths := make([dynamic]string)
	defer delete(in_paths)
	prefixes := make([dynamic]string)
	defer delete(prefixes)
	out_path := ""
	dts_out_path := ""
	run_opt := true
	strip_custom := false
	quiet := false
	report_json := false

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) { fmt.eprintln("error: -o requires an output path"); return 2 }
			out_path = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") { out_path = arg[3:] }
		else if strings.has_prefix(arg, "--out=") { out_path = arg[6:] }
		else if strings.has_prefix(arg, "--prefixes=") {
			raw := arg[len("--prefixes="):]
			for part in strings.split_iterator(&raw, ",") {
				append(&prefixes, part)
			}
		} else if strings.has_prefix(arg, "--dts-out=") { dts_out_path = arg[len("--dts-out="):] }
		else if arg == "--no-opt" { run_opt = false }
		else if arg == "--strip-custom" { strip_custom = true }
		else if arg == "--quiet" { quiet = true }
		else if arg == "--report-json" { report_json = true }
		else if !strings.has_prefix(arg, "-") { append(&in_paths, arg) }
		else { fmt.eprintf("error: unknown fuse option: %s\n", arg); return 2 }
		i += 1
	}

	if len(in_paths) < 2 || out_path == "" {
		fmt.eprintln("error: fuse requires at least 2 input .wasm files and -o <fused.wasm>")
		return 2
	}

	t0 := time.now()
	raw_files := make([][]u8, len(in_paths))
	defer {
		for f in raw_files { delete(f) }
		delete(raw_files)
	}
	mods := make([]wasm.Module, len(in_paths))
	parsed_cnt := 0
	defer {
		for k in 0 ..< parsed_cnt { wasm.module_destroy(&mods[k]) }
		delete(mods)
	}
	mod_ptrs := make([]^wasm.Module, len(in_paths))
	defer delete(mod_ptrs)

	for p, idx in in_paths {
		d, rerr := os.read_entire_file(p, context.allocator)
		if rerr != nil { fmt.eprintf("error: failed to read %s: %v\n", p, rerr); return 1 }
		raw_files[idx] = d
		m, perr := wasm.parse_module(d)
		if perr != .None { fmt.eprintf("error: failed to parse %s: %v\n", p, perr); return 1 }
		mods[idx] = m
		mod_ptrs[idx] = &mods[idx]
		parsed_cnt += 1
	}

	out_bytes, rep, ferr := wasm.fuse_modules(mod_ptrs, wasm.Fuse_Options{
		prefixes     = prefixes[:],
		run_opt      = run_opt,
		strip_custom = strip_custom,
	})
	if ferr != .None { fmt.eprintf("error: fuse failed: %v\n", ferr); return 1 }
	defer delete(out_bytes)

	if werr := os.write_entire_file(out_path, out_bytes); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
		return 1
	}

	if dts_out_path != "" {
		om, oerr := wasm.parse_module(out_bytes)
		if oerr != .None { fmt.eprintf("error: failed to parse fused output for dts: %v\n", oerr); return 1 }
		defer wasm.module_destroy(&om)
		dts_str, derr := wasm.generate_dts(&om)
		if derr != .None { fmt.eprintf("error: dts generation failed: %v\n", derr); return 1 }
		defer delete(dts_str)
		if werr := os.write_entire_file(dts_out_path, transmute([]u8)dts_str); werr != nil {
			fmt.eprintf("error: failed to write dts %s: %v\n", dts_out_path, werr)
			return 1
		}
	}

	elapsed_ms := time.duration_milliseconds(time.since(t0))
	if report_json {
		fmt.print("{")
		fmt.printf(
			`"inputModules":%d,"sumInputBytes":%d,"outBytes":%d,"totalMemories":%d,"totalTables":%d,"origFuncs":%d,"keptFuncs":%d,"origImports":%d,"dedupedImports":%d,"exportsCount":%d,"icfFoldedFuncs":%d,"icfSavedBytes":%d,"optBytesSaved":%d,"elapsedMs":%.2f`,
			rep.input_modules, rep.sum_input_bytes, rep.out_bytes, rep.total_memories, rep.total_tables,
			rep.orig_funcs, rep.kept_funcs, rep.orig_imports, rep.deduped_imports, rep.exports_count,
			rep.icf_folded_funcs, rep.icf_saved_bytes, rep.opt_bytes_saved, elapsed_ms,
		)
		fmt.println("}")
	} else if !quiet {
		saved := rep.sum_input_bytes - rep.out_bytes
		pct := 100.0 * f64(saved) / f64(rep.sum_input_bytes) if rep.sum_input_bytes > 0 else 0.0
		fmt.printf("wasmshake fuse (%d modules): -> %s in %.2f ms\n", rep.input_modules, out_path, elapsed_ms)
		fmt.printf("  Size:       %d B -> %d B (diff %+d B, %.2f%%)\n", rep.sum_input_bytes, rep.out_bytes, -saved, -pct)
		fmt.printf("  Resources:  %d memories | %d tables | %d -> %d funcs | %d deduped imports | %d exports\n",
			rep.total_memories, rep.total_tables, rep.orig_funcs, rep.kept_funcs, rep.deduped_imports, rep.exports_count)
		if rep.icf_folded_funcs > 0 || rep.opt_bytes_saved > 0 {
			fmt.printf("  Cross-Opt:  %d ICF folded (-%d B) | opt -%d B\n", rep.icf_folded_funcs, rep.icf_saved_bytes, rep.opt_bytes_saved)
		}
	}
	return 0
}

cmd_defrag :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: defrag requires <in.wasm> -o <out.wasm>")
		return 2
	}
	in_path := ""
	out_path := ""
	profile_path := ""
	quiet := false
	report_json := false
	opts := wasm.Defrag_Options{shrink_memory_min = -1}
	exports_list := make([dynamic]string)
	defer delete(exports_list)

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) { fmt.eprintln("error: -o requires an output path"); return 2 }
			out_path = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") { out_path = arg[3:] }
		else if strings.has_prefix(arg, "--out=") { out_path = arg[6:] }
		else if arg == "--defrag-relocs" { opts.defrag_relocs = true }
		else if strings.has_prefix(arg, "--shrink-memory-min=") {
			val := arg[len("--shrink-memory-min="):]
			if val == "auto" {
				opts.shrink_memory_min = 0
			} else if n, ok := strconv.parse_int(val); ok && n > 0 {
				opts.shrink_memory_min = n
			} else {
				fmt.eprintf("error: invalid --shrink-memory-min value: %s\n", arg)
				return 2
			}
		} else if strings.has_prefix(arg, "--stack-size=") {
			if n, ok := strconv.parse_int(arg[len("--stack-size="):]); ok && n > 0 {
				opts.stack_size = n
			} else {
				fmt.eprintf("error: invalid --stack-size value: %s\n", arg)
				return 2
			}
		} else if strings.has_prefix(arg, "--data-base=") {
			if n, ok := strconv.parse_int(arg[len("--data-base="):]); ok && n > 0 {
				opts.data_base = n
			} else {
				fmt.eprintf("error: invalid --data-base value: %s\n", arg)
				return 2
			}
		} else if strings.has_prefix(arg, "--profile=") {
			profile_path = arg[len("--profile="):]
		} else if strings.has_prefix(arg, "--exports=") {
			raw := arg[len("--exports="):]
			for part in strings.split_iterator(&raw, ",") {
				t := strings.trim_space(part)
				if len(t) > 0 { append(&exports_list, t) }
			}
		} else if arg == "--prune-indirect-by-sig" { opts.prune_indirect_by_sig = true }
		else if arg == "--closed-tables" { opts.closed_tables = true }
		else if arg == "--trim-data-zeros" { opts.trim_data_zeros = true }
		else if arg == "--opt" { opts.opt = true }
		else if arg == "--strip-custom" { opts.strip_custom = true }
		else if arg == "--quiet" { quiet = true }
		else if arg == "--report-json" { report_json = true }
		else if !strings.has_prefix(arg, "-") && in_path == "" { in_path = arg }
		else { fmt.eprintf("error: unknown defrag option: %s\n", arg); return 2 }
		i += 1
	}

	if in_path == "" || out_path == "" {
		fmt.eprintln("error: defrag requires <in.wasm> and -o <out.wasm>")
		return 2
	}
	opts.exports = exports_list[:]

	t0 := time.now()
	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil { fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr); return 1 }
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None { fmt.eprintf("error: failed to parse %s: %v\n", in_path, perr); return 1 }
	defer wasm.module_destroy(&m)

	prof_data: wasm.Profile_Data
	defer wasm.profile_data_destroy(&prof_data)
	if profile_path != "" {
		pdata, pferr := os.read_entire_file(profile_path, context.allocator)
		if pferr != nil { fmt.eprintf("error: failed to read profile %s: %v\n", profile_path, pferr); return 1 }
		defer delete(pdata)
		pserr: wasm.Error
		prof_data, pserr = wasm.parse_profile_data(pdata, len(m.codes))
		if pserr != .None { fmt.eprintf("error: invalid profile %s: %v\n", profile_path, pserr); return 1 }
		if prof_data.has_mem_hwm {
			opts.has_profile = true
			opts.profile_mem_hwm = prof_data.mem_hwm_max_addr
		}
	}

	out_bytes, rep, derr := wasm.defrag_module(&m, opts)
	if derr != .None { fmt.eprintf("error: defrag failed: %v\n", derr); return 1 }
	defer delete(out_bytes)

	if werr := os.write_entire_file(out_path, out_bytes); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
		return 1
	}
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	if report_json {
		fmt.print("{")
		fmt.printf(
			`"origBytes":%d,"outBytes":%d,"origMemMin":%d,"outMemMin":%d,"origMemBytes":%d,"outMemBytes":%d,"origDataSpan":%d,"outDataSpan":%d,"liveDataSyms":%d,"deadDataSyms":%d,"clustersPacked":%d,"codeRelocsFixed":%d,"dataRelocsFixed":%d,"globalRelocsFixed":%d,"globalsUpdated":%d,"relocsDefragged":%v,"memMinShrunk":%v,"elapsedMs":%.2f`,
			rep.orig_bytes, rep.out_bytes, rep.orig_mem_min, rep.out_mem_min,
			rep.orig_mem_bytes, rep.out_mem_bytes, rep.orig_data_span, rep.out_data_span,
			rep.live_data_syms, rep.dead_data_syms, rep.clusters_packed,
			rep.code_relocs_fixed, rep.data_relocs_fixed, rep.global_relocs_fixed,
			rep.globals_updated, rep.relocs_defragged, rep.mem_min_shrunk, elapsed_ms,
		)
		fmt.println("}")
	} else if !quiet {
		fmt.printf("wasmshake defrag: %s -> %s in %.2f ms\n", in_path, out_path, elapsed_ms)
		fmt.printf("  Size:       %d B -> %d B\n", rep.orig_bytes, rep.out_bytes)
		fmt.printf("  Memory Min: %d pages (%d B) -> %d pages (%d B)\n",
			rep.orig_mem_min, rep.orig_mem_bytes, rep.out_mem_min, rep.out_mem_bytes)
		fmt.printf("  Data Span:  %d B -> %d B (clusters=%d, liveSyms=%d, deadSyms=%d)\n",
			rep.orig_data_span, rep.out_data_span, rep.clusters_packed, rep.live_data_syms, rep.dead_data_syms)
		if rep.relocs_defragged {
			fmt.printf("  Relocs:     %d CODE + %d DATA + %d GLOBAL patched | %d globals updated\n",
				rep.code_relocs_fixed, rep.data_relocs_fixed, rep.global_relocs_fixed, rep.globals_updated)
		}
	}
	return 0
}

cmd_to_js :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: to-js requires <in.wasm> -o <out.mjs>")
		return 2
	}
	in_path := ""
	out_path := ""
	dts_out_path := ""
	tight_mem := true
	quiet := false
	report_json := false

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) { fmt.eprintln("error: -o requires an output path"); return 2 }
			out_path = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") { out_path = arg[3:] }
		else if strings.has_prefix(arg, "--out=") { out_path = arg[6:] }
		else if strings.has_prefix(arg, "--dts-out=") { dts_out_path = arg[len("--dts-out="):] }
		else if arg == "--no-tight-memory" { tight_mem = false }
		else if arg == "--quiet" { quiet = true }
		else if arg == "--report-json" { report_json = true }
		else if !strings.has_prefix(arg, "-") && in_path == "" { in_path = arg }
		else { fmt.eprintf("error: unknown to-js option: %s\n", arg); return 2 }
		i += 1
	}
	if in_path == "" || out_path == "" {
		fmt.eprintln("error: to-js requires <in.wasm> and -o <out.mjs>")
		return 2
	}

	t0 := time.now()
	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil { fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr); return 1 }
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None { fmt.eprintf("error: failed to parse %s: %v\n", in_path, perr); return 1 }
	defer wasm.module_destroy(&m)

	js_str, rep, cerr := wasm.compile_module_to_js(&m, wasm.To_Js_Options{tight_memory = tight_mem})
	defer wasm.to_js_report_destroy(&rep)
	if cerr != .None {
		if len(rep.error_msg) > 0 {
			fmt.eprintf("error: to-js failed: %s (%v)\n", rep.error_msg, cerr)
		} else {
			fmt.eprintf("error: to-js failed: %v\n", cerr)
		}
		return 1
	}
	defer delete(js_str)

	if werr := os.write_entire_file(out_path, transmute([]u8)js_str); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
		return 1
	}

	dts_bytes := 0
	if dts_out_path != "" {
		dts_str, derr := wasm.generate_to_js_dts(&m)
		if derr != .None { fmt.eprintf("error: to-js dts failed: %v\n", derr); return 1 }
		defer delete(dts_str)
		dts_bytes = len(dts_str)
		if werr := os.write_entire_file(dts_out_path, transmute([]u8)dts_str); werr != nil {
			fmt.eprintf("error: failed to write %s: %v\n", dts_out_path, werr)
			return 1
		}
	}
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	if report_json {
		fmt.print("{")
		fmt.printf(`"origBytes":%d,"outJsBytes":%d,"outDtsBytes":%d,"funcCount":%d,"importCount":%d,"exportCount":%d,"wasmMinBytes":%d,"jsInitialBytes":%d,"usesMemPages":%v,"elapsedMs":%.2f`,
			rep.orig_bytes, rep.out_js_bytes, dts_bytes, rep.func_count, rep.import_count, rep.export_count,
			rep.wasm_min_bytes, rep.js_initial_bytes, rep.uses_mem_pages, elapsed_ms)
		fmt.println("}")
	} else if !quiet {
		fmt.printf("wasmshake to-js: %s -> %s in %.2f ms\n", in_path, out_path, elapsed_ms)
		fmt.printf("  Size:       %d B wasm -> %d B sync ESM JS (%d funcs, %d exports)\n",
			rep.orig_bytes, rep.out_js_bytes, rep.func_count, rep.export_count)
		fmt.printf("  Memory:     %d B wasm min -> %d B initial JS ArrayBuffer (usesMemPages=%v)\n",
			rep.wasm_min_bytes, rep.js_initial_bytes, rep.uses_mem_pages)
	}
	return 0
}

cmd_bridge :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: bridge requires <in.wasm> -o <bridge.mjs>")
		return 2
	}
	in_path := ""
	out_path := ""
	dts_out_path := ""
	wasm_path := ""
	quiet := false
	report_json := false

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) { fmt.eprintln("error: -o requires an output path"); return 2 }
			out_path = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") { out_path = arg[3:] }
		else if strings.has_prefix(arg, "--out=") { out_path = arg[6:] }
		else if strings.has_prefix(arg, "--dts-out=") { dts_out_path = arg[len("--dts-out="):] }
		else if strings.has_prefix(arg, "--wasm-path=") { wasm_path = arg[len("--wasm-path="):] }
		else if arg == "--quiet" { quiet = true }
		else if arg == "--report-json" { report_json = true }
		else if !strings.has_prefix(arg, "-") && in_path == "" { in_path = arg }
		else { fmt.eprintf("error: unknown bridge option: %s\n", arg); return 2 }
		i += 1
	}
	if in_path == "" || out_path == "" {
		fmt.eprintln("error: bridge requires <in.wasm> and -o <bridge.mjs>")
		return 2
	}

	t0 := time.now()
	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil { fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr); return 1 }
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None { fmt.eprintf("error: failed to parse %s: %v\n", in_path, perr); return 1 }
	defer wasm.module_destroy(&m)

	mjs_str, dts_str, rep, berr := wasm.generate_bridge(&m, wasm.Bridge_Options{wasm_path = wasm_path})
	if berr != .None { fmt.eprintf("error: bridge failed: %v\n", berr); return 1 }
	defer delete(mjs_str)
	defer delete(dts_str)

	if werr := os.write_entire_file(out_path, transmute([]u8)mjs_str); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
		return 1
	}
	if dts_out_path != "" {
		if werr := os.write_entire_file(dts_out_path, transmute([]u8)dts_str); werr != nil {
			fmt.eprintf("error: failed to write %s: %v\n", dts_out_path, werr)
			return 1
		}
	}
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	if report_json {
		fmt.print("{")
		fmt.printf(`"origBytes":%d,"outMjsBytes":%d,"outDtsBytes":%d,"hasMemory":%v,"memoryExport":%q,"allocExport":%q,"freeExport":%q,"ptrExports":%d,"funcPassthroughs":%d,"elapsedMs":%.2f`,
			rep.orig_bytes, rep.out_mjs_bytes, rep.out_dts_bytes, rep.has_memory, rep.memory_export,
			rep.alloc_export, rep.free_export, rep.ptr_exports, rep.func_passthroughs, elapsed_ms)
		fmt.println("}")
	} else if !quiet {
		fmt.printf("wasmshake bridge: %s -> %s in %.2f ms\n", in_path, out_path, elapsed_ms)
		fmt.printf("  Output:     %d B .mjs | %d B .d.ts | %d func passthroughs\n",
			rep.out_mjs_bytes, rep.out_dts_bytes, rep.func_passthroughs)
		fmt.printf("  Detected:   memory=%q alloc=%q free=%q ptrExports=%d\n",
			rep.memory_export, rep.alloc_export, rep.free_export, rep.ptr_exports)
	}
	return 0
}

cmd_gpu_lift :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: gpu-lift requires <in.wasm> --func=<export_name> -o <shader.wgsl>")
		return 2
	}
	in_path := ""
	func_name := ""
	out_path := ""
	ts_out_path := ""
	quiet := false
	report_json := false

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) { fmt.eprintln("error: -o requires an output path"); return 2 }
			out_path = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") { out_path = arg[3:] }
		else if strings.has_prefix(arg, "--out=") { out_path = arg[6:] }
		else if strings.has_prefix(arg, "--func=") { func_name = arg[len("--func="):] }
		else if strings.has_prefix(arg, "--ts-out=") { ts_out_path = arg[len("--ts-out="):] }
		else if arg == "--quiet" { quiet = true }
		else if arg == "--report-json" { report_json = true }
		else if !strings.has_prefix(arg, "-") && in_path == "" { in_path = arg }
		else { fmt.eprintf("error: unknown gpu-lift option: %s\n", arg); return 2 }
		i += 1
	}
	if in_path == "" || func_name == "" || out_path == "" {
		fmt.eprintln("error: gpu-lift requires <in.wasm>, --func=<export_name>, and -o <shader.wgsl>")
		return 2
	}

	t0 := time.now()
	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil { fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr); return 1 }
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None { fmt.eprintf("error: failed to parse %s: %v\n", in_path, perr); return 1 }
	defer wasm.module_destroy(&m)

	wgsl_str, ts_str, rep, lerr := wasm.lift_func_to_wgsl(&m, func_name)
	defer wasm.gpu_lift_report_destroy(&rep)
	if lerr != .None {
		if len(rep.error_msg) > 0 {
			fmt.eprintf("error: %s (%v)\n", rep.error_msg, lerr)
		} else {
			fmt.eprintf("error: gpu-lift failed: %v\n", lerr)
		}
		return 1
	}
	defer delete(wgsl_str)
	defer delete(ts_str)

	if werr := os.write_entire_file(out_path, transmute([]u8)wgsl_str); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
		return 1
	}
	if ts_out_path != "" {
		if werr := os.write_entire_file(ts_out_path, transmute([]u8)ts_str); werr != nil {
			fmt.eprintf("error: failed to write %s: %v\n", ts_out_path, werr)
			return 1
		}
	}
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	if report_json {
		fmt.print("{")
		fmt.printf(`"funcName":%q,"funcIdx":%d,"isSimd":%v,"elemStride":%d,"workgroupSize":%d,"bufferCount":%d,"uniformCount":%d,"lenParamIdx":%d,"lenDivFactor":%d,"outWgslBytes":%d,"outTsBytes":%d,"elapsedMs":%.2f`,
			rep.func_name, rep.func_idx, rep.is_simd, rep.elem_stride, rep.workgroup_size,
			rep.buffer_count, rep.uniform_count, rep.len_param_idx, rep.len_div_factor,
			rep.out_wgsl_bytes, rep.out_ts_bytes, elapsed_ms)
		fmt.println("}")
	} else if !quiet {
		fmt.printf("wasmshake gpu-lift (%s): %s -> %s in %.2f ms\n", func_name, in_path, out_path, elapsed_ms)
		fmt.printf("  Kernel:     simd=%v stride=%dB workgroup=%d buffers=%d uniforms=%d lenDiv=%d\n",
			rep.is_simd, rep.elem_stride, rep.workgroup_size, rep.buffer_count, rep.uniform_count, rep.len_div_factor)
		fmt.printf("  Output:     %d B .wgsl | %d B launcher.ts\n", rep.out_wgsl_bytes, rep.out_ts_bytes)
	}
	return 0
}

cmd_tier :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: tier requires <in.wasm> -o <out_dir>")
		return 2
	}
	in_path := ""
	out_dir := ""
	profile_path := ""
	quiet := false
	report_json := false
	opts := wasm.Tier_Options{strip_custom = true}
	exports_list := make([dynamic]string)
	defer delete(exports_list)

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) { fmt.eprintln("error: -o requires an output directory"); return 2 }
			out_dir = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") { out_dir = arg[3:] }
		else if strings.has_prefix(arg, "--out=") { out_dir = arg[6:] }
		else if strings.has_prefix(arg, "--exports=") {
			raw := arg[len("--exports="):]
			for part in strings.split_iterator(&raw, ",") {
				t := strings.trim_space(part)
				if len(t) > 0 { append(&exports_list, t) }
			}
		} else if strings.has_prefix(arg, "--gpu-func=") {
			opts.gpu_func = arg[len("--gpu-func="):]
		} else if strings.has_prefix(arg, "--profile=") {
			profile_path = arg[len("--profile="):]
		} else if arg == "--closed-tables" {
			opts.closed_tables = true
		} else if arg == "--keep-custom" {
			opts.strip_custom = false
		} else if arg == "--strip-custom" {
			opts.strip_custom = true
		} else if arg == "--quiet" {
			quiet = true
		} else if arg == "--report-json" {
			report_json = true
		} else if !strings.has_prefix(arg, "-") && in_path == "" {
			in_path = arg
		} else {
			fmt.eprintf("error: unknown tier option: %s\n", arg)
			return 2
		}
		i += 1
	}

	if in_path == "" || out_dir == "" {
		fmt.eprintln("error: tier requires <in.wasm> and -o <out_dir>")
		return 2
	}
	opts.exports = exports_list[:]

	t0 := time.now()
	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil { fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr); return 1 }
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None { fmt.eprintf("error: failed to parse %s: %v\n", in_path, perr); return 1 }
	defer wasm.module_destroy(&m)

	prof_data: wasm.Profile_Data
	defer wasm.profile_data_destroy(&prof_data)
	if profile_path != "" {
		pdata, pferr := os.read_entire_file(profile_path, context.allocator)
		if pferr != nil { fmt.eprintf("error: failed to read profile %s: %v\n", profile_path, pferr); return 1 }
		defer delete(pdata)
		pserr: wasm.Error
		prof_data, pserr = wasm.parse_profile_data(pdata, len(m.codes))
		if pserr != .None { fmt.eprintf("error: invalid profile %s: %v\n", profile_path, pserr); return 1 }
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
		if prof_data.has_mem_hwm {
			opts.has_mem_hwm = true
			opts.profile_mem_hwm = prof_data.mem_hwm_max_addr
		}
	}

	tout, terr := wasm.tier_module(&m, opts)
	if terr != .None { fmt.eprintf("error: tier failed: %v\n", terr); return 1 }
	defer wasm.tier_output_destroy(&tout)

	_ = os.make_directory_all(out_dir)

	wasm_path := fmt.tprintf("%s/app.wasm", out_dir)
	if werr := os.write_entire_file(wasm_path, tout.wasm_bytes); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", wasm_path, werr); return 1
	}
	if tout.report.has_csp_js {
		csp_path := fmt.tprintf("%s/app.csp.mjs", out_dir)
		if werr := os.write_entire_file(csp_path, transmute([]u8)tout.csp_js); werr != nil {
			fmt.eprintf("error: failed to write %s: %v\n", csp_path, werr); return 1
		}
	}
	if tout.report.has_webgpu {
		wgsl_path := fmt.tprintf("%s/%s", out_dir, tout.wgsl_file)
		if werr := os.write_entire_file(wgsl_path, transmute([]u8)tout.wgsl); werr != nil {
			fmt.eprintf("error: failed to write %s: %v\n", wgsl_path, werr); return 1
		}
	}
	loader_mjs_path := fmt.tprintf("%s/loader.mjs", out_dir)
	if werr := os.write_entire_file(loader_mjs_path, transmute([]u8)tout.loader_mjs); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", loader_mjs_path, werr); return 1
	}
	loader_dts_path := fmt.tprintf("%s/loader.d.ts", out_dir)
	if werr := os.write_entire_file(loader_dts_path, transmute([]u8)tout.loader_dts); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", loader_dts_path, werr); return 1
	}
	manifest_path := fmt.tprintf("%s/manifest.json", out_dir)
	if werr := os.write_entire_file(manifest_path, transmute([]u8)tout.manifest_json); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", manifest_path, werr); return 1
	}

	elapsed_ms := time.duration_milliseconds(time.since(t0))
	rep := tout.report
	if report_json {
		fmt.print("{")
		fmt.printf(
			`"origBytes":%d,"wasmBytes":%d,"hasCspJs":%v,"cspJsBytes":%d,"hasWebgpu":%v,"wgslBytes":%d,"wgslFile":%q,"loaderMjsBytes":%d,"loaderDtsBytes":%d,"relocsDefragged":%v,"origFuncs":%d,"keptFuncs":%d,"keptExports":%d,"elapsedMs":%.2f`,
			rep.orig_bytes, rep.wasm_bytes, rep.has_csp_js, rep.csp_js_bytes,
			rep.has_webgpu, rep.wgsl_bytes, tout.wgsl_file,
			rep.loader_mjs_bytes, rep.loader_dts_bytes, rep.relocs_defragged,
			rep.orig_funcs, rep.kept_funcs, rep.kept_exports, elapsed_ms,
		)
		fmt.println("}")
	} else if !quiet {
		saved := rep.orig_bytes - rep.wasm_bytes
		pct := 100.0 * f64(saved) / f64(rep.orig_bytes) if rep.orig_bytes > 0 else 0.0
		fmt.printf("wasmshake tier: %s -> %s/ in %.2f ms\n", in_path, out_dir, elapsed_ms)
		fmt.printf("  app.wasm:   %d B -> %d B (saved %d B, -%.2f%%, defragRelocs=%v)\n",
			rep.orig_bytes, rep.wasm_bytes, saved, pct, rep.relocs_defragged)
		if rep.has_csp_js {
			fmt.printf("  app.csp:    %d B (zero-Wasm sync JS fallback)\n", rep.csp_js_bytes)
		} else {
			fmt.printf("  app.csp:    skipped (%s)\n", tout.csp_reason)
		}
		if rep.has_webgpu {
			fmt.printf("  webgpu:     %s (%d B WGSL compute shader)\n", tout.wgsl_file, rep.wgsl_bytes)
		} else if len(opts.gpu_func) > 0 {
			fmt.printf("  webgpu:     skipped (%s)\n", tout.gpu_reason)
		}
		fmt.printf("  loader:     loader.mjs (%d B) + loader.d.ts (%d B) + manifest.json\n",
			rep.loader_mjs_bytes, rep.loader_dts_bytes)
	}
	return 0
}

cmd_edge :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: edge requires <in.wasm> -o <out_dir>")
		return 2
	}
	in_path := ""
	out_dir := ""
	profile_path := ""
	preinit_snap_path := ""
	quiet := false
	report_json := false
	opts := wasm.Edge_Options{budget_kb = wasm.CLOUDFLARE_FREE_BUDGET_KB}
	exports_list := make([dynamic]string)
	defer delete(exports_list)

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) { fmt.eprintln("error: -o requires an output directory"); return 2 }
			out_dir = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") { out_dir = arg[3:] }
		else if strings.has_prefix(arg, "--out=") { out_dir = arg[6:] }
		else if strings.has_prefix(arg, "--exports=") {
			raw := arg[len("--exports="):]
			for part in strings.split_iterator(&raw, ",") {
				t := strings.trim_space(part)
				if len(t) > 0 { append(&exports_list, t) }
			}
		} else if strings.has_prefix(arg, "--profile=") { profile_path = arg[len("--profile="):] }
		else if strings.has_prefix(arg, "--preinit-snap=") { preinit_snap_path = arg[len("--preinit-snap="):] }
		else if strings.has_prefix(arg, "--worker-name=") { opts.worker_name = arg[len("--worker-name="):] }
		else if strings.has_prefix(arg, "--budget-kb=") {
			if n, ok := strconv.parse_int(arg[len("--budget-kb="):]); ok && n > 0 {
				opts.budget_kb = n
			} else {
				fmt.eprintf("error: invalid --budget-kb value: %s\n", arg)
				return 2
			}
		} else if arg == "--closed-tables" { opts.closed_tables = true }
		else if arg == "--inline-imports" { opts.inline_imports = true }
		else if arg == "--cf-trampolines" { opts.force_cf_trampolines = true; opts.no_cf_trampolines = false }
		else if strings.has_prefix(arg, "--cf-trampolines=") {
			opts.force_cf_trampolines = true
			opts.no_cf_trampolines = false
			opts.cf_trampolines_spec = arg[len("--cf-trampolines="):]
		}
		else if arg == "--no-cf-trampolines" { opts.no_cf_trampolines = true; opts.force_cf_trampolines = false }
		else if arg == "--host-table-calls" { opts.host_table_calls = true }
		else if arg == "--shrink-memory" { opts.shrink_memory = true }
		else if arg == "--opt" { opts.opt = true }
		else if arg == "--quiet" { quiet = true }
		else if arg == "--report-json" { report_json = true }
		else if !strings.has_prefix(arg, "-") && in_path == "" { in_path = arg }
		else { fmt.eprintf("error: unknown edge option: %s\n", arg); return 2 }
		i += 1
	}

	if in_path == "" || out_dir == "" {
		fmt.eprintln("error: edge requires <in.wasm> and -o <out_dir>")
		return 2
	}
	opts.exports = exports_list[:]

	t0 := time.now()
	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil { fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr); return 1 }
	defer delete(data)

	m, perr := wasm.parse_module(data)
	if perr != .None { fmt.eprintf("error: failed to parse %s: %v\n", in_path, perr); return 1 }
	defer wasm.module_destroy(&m)

	snap_bytes: []u8
	defer delete(snap_bytes)
	if preinit_snap_path != "" {
		serr: os.Error
		snap_bytes, serr = os.read_entire_file(preinit_snap_path, context.allocator)
		if serr != nil { fmt.eprintf("error: failed to read preinit snapshot %s: %v\n", preinit_snap_path, serr); return 1 }
		opts.preinit_snap = snap_bytes
	}

	prof_data: wasm.Profile_Data
	defer wasm.profile_data_destroy(&prof_data)
	if profile_path != "" {
		pdata, pferr := os.read_entire_file(profile_path, context.allocator)
		if pferr != nil { fmt.eprintf("error: failed to read profile %s: %v\n", profile_path, pferr); return 1 }
		defer delete(pdata)
		pserr: wasm.Error
		prof_data, pserr = wasm.parse_profile_data(pdata, len(m.codes))
		if pserr != .None { fmt.eprintf("error: invalid profile %s: %v\n", profile_path, pserr); return 1 }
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
		if prof_data.has_mem_hwm {
			opts.has_mem_hwm = true
			opts.profile_mem_hwm = prof_data.mem_hwm_max_addr
		}
	}

	eout, eerr := wasm.edge_bundle_module(&m, opts)
	if eerr == .Verify_Failed {
		fmt.eprintf("error: verify-shake rejected the shaken module, nothing written: %s\n", eout.fail_reason)
		if strings.contains(eout.fail_reason, "observable by the host") {
			fmt.eprintln("  (pass --host-table-calls if the host only calls table entries, as Emscripten glue does)")
		}
		return 1
	}
	if eerr != .None { fmt.eprintf("error: edge failed: %v\n", eerr); return 1 }
	defer wasm.edge_output_destroy(&eout)

	_ = os.make_directory_all(out_dir)
	if werr := os.write_entire_file(fmt.tprintf("%s/shaken.wasm", out_dir), eout.wasm_bytes); werr != nil {
		fmt.eprintf("error: failed to write shaken.wasm: %v\n", werr); return 1
	}
	if werr := os.write_entire_file(fmt.tprintf("%s/shaken.d.ts", out_dir), transmute([]u8)eout.dts); werr != nil {
		fmt.eprintf("error: failed to write shaken.d.ts: %v\n", werr); return 1
	}
	env_dts := "declare module '*.wasm' {\n  const wasmModule: WebAssembly.Module;\n  export default wasmModule;\n}\n"
	if werr := os.write_entire_file(fmt.tprintf("%s/env.d.ts", out_dir), transmute([]u8)env_dts); werr != nil {
		fmt.eprintf("error: failed to write env.d.ts: %v\n", werr); return 1
	}
	if werr := os.write_entire_file(fmt.tprintf("%s/worker.ts", out_dir), transmute([]u8)eout.worker_ts); werr != nil {
		fmt.eprintf("error: failed to write worker.ts: %v\n", werr); return 1
	}
	if werr := os.write_entire_file(fmt.tprintf("%s/wrangler.toml", out_dir), transmute([]u8)eout.wrangler_toml); werr != nil {
		fmt.eprintf("error: failed to write wrangler.toml: %v\n", werr); return 1
	}
	if werr := os.write_entire_file(fmt.tprintf("%s/edge-manifest.json", out_dir), transmute([]u8)eout.manifest_json); werr != nil {
		fmt.eprintf("error: failed to write edge-manifest.json: %v\n", werr); return 1
	}

	elapsed_ms := time.duration_milliseconds(time.since(t0))
	rep := eout.report
	if report_json {
		fmt.print(eout.manifest_json)
	} else if !quiet {
		fmt.printf("wasmshake edge: %s -> %s/ in %.2f ms\n", in_path, out_dir, elapsed_ms)
		fmt.printf("  shaken.wasm: %d B -> %d B (%d B gz) | funcs %d -> %d | superopt -%d B\n",
			rep.orig_bytes, rep.shaken_wasm_bytes, rep.shaken_wasm_gz_bytes,
			rep.orig_funcs, rep.kept_funcs, rep.superopt_saved_bytes)
		fmt.printf("  CF Budget:   %d B / %d B gz (%.1f%% of cap) | ok=%v\n",
			rep.total_gz_bytes, rep.budget_bytes, 100.0 * f64(rep.total_gz_bytes) / f64(rep.budget_bytes), rep.budget_ok)
		fmt.printf("  CF Memory:   %d pages (%.2f MiB / 128 MiB cap) | ok=%v\n",
			rep.initial_mem_pages, f64(rep.initial_mem_bytes) / (1024.0 * 1024.0), rep.ram_ok)
		if rep.cf_trampolines_applied {
			fmt.printf("  CF Tramps:   %d pre-compiled slots at table[0]+%d (0 runtime WebAssembly.Module())\n",
				rep.cf_trampolines_total_slots, rep.cf_trampolines_base_slot)
		}
		if rep.verified {
			fmt.printf("  Verified:    shake step proven fail-stop (same result or a trap)%s\n", ", assuming the host only calls table entries" if rep.host_table_calls else "")
		} else {
			fmt.printf("  Verified:    NO (--opt rewrites are not modelled by verify-shake; drop --opt for a proven build)\n")
		}
		fmt.printf("  Emitted:     wrangler.toml, worker.ts, shaken.wasm, shaken.d.ts, edge-manifest.json\n")
	}

	if !rep.budget_ok || !rep.ram_ok {
		fmt.eprintf("error: Cloudflare Workers compatibility contract failed: %s\n", eout.fail_reason)
		return 1
	}
	return 0
}

cmd_component :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: component requires <in.wasm> -o <out.wasm>")
		return 2
	}
	in_path := ""
	out_path := ""
	quiet := false
	report_json := false
	opts := wasm.Component_Shake_Options{
		prune_indirect_by_sig = true,
		trim_data_zeros       = true,
		icf_mode              = .Safe,
		opt                   = true,
	}
	exports_list := make([dynamic]string)
	defer delete(exports_list)

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) { fmt.eprintln("error: -o requires an output path"); return 2 }
			out_path = args[i + 1]
			i += 2
			continue
		}
		if strings.has_prefix(arg, "-o=") { out_path = arg[3:] }
		else if strings.has_prefix(arg, "--out=") { out_path = arg[6:] }
		else if strings.has_prefix(arg, "--exports=") {
			raw := arg[len("--exports="):]
			for part in strings.split_iterator(&raw, ",") {
				t := strings.trim_space(part)
				if len(t) > 0 { append(&exports_list, t) }
			}
		} else if arg == "--opt" { opts.opt = true }
		else if arg == "--no-opt" { opts.opt = false }
		else if arg == "--superopt" { opts.superopt = true }
		else if arg == "--inline-imports" { opts.inline_imports = true }
		else if arg == "--icf" || arg == "--icf=safe" { opts.icf_mode = .Safe }
		else if arg == "--icf=all" { opts.icf_mode = .All }
		else if arg == "--icf=none" { opts.icf_mode = .None }
		else if arg == "--trim-data-zeros" { opts.trim_data_zeros = true }
		else if arg == "--reorder-funcs" { opts.reorder_funcs = true }
		else if arg == "--closed-tables" { opts.closed_tables = true }
		else if arg == "--strip-custom" { opts.strip_custom = true }
		else if arg == "--quiet" { quiet = true }
		else if arg == "--report-json" { report_json = true }
		else if !strings.has_prefix(arg, "-") && in_path == "" { in_path = arg }
		else { fmt.eprintf("error: unknown component option: %s\n", arg); return 2 }
		i += 1
	}

	if in_path == "" || out_path == "" {
		fmt.eprintln("error: component requires <in.wasm> and -o <out.wasm>")
		return 2
	}
	opts.exports = exports_list[:]

	t0 := time.now()
	data, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil { fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr); return 1 }
	defer delete(data)

	out_bytes, rep, cerr := wasm.shake_component(data, opts)
	if cerr != .None { fmt.eprintf("error: component shake failed: %v\n", cerr); return 1 }
	defer delete(out_bytes)

	if werr := os.write_entire_file(out_path, out_bytes); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr); return 1
	}
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	if report_json {
		fmt.print("{")
		fmt.printf(`"origBytes":%d,"outBytes":%d,"coreModules":%d,"nestedComponents":%d,"origComponentExports":%d,"keptComponentExports":%d,"prunedComponentExports":%d,"origCoreFuncs":%d,"keptCoreFuncs":%d,"origCoreBytes":%d,"keptCoreBytes":%d,"elapsedMs":%.2f`,
			rep.orig_bytes, rep.out_bytes, rep.core_modules, rep.nested_components,
			rep.orig_component_exports, rep.kept_component_exports, rep.pruned_component_exports,
			rep.orig_core_funcs, rep.kept_core_funcs, rep.orig_core_bytes, rep.kept_core_bytes, elapsed_ms)
		fmt.println("}")
	} else if !quiet {
		saved := rep.orig_bytes - rep.out_bytes
		pct := 100.0 * f64(saved) / f64(rep.orig_bytes) if rep.orig_bytes > 0 else 0.0
		fmt.printf("wasmshake component: %s -> %s in %.2f ms\n", in_path, out_path, elapsed_ms)
		fmt.printf("  Size:       %d B -> %d B (saved %d B, -%.2f%%)\n", rep.orig_bytes, rep.out_bytes, saved, pct)
		fmt.printf("  Component:  %d core modules | %d -> %d component exports (-%d)\n",
			rep.core_modules, rep.orig_component_exports, rep.kept_component_exports, rep.pruned_component_exports)
		fmt.printf("  Core Funcs: %d -> %d | core bytes %d -> %d B\n",
			rep.orig_core_funcs, rep.kept_core_funcs, rep.orig_core_bytes, rep.kept_core_bytes)
	}
	return 0
}

cmd_attest :: proc(args: []string) -> int {
	// Convenience alias for `wasmshake shake ... --attest=<path>`: requires `--attest=<path>`.
	has_attest := false
	for a in args {
		if strings.has_prefix(a, "--attest=") { has_attest = true; break }
	}
	if !has_attest {
		fmt.eprintln("error: attest requires <in.wasm> -o <out.wasm> --attest=<attest.json> [shake options...]")
		return 2
	}
	return cmd_shake(args)
}

cmd_verify_attest :: proc(args: []string) -> int {
	if len(args) < 1 {
		fmt.eprintln("error: verify-attest requires <attest.json> --input=<in.wasm> --output=<out.wasm>")
		return 2
	}
	attest_path := ""
	in_path := ""
	out_path := ""
	profile_path := ""
	quiet := false
	report_json := false

	for arg in args {
		if strings.has_prefix(arg, "--input=") { in_path = arg[len("--input="):] }
		else if strings.has_prefix(arg, "--output=") { out_path = arg[len("--output="):] }
		else if strings.has_prefix(arg, "--profile=") { profile_path = arg[len("--profile="):] }
		else if arg == "--quiet" { quiet = true }
		else if arg == "--report-json" { report_json = true }
		else if !strings.has_prefix(arg, "-") && attest_path == "" { attest_path = arg }
		else { fmt.eprintf("error: unknown verify-attest option: %s\n", arg); return 2 }
	}

	if attest_path == "" || in_path == "" || out_path == "" {
		fmt.eprintln("error: verify-attest requires <attest.json> --input=<in.wasm> --output=<out.wasm>")
		return 2
	}

	att_bytes, aerr := os.read_entire_file(attest_path, context.allocator)
	if aerr != nil { fmt.eprintf("error: failed to read %s: %v\n", attest_path, aerr); return 1 }
	defer delete(att_bytes)

	in_bytes, ierr := os.read_entire_file(in_path, context.allocator)
	if ierr != nil { fmt.eprintf("error: failed to read %s: %v\n", in_path, ierr); return 1 }
	defer delete(in_bytes)

	out_bytes, oerr := os.read_entire_file(out_path, context.allocator)
	if oerr != nil { fmt.eprintf("error: failed to read %s: %v\n", out_path, oerr); return 1 }
	defer delete(out_bytes)

	prof_bytes: []u8
	defer delete(prof_bytes)
	if profile_path != "" {
		perr: os.Error
		prof_bytes, perr = os.read_entire_file(profile_path, context.allocator)
		if perr != nil { fmt.eprintf("error: failed to read profile %s: %v\n", profile_path, perr); return 1 }
	}

	res := wasm.verify_attestation(att_bytes, in_bytes, out_bytes, prof_bytes)
	defer wasm.attest_verify_result_destroy(&res)

	if report_json {
		fmt.print("{")
		fmt.printf(`"ok":%v,"inputHashMatch":%v,"outputHashMatch":%v,"profileHashMatch":%v,"subsetVerified":%v,"reproducible":%v,"computedInputSha256":%q,"computedOutputSha256":%q,"regeneratedSha256":%q,"reason":%q`,
			res.ok, res.input_hash_match, res.output_hash_match, res.profile_hash_match,
			res.subset_verified, res.reproducible,
			res.computed_input_sha256, res.computed_output_sha256, res.regenerated_sha256, res.reason)
		fmt.println("}")
	} else if !quiet {
		if res.ok {
			fmt.printf("REPRODUCIBLE & VERIFIED: %s\n", attest_path)
			fmt.printf("  input_sha256:  %s\n", res.computed_input_sha256)
			fmt.printf("  output_sha256: %s\n", res.computed_output_sha256)
			fmt.printf("  regen_sha256:  %s (byte-for-byte identical)\n", res.regenerated_sha256)
		} else {
			fmt.eprintf("VERIFICATION FAILED: %s (%s)\n", attest_path, res.reason)
		}
	}
	return 0 if res.ok else 1
}

main :: proc() {
	if len(os.args) < 2 {
		print_usage()
		os.exit(2)
	}
	cmd := os.args[1]
	rest := os.args[2:]
	code := 0
	switch cmd {
	case "inspect":
		code = cmd_inspect(rest)
	case "bloat":
		code = cmd_bloat(rest)
	case "instrument":
		code = cmd_instrument(rest)
	case "defrag":
		code = cmd_defrag(rest)
	case "to-js":
		code = cmd_to_js(rest)
	case "bridge":
		code = cmd_bridge(rest)
	case "gpu-lift":
		code = cmd_gpu_lift(rest)
	case "tier":
		code = cmd_tier(rest)
	case "edge":
		code = cmd_edge(rest)
	case "component":
		code = cmd_component(rest)
	case "attest":
		code = cmd_attest(rest)
	case "verify-attest":
		code = cmd_verify_attest(rest)
	case "expose-globals":
		code = cmd_expose_globals(rest)
	case "preinit":
		code = cmd_preinit(rest)
	case "dts":
		code = cmd_dts(rest)
	case "specialize":
		code = cmd_specialize(rest)
	case "split":
		code = cmd_split(rest)
	case "fuse":
		code = cmd_fuse(rest)
	case "shake":
		code = cmd_shake(rest)
	case "check":
		code = cmd_check(rest)
	case "verify-shake":
		code = cmd_verify_shake(rest)
	case "heal":
		code = cmd_heal(rest)
	case "shrink-repro":
		code = cmd_shrink_repro(rest)
	case "-h", "--help", "help":
		print_usage()
		code = 0
	case:
		fmt.eprintf("error: unknown command %q\n", cmd)
		print_usage()
		code = 2
	}
	os.exit(code)
}
