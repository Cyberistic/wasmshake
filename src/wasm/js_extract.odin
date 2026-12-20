package wasm

// Static JS/TS export extractor (`--from-js=<file>`).
// Scans a JS/TS source file for:
//   1. Direct identifiers matching the Wasm module's export names (e.g. `tq_build`, `instance.exports.foo`).
//   2. High-level wrapper method names mapped via an optional wrapper manifest (includes TinyQuery `tq.js` mapping).
//   3. Dynamic property access (`exports[` / `.exports[`) — fails open safely by returning all exports with a flag!

JS_Extract_Result :: struct {
	exports:            [dynamic]string,
	failed_open:        bool,
	fail_open_reason:   string,
	matched_wrappers:   [dynamic]string,
}

js_extract_result_destroy :: proc(res: ^JS_Extract_Result) {
	delete(res.exports)
	delete(res.matched_wrappers)
}

Wrapper_Rule :: struct {
	js_method:    string,
	wasm_exports: []string,
}

// Known TinyQuery JS wrapper (`tq.js`) -> Wasm export dependencies.
// Implicit I/O buffer exports (`tq_input_ptr`, `tq_alloc_input`, `tq_parquet_input_ptr`, etc.)
// are pulled automatically whenever a wrapper method using them is referenced.
@(rodata)
TINYQUERY_WRAPPER_RULES := [?]Wrapper_Rule{
	{"ping",               {"tq_ping"}},
	{"features",           {"tq_features"}},
	{"transpile",          {"tq_transpile", "tq_input_ptr", "tq_alloc_input"}},
	{"build",              {"tq_build", "tq_input_ptr", "tq_alloc_input"}},
	{"buildPrepared",      {"tq_build_prepared", "tq_build", "tq_input_ptr", "tq_alloc_input"}},
	{"buildWrite",         {"tq_build_write", "tq_input_ptr", "tq_alloc_input"}},
	{"buildWritePrepared", {"tq_build_write_prepared", "tq_build_write", "tq_input_ptr", "tq_alloc_input"}},
	{"registerSchema",     {"tq_register_schema", "tq_input_ptr", "tq_alloc_input"}},
	{"clearSchema",        {"tq_clear_schema"}},
	{"schemaDDL",          {"tq_schema_ddl", "tq_input_ptr", "tq_alloc_input"}},
	{"schemaDiff",         {"tq_schema_diff", "tq_input_ptr", "tq_alloc_input"}},
	{"planMissBatch",      {"tq_plan_miss_batch", "tq_input_ptr", "tq_alloc_input"}},
	{"queryParquet",       {"tq_query_parquet", "tq_parquet_input_ptr", "tq_parquet_free_input", "tq_input_ptr", "tq_alloc_input"}},
	{"planParquetFooter",  {"tq_parquet_plan_footer", "tq_parquet_input_ptr", "tq_parquet_free_input", "tq_input_ptr", "tq_alloc_input"}},
	{"execParquetRowGroup",{"tq_parquet_exec_rg", "tq_parquet_input_ptr", "tq_parquet_free_input", "tq_input_ptr", "tq_alloc_input"}},
	{"wasmMemoryBytes",    {"tq_wasm_memory_bytes"}},
	{"registerParquet",    {"tq_register_parquet", "tq_parquet_input_ptr", "tq_parquet_free_input", "tq_input_ptr", "tq_alloc_input"}},
	{"parquetColumns",     {"tq_parquet_columns", "tq_input_ptr", "tq_alloc_input"}},
	{"queryParquets",      {"tq_query_parquets", "tq_input_ptr", "tq_alloc_input"}},
	{"writeParquetTable",  {"tq_write_parquet_table", "tq_binary_out_ptr", "tq_input_ptr", "tq_alloc_input"}},
	{"writeParquetQuery",  {"tq_write_parquet_query", "tq_binary_out_ptr", "tq_input_ptr", "tq_alloc_input"}},
	{"registerTable",      {"tq_register_table_json", "tq_parquet_input_ptr", "tq_parquet_free_input"}},
	{"clearTables",        {"tq_clear_tables"}},
	{"queryTables",        {"tq_query_tables", "tq_input_ptr", "tq_alloc_input"}},
}

@(private="file")
is_ident_char :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '$'
}

// Strip JS line/block comments and collect identifier tokens while checking for dynamic `exports[...]` access.
extract_exports_from_js :: proc(js_src: string, m: ^Module, allocator := context.allocator) -> JS_Extract_Result {
	context.allocator = allocator
	res: JS_Extract_Result

	// Build set of actual export names in the Wasm module.
	mod_exports := make(map[string]bool)
	defer delete(mod_exports)
	for ex in m.exports {
		mod_exports[ex.name] = true
	}

	// Build set of wrapper method names.
	wrapper_map := make(map[string][]string)
	defer delete(wrapper_map)
	for rule in TINYQUERY_WRAPPER_RULES {
		wrapper_map[rule.js_method] = rule.wasm_exports
	}

	// Tokenize JS source, skipping // and /* */ comments and string literals (except checking identifiers).
	bytes_src := transmute([]u8)js_src
	n := len(bytes_src)
	i := 0
	found := make(map[string]bool)
	defer delete(found)
	seen_wrap := make(map[string]bool)
	defer delete(seen_wrap)

	for i < n {
		c := bytes_src[i]
		// Line comment
		if c == '/' && i + 1 < n && bytes_src[i + 1] == '/' {
			i += 2
			for i < n && bytes_src[i] != '\n' { i += 1 }
			continue
		}
		// Block comment
		if c == '/' && i + 1 < n && bytes_src[i + 1] == '*' {
			i += 2
			for i + 1 < n && !(bytes_src[i] == '*' && bytes_src[i + 1] == '/') { i += 1 }
			i = min(i + 2, n)
			continue
		}
		// String literals: skip over them so SQL strings don't trigger false matches.
		if c == '\'' || c == '"' || c == '`' {
			quote := c
			i += 1
			for i < n && bytes_src[i] != quote {
				if bytes_src[i] == '\\' { i += 2; continue }
				i += 1
			}
			if i < n { i += 1 }
			continue
		}
		// Identifier
		if is_ident_char(c) {
			start := i
			for i < n && is_ident_char(bytes_src[i]) { i += 1 }
			tok := string(bytes_src[start:i])

			// Check for dynamic `exports[...]` access (fail open!).
			if tok == "exports" {
				j := i
				for j < n && (bytes_src[j] == ' ' || bytes_src[j] == '\t') { j += 1 }
				if j < n && bytes_src[j] == '[' {
					res.failed_open = true
					res.fail_open_reason = "dynamic `exports[...]` access detected"
					for ex in m.exports {
						append(&res.exports, ex.name)
					}
					return res
				}
			}

			// Direct match against Wasm module export names.
			if mod_exports[tok] {
				found[tok] = true
			}

			// Wrapper method match (e.g. `tq.build(...)` or `const { build } = tq`).
			if deps, ok := wrapper_map[tok]; ok {
				if !seen_wrap[tok] {
					seen_wrap[tok] = true
					append(&res.matched_wrappers, tok)
				}
				for dep in deps {
					if mod_exports[dep] {
						found[dep] = true
					}
				}
			}
			continue
		}
		i += 1
	}

	// Preserve module export order for deterministic output.
	for ex in m.exports {
		if found[ex.name] {
			append(&res.exports, ex.name)
		}
	}
	return res
}
