# Machine-Proving a Wasm Tree-Shaker: 11 Edge-Case Bugs Closed with Lean 4 + Dual-Kernel Verification

A binary rewriter sits at the bottom of your supply chain. If a LEB128 decoder silently wraps an integer on a malformed section, or an optimizer pass slices out of bounds on a weird SIMD instruction, or a JS fallback rounds a 64-bit integer twice, the failure looks like a random production crash—or worse, a silent wrong answer.

Unit tests check the inputs you thought of. To check **every** input—across all `2^64` 64-bit integers, all byte slices, and all instruction spans—we subjected WasmShake's core Odin codec and rewriting passes to **Leadin Stage 32** dual-kernel formal verification (Lean 4 `v4.36.0` + an independent Odin proof checker `odin-kernel`), paired it with a **1,200-case seeded differential fuzzer**, and added deterministic SHA-256 build provenance (`wasmshake attest`).

That verification pass was not ceremonial: it found and proved **11 real edge-case bugs across 5 Odin files**—including an `i64` subtraction underflow in `opt.odin:46` that only surfaced *during re-verification of the first fix*—while the differential fuzzer caught a subtle 1-ULP IEEE-754 double-rounding bug in `f32.convert_i64`.

---

## 1. Dual-Kernel Verification Architecture (Leadin Stage 32)

Leadin captures unmodified Odin source directly into a formally specified Lean 4 IR (`LeadinTrusted.OdinIR` / `Semantics`), proves theorems in Lean 4 inside a Seatbelt sandbox, exports every proof term to a compact `LDX1` binary format, and **replays the entire proof from scratch in an independent Odin type-checker** (`trusted/odin-kernel/`).

Even if a bug existed in Lean's C++ kernel, the independent Odin kernel has to independently accept every declaration.

| Verification Target | Odin Sources | Procs Verified | Theorems | LDX1 Decls Replayed | Axioms / Escape Hatches |
|---|---|---:|---:|---:|---|
| `Stage32WasmShakeLeb` | `src/wasm/leb.odin` | `19 / 19` (`100%`) | `21` | `4,362` (`2,579` thms) | `0 sorry`, `0 custom axioms`, `0 native_decide` |
| `Stage32WasmShakeCore` | `src/wasm/{bytecode,leb,module,opt,icf,compact}.odin` | `25` (`17` core + `8` trans.) | `15` | `4,994` (`2,947` thms) | `0 sorry`, `0 custom axioms`, `0 native_decide` |
| **Total (Stage 32)** | **6 Odin files** | **36 unique procs** | **36** | **9,356** | Unified `tcb_sha256 = 522ceda2bc4d` (`0` TCB edits) |

Every theorem uses only standard Lean foundational axioms (`propext`, `Quot.sound`, `Classical.choice`—zero `Lean.ofReduceBool`, zero `native_decide`, zero `@[no_bounds_check]` sites).

---

## 2. Walkthrough: The 11 Real Edge-Case Bugs Proved Closed

All 11 bugs existed in working, test-passing, `-vet`-clean Odin code (commits [`5301b58`](../../src/wasm/leb.odin) and [`4037f71`](../../src/wasm/opt.odin)). None crashed our existing test suite; every single one was caught by universal quantification in Lean 4.

### Bugs 1–3: `src/wasm/leb.odin:43–61` (`read_byte` & `read_bytes`)

Before the proof:

```odin
read_byte :: proc(r: ^Reader) -> (u8, Error) {
    if r.pos >= len(r.data) { return 0, .Unexpected_EOF }
    b := r.data[r.pos]
    r.pos += 1
    return b, .None
}

read_bytes :: proc(r: ^Reader, n: int) -> ([]u8, Error) {
    if n < 0 || r.pos + n > len(r.data) { return nil, .Unexpected_EOF }
    s := r.data[r.pos : r.pos + n]
    r.pos += n
    return s, .None
}
```

