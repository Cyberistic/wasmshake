.PHONY: build build-wasm test test-proposals test-ts test-v02 verify clean

build:
	odin build src -out:wasmshake -o:speed -vet

build-wasm: build
	@mkdir -p out
	@LLD_BIN=""; for d in /opt/homebrew/Cellar/lld@22/*/bin /opt/homebrew/Cellar/lld@20/*/bin /opt/homebrew/opt/lld/bin; do \
		if [ -x "$$d/wasm-ld" ]; then LLD_BIN="$$d:"; break; fi; \
	done; \
	PATH="$$LLD_BIN$$PATH" odin build src/wasm_api -target:js_wasm32 -no-entry-point -o:size -disable-assert -no-type-assert -vet \
		-extra-linker-flags:"--strip-all --gc-sections" -out:out/wasmshake_raw.wasm
	./wasmshake shake out/wasmshake_raw.wasm -o packages/wasmshake-plugin/wasmshake.wasm \
		--exports=memory,ws_verify_shake,ws_alloc_in,ws_alloc_exports,ws_alloc_profile,ws_alloc_snapshot,ws_shake,ws_instrument,ws_instrument_ex,ws_shake_profile,ws_split,ws_expose_globals,ws_preinit,ws_dts,ws_defrag,ws_to_js,ws_bridge,ws_gpu_lift,ws_out_ptr,ws_out_len,ws_sec_ptr,ws_sec_len,ws_report_ptr,ws_report_len,ws_reset \
		--prune-indirect-by-sig --trim-data-zeros --icf --opt --reorder-funcs --strip-custom

test:
	odin test tests -vet

test-proposals: build
	node scripts/verify_proposals_live.mjs

test-ts: build
	node examples/ts-e2e/run_ts_e2e.mjs

test-v02: build
	node scripts/verify_v02_breakthroughs.mjs

verify: build test test-proposals
	@node -e "const fs=require('fs'), pkg=JSON.parse(fs.readFileSync('packages/wasmshake-plugin/package.json','utf8')).version, odin=fs.readFileSync('src/wasm/version.odin','utf8').match(/WASMSHAKE_VERSION\s*::\s*\"([^\"]+)\"/)?.[1]; if(pkg!==odin){console.error('Version mismatch:',pkg,'!=',odin);process.exit(1);} console.log('Version OK:',pkg);"
	node scripts/verify_heal_and_check.mjs
	node scripts/fuzz_wasmshake.mjs
	node scripts/mutate_verify.mjs

clean:
	rm -rf wasmshake out .wasmshake-cache examples/ts-e2e/dist
