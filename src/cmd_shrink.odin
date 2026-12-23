package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import wasm "./wasm"

@(private="file")
Shell_Predicate_Ctx :: struct {
	cmd_template: string,
	cand_path:    string,
}

@(private="file")
build_shell_command :: proc(template, wasm_path: string, allocator := context.allocator) -> string {
	if strings.contains(template, "{wasm}") {
		replaced, was_alloc := strings.replace_all(template, "{wasm}", wasm_path, allocator)
		if was_alloc { return replaced }
		return strings.clone(replaced, allocator)
	}
	return fmt.aprintf("%s %s", template, wasm_path, allocator = allocator)
}

@(private="file")
run_shell_predicate :: proc(candidate: []u8, user_data: rawptr) -> bool {
	ctx := (^Shell_Predicate_Ctx)(user_data)
	if werr := os.write_entire_file(ctx.cand_path, candidate); werr != nil {
		return false
	}

	full_cmd := build_shell_command(ctx.cmd_template, ctx.cand_path)
	defer delete(full_cmd)

	when ODIN_OS == .Windows {
		argv := []string{"cmd", "/C", full_cmd}
	} else {
		argv := []string{"/bin/sh", "-c", full_cmd}
	}

	state, stdout, stderr, err := os.process_exec(os.Process_Desc{command = argv}, context.allocator)
	delete(stdout)
	delete(stderr)
	if err != nil {
		return false
	}
	return state.exited && state.exit_code == 0
}

// Optional delegation to `wasm-tools shrink` when `--wasm-tools` is requested and
// `wasm-tools` is available on PATH. Returns reduced bytes on success, or nil on
// unavailability/failure so native ddmin takes over cleanly.
@(private="file")
try_wasm_tools_shrink :: proc(
	in_path: string,
	tmp_dir: string,
	cmd_template: string,
	quiet: bool,
) -> ([]u8, bool) {
	when ODIN_OS == .Windows {
		return nil, false
	} else {
		pred_script, jerr1 := os.join_path({tmp_dir, "pred.sh"}, context.allocator)
		if jerr1 != nil { return nil, false }
		defer delete(pred_script)

		wt_out, jerr2 := os.join_path({tmp_dir, "wt_out.wasm"}, context.allocator)
		if jerr2 != nil { return nil, false }
		defer delete(wt_out)

		body_cmd := build_shell_command(cmd_template, `"$1"`)
		defer delete(body_cmd)
		script_src := fmt.aprintf("#!/bin/sh\n%s\n", body_cmd)
		defer delete(script_src)

		if werr := os.write_entire_file(pred_script, transmute([]u8)script_src); werr != nil {
			return nil, false
		}
		if cerr := os.chmod(pred_script, {.Read_User, .Write_User, .Execute_User}); cerr != nil {
			// Fallback via chmod command if needed
			s0, o0, e0, _ := os.process_exec(os.Process_Desc{command = []string{"chmod", "+x", pred_script}}, context.allocator)
			delete(o0)
			delete(e0)
			if !s0.exited || s0.exit_code != 0 { return nil, false }
		}

		state, stdout, stderr, err := os.process_exec(os.Process_Desc{
			command = []string{"wasm-tools", "shrink", pred_script, in_path, "-o", wt_out},
		}, context.allocator)
		delete(stdout)
		delete(stderr)
		if err != nil || !state.exited || state.exit_code != 0 {
			if !quiet {
				fmt.println("shrink-repro: wasm-tools unavailable or did not reduce; falling back to native ddmin")
			}
			return nil, false
		}

		reduced, rerr := os.read_entire_file(wt_out, context.allocator)
		if rerr != nil || len(reduced) == 0 {
			delete(reduced)
			return nil, false
		}
		return reduced, true
	}
}

@(private="file")
print_shrink_repro_usage :: proc() {
	fmt.println(`Usage:
  wasmshake shrink-repro <in.wasm> -o <min.wasm> --cmd="<command with {wasm}>" [options]

Options:
  -o, --out=<min.wasm>      Output path for the minimized Wasm reproducer (required)
  --cmd="<shell command>"   Predicate command; exit code 0 = interesting (required).
                            "{wasm}" is replaced with the candidate .wasm file path.
  --max-iters=N             Maximum predicate evaluations (default: 400)
  --max-rounds=N            Maximum fixed-point ddmin rounds (default: 6)
  --wasm-tools              Delegate first to 'wasm-tools shrink' if on PATH, then refine natively
  --report-json             Emit machine-readable JSON summary to stdout
  --quiet                   Suppress human-readable summary`)
}

