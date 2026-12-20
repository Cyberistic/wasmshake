.PHONY: build test test-proposals test-ts clean

build:
	odin build src -out:wasmshake -o:speed -vet

test:
	odin test tests -vet

test-proposals: build
	node scripts/verify_proposals_live.mjs

test-ts: build
	node examples/ts-e2e/run_ts_e2e.mjs

clean:
	rm -rf wasmshake out .wasmshake-cache examples/ts-e2e/dist
