# Lifting Raw WebAssembly SIMD Loops to WebGPU WGSL Compute Shaders (Zero Source Code)

Compilers throw away high-level loop structure when they emit WebAssembly, but they cannot hide the dataflow. A tight numeric or pixel kernel in a `.wasm` binary still has a linear induction variable, affine memory addresses of the form `base + stride * i + offset`, pure arithmetic over scalars or `v128` vectors, and a `br_if` back-edge.

That is enough to recover a data-parallel compute kernel directly from raw bytecode—without source code, DWARF debug info, or recompiling—and lower it to a spec-valid WebGPU WGSL `@compute @workgroup_size(64)` shader plus a strictly typed TypeScript launcher.

This write-up walks through WasmShake's GPU lifter ([`src/wasm/gpu_lift.odin`](../../src/wasm/gpu_lift.odin)) and its 3-tier adaptive bundler ([`src/wasm/tier.odin`](../../src/wasm/tier.odin)): how affine induction recovery works, how `v128` SIMD and byte-level RGBA kernels map cleanly to `vec4<f32>` and race-free `array<u32>` storage buffers, where the lifter refuses to guess and fails closed, and how `wasmshake tier` packages WebGPU, Wasm, and zero-Wasm strict-CSP JavaScript behind one `< 2 KB` loader.

---

## 1. Why Lift from `.wasm` Instead of Source?

If you own the C/Rust/Odin source of an algorithm, you can write a WGSL shader by hand. In practice, browser apps ship precompiled `.wasm` kernels from npm packages, third-party ML backends, or polyglot libraries where maintaining parallel CPU-Wasm and WGSL implementations creates two problems:

1. **Semantic drift**: IEEE-754 rounding, clamping, integer overflow wrapping, and `select` operand order diverge quietly between hand-ported CPU and GPU implementations.
2. **Runtime fragility**: WebGPU is absent in headless CI, older Safari/Firefox configurations, virtualized GPUs, and enterprise sandboxes; conversely, strict Content-Security-Policy environments disable `WebAssembly` altogether (`unsafe-wasm-eval` blocked).

Lifting directly from `.wasm` makes the WebAssembly binary the single source of truth. The GPU shader is mechanically derived from the exact bytecode that runs on CPU, verified bit-for-bit against V8, and paired with an automatic fallback path.

---

## 2. Pipeline Inside `gpu_lift.odin`

`lift_func_to_wgsl(m, func_name)` takes a parsed `Module` and an exported defined function name. It runs seven deterministic passes with zero external dependencies:

```
export func_name
  │
  ├─ 1. Decode local types & pre-validate every opcode (fail-closed gate)
  ├─ 2. Locate primary `loop` (0x03) .. matching `end` (0x0B)
  ├─ 3. Symbolic pre-loop pass: capture initial local expressions
  ├─ 4. Induction Variable (IV) & bound detection (`i += step`, `br_if` cmp)
  ├─ 5. Loop-carried dependency check (read-before-write on non-IV locals)
  ├─ 6. Symbolic execution of loop body -> GExpr DAG + GStmt list + buffer table
  └─ 7. Emit WGSL `@compute @workgroup_size(64)` + strict TypeScript launcher
```

### 2.1 Fail-Closed Pre-Validation (`decode_kernel_insts`)

Before looking for a loop, `decode_kernel_insts` walks the entire function body and rejects any instruction that cannot execute inside a pure data-parallel WGSL workgroup invocation:

| Opcode(s) | Meaning | Lifter Behavior |
|---|---|---|
| `0x0E` | `br_table` | Reject (`Unsupported_Opcode`) |
| `0x10`, `0x12` | `call`, `return_call` | Reject — no call graph / recursion inlined into WGSL |
| `0x11`, `0x13` | `call_indirect`, `return_call_indirect` | Reject — dynamic function table dispatch |
| `0x14`, `0x15` | `call_ref`, `return_call_ref` | Reject |
| `0x24` | `global.set` | Reject — cross-invocation side effect |
| `0x3F`, `0x40` | `memory.size`, `memory.grow` | Reject — host memory mutation |
| `0x44` | `f64.const` / `f64` ops | Reject — WGSL compute shaders do not support `f64` |
| `0xFC` (`sub > 7`) | Bulk memory / table ops | Reject (only saturating truncations `0..7` allowed) |
| `0xFE` | Atomics / threads | Reject |
| `ma.mem_idx != 0` | Multi-memory load/store | Reject |