Three universal safety violations fell out immediately:
1. **`read_byte` with `r.pos < 0`** (witness: `data = [42], r.pos = -1`): `r.pos >= len(r.data)` is false, triggering an out-of-bounds negative slice index.
2. **`read_bytes` with `r.pos < 0`** (witness: `data = [42], r.pos = -1, n = 1`): `r.pos + n == 0 <= 1` passes the guard and slices `r.data[-1 : 0]`.
3. **`read_bytes` signed `i64` addition overflow** (witness: `data = [42], r.pos = 1, n = i64Max`): in 64-bit two's complement, `1 + (2^63 - 1)` wraps to `-2^63 <= 1`, passing `r.pos + n > len(r.data)` and slicing `r.data[1 : -2^63]`.

**Patched & proved universally UB-free** (`leb_read_byte_and_read_bytes_universal_safety_fixed`):

```odin
read_byte :: proc(r: ^Reader) -> (u8, Error) {
    if r.pos < 0 || r.pos >= len(r.data) { return 0, .Unexpected_EOF }
    b := r.data[r.pos]
    r.pos += 1
    return b, .None
}

read_bytes :: proc(r: ^Reader, n: int) -> ([]u8, Error) {
    if r.pos < 0 || n < 0 || r.pos > len(r.data) || n > len(r.data) - r.pos {
        return nil, .Unexpected_EOF
    }
    s := r.data[r.pos : r.pos + n]
    r.pos += n
    return s, .None
}
```

Because `0 <= r.pos <= len(r.data)`, `len(r.data) - r.pos` cannot underflow or overflow, and `n <= len(r.data) - r.pos` guarantees `r.pos + n <= len(r.data)` with zero wrapping.

### Bugs 4–6: `src/wasm/module.odin:212–241` (`read_limits`)

Three spec-conformance and error-path bugs in Wasm memory/table limit decoding:
4. **Shared memory without `max`**: Accepted `flags = 0x02` (`shared` bit set, `has_max` bit `0x01` clear) and `flags = 0x06` (Memory64 shared without `max`), violating the Wasm Threads specification.
5. **Inverted bounds (`min > max`)**: Accepted limits where `has_max` was true but `min > max`.
6. **Dirty named returns on error**: On `is64` error paths (`if err != .None { return }`), Odin's bare `return` leaked the already-assigned `flags`, `has_max`, and `min` values alongside the error instead of zeroing `(0, 0, 0, false, err)`.

**Patched & proved closed** (`read_limits_exact_and_validated_fixed`): added `((flags & 0x02) != 0 && (flags & 0x01) == 0)` rejection, `if has_max && min > max { return 0, 0, 0, false, .Invalid_Limits }`, and explicit zeroed error returns on all branches.

### Bug 7: `src/wasm/bytecode.odin:64` (`map_idx`)

```odin
// Before:
if len(m) == 0 { return idx }
return m[idx]

// After:
if len(m) == 0 || int(idx) >= len(m) { return idx }
return m[idx]
```

If an index remap table is non-empty yet shorter than a malformed or newly synthesized `idx`, `m[idx]` panicked. Proved universally UB-free in `map_idx_exact_and_ub_free_fixed`.

### Bugs 8–9: `src/wasm/compact.odin:231–240` (`choose_data_block_params`)

```odin
// Before:
bs := u32(req_block_size)
if bs < 16 { bs = DEFAULT_DATA_BLOCK_SIZE }
```

Casting signed `int` (`i64`) directly to `u32` silently corrupted two boundary regimes:
8. **Negative `req_block_size`** (witness: `-1`): wrapped to `u32(0xFFFFFFFF)`, bypassing `bs < 16` and blowing past the `1 MiB` block-size cap.
9. **Large `req_block_size`** (witness: `2^32`): truncated modulo `2^32` to `0`, or for values `> 1 << 20`, drove the power-of-2 rounding loop (`p <<= 1`) into overflow.

**Patched & proved closed** (`choose_data_block_params_invariants_and_clamping_fixed`): explicit signed clamping (`>= 1 << 20` → `1 << 20`, `>= 16` → `u32(req_block_size)`, else `DEFAULT_DATA_BLOCK_SIZE = 256`), proving `-1 → 256`, `2^32 → 1,048,576`, exact power-of-2 alignment, and mask-word budget invariants.