cmd_shrink_repro :: proc(args: []string) -> int {
	in_path := ""
	out_path := ""
	cmd_template := ""
	max_iters := 400
	max_rounds := 6
	use_wasm_tools := false
	quiet := false
	report_json := false

	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			print_shrink_repro_usage()
			return 0
		} else if arg == "-o" || arg == "--out" {
			if i + 1 >= len(args) {
				fmt.eprintln("error: -o requires an output path")
				return 2
			}
			out_path = args[i + 1]
			i += 2
			continue
		} else if strings.has_prefix(arg, "-o=") {
			out_path = arg[3:]
		} else if strings.has_prefix(arg, "--out=") {
			out_path = arg[6:]
		} else if arg == "--cmd" {
			if i + 1 >= len(args) {
				fmt.eprintln("error: --cmd requires a predicate shell command")
				return 2
			}
			cmd_template = args[i + 1]
			i += 2
			continue
		} else if strings.has_prefix(arg, "--cmd=") {
			cmd_template = arg[len("--cmd="):]
		} else if strings.has_prefix(arg, "--max-iters=") {
			if n, ok := strconv.parse_int(arg[len("--max-iters="):]); ok && n > 0 {
				max_iters = n
			} else {
				fmt.eprintf("error: invalid --max-iters value: %s\n", arg)
				return 2
			}
		} else if strings.has_prefix(arg, "--max-rounds=") {
			if n, ok := strconv.parse_int(arg[len("--max-rounds="):]); ok && n > 0 {
				max_rounds = n
			} else {
				fmt.eprintf("error: invalid --max-rounds value: %s\n", arg)
				return 2
			}
		} else if arg == "--wasm-tools" || arg == "--use-wasm-tools" {
			use_wasm_tools = true
		} else if arg == "--quiet" {
			quiet = true
		} else if arg == "--report-json" {
			report_json = true
		} else if !strings.has_prefix(arg, "-") && in_path == "" {
			in_path = arg
		} else {
			fmt.eprintf("error: unknown shrink-repro option: %s\n", arg)
			return 2
		}
		i += 1
	}

	if in_path == "" || out_path == "" || cmd_template == "" {
		fmt.eprintln("error: shrink-repro requires <in.wasm>, -o <min.wasm>, and --cmd=\"<command with {wasm}>\"")
		print_shrink_repro_usage()
		return 2
	}

	t0 := time.now()
	orig_bytes, rerr := os.read_entire_file(in_path, context.allocator)
	if rerr != nil {
		fmt.eprintf("error: failed to read %s: %v\n", in_path, rerr)
		return 1
	}
	defer delete(orig_bytes)

	tmp_dir, terr := os.make_directory_temp("", "wasmshake-shrink-*", context.allocator)
	if terr != nil {
		fmt.eprintf("error: failed to create temp directory: %v\n", terr)
		return 1
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir)
	}

	cand_path, jerr := os.join_path({tmp_dir, "cand.wasm"}, context.allocator)
	if jerr != nil {
		fmt.eprintf("error: failed to build temp path: %v\n", jerr)
		return 1
	}
	defer delete(cand_path)

	seed_bytes := orig_bytes
	wt_owned: []u8
	defer delete(wt_owned)
	used_wt := false
	if use_wasm_tools {
		if reduced, ok := try_wasm_tools_shrink(in_path, tmp_dir, cmd_template, quiet || report_json); ok {
			if len(reduced) < len(orig_bytes) {
				wt_owned = reduced
				seed_bytes = reduced
				used_wt = true
			} else {
				delete(reduced)
			}
		}
	}

	pred_ctx := Shell_Predicate_Ctx{
		cmd_template = cmd_template,
		cand_path    = cand_path,
	}

	min_bytes, rep, serr := wasm.shrink_repro(
		seed_bytes,
		run_shell_predicate,
		&pred_ctx,
		wasm.Shrink_Options{
			max_iters  = max_iters,
			max_rounds = max_rounds,
		},
	)
	if serr != .None {
		if serr == .Verify_Failed {
			fmt.eprintf("error: initial input %s did not satisfy --cmd predicate (must exit 0)\n", in_path)
		} else {
			fmt.eprintf("error: shrink-repro failed on %s: %v\n", in_path, serr)
		}
		return 1
	}
	defer delete(min_bytes)

	if werr := os.write_entire_file(out_path, min_bytes); werr != nil {
		fmt.eprintf("error: failed to write %s: %v\n", out_path, werr)
		return 1
	}

	elapsed_ms := time.duration_milliseconds(time.since(t0))
	orig_total := len(orig_bytes)
	saved_pct := 0.0
	if orig_total > 0 {
		saved_pct = 100.0 * f64(orig_total - len(min_bytes)) / f64(orig_total)
	}

	if report_json {
		fmt.print("{")
		fmt.printf(
			`"origBytes":%d,"outBytes":%d,"savedPct":%.2f,"origFuncs":%d,"outFuncs":%d,"origExports":%d,"outExports":%d,"origDataBytes":%d,"outDataBytes":%d,"testsRun":%d,"acceptedSteps":%d,"rounds":%d,"usedWasmTools":%v,"elapsedMs":%.2f`,
			orig_total, len(min_bytes), saved_pct,
			rep.orig_funcs, rep.out_funcs, rep.orig_exports, rep.out_exports,
			rep.orig_data_bytes, rep.out_data_bytes,
			rep.tests_run, rep.accepted_steps, rep.rounds, used_wt, elapsed_ms,
		)
		fmt.println("}")
	} else if !quiet {
		fmt.printf("wasmshake shrink-repro: %d B -> %d B (saved %.1f%%, %d tests run, %d steps) in %.1f ms -> %s\n",
			orig_total, len(min_bytes), saved_pct, rep.tests_run, rep.accepted_steps, elapsed_ms, out_path)
		fmt.printf("  funcs: %d -> %d | exports: %d -> %d | data: %d B -> %d B\n",
			rep.orig_funcs, rep.out_funcs, rep.orig_exports, rep.out_exports, rep.orig_data_bytes, rep.out_data_bytes)
	}
	return 0
}