Notice the discipline: we never emit "best-effort" WGSL with comments or silently drop side effects. If a function touches anything outside pure linear-memory arithmetic, `lift_func_to_wgsl` returns an owned diagnostic `error_msg` and `.Unsupported_Opcode`.

### 2.2 Pre-Loop State & Affine Induction Variable Recovery

Compilers emit loop counters in slightly different shapes depending on optimization level (`local.get k; i32.const step; i32.add; local.tee k` or the commuted `i32.const step; local.get k; i32.add; local.set k`).

Pass 4 scans `[loop_start + 1 .. loop_end)` for both patterns with `step > 0`, marking every matching local `k` in `is_iv[k]` with `iv_step[k]`. A kernel can have multiple synchronized induction variables (for example, an element index `i += 1` alongside a byte pointer `ptr += 4`). The lifter picks `primary_iv` (preferring an IV initialized to a constant) and substitutes every IV `k` with the symbolic expression:

```
cur_locals[k] = pre_locals[k] + idx * iv_step[k]
```

where `idx` is the normalized `GExpr_Kind.Iv` corresponding to `@builtin(global_invocation_id) gid.x`.

To recover the dispatch length and vectorization factor, the lifter inspects the `br_if` (`0x0D`) comparison (`0x46..0x4F`) inside the loop, looking back up to 6 instructions for a non-IV local whose pre-loop definition is either:
- a direct parameter `len_param_idx` (`len_bound_scale = 1`), or
- a scaled bound `param << k` or `param * k` (`len_bound_scale = 1 << k` or `k`).

From the primary IV step `prim_step` and `len_bound_scale`, it computes:

```odin
if prim_step > len_bound_scale && prim_step % len_bound_scale == 0 {
    rep.len_div_factor = prim_step / len_bound_scale
} else {
    rep.len_div_factor = 1
}
```

For a `v128` SIMD loop where the caller passes `n` scalar `f32` elements (`len_bound_scale = 1`) and the loop increments `i += 4` (`prim_step = 4`), `len_div_factor` becomes `4`. The generated TypeScript launcher automatically computes `dispatchLen = Math.floor(input.length / 4)` and dispatches `Math.ceil(dispatchLen / 64)` workgroups of `vec4<f32>` invocations.

### 2.3 Loop-Carried Dependency Rejection

Before executing the loop body symbolically, `gpu_lift.odin` runs a linear read-before-write scan over `[loop_start + 1 .. loop_end)` for all non-IV locals:

```odin
for idx := loop_start + 1; idx < loop_end; idx += 1 {
    gi := insts[idx]
    if gi.op == 0x20 { // local.get
        lk := int(gi.imm_i)
        if lk >= 0 && lk < n_locals && !is_iv[lk] && !written[lk] {
            read_before_write[lk] = true
        }
    } else if gi.op == 0x21 || gi.op == 0x22 { // local.set / local.tee
        lk := int(gi.imm_i)
        if lk >= 0 && lk < n_locals && !is_iv[lk] {
            written[lk] = true
        }
    }
}
for k in 0 ..< n_locals {
    if written[k] && read_before_write[k] {
        rep.error_msg = g_prefix_int("gpu-lift: loop-carried dependency on local ", k)
        return "", "", rep, .Unsupported_Opcode
    }
}
```

A reduction accumulator like `sum += load(ptr + i * 4)` reads `local 3` (`sum`) before writing it inside the loop body, so `written[3] && read_before_write[3]` fires immediately and fails closed. By contrast, a loop-local temporary like `y = (r*77 + g*150 + b*29) >> 8` is written before any read in the same iteration (`read_before_write[y] == false`), so it passes cleanly.

### 2.4 Affine Address Decomposition (`Lin_Addr`)

