package wasm

// Stability tier registry for all WasmShake CLI subcommands + bounded Levenshtein
// `did_you_mean` suggestion helper (pure Odin, zero deps, js_wasm32-compatible).

Stability_Tier :: enum u8 {
	Stable       = 0,
	Beta         = 1,
	Experimental = 2,
}

Command_Tier_Info :: struct {
	name:        string,
	tier:        Stability_Tier,
	description: string,
}

@(rodata)
COMMAND_TIERS := [23]Command_Tier_Info{
	// Stable
	{name = "shake",          tier = .Stable,       description = "Tree-shake and optimize a WebAssembly module"},
	{name = "verify-shake",   tier = .Stable,       description = "Independently prove a shaken module is a fail-stop refinement"},
	{name = "heal",           tier = .Stable,       description = "Map runtime trap/guard logs back to hot functions in a profile"},
	{name = "inspect",        tier = .Stable,       description = "Inspect sections, sizes, exports, and top functions"},
	{name = "bloat",          tier = .Stable,       description = "Analyze retained code/data bloat and per-export attribution"},
	{name = "check",          tier = .Stable,       description = "Validate WebAssembly binary structure and compatibility"},
	{name = "dts",            tier = .Stable,       description = "Generate strict TypeScript .d.ts declarations"},
	{name = "attest",         tier = .Stable,       description = "Emit SHA-256 provenance and subset attestation manifest"},
	{name = "verify-attest",  tier = .Stable,       description = "Verify a WasmShake attestation manifest against input/output"},
	{name = "instrument",     tier = .Stable,       description = "Instrument a module for profile-guided tree-shaking"},
	{name = "split",          tier = .Stable,       description = "Split a module into lazy-loaded primary and secondary chunks"},
	{name = "shrink-repro",   tier = .Stable,       description = "Minimize a failing .wasm reproducer with structure-preserving ddmin"},
	// Beta
	{name = "preinit",        tier = .Beta,         description = "Bake a pre-initialized linear memory snapshot into a module"},
	{name = "defrag",         tier = .Beta,         description = "Defragment linear memory and tighten initial memory pages"},
	{name = "edge",           tier = .Beta,         description = "Bundle a module for Cloudflare Workers edge deployment"},
	{name = "tier",           tier = .Beta,         description = "Emit tiered multi-target runtime bundles"},
	{name = "bridge",         tier = .Beta,         description = "Generate typed JS/Wasm bridge glue"},
	{name = "expose-globals", tier = .Beta,         description = "Export internal globals for snapshot and inspection workflows"},
	// Experimental
	{name = "gpu-lift",       tier = .Experimental, description = "Lift a pure numeric Wasm function to a WebGPU WGSL compute shader"},
	{name = "to-js",          tier = .Experimental, description = "Transpile a Wasm module to standalone JavaScript"},
	{name = "fuse",           tier = .Experimental, description = "Fuse multiple Wasm modules into a single module"},
	{name = "component",      tier = .Experimental, description = "Optimize core modules inside a WebAssembly Component"},
	{name = "specialize",     tier = .Experimental, description = "Partially evaluate and specialize exported function parameters"},
}

stability_tier_string :: proc(tier: Stability_Tier) -> string {
	switch tier {
	case .Stable:       return "stable"
	case .Beta:         return "beta"
	case .Experimental: return "experimental"
	}
	return "experimental"
}

lookup_command_tier :: proc(cmd: string) -> (Command_Tier_Info, bool) {
	for info in COMMAND_TIERS {
		if info.name == cmd {
			return info, true
		}
	}
	return Command_Tier_Info{}, false
}

// Compute Levenshtein edit distance between `a` and `b`, bounded by `max_dist`.
// Returns exact distance if <= max_dist, otherwise returns max_dist + 1.
levenshtein_bounded :: proc(a, b: string, max_dist := 2) -> int {
	if max_dist < 0 { return 1 }
	la := len(a)
	lb := len(b)
	diff := la - lb
	if diff < 0 { diff = -diff }
	if diff > max_dist { return max_dist + 1 }
	if la == 0 { return lb }
	if lb == 0 { return la }

	// Ensure `s2` is the shorter string for O(min(la, lb)) space.
	s1 := a
	s2 := b
	if la < lb {
		s1, s2 = b, a
		la, lb = lb, la
	}

	stack_prev: [257]int
	stack_curr: [257]int
	prev: []int
	curr: []int
	heap_buf: []int
	defer if len(heap_buf) > 0 { delete(heap_buf) }

	if lb <= 256 {
		prev = stack_prev[:lb + 1]
		curr = stack_curr[:lb + 1]
	} else {
		heap_buf = make([]int, (lb + 1) * 2)
		prev = heap_buf[:lb + 1]
		curr = heap_buf[lb + 1:]
	}

	for j in 0 ..= lb {
		prev[j] = j
	}

	limit := max_dist + 1
	for i in 1 ..= la {
		curr[0] = i
		row_min := curr[0]
		ca := s1[i - 1]
		for j in 1 ..= lb {
			cost := 0 if ca == s2[j - 1] else 1
			del_cost := prev[j] + 1
			ins_cost := curr[j - 1] + 1
			sub_cost := prev[j - 1] + cost
			v := min(del_cost, min(ins_cost, sub_cost))
			curr[j] = v
			if v < row_min { row_min = v }
		}
		if row_min > max_dist {
			return limit
		}
		prev, curr = curr, prev
	}
	if prev[lb] > max_dist {
		return limit
	}
	return prev[lb]
}

// Find the closest candidate in `candidates` within bounded Levenshtein distance <= `max_dist`.
did_you_mean :: proc(query: string, candidates: []string, max_dist := 2) -> (best: string, ok: bool) {
	if len(query) == 0 || len(candidates) == 0 || max_dist < 0 {
		return "", false
	}
	best_dist := max_dist + 1
	for cand in candidates {
		if len(cand) == 0 { continue }
		d := levenshtein_bounded(query, cand, best_dist - 1)
		if d < best_dist {
			best_dist = d
			best = cand
			ok = true
			if best_dist == 0 {
				return best, true
			}
		}
	}
	return best, ok
}

// Convenience helper: find the closest CLI subcommand name within Levenshtein distance <= `max_dist`.
did_you_mean_command :: proc(query: string, max_dist := 2) -> (best: string, ok: bool) {
	if len(query) == 0 || max_dist < 0 {
		return "", false
	}
	best_dist := max_dist + 1
	for info in COMMAND_TIERS {
		d := levenshtein_bounded(query, info.name, best_dist - 1)
		if d < best_dist {
			best_dist = d
			best = info.name
			ok = true
			if best_dist == 0 {
				return best, true
			}
		}
	}
	return best, ok
}
