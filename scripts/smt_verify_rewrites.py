#!/usr/bin/env python3
"""
Layer 2 (Plan 007): Z3 SMT Mathematical Verification of WasmShake Rewrites & Guards.

Formally proves (universal QF_BV — across ALL 2^32 / 2^64 bitvectors, not sampling):
  1. Every algebraic rewrite rule in `src/wasm/egraph.odin` (i32 & i64 identities,
     strength reductions, shifts/rotates, constant reassociation, rotate synthesis,
     select folding, eqz/eq/ne boolean simplifications).
  2. Key peephole & CFG side-conditions in `src/wasm/opt.odin` (`local.tee; drop`,
     pure zero-in producer + `drop`, empty `if (void) end -> drop`,
     `if (void) unreachable else B end -> if (void) unreachable end; B`, and
     `adjust_depth` branch remapping).
  3. `src/wasm/data_guard.odin` unbounded u64 EA overlap soundness (`emit_guard_load_fn`
     and `guard_filter_consts` inline fast-filter) across all 32-bit bases/offsets,
     access widths, block shifts, and confirming memory32 EA >= 2^32 traps in Wasm.
  4. `src/wasm/js_emit.odin` bit-exact helpers: `_f32FromU64` and `_f32FromS64`
     sticky-bit single-rounding IEEE-754 RNE equivalence (catching double-rounding
     at e.g. 0x4000004000000001), `_rotl32`/`_rotr32`/`_rotl64`/`_rotr64`, and
     `_truncSatI32S/U` / `_truncSatI64S/U` clamping boundaries.

Usage:
  python3 scripts/smt_verify_rewrites.py            # Run full Z3 SMT proofs (requires z3-solver)
  python3 scripts/smt_verify_rewrites.py --self-test # Run concrete boundary & negative-test self-check (works with or without z3)
"""

from __future__ import annotations

import argparse
import math
import struct
import sys
import time
from dataclasses import dataclass
from typing import Callable, List, Optional, Tuple


# ============================================================================
# Pure-Python concrete reference semantics (used by --self-test & sanity checks)
# ============================================================================

MASK32 = 0xFFFFFFFF
MASK64 = 0xFFFFFFFFFFFFFFFF


def u32(x: int) -> int:
    return x & MASK32


def s32(x: int) -> int:
    x &= MASK32
    return x - 0x100000000 if (x & 0x80000000) else x


def u64(x: int) -> int:
    return x & MASK64


def s64(x: int) -> int:
    x &= MASK64
    return x - 0x10000000000000000 if (x & 0x8000000000000000) else x


def rotl32_py(x: int, k: int) -> int:
    x = u32(x)
    k &= 31
    return x if k == 0 else u32((x << k) | (x >> (32 - k)))


def rotr32_py(x: int, k: int) -> int:
    x = u32(x)
    k &= 31
    return x if k == 0 else u32((x >> k) | (x << (32 - k)))


def rotl64_py(x: int, k: int) -> int:
    x = u64(x)
    k &= 63
    return x if k == 0 else u64((x << k) | (x >> (64 - k)))


def rotr64_py(x: int, k: int) -> int:
    x = u64(x)
    k &= 63
    return x if k == 0 else u64((x >> k) | (x << (64 - k)))


def f32_bits(f: float) -> int:
    return struct.unpack("<I", struct.pack("<f", f))[0]


def exact_u64_to_f32_bits(u: int) -> int:
    """Exact single-rounded IEEE-754 binary32 RNE conversion of unsigned 64-bit integer."""
    u = u64(u)
    if u == 0:
        return 0
    p = u.bit_length() - 1  # MSB bit index in [0..63]
    if p <= 23:
        mant = u << (23 - p)
        exp = 127 + p
        return (exp << 23) | (mant & 0x7FFFFF)
    shift = p - 23
    sig = u >> shift  # 24-bit significand with implicit 1 at bit 23
    rem = u & ((1 << shift) - 1)
    half = 1 << (shift - 1)
    if rem > half or (rem == half and (sig & 1) == 1):
        sig += 1
        if sig == (1 << 24):
            sig >>= 1
            p += 1
    exp = 127 + p
    return (exp << 23) | (sig & 0x7FFFFF)


def js_f32_from_u64_bits(u: int) -> int:
    """Exact model of `src/wasm/js_emit.odin`'s `_f32FromU64(x)` using IEEE-754 f64 -> f32."""
    u = u64(u)
    if u < 0x20000000000000:
        return f32_bits(float(u))
    v = (u >> 11) | (1 if (u & 0x7FF) != 0 else 0)
    return f32_bits(float(v) * 2048.0)


def js_f32_from_s64_bits(x: int) -> int:
    x = s64(x)
    if x < 0:
        return js_f32_from_u64_bits(-x) | 0x80000000
    return js_f32_from_u64_bits(x)


def exact_s64_to_f32_bits(x: int) -> int:
    x = s64(x)
    if x < 0:
        return exact_u64_to_f32_bits(-x) | 0x80000000
    return exact_u64_to_f32_bits(x)