Every memory load or store pops an address expression `addr_eid` and runs `eval_lin_addr`, decomposing it into:

```odin
Lin_Addr :: struct {
    valid:      bool,
    is_param:   bool,
    param_idx:  u32,   // pointer parameter index (e.g. param 0 = in_ptr)
    const_base: i64,   // constant byte offset or static .bss base address
    iv_coeff:   i64,   // byte stride per invocation (4 for f32/i32/RGBA, 16 for v128)
}
```

`eval_lin_addr` folds `i32.add` (`0x6A`), `i32.mul` (`0x6C`), and `i32.shl` (`0x74`, shift `0..16`), rejecting non-affine expressions such as adding two pointer parameters (`a.is_param && b.is_param`) or indirect gather indices (`buf[idx_buf[i]]`). If `iv_coeff <= 0`, the lifter fails closed: `"memory load address is not an affine function of loop IV"`.

Buffers are deduplicated by `(is_param, param_idx)` or `const_base`. A buffer that is only loaded becomes `var<storage, read>`; any buffer with a store upgrades to `var<storage, read_write>`. Any scalar function parameter that is neither a buffer pointer nor `len_param_idx` is packed into the `Params` uniform struct (`u_<param_idx>: f32 | i32`), 16-byte aligned for WebGPU uniform buffer layout rules.

---

## 3. Lifting Three Real Kernel Classes (Exact Generated WGSL)

All three kernels below are built into `scripts/verify_v07_frontiers.mjs` (`out/verify_v07/gpu_kernels.wasm`), lifted by both the native Odin CLI (`wasmshake gpu-lift`) and the self-hosted `wasmshake.wasm` (`gpuLiftInProcess`, verified byte-for-byte identical), executed on live inputs in V8, and cross-checked element-by-element against a full WGSL AST compute interpreter running every `gid.x = 0..params.len - 1`.

### 3.1 Scalar `f32` Kernel: `nn_relu_scale`

**Raw Wasm bytecode** (`(in: i32, out: i32, n: i32, scale: f32) -> ()`, local `4 = i`):

```wat
(loop
  (f32.store
    (i32.add (local.get $out) (i32.shl (local.get $i) (i32.const 2)))
    (f32.mul
      (f32.max
        (f32.load (i32.add (local.get $in) (i32.shl (local.get $i) (i32.const 2))))
        (f32.const 0.0))
      (local.get $scale)))
  (br_if 0 (i32.lt_s (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $n))))
```

**Generated WGSL** (`546 B` reported in v0.7 / `545 B` at HEAD):

```wgsl
// Auto-generated by WasmShake gpu-lift — WebGPU WGSL Compute Shader
// Lifted from Wasm export: nn_relu_scale

struct Params {
  len: u32,
  u_3: f32,
}

@group(0) @binding(0) var<storage, read> buf_0: array<f32>;
@group(0) @binding(1) var<storage, read_write> buf_1: array<f32>;
@group(0) @binding(2) var<uniform> params: Params;

@compute @workgroup_size(64)
fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
  if (gid.x >= params.len) {
    return;
  }
  let idx: u32 = gid.x;
  buf_1[idx] = (max(buf_0[idx], 0.0f) * params.u_3);
}
```

**Parity**: 64/64 `Float32Array` outputs bit-exact (`Object.is(wasmOut[i], wgslOut[i]) === true`) with `scale = 1.75` and signed inputs `(i - 32) * 0.375`.

Note how float literals are emitted in `g_f32_lit`: exact integers in `[-1e7, 1e7]` render cleanly as `0.0f`, while arbitrary fractional IEEE-754 constants emit `bitcast<f32>(0x...u)` directly from the raw `u32` bits. That eliminates decimal formatting drift and avoids pulling a float-to-decimal formatter into the Odin binary.

### 3.2 `v128` SIMD Vector Lifting: `simd_saxpy` (`f32x4` → `array<vec4<f32>>`)