### Bugs 10–11: `src/wasm/opt.odin:46` (`is_pure_zero_in_producer`) — The Re-Verification Catch

This one is a textbook case for why machine-checked re-verification beats human code review.

Originally, `is_pure_zero_in_producer` checked for `v128.const` (`0xFD 0x0C`) like this:

```odin
case 0xFD:
    if sp.end - sp.start > 1 {
        r := reader_init(expr[sp.start + 1 : sp.end])
```

**Bug 10**: Missing slice bounds checks on `sp.start` and `sp.end`. So in commit `5301b58` we patched it to what looks completely airtight to any human engineer:

```odin
if sp.start >= 0 && sp.end <= len(expr) && sp.end - sp.start > 1 {
```

Then we re-ran Leadin's proof obligation (`is_pure_zero_in_producer_exact_and_bounds_fixed`) over arbitrary `Inst_Span`. **The proof refused to close.** Why?

**Bug 11**: Take `sp.start = 1` and `sp.end = -9223372036854775808` (`min(i64)`):
- `sp.start >= 0` → `1 >= 0` (**true**)
- `sp.end <= len(expr)` → `-2^63 <= len(expr)` (**true**)
- `sp.end - sp.start` → `(-2^63) - 1` **underflows signed 64-bit integer arithmetic** and wraps to `+9223372036854775807` (`max(i64)`), which is `> 1` (**true**)!

The guard passed and handed `expr[2 : -9223372036854775808]` directly to Odin's slice operator.

Commit `4037f71` added the 1-clause guard `sp.start < sp.end`:

```odin
if sp.start >= 0 && sp.start < sp.end && sp.end <= len(expr) && sp.end - sp.start > 1 {
```

With `0 <= sp.start < sp.end <= len(expr)`, `sp.end - sp.start` is strictly positive and bounded by `i64Max`, closing `is_pure_zero_in_producer_exact_and_bounds_fixed` unconditionally across all slices and all `Inst_Span` values.

---

## 3. Core Algebraic Invariants Proved Alongside the Bug Fixes

Beyond UB freedom, the 36 Stage 32 theorems establish core Wasm specification invariants:

- **Exact LEB128 bijections (`read_*` ∘ `write_*` = id)**: Universally proved for `uleb32` (1..5 B), `uleb64` (1..10 B), `sleb32`, `sleb64`, and WebAssembly's tricky 33-bit signed blocktype `sleb33` over `[-2^32, 2^32 - 1]`—explicitly pinning the `typeidx = 127 → [0xFF, 0x00]` vs `-1 → [0xFF, 0x7F]` sign-bit boundary—plus fail-closed `.LEB_Overflow` / `.Unexpected_EOF` on truncated or overlong encodings.
- **Wasm section ordering (`section_order_rank_bijection_and_spec`)**: Proves `DataCount(12) < Code(10)` and `Memory(5) < Tag(13) < Global(6)` and bijectivity on section IDs `1..13`.
- **ICF hash bijectivity (`fnv1a_64_exact_composition_and_bijective_step`)**: Proves streaming composition `fnv1a(seed, a ++ b) == fnv1a(fnv1a(seed, a), b)` and single-byte step bijectivity mod $2^{64}$ via the explicit multiplicative inverse `14886173955864302971` of the FNV-1a prime `1099511628211`, plus golden test vectors (`""`, `"a"`, `"foobar"`).
- **Multi-memory `memarg` round-trip & cursor equivalence**: `read_memarg`/`write_memarg` canonical round-trip and exact byte-cursor agreement with `skip_memarg`.
- **CFG block-removal depth adjustment (`adjust_depth_exact_monotone_and_bounds`)**: Proves `--opt`'s untargeted void-block elimination computes exact, monotone, in-bounds branch depths.

---

## 4. The 1,200-Case Seeded Differential Fuzzer & The 1-ULP `f32.convert_i64` Bug

Formal verification covers the Odin primitives; differential fuzzing covers the entire multi-pass pipeline end-to-end against V8.