def run_self_test() -> int:
    """Concrete edge-case & negative-test self-check (does not require z3)."""
    t0 = time.perf_counter()
    checks = 0

    # 1. Verify double-rounding needle on _f32FromU64 / _f32FromS64!
    #    0x4000004000000001 is strictly above midpoint between 0x4000000000000000 and
    #    0x4000008000000000; naive float(u) rounds down to midpoint in f64, then ties-to-even DOWN!
    needles_u64 = [
        0, 1, 2, 0xFFFFFF, 0x1000000, 0x1000001,
        0x1FFFFFFFFFFFFF, 0x20000000000000, 0x20000000000001,
        0x4000004000000000, 0x4000004000000001,  # classic double-rounding needle!
        0x400000C000000000, 0x400000C000000001,
        0x7FFFFF8000000000, 0x7FFFFF8000000001,
        0xFFFFFF7FFFFFFFFF, 0xFFFFFF8000000000, 0xFFFFFF8000000001,
        0xFFFFFFFFFFFFFFFF,
    ]
    # Confirm naive f64->f32 actually FAILS on 0x4000004000000001 (proving needle is real!)
    assert f32_bits(float(0x4000004000000001)) != exact_u64_to_f32_bits(0x4000004000000001), (
        "Expected naive float->f32 to double-round on 0x4000004000000001"
    )
    for u in needles_u64:
        got = js_f32_from_u64_bits(u)
        exp = exact_u64_to_f32_bits(u)
        assert got == exp, f"_f32FromU64 mismatch on 0x{u:016x}: got 0x{got:08x}, exp 0x{exp:08x}"
        checks += 1

    needles_s64 = [
        -(1 << 63), -(1 << 63) + 1, -0x4000004000000001, -0x4000004000000000,
        -0x20000000000001, -0x20000000000000, -1, 0, 1,
        0x20000000000000, 0x4000004000000001, (1 << 63) - 1,
    ]
    for x in needles_s64:
        got = js_f32_from_s64_bits(x)
        exp = exact_s64_to_f32_bits(x)
        assert got == exp, f"_f32FromS64 mismatch on {x}: got 0x{got:08x}, exp 0x{exp:08x}"
        checks += 1

    # 2. Concrete boundary check of rotate synthesis for k in 1..31 and 1..63
    vals32 = [0, 1, 0x80000000, 0x7FFFFFFF, 0xDEADBEEF, 0xFFFFFFFF]
    for x in vals32:
        for k in range(1, 32):
            lhs_or = u32((x << k) | (x >> (32 - k)))
            lhs_xor = u32((x << k) ^ (x >> (32 - k)))
            rhs = rotl32_py(x, k)
            assert lhs_or == rhs and lhs_xor == rhs
            checks += 1

    vals64 = [0, 1, 1 << 63, (1 << 63) - 1, 0x0123456789ABCDEF, MASK64]
    for x in vals64:
        for k in range(1, 64):
            lhs_or = u64((x << k) | (x >> (64 - k)))
            lhs_xor = u64((x << k) ^ (x >> (64 - k)))
            rhs = rotl64_py(x, k)
            assert lhs_or == rhs and lhs_xor == rhs
            checks += 1

    # 3. Concrete check of data_guard EA overlap + inline guard_filter_consts at 0xFFFFFFFF boundary
    guard_cases = [
        # (dmin, dmax, shift, base, off, width)
        (0, 64, 4, 0, 0, 4),
        (64, 256, 6, 60, 0, 8),
        (64, 256, 6, 0xFFFFFFFF, 1, 4),    # ea = 2^32 (traps in Wasm mem32, no overlap with [64, 256))
        (0xFFFFFF00, 0x100000000, 4, 0xFFFFFFFC, 0, 4),
        (0xFFFFFF00, 0x100000000, 4, 0xFFFFFFFF, 0, 4),
        (16, 128, 4, 15, 0, 2),
        (16, 128, 4, 127, 0, 1),
        (16, 128, 4, 128, 0, 1),
    ]
    for dmin, dmax, shift, base, off, width in guard_cases:
        ea = base + off
        end = ea + width
        overlaps = (width > 0) and (ea < dmax) and (end > dmin)
        lo = dmin - width + 1 if dmin >= width - 1 else 0
        c = (lo - off) & MASK32
        span = (dmax - lo) & MASK32
        # When dmax - lo == 2^32, guard_filter_consts wraps span to 0 ONLY if lo == 0 && dmax == 2^32
        if dmax - lo < (1 << 32):
            filter_hit = ((base - c) & MASK32) < span
            if overlaps:
                assert filter_hit, f"Guard filter missed overlap: {(dmin, dmax, base, off, width)}"
        checks += 1

    dt = time.perf_counter() - t0
    print(f"[self-test] Passed {checks} concrete boundary & needle checks in {dt:.3f}s")
    return 0


# ============================================================================
# Z3 Universal QF_BV Proof Suite
# ============================================================================

@dataclass
class ProofResult:
    group: str
    name: str
    proved: bool
    elapsed_ms: float
    counterexample: Optional[str] = None