Wasm SIMD128 (`0xFD`) kernels operate on 16-byte `v128` lanes. `gpu_lift.odin` enforces an exact 16-byte IV stride (`la.iv_coeff == 16`) on `v128.load` (`0xFD 0x00`) and `v128.store` (`0xFD 0x0B`), tracks whether the vector algebra is floating-point (`f32x4.*` → `Vec4F32`) or integer (`i32x4.*` → `Vec4I32`), and lowers `f32x4.splat` (`0xFD 0x13`), `f32x4.mul` (`0xFD 0xE6`), `f32x4.add` (`0xFD 0xE4`), `abs`/`neg`/`sqrt`/`min`/`max`/`ceil`/`floor`/`trunc`, and `v128.const` (`0xFD 0x0C`) straight to WGSL `vec4<f32>` / `vec4<i32>`.

**Raw Wasm SIMD128 bytecode** (`(x, y, out, n, alpha: f32) -> ()`, local `5 = i`, step `4`):

```wat
(loop
  (v128.store align=4
    (i32.add (local.get $out) (i32.shl (local.get $i) (i32.const 2)))
    (f32x4.add
      (f32x4.mul
        (v128.load align=4 (i32.add (local.get $x) (i32.shl (local.get $i) (i32.const 2))))
        (f32x4.splat (local.get $alpha)))
      (v128.load align=4 (i32.add (local.get $y) (i32.shl (local.get $i) (i32.const 2))))))
  (br_if 0 (i32.lt_s (local.tee $i (i32.add (local.get $i) (i32.const 4))) (local.get $n))))
```

Notice the address arithmetic: `i` advances by `4` per iteration, and `i << 2` scales by `4`, so `eval_lin_addr` computes `iv_coeff = 4 * 4 = 16` bytes per workgroup invocation while `len_div_factor = 4`.

**Generated WGSL** (`636 B` reported in v0.7 / `635 B` at HEAD):

```wgsl
// Auto-generated by WasmShake gpu-lift — WebGPU WGSL Compute Shader
// Lifted from Wasm export: simd_saxpy

struct Params {
  len: u32,
  u_4: f32,
}

@group(0) @binding(0) var<storage, read> buf_0: array<vec4<f32>>;
@group(0) @binding(1) var<storage, read> buf_1: array<vec4<f32>>;
@group(0) @binding(2) var<storage, read_write> buf_2: array<vec4<f32>>;
@group(0) @binding(3) var<uniform> params: Params;

@compute @workgroup_size(64)
fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
  if (gid.x >= params.len) {
    return;
  }
  let idx: u32 = gid.x;
  buf_2[idx] = ((buf_0[idx] * vec4<f32>(params.u_4)) + buf_1[idx]);
}
```

**Parity**: 64/64 `f32` lanes (16 `vec4<f32>` invocations, `alpha = 2.5`) bit-exact with V8 SIMD128 execution.

### 3.3 Race-Free RGBA Byte-Coalescing: `rgba_grayscale` (`load8_u`/`store8` → `array<u32>`)

WGSL does not have a `u8` storage buffer element type (`array<u8>` is illegal in WGSL). Naive byte-level GPU lowering either explodes memory traffic by promoting every byte to `u32` (4× RAM) or causes torn read-modify-write data races when adjacent threads write bytes inside the same 32-bit word.

`gpu_lift.odin` solves this for RGBA pixel kernels cleanly:
1. When it sees `i32.load8_u` (`0x2D`) or `i32.store8` (`0x3A`), it checks that `la.iv_coeff == 4` (4-byte pixel stride) and `0 <= total_off <= 3` (sub-pixel channel offset `R=0, G=1, B=2, A=3`). Any other byte stride fails closed.
2. It marks the buffer `byte_ops = true`, `elem_type = .U32` (`array<u32>`).
3. Each `i32.load8_u` at `byte_off` lowers to `i32((buf_0[idx] >> (byte_off * 8u)) & 0xFFu)`.
4. All `Store_Byte` statements targeting the same output buffer in an iteration are grouped into `[4]int` channel slots (`lanes[0..3]`) and emitted as a **single, race-free 32-bit store** per invocation:

**Generated WGSL** (`1,210 B` reported in v0.7 / `1,209 B` at HEAD):