[`scripts/fuzz_wasmshake.mjs`](../../scripts/fuzz_wasmshake.mjs) deterministically generates **1,200 spec-valid Wasm modules** (seed `0x20260800`) across 22 families—nested `block`/`loop`/`if`/`else`/`br_table`, multi-value `s33` blocktypes, signed/unsigned division traps, DAE/ICF/inline patterns, active and passive `.data`, `call_indirect` devirtualization, multi-table, and bulk memory—and verifies:

- `shake --prune-indirect-by-sig --devirt --icf=safe --opt --trim-data-zeros --reorder-funcs` (**1,200 / 1,200** pass)
- `specialize` (**1,030 / 1,030** pass)
- 2-module multi-memory `fuse` (**400 / 400** pass)
- `to-js` zero-Wasm JS compiler (**1,200 / 1,200** pass)
- Total wall time: **~4.6 s**, **0 failures**.

### Real Bug Caught by the Fuzzer: 1-ULP IEEE-754 Double Rounding

In `to-js` (`src/wasm/js_emit.odin`), `f32.convert_i64_s` (`0xB4`) and `f32.convert_i64_u` (`0xB5`) originally emitted `Math.fround(Number(x))`. That rounds twice: first from 64-bit `BigInt` to 53-bit IEEE-754 `f64`, then from `f64` to 24-bit `f32`.

On the 64-bit witness `0x4000004000000001n` (just above a halfway boundary between two representable `f32` values):
1. `Number(0x4000004000000001n)` drops the low sticky `1` bit when rounding to 53-bit `f64`, landing on the exact midpoint `0x4000004000000000`.
2. `Math.fround` then applies round-to-nearest-even and rounds **down**, off by 1 ULP from Wasm's single rounding (which rounds **up** because the low bit was non-zero).

We replaced it in [`src/wasm/js_emit.odin:1253–1254`](../../src/wasm/js_emit.odin) with exact sticky-bit single rounding:

```js
function _f32FromU64(x) {
  const u = BigInt.asUintN(64, x);
  if (u < 0x20000000000000n) return Math.fround(Number(u));
  return Math.fround(Number((u >> 11n) | ((u & 0x7ffn) !== 0n ? 1n : 0n)) * 2048);
}
function _f32FromS64(x) { return x < 0n ? -_f32FromU64(-x) : _f32FromU64(x); }
```

Shifting right by 11 bits compresses the 64-bit unsigned integer into 53 exact bits (lossless in `Number`) while OR-ing the sticky bit `(u & 0x7ffn) !== 0n` into bit 0—preserving the exact rounding direction for the single `Math.fround` step, and locked in permanently by Odin unit test `test_to_js_f32_convert_i64_single_rounding`.

---

## 5. Cryptographic Provenance & Reproducibility (`wasmshake attest`)

Formal proofs verify the tool; [`src/wasm/attest.odin`](../../src/wasm/attest.odin) verifies every build artifact the tool produces.

Running:

```bash
./wasmshake attest app.wasm -o app.shaken.wasm --attest=attest.json --exports=run --opt --superopt
./wasmshake verify-attest attest.json --input=app.wasm --output=app.shaken.wasm
```

emits a deterministic `wasmshake/attest/v1` JSON manifest binding:
- `input_sha256` & `input_bytes`
- `output_sha256` & `output_bytes`
- `profile_sha256` (when PGO-shaken) and optional `leadin_receipt_sha256`
- the exact `flags` object (`exports`, `keep_funcs`, `icf_mode`, `opt`, `superopt`, `inline_imports`, `reorder_funcs`, etc.)
- `structural_subset_proof`:
  - `no_new_imports`: every output import existed in the input with exact `(module, field, kind)`
  - `no_new_exports`: every output export existed in the input with exact `(name, kind)`
  - `func_count_bounded`: `len(m_out.codes) <= len(m_in.codes) + synth_cap`

`verify-attest` does not merely check hashes. It re-hashes input, output, and profile, re-verifies the structural subset invariants on both parsed Wasm modules, reconstructs `Shake_Options` from `flags`, **re-executes `shake_module` deterministically**, and asserts `bytes.equal(regen, out_bytes)`—printing `REPRODUCIBLE & VERIFIED` or failing closed on any 1-byte tamper in the input, output, or profile.
