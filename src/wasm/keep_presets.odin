package wasm

import "core:fmt"
import "core:mem"
import "core:text/regex"

// Go runtime preset regex for TinyGo / Go Wasm binaries (name section writes '/' as '_').
GO_RUNTIME_KEEP_PATTERN :: "^(runtime|sync|internal_|syscall|time\\.|time_|os\\.|os_|type_\\.|memcmp|memchr|memeq|cmpbody|callRet|gcWriteBarrier|wasm|_rt0)"

keep_runtime_pattern :: proc(name: string) -> (pattern: string, ok: bool) {
	switch name {
	case "go":
		return GO_RUNTIME_KEEP_PATTERN, true
	}
	return "", false
}

// Match defined functions against one or more regex patterns using the Wasm name section.
// Returns defined function indices (0 ..< len(m.codes)). Hard error if m has no name section
// or if any pattern fails to compile.
match_keep_patterns :: proc(
	m: ^Module,
	patterns: []string,
	allocator := context.allocator,
) -> (
	defs: [dynamic]u32,
	err_msg: string,
) {
	if len(patterns) == 0 {
		return nil, ""
	}
	if len(m.func_names) == 0 {
		return nil, "binary has no name section (required for --keep-pattern / --keep-runtime)"
	}

	scratch_arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch_arena, context.allocator)
	defer mem.dynamic_arena_destroy(&scratch_arena)
	scratch_alloc := mem.dynamic_arena_allocator(&scratch_arena)

	compiled := make([dynamic]regex.Regular_Expression, 0, len(patterns), context.allocator)
	defer {
		for re in compiled {
			regex.destroy(re, context.allocator)
		}
		delete(compiled)
	}

	for pat in patterns {
		mem.dynamic_arena_reset(&scratch_arena)
		re, rerr := regex.create(pat, {.No_Capture}, context.allocator, scratch_alloc)
		if rerr != nil {
			return nil, fmt.tprintf("invalid --keep-pattern regex %q: %v", pat, rerr)
		}
		append(&compiled, re)
	}

	cap := regex.preallocate_capture(context.allocator)
	defer regex.destroy(cap, context.allocator)

	defs = make([dynamic]u32, 0, 64, allocator)
	for di in 0 ..< len(m.codes) {
		fidx := m.n_func_imports + u32(di)
		nm, has_nm := m.func_names[fidx]
		if !has_nm { continue }
		matched := false
		for re in compiled {
			mem.dynamic_arena_reset(&scratch_arena)
			_, ok := regex.match(re, nm, &cap, scratch_alloc)
			if ok {
				matched = true
				break
			}
		}
		if matched {
			append(&defs, u32(di))
		}
	}
	return defs, ""
}