```wgsl
// Auto-generated by WasmShake gpu-lift — WebGPU WGSL Compute Shader
// Lifted from Wasm export: rgba_grayscale

struct Params {
  len: u32,
}

@group(0) @binding(0) var<storage, read> buf_0: array<u32>;
@group(0) @binding(1) var<storage, read_write> buf_1: array<u32>;
@group(0) @binding(2) var<uniform> params: Params;

@compute @workgroup_size(64)
fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
  if (gid.x >= params.len) {
    return;
  }
  let idx: u32 = gid.x;
  let _b0: u32 = u32(i32(u32((((i32((buf_0[idx]) & 0xFFu) * i32(77)) + (i32((buf_0[idx] >> 8u) & 0xFFu) * i32(150))) + (i32((buf_0[idx] >> 16u) & 0xFFu) * i32(29)))) >> (u32(i32(8)) & 31u))) & 0xFFu;
  let _b1: u32 = u32(i32(u32((((i32((buf_0[idx]) & 0xFFu) * i32(77)) + (i32((buf_0[idx] >> 8u) & 0xFFu) * i32(150))) + (i32((buf_0[idx] >> 16u) & 0xFFu) * i32(29)))) >> (u32(i32(8)) & 31u))) & 0xFFu;
  let _b2: u32 = u32(i32(u32((((i32((buf_0[idx]) & 0xFFu) * i32(77)) + (i32((buf_0[idx] >> 8u) & 0xFFu) * i32(150))) + (i32((buf_0[idx] >> 16u) & 0xFFu) * i32(29)))) >> (u32(i32(8)) & 31u))) & 0xFFu;
  let _b3: u32 = u32(i32((buf_0[idx] >> 24u) & 0xFFu)) & 0xFFu;
  buf_1[idx] = _b0 | (_b1 << 8u) | (_b2 << 16u) | (_b3 << 24u);
}
```

**Parity**: 64/64 packed `Uint32Array` RGBA pixels match V8 Wasm bit-for-bit (`wasmOutU32[p] === wgslOutU32[p]`).

### 3.4 Subtle Semantics That Catch Naive Lifters

Two small details in `gpu_lift.odin` are easy to get wrong if you write a lifter quickly:

- **`select` operand order**: Wasm `select(a, b, c)` returns `a` when `c != 0` and `b` when `c == 0`. WGSL `select(falseVal, trueVal, cond)` is reversed! `emit_wgsl_expr` emits `select(b, a, (c) != 0)`.
- **Branch predication**: Value-producing `if/else` blocks and symmetric `if (c) out[i] = a else out[i] = b` stores are predicated into `GExpr_Kind.Select` nodes (including per-local phi merges at `0x0B`), keeping every workgroup lane completely uniform and branch-free.
- **Shift masking**: Wasm masks `i32` shift counts by `31` (`b & 31`); WGSL requires unsigned shift counts `< 32` to avoid UB. `emit_wgsl_expr` emits `(u32(b) & 31u)` on every shift.

---

## 4. Strict TypeScript Launcher & Transparent CPU-Wasm Fallback

`wasmshake gpu-lift kernels.wasm --func=simd_saxpy -o saxpy.wgsl --ts-out=saxpy.launcher.ts` emits a self-contained TypeScript module that passes:

```bash
tsc --noEmit --strict --noUncheckedIndexedAccess --exactOptionalPropertyTypes
```

with **zero `@webgpu/types` dependency** (it declares minimal structural interfaces `GpuDeviceLike`, `GpuBufferLike`, `GpuPassLike`, `GpuEncoderLike`). It exports:

- `WGSL_SHADER`: the lifted WGSL string
- `KernelInput` / `KernelOutput`: typed `Float32Array` / `Int32Array` / `Uint32Array` views matching each buffer's `Gpu_Elem_Type`
- `hasWebGPU()`: safe runtime capability probe
- `runOnWebGPU(input)`: allocates uniform + storage + staging buffers, submits `dispatchWorkgroups(Math.ceil(dispatchLen / 64))`, maps outputs, copies results out, and destroys every GPU buffer
- `runWithFallback(input, cpuWasmFallback)`: tries WebGPU and falls back transparently to CPU-Wasm if adapter/device acquisition fails