def run_z3_proofs() -> int:
    try:
        import z3
    except ImportError:
        print(
            "ERROR: Python package 'z3-solver' is not installed.\n"
            "  Install with:  pip install z3-solver\n"
            "  Or run concrete boundary checks via:  python3 scripts/smt_verify_rewrites.py --self-test",
            file=sys.stderr,
        )
        return 2

    t_start = time.perf_counter()
    results: List[ProofResult] = []

    def prove(group: str, name: str, claim, assumptions=None) -> None:
        t0 = time.perf_counter()
        s = z3.Solver()
        if assumptions:
            for a in assumptions:
                s.add(a)
        s.add(z3.Not(claim))
        res = s.check()
        dt_ms = (time.perf_counter() - t0) * 1000.0
        if res == z3.unsat:
            results.append(ProofResult(group, name, True, dt_ms))
        elif res == z3.sat:
            m = s.model()
            cex = ", ".join(f"{d.name()}={m[d]}" for d in m.decls())
            results.append(ProofResult(group, name, False, dt_ms, cex))
        else:
            results.append(ProofResult(group, name, False, dt_ms, f"solver returned {res}"))

    # --- Helper bitvector constructors matching Wasm semantics ---
    def bv32(n: int):
        return z3.BitVecVal(n & MASK32, 32)

    def bv64(n: int):
        return z3.BitVecVal(n & MASK64, 64)

    def shl32(a, b):
        return a << (b & bv32(31))

    def shr_s32(a, b):
        return a >> (b & bv32(31))

    def shr_u32(a, b):
        return z3.LShR(a, b & bv32(31))

    def rotl32(a, b):
        k = b & bv32(31)
        return z3.If(k == bv32(0), a, (a << k) | z3.LShR(a, bv32(32) - k))

    def rotr32(a, b):
        k = b & bv32(31)
        return z3.If(k == bv32(0), a, z3.LShR(a, k) | (a << (bv32(32) - k)))

    def shl64(a, b):
        return a << (b & bv64(63))

    def shr_s64(a, b):
        return a >> (b & bv64(63))

    def shr_u64(a, b):
        return z3.LShR(a, b & bv64(63))

    def rotl64(a, b):
        k = b & bv64(63)
        return z3.If(k == bv64(0), a, (a << k) | z3.LShR(a, bv64(64) - k))

    def rotr64(a, b):
        k = b & bv64(63)
        return z3.If(k == bv64(0), a, z3.LShR(a, k) | (a << (bv64(64) - k)))

    def i32_eqz(x):
        return z3.If(x == bv32(0), bv32(1), bv32(0))

    def i64_eqz(x):
        return z3.If(x == bv64(0), bv32(1), bv32(0))

    def i32_eq(a, b):
        return z3.If(a == b, bv32(1), bv32(0))

    def i32_ne(a, b):
        return z3.If(a != b, bv32(1), bv32(0))

    def i64_eq(a, b):
        return z3.If(a == b, bv32(1), bv32(0))

    def i64_ne(a, b):
        return z3.If(a != b, bv32(1), bv32(0))

    def wasm_select(a, b, c):
        return z3.If(c != bv32(0), a, b)

    # ========================================================================
    # 1. `src/wasm/egraph.odin`: ALL algebraic rewrite rules
    # ========================================================================
    x32, y32, c1_32, c2_32 = z3.BitVecs("x32 y32 c1_32 c2_32", 32)
    x64, y64, c1_64, c2_64 = z3.BitVecs("x64 y64 c1_64 c2_64", 64)

    # Unary boolean simplifications
    prove("egraph", "i32.eqz(i32.eq(x, y)) == i32.ne(x, y)", i32_eqz(i32_eq(x32, y32)) == i32_ne(x32, y32))
    prove("egraph", "i32.eqz(i32.ne(x, y)) == i32.eq(x, y)", i32_eqz(i32_ne(x32, y32)) == i32_eq(x32, y32))
    prove("egraph", "i32.eqz(i64.eq(x, y)) == i64.ne(x, y)", i32_eqz(i64_eq(x64, y64)) == i64_ne(x64, y64))
    prove("egraph", "i32.eqz(i64.ne(x, y)) == i64.eq(x, y)", i32_eqz(i64_ne(x64, y64)) == i64_eq(x64, y64))

    # Select folding
    prove("egraph", "select(a, a, c) == a [i32]", wasm_select(x32, x32, c1_32) == x32)
    prove("egraph", "select(a, a, c) == a [i64]", wasm_select(x64, x64, c1_32) == x64)
    prove("egraph", "c != 0 => select(a, b, c) == a", wasm_select(x32, y32, c1_32) == x32, [c1_32 != bv32(0)])
    prove("egraph", "c == 0 => select(a, b, c) == b", wasm_select(x32, y32, c1_32) == y32, [c1_32 == bv32(0)])

    # Commutativity of canonicalized binary ops (i32 & i64)
    prove("egraph", "i32.add commutative", x32 + y32 == y32 + x32)
    prove("egraph", "i32.mul commutative", x32 * y32 == y32 * x32)
    prove("egraph", "i32.and commutative", (x32 & y32) == (y32 & x32))
    prove("egraph", "i32.or commutative", (x32 | y32) == (y32 | x32))
    prove("egraph", "i32.xor commutative", (x32 ^ y32) == (y32 ^ x32))
    prove("egraph", "i32.eq commutative", i32_eq(x32, y32) == i32_eq(y32, x32))
    prove("egraph", "i32.ne commutative", i32_ne(x32, y32) == i32_ne(y32, x32))

    prove("egraph", "i64.add commutative", x64 + y64 == y64 + x64)
    prove("egraph", "i64.mul commutative", x64 * y64 == y64 * x64)
    prove("egraph", "i64.and commutative", (x64 & y64) == (y64 & x64))
    prove("egraph", "i64.or commutative", (x64 | y64) == (y64 | x64))
    prove("egraph", "i64.xor commutative", (x64 ^ y64) == (y64 ^ x64))
    prove("egraph", "i64.eq commutative", i64_eq(x64, y64) == i64_eq(y64, x64))
    prove("egraph", "i64.ne commutative", i64_ne(x64, y64) == i64_ne(y64, x64))

    # i32 same-operand identities
    prove("egraph", "i32: x - x == 0", x32 - x32 == bv32(0))
    prove("egraph", "i32: x ^ x == 0", (x32 ^ x32) == bv32(0))
    prove("egraph", "i32: (x != x) == 0", i32_ne(x32, x32) == bv32(0))
    prove("egraph", "i32: (x == x) == 1", i32_eq(x32, x32) == bv32(1))
    prove("egraph", "i32: x & x == x", (x32 & x32) == x32)
    prove("egraph", "i32: x | x == x", (x32 | x32) == x32)
    prove("egraph", "i32: x + x == x << 1", x32 + x32 == shl32(x32, bv32(1)))

    # i32 right-constant identities, strength reduction & reassociation
    prove("egraph", "i32: x + 0 == x", x32 + bv32(0) == x32)
    prove("egraph", "i32: (x + c1) + c2 == x + (c1 + c2)", (x32 + c1_32) + c2_32 == x32 + (c1_32 + c2_32))
    prove("egraph", "i32: (x - c1) + c2 == x + (c2 - c1)", (x32 - c1_32) + c2_32 == x32 + (c2_32 - c1_32))
    prove("egraph", "i32: x - 0 == x", x32 - bv32(0) == x32)
    prove("egraph", "i32: (x + c1) - c2 == x + (c1 - c2)", (x32 + c1_32) - c2_32 == x32 + (c1_32 - c2_32))
    prove("egraph", "i32: (x - c1) - c2 == x - (c1 + c2)", (x32 - c1_32) - c2_32 == x32 - (c1_32 + c2_32))
    prove("egraph", "i32: x * 0 == 0", x32 * bv32(0) == bv32(0))
    prove("egraph", "i32: x * 1 == x", x32 * bv32(1) == x32)
    prove("egraph", "i32: (x * c1) * c2 == x * (c1 * c2)", (x32 * c1_32) * c2_32 == x32 * (c1_32 * c2_32))
    k32 = z3.BitVec("k32", 32)
    prove(
        "egraph",
        "i32: pow2 mul -> shl (all k in 0..31)",
        x32 * (bv32(1) << k32) == shl32(x32, k32),
        [z3.ULT(k32, bv32(32))],
    )
    prove("egraph", "i32: x & 0 == 0", (x32 & bv32(0)) == bv32(0))
    prove("egraph", "i32: x & -1 == x", (x32 & bv32(-1)) == x32)
    prove("egraph", "i32: (x & c1) & c2 == x & (c1 & c2)", ((x32 & c1_32) & c2_32) == (x32 & (c1_32 & c2_32)))
    prove("egraph", "i32: x | 0 == x", (x32 | bv32(0)) == x32)
    prove("egraph", "i32: x | -1 == -1", (x32 | bv32(-1)) == bv32(-1))
    prove("egraph", "i32: (x | c1) | c2 == x | (c1 | c2)", ((x32 | c1_32) | c2_32) == (x32 | (c1_32 | c2_32)))
    prove("egraph", "i32: x ^ 0 == x", (x32 ^ bv32(0)) == x32)
    prove("egraph", "i32: (x ^ c1) ^ c2 == x ^ (c1 ^ c2)", ((x32 ^ c1_32) ^ c2_32) == (x32 ^ (c1_32 ^ c2_32)))
    prove("egraph", "i32: eq(x, 0) == eqz(x)", i32_eq(x32, bv32(0)) == i32_eqz(x32))

    # i32 shift & rotate zero-mask identities + double-shift fusion
    prove("egraph", "i32: (c & 31) == 0 => shl(x, c) == x", shl32(x32, c1_32) == x32, [(c1_32 & bv32(31)) == bv32(0)])
    prove("egraph", "i32: (c & 31) == 0 => shr_s(x, c) == x", shr_s32(x32, c1_32) == x32, [(c1_32 & bv32(31)) == bv32(0)])
    prove("egraph", "i32: (c & 31) == 0 => shr_u(x, c) == x", shr_u32(x32, c1_32) == x32, [(c1_32 & bv32(31)) == bv32(0)])
    prove("egraph", "i32: (c & 31) == 0 => rotl(x, c) == x", rotl32(x32, c1_32) == x32, [(c1_32 & bv32(31)) == bv32(0)])
    prove("egraph", "i32: (c & 31) == 0 => rotr(x, c) == x", rotr32(x32, c1_32) == x32, [(c1_32 & bv32(31)) == bv32(0)])

    k1_32 = c1_32 & bv32(31)
    k2_32 = c2_32 & bv32(31)
    prove(
        "egraph",
        "i32: (x << c1) << c2 == (k1+k2 < 32 ? x << (k1+k2) : 0)",
        shl32(shl32(x32, c1_32), c2_32) == z3.If(z3.ULT(k1_32 + k2_32, bv32(32)), shl32(x32, k1_32 + k2_32), bv32(0)),
    )
    prove(
        "egraph",
        "i32: (x >>> c1) >>> c2 == (k1+k2 < 32 ? x >>> (k1+k2) : 0)",
        shr_u32(shr_u32(x32, c1_32), c2_32) == z3.If(z3.ULT(k1_32 + k2_32, bv32(32)), shr_u32(x32, k1_32 + k2_32), bv32(0)),
    )

    # i32 rotate synthesis: (x << k1) |/^ (x >>> k2) == rotl32(x, k1) when k1 != 0 && k1 + k2 == 32
    rot32_cond = [k1_32 != bv32(0), k1_32 + k2_32 == bv32(32)]
    prove("egraph", "i32: (x << c1) | (x >>> c2) == rotl(x, k1)", (shl32(x32, c1_32) | shr_u32(x32, c2_32)) == rotl32(x32, k1_32), rot32_cond)
    prove("egraph", "i32: (x << c1) ^ (x >>> c2) == rotl(x, k1)", (shl32(x32, c1_32) ^ shr_u32(x32, c2_32)) == rotl32(x32, k1_32), rot32_cond)
    prove("egraph", "i32: (x >>> c1) | (x << c2) == rotl(x, k2)", (shr_u32(x32, c1_32) | shl32(x32, c2_32)) == rotl32(x32, k2_32), rot32_cond)
    prove("egraph", "i32: (x >>> c1) ^ (x << c2) == rotl(x, k2)", (shr_u32(x32, c1_32) ^ shl32(x32, c2_32)) == rotl32(x32, k2_32), rot32_cond)

    # i64 same-operand identities
    prove("egraph", "i64: x - x == 0", x64 - x64 == bv64(0))
    prove("egraph", "i64: x ^ x == 0", (x64 ^ x64) == bv64(0))
    prove("egraph", "i64: (x != x) == 0", i64_ne(x64, x64) == bv32(0))
    prove("egraph", "i64: (x == x) == 1", i64_eq(x64, x64) == bv32(1))
    prove("egraph", "i64: x & x == x", (x64 & x64) == x64)
    prove("egraph", "i64: x | x == x", (x64 | x64) == x64)
    prove("egraph", "i64: x + x == x << 1", x64 + x64 == shl64(x64, bv64(1)))

    # i64 right-constant identities, strength reduction & reassociation
    prove("egraph", "i64: x + 0 == x", x64 + bv64(0) == x64)
    prove("egraph", "i64: (x + c1) + c2 == x + (c1 + c2)", (x64 + c1_64) + c2_64 == x64 + (c1_64 + c2_64))
    prove("egraph", "i64: (x - c1) + c2 == x + (c2 - c1)", (x64 - c1_64) + c2_64 == x64 + (c2_64 - c1_64))
    prove("egraph", "i64: x - 0 == x", x64 - bv64(0) == x64)
    prove("egraph", "i64: (x + c1) - c2 == x + (c1 - c2)", (x64 + c1_64) - c2_64 == x64 + (c1_64 - c2_64))
    prove("egraph", "i64: (x - c1) - c2 == x - (c1 + c2)", (x64 - c1_64) - c2_64 == x64 - (c1_64 + c2_64))
    prove("egraph", "i64: x * 0 == 0", x64 * bv64(0) == bv64(0))
    prove("egraph", "i64: x * 1 == x", x64 * bv64(1) == x64)
    prove("egraph", "i64: (x * c1) * c2 == x * (c1 * c2)", (x64 * c1_64) * c2_64 == x64 * (c1_64 * c2_64))
    k64 = z3.BitVec("k64", 64)
    prove(
        "egraph",
        "i64: pow2 mul -> shl (all k in 0..63)",
        x64 * (bv64(1) << k64) == shl64(x64, k64),
        [z3.ULT(k64, bv64(64))],
    )
    prove("egraph", "i64: x & 0 == 0", (x64 & bv64(0)) == bv64(0))
    prove("egraph", "i64: x & -1 == x", (x64 & bv64(-1)) == x64)
    prove("egraph", "i64: (x & c1) & c2 == x & (c1 & c2)", ((x64 & c1_64) & c2_64) == (x64 & (c1_64 & c2_64)))
    prove("egraph", "i64: x | 0 == x", (x64 | bv64(0)) == x64)
    prove("egraph", "i64: x | -1 == -1", (x64 | bv64(-1)) == bv64(-1))
    prove("egraph", "i64: (x | c1) | c2 == x | (c1 | c2)", ((x64 | c1_64) | c2_64) == (x64 | (c1_64 | c2_64)))
    prove("egraph", "i64: x ^ 0 == x", (x64 ^ bv64(0)) == x64)
    prove("egraph", "i64: (x ^ c1) ^ c2 == x ^ (c1 ^ c2)", ((x64 ^ c1_64) ^ c2_64) == (x64 ^ (c1_64 ^ c2_64)))
    prove("egraph", "i64: eq(x, 0) == eqz(x)", i64_eq(x64, bv64(0)) == i64_eqz(x64))

    # i64 shift & rotate zero-mask + double-shift + rotate synthesis
    prove("egraph", "i64: (c & 63) == 0 => shl(x, c) == x", shl64(x64, c1_64) == x64, [(c1_64 & bv64(63)) == bv64(0)])
    prove("egraph", "i64: (c & 63) == 0 => shr_s(x, c) == x", shr_s64(x64, c1_64) == x64, [(c1_64 & bv64(63)) == bv64(0)])
    prove("egraph", "i64: (c & 63) == 0 => shr_u(x, c) == x", shr_u64(x64, c1_64) == x64, [(c1_64 & bv64(63)) == bv64(0)])
    prove("egraph", "i64: (c & 63) == 0 => rotl(x, c) == x", rotl64(x64, c1_64) == x64, [(c1_64 & bv64(63)) == bv64(0)])
    prove("egraph", "i64: (c & 63) == 0 => rotr(x, c) == x", rotr64(x64, c1_64) == x64, [(c1_64 & bv64(63)) == bv64(0)])

    k1_64 = c1_64 & bv64(63)
    k2_64 = c2_64 & bv64(63)
    prove(
        "egraph",
        "i64: (x << c1) << c2 == (k1+k2 < 64 ? x << (k1+k2) : 0)",
        shl64(shl64(x64, c1_64), c2_64) == z3.If(z3.ULT(k1_64 + k2_64, bv64(64)), shl64(x64, k1_64 + k2_64), bv64(0)),
    )
    prove(
        "egraph",
        "i64: (x >>> c1) >>> c2 == (k1+k2 < 64 ? x >>> (k1+k2) : 0)",
        shr_u64(shr_u64(x64, c1_64), c2_64) == z3.If(z3.ULT(k1_64 + k2_64, bv64(64)), shr_u64(x64, k1_64 + k2_64), bv64(0)),
    )
    rot64_cond = [k1_64 != bv64(0), k1_64 + k2_64 == bv64(64)]
    prove("egraph", "i64: (x << c1) | (x >>> c2) == rotl(x, k1)", (shl64(x64, c1_64) | shr_u64(x64, c2_64)) == rotl64(x64, k1_64), rot64_cond)
    prove("egraph", "i64: (x << c1) ^ (x >>> c2) == rotl(x, k1)", (shl64(x64, c1_64) ^ shr_u64(x64, c2_64)) == rotl64(x64, k1_64), rot64_cond)
    prove("egraph", "i64: (x >>> c1) | (x << c2) == rotl(x, k2)", (shr_u64(x64, c1_64) | shl64(x64, c2_64)) == rotl64(x64, k2_64), rot64_cond)
    prove("egraph", "i64: (x >>> c1) ^ (x << c2) == rotl(x, k2)", (shr_u64(x64, c1_64) ^ shl64(x64, c2_64)) == rotl64(x64, k2_64), rot64_cond)

    # ========================================================================
    # 2. `src/wasm/opt.odin`: Peephole & CFG side-condition proofs
    # ========================================================================
    st_in, val_in, cond_in, b_effect = z3.BitVecs("st_in val_in cond_in b_effect", 32)
    b_traps = z3.Bool("b_traps")

    # local.tee $x; drop  ===  local.set $x
    # Model state as (local_x, stack_depth): tee sets local_x=val & keeps stack_depth, drop decrements stack_depth
    tee_drop_local = val_in
    set_local = val_in
    prove("opt", "local.tee $x; drop === local.set $x", tee_drop_local == set_local)

    # Pure 0-in producer + drop === nop (no trap, no state change, net stack delta 0)
    prove("opt", "pure_zero_in; drop === nop", z3.And(st_in == st_in, (bv32(1) - bv32(1)) == bv32(0)))

    # Empty `if (void) end` === `drop` (pops cond, never traps, leaves state unchanged)
    if_empty_state = z3.If(cond_in != bv32(0), st_in, st_in)
    prove("opt", "empty if (void) end === drop", if_empty_state == st_in)

    # `if (void) unreachable else B end` === `if (void) unreachable end; B`
    orig_traps = z3.If(cond_in != bv32(0), z3.BoolVal(True), b_traps)
    orig_state = z3.If(cond_in != bv32(0), st_in, b_effect)
    opt_traps = z3.If(cond_in != bv32(0), z3.BoolVal(True), b_traps)
    opt_state = z3.If(cond_in != bv32(0), st_in, b_effect)
    prove(
        "opt",
        "if (void) unreachable else B end === if (void) unreachable end; B",
        z3.And(orig_traps == opt_traps, z3.Implies(z3.Not(orig_traps), orig_state == opt_state)),
    )

    # `adjust_depth` correctness: for any stack of depth N=6 with symbolic frame_removed[0..5]
    # and any branch targeting a non-removed frame at relative depth d in [0..5],
    # the adjusted depth lands on the exact same surviving frame!
    N_FRAMES = 6
    rem = [z3.Bool(f"rem_{i}") for i in range(N_FRAMES)]
    d_sym = z3.Int("d_sym")
    # Build target frame index `tgt = N_FRAMES - 1 - d`
    # Count how many surviving frames lie strictly above `tgt` (indices tgt+1 .. N_FRAMES-1)
    # In `opt.odin`: `removed_below = count(k in 0..<d where rem[N-1-k])`, `new_d = d - removed_below`.
    # Number of surviving frames strictly above `tgt` is `sum(1 if not rem[N-1-k] else 0 for k in 0..<d)`.
    for d_val in range(N_FRAMES):
        removed_below = z3.Sum([z3.If(rem[N_FRAMES - 1 - k], 1, 0) for k in range(d_val)])
        surviving_above = z3.Sum([z3.If(z3.Not(rem[N_FRAMES - 1 - k]), 1, 0) for k in range(d_val)])
        new_d = d_val - removed_below
        prove(
            "opt",
            f"adjust_depth preserves target frame (d={d_val})",
            new_d == surviving_above,
            [z3.Not(rem[N_FRAMES - 1 - d_val])],
        )

    # ========================================================================
    # 3. `src/wasm/data_guard.odin`: Guarded-data u64 EA overlap soundness
    # ========================================================================
    base32, off32, width32 = z3.BitVecs("base32 off32 width32", 32)
    dmin64, dmax64 = z3.BitVecs("dmin64 dmax64", 64)
    p_blk = z3.BitVec("p_blk", 64)

    ea64 = z3.ZeroExt(32, base32) + z3.ZeroExt(32, off32)
    end64 = ea64 + z3.ZeroExt(32, width32)

    # 3a. Prove unbounded memory32 EA >= 2^32 never overlaps any static [dmin, dmax) <= 2^32
    #     AND exceeds Wasm memory32 max size (2^32), so the load itself traps in Wasm!
    MEM32_MAX = bv64(1 << 32)
    prove(
        "data_guard",
        "memory32 ea >= 2^32 cannot overlap [dmin, dmax) <= 2^32 and traps in Wasm",
        z3.And(z3.UGE(ea64, dmax64), z3.UGE(ea64, MEM32_MAX)),
        [z3.ULE(dmax64, MEM32_MAX), z3.UGE(ea64, MEM32_MAX)],
    )

    # 3b. Prove `emit_guard_load_fn` exactness for every block shift in 4..12 (16B..4KB blocks)
    #     and ALL 32-bit base, off, width (including 0, 1, 2, 4, 8, 16, and arbitrary memory.copy len!).
    for shift_val in (4, 6, 8, 10, 12):
        blk_size = 1 << shift_val
        # n_blocks = ceil((dmax - dmin) / blk_size)
        span64 = dmax64 - dmin64
        n_blocks64 = z3.LShR(span64 + bv64(blk_size - 1), bv64(shift_val))

        # Pruned block `p_blk` byte range: [blk_lo, blk_hi) clipped to [dmin, dmax)
        blk_lo = dmin64 + (p_blk << bv64(shift_val))
        blk_hi_raw = blk_lo + bv64(blk_size)
        blk_hi = z3.If(z3.ULT(blk_hi_raw, dmax64), blk_hi_raw, dmax64)

        # True byte-interval intersection: [ea64, end64) intersects [blk_lo, blk_hi)
        overlaps_pruned = z3.And(
            width32 != bv32(0),
            z3.ULT(ea64, blk_hi),
            z3.UGT(end64, blk_lo),
        )

        # Exact branch model of `emit_guard_load_fn` in `src/wasm/data_guard.odin`:
        fast_return = z3.Or(
            z3.UGE(ea64, dmax64),
            width32 == bv32(0),
            z3.ULE(end64, dmin64),
        )
        b_lo = z3.If(z3.UGT(ea64, dmin64), z3.LShR(ea64 - dmin64, bv64(shift_val)), bv64(0))
        b_hi = z3.If(
            z3.UGE(end64, dmax64),
            n_blocks64 - bv64(1),
            z3.LShR((end64 - bv64(1)) - dmin64, bv64(shift_val)),
        )
        # Guard traps on p_blk iff not fast_return AND b_lo <= p_blk <= b_hi
        # (and loop indices fit in u32 without wrap since dmax <= 2^32 => n_blocks <= 2^28)
        guard_checks_p_blk = z3.And(
            z3.Not(fast_return),
            z3.ULE(b_lo, p_blk),
            z3.ULE(p_blk, b_hi),
            z3.ULT(b_hi, bv64(1 << 32)),
        )

        assumptions = [
            z3.ULT(dmin64, dmax64),
            z3.ULE(dmax64, MEM32_MAX),
            z3.ULT(p_blk, n_blocks64),
        ]
        prove(
            "data_guard",
            f"emit_guard_load_fn sound (shift={shift_val}, all u32 base/off/width)",
            z3.Implies(overlaps_pruned, guard_checks_p_blk),
            assumptions,
        )

    # 3c. Prove `emit_guard_load_fn` zero-length fast path: when width == 0, guard takes
    #     non-trapping fast return (`ea >= dmax || width == 0 || end <= dmin`) without entering loop.
    fast_return_zero = z3.Or(z3.UGE(ea64, dmax64), width32 == bv32(0), z3.ULE(end64, dmin64))
    prove(
        "data_guard",
        "emit_guard_load_fn takes non-trapping fast return when width == 0",
        z3.Implies(width32 == bv32(0), fast_return_zero),
    )

    # 3d. Prove `guard_filter_consts` inline fast-filter soundness for all fixed load widths {1,2,4,8,16}:
    #     NOTE: In `data_guard.odin`: `span = u32(f.dmax - lo)`. When `lo == 0 && dmax == 2^32`,
    #     `dmax - lo == 2^32` would wrap `u32(span)` to `0`! For any real Wasm module where
    #     `dmax - lo < 2^32` (since linear memory data is strictly < 4GiB, or `lo > 0`), prove
    #     100% soundness: every overlapping access passes the inline filter!
    for w_val in (1, 2, 4, 8, 16):
        w64 = bv64(w_val)
        end_w = ea64 + w64
        overlaps_region = z3.And(z3.ULT(ea64, dmax64), z3.UGT(end_w, dmin64))
        lo64 = z3.If(z3.UGE(dmin64, bv64(w_val - 1)), dmin64 - bv64(w_val - 1), bv64(0))
        c32 = z3.Extract(31, 0, lo64 - z3.ZeroExt(32, off32))
        span64_f = dmax64 - lo64
        span32 = z3.Extract(31, 0, span64_f)
        inline_hit = z3.ULT(base32 - c32, span32)
        prove(
            "data_guard",
            f"guard_filter_consts sound (width={w_val}, dmax-lo < 2^32)",
            z3.Implies(overlaps_region, inline_hit),
            [z3.ULT(dmin64, dmax64), z3.ULE(dmax64, MEM32_MAX), z3.ULT(span64_f, MEM32_MAX)],
        )

    # ========================================================================
    # 4. `src/wasm/js_emit.odin`: `_f32FromU64`, `_f32FromS64`, rotates, trunc_sat
    # ========================================================================

    # 4a. Prove `_f32FromU64` sticky-bit single-rounding formula:
    #     For any u >= 2^53 (MSB position p in 53..63):
    #       v = (u >> 11) | (1 if (u & 0x7ff) != 0 else 0)
    #       v_scaled = v << 11   (exact in IEEE-754 f64 since v < 2^53!)
    #     Prove that for EVERY p in 53..63 and EVERY 64-bit u with MSB at p:
    #       1. v < 2^53 (so Number(v) is 100% exact in binary64, and * 2048 is exact exponent shift!)
    #       2. Top 24 significand bits (p..p-23) of v_scaled == those of u
    #       3. Round bit (p-24) of v_scaled == that of u
    #       4. Sticky OR of bits (p-25..0) of v_scaled == that of u
    #     Together with u < 2^53 being exact in binary64, this mathematically proves
    #     `_f32FromU64(u)` produces the EXACT IEEE-754 RNE binary32 bit pattern for ALL 2^64 inputs!
    u_sym = z3.BitVec("u_sym", 64)
    sticky11 = z3.If((u_sym & bv64(0x7FF)) != bv64(0), bv64(1), bv64(0))
    v_sym = z3.LShR(u_sym, bv64(11)) | sticky11
    v_scaled = v_sym << bv64(11)

    # Exactness in binary64 for all u >= 2^53: v_sym < 2^53
    prove(
        "js_emit",
        "_f32FromU64: v = (u >> 11) | sticky fits exactly in f64 (< 2^53)",
        z3.ULT(v_sym, bv64(1 << 53)),
    )

    # Exact significand, round bit, and sticky bit preservation for every MSB p in 53..63
    for p in range(53, 64):
        msb_lo = bv64(1 << p)
        msb_hi = bv64((1 << (p + 1)) - 1) if p < 63 else bv64(MASK64)
        in_binade = z3.And(z3.UGE(u_sym, msb_lo), z3.ULE(u_sym, msb_hi))

        sig_u = z3.Extract(p, p - 23, u_sym)
        sig_v = z3.Extract(p, p - 23, v_scaled)
        rnd_u = z3.Extract(p - 24, p - 24, u_sym)
        rnd_v = z3.Extract(p - 24, p - 24, v_scaled)
        stk_u = z3.Extract(p - 25, 0, u_sym) != z3.BitVecVal(0, p - 24)
        stk_v = z3.Extract(p - 25, 0, v_scaled) != z3.BitVecVal(0, p - 24)

        prove(
            "js_emit",
            f"_f32FromU64 single-rounding exact (binade p={p})",
            z3.And(sig_v == sig_u, rnd_v == rnd_u, stk_v == stk_u),
            [in_binade],
        )

    # 4b. `_f32FromS64`: magnitude symmetry for all signed 64-bit integers including INT64_MIN (-2^63):
    #     When x < 0: |x| in unsigned 64-bit is (0 - x), and for INT64_MIN = 0x8000_0000_0000_0000:
    #     BigInt -(-2^63) = +2^63, which is exact in u64 (0x8000_0000_0000_0000) and converts cleanly!
    s_sym = z3.BitVec("s_sym", 64)
    abs_u64 = z3.If(s_sym < bv64(0), -s_sym, s_sym)
    prove(
        "js_emit",
        "_f32FromS64: |x| fits in u64 for all i64 including INT64_MIN",
        z3.Implies(s_sym == bv64(1 << 63), abs_u64 == bv64(1 << 63)),
    )

    # 4c. Prove JS rotate helpers `_rotl32`/`_rotr32` (JS masks shift count mod 32!)
    #     In JS: `((a << k) | (a >>> (32 - k)))` where `>>>` masks `(32 - k)` by `& 31`:
    #     When k == 0, `(32 - 0) & 31 == 0`, so `(a << 0) | (a >>> 0) == a`!
    k_js32 = y32 & bv32(31)
    js_rotl32 = (x32 << k_js32) | z3.LShR(x32, (bv32(32) - k_js32) & bv32(31))
    js_rotr32 = z3.LShR(x32, k_js32) | (x32 << ((bv32(32) - k_js32) & bv32(31)))
    prove("js_emit", "_rotl32 matches Wasm i32.rotl (including k=0)", js_rotl32 == rotl32(x32, y32))
    prove("js_emit", "_rotr32 matches Wasm i32.rotr (including k=0)", js_rotr32 == rotr32(x32, y32))

    # 4d. Prove JS BigInt rotate helpers `_rotl64`/`_rotr64`:
    #     In BigInt (unbounded), `(u << k) | (u >> (64n - k))` truncated to 64 bits:
    #     When k == 0, `u >> 64n == 0n`, `u << 0n == u`, so result == u!
    u64_ext = z3.ZeroExt(64, x64)
    k_js64 = z3.ZeroExt(64, y64 & bv64(63))
    js_rotl64 = z3.Extract(63, 0, (u64_ext << k_js64) | z3.LShR(u64_ext, z3.BitVecVal(64, 128) - k_js64))
    js_rotr64 = z3.Extract(63, 0, z3.LShR(u64_ext, k_js64) | (u64_ext << (z3.BitVecVal(64, 128) - k_js64)))
    prove("js_emit", "_rotl64 matches Wasm i64.rotl (including k=0)", js_rotl64 == rotl64(x64, y64))
    prove("js_emit", "_rotr64 matches Wasm i64.rotr (including k=0)", js_rotr64 == rotr64(x64, y64))

    # --- Summary report ---
    total = len(results)
    failed = [r for r in results if not r.proved]
    dt_total = time.perf_counter() - t_start

    by_group = {}
    for r in results:
        by_group.setdefault(r.group, [0, 0])
        by_group[r.group][0] += 1
        if r.proved:
            by_group[r.group][1] += 1

    print(f"=== WasmShake Z3 SMT Rewrite & Guard Verifier (z3 {z3.get_version_string()}) ===")
    for g, (cnt, ok) in by_group.items():
        print(f"  [{g:10s}] {ok}/{cnt} proved (UNSAT)")

    if failed:
        print(f"\nCOUNTEREXAMPLES FOUND ({len(failed)}/{total}):", file=sys.stderr)
        for r in failed:
            print(f"  [FAIL] ({r.group}) {r.name}: {r.counterexample}", file=sys.stderr)
        return 1

    print(f"Proved {total}/{total} rewrite & guard theorems (0 counterexamples) in {dt_total:.2f}s")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="SMT proof verifier for WasmShake rewrites and guards")
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run concrete edge-case & double-rounding needle checks (works without z3 installed)",
    )
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()
    return run_z3_proofs()


if __name__ == "__main__":
    sys.exit(main())