---

## 5. Three-Tier Adaptive Bundling (`wasmshake tier`)

`gpu-lift` handles one compute kernel; [`src/wasm/tier.odin`](../../src/wasm/tier.odin) (`wasmshake tier`) turns an entire `.wasm` module into a complete **3-tier adaptive deployment bundle** in one command:

```bash
./wasmshake tier app.wasm -o dist/adaptive --exports=memory,relu,add_bias --gpu-func=relu
```

`tier_module` executes four coordinated stages:

1. **`app.wasm` (Tier 2 — Native Wasm)**: Runs `shake_module` with `--opt --icf=safe --trim-data-zeros --reorder-funcs`. If the input carries `linking` + `reloc.CODE`/`reloc.DATA`, it runs `defrag_module(--defrag-relocs)` first to compact linear memory and lower `memory[0].min`. If a profile recorded memory high-water mark (`profile_mem_hwm`), it tightens `memory[0].min` automatically.
2. **`app.csp.mjs` (Tier 3 — Zero-Wasm Synchronous Pure JS)**: Compiles the shaken `app.wasm` via `compile_module_to_js` (`to-js`, with `tight_memory = true` sizing single-page buffers down to `4 KB` instead of `64 KB`). If the module uses `v128` SIMD, EH, or multi-memory, Tier 3 does not error—it records `{ "status": "skipped", "reason": "..." }` cleanly in `manifest.json`.
3. **`app.<gpu_func>.wgsl` (Tier 1 — WebGPU Compute)**: Runs `lift_func_to_wgsl` against `app.wasm` (and automatically retries against the pre-`--opt` input module if `--opt` reshaped the loop while preserving the export). Again, non-liftable kernels record `"status": "skipped"` with the exact fail-closed reason rather than breaking the build.
4. **`loader.mjs` (< 2 KB) + strict `loader.d.ts` + `manifest.json`**: Generates a tiny zero-dependency ESM loader and strict TypeScript declarations whose `WasmExports` only expose surviving exports, swapping `WebAssembly.Memory` for a structural `TierMemory` interface (`{ readonly buffer: ArrayBuffer; grow(delta: number): number }`) so Wasm and JS-CSP return the exact same TypeScript type.

At runtime, `load({ prefer: "auto" })` resolves the highest viable tier automatically:

```
navigator.gpu available? ──yes──▶ { tier: "webgpu", exports, instance?, gpu: { wgsl, adapter, device } }
         │ no
WebAssembly available?   ──yes──▶ { tier: "wasm",   exports, instance }
         │ no (strict CSP / WebAssembly = undefined)
app.csp.mjs emitted?     ──yes──▶ { tier: "js-csp", exports }
```

### Observed End-to-End Tier Results

| Target | Input | `app.wasm` | `app.csp.mjs` | `.wgsl` | Verification |
|---|---:|---:|---:|---:|---|
| `nn_relu_scale` / `simd_saxpy` / `rgba_grayscale` | `gpu_kernels.wasm` | shaken | skipped on SIMD | `546 B` / `636 B` / `1,210 B` | 64/64 bit-exact WGSL == V8 Wasm; strict `tsc` 0 errors |
| 120-lang Odin highlighter (`--emit-relocs`, 2 langs) | `971,015 B` | **`11,754 B`** (`-98.8%`) | **`42,658 B`** | n/a | 100% identical HTML across `wasm` and `js-csp` (`globalThis.WebAssembly = undefined`) |
| Non-liftable kernels (`bad_grow`, `bad_indirect`, `bad_reduce`) | `gpu_kernels.wasm` | shaken | — | **fail-closed** | All 3 rejected cleanly with exact diagnostic reasons |

No manual shader ports, no runtime `eval`, no `@webgpu/types` bloat, and no silent miscompilation: if a Wasm loop is provably data-parallel, it lifts to WebGPU; if not, it stays on Wasm or drops down to zero-Wasm synchronous JS behind the exact same typed interface.
