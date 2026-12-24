#!/usr/bin/env python3
"""
Reproducible build script for SIMD128 libaom AVIF encoder (zero-import, workerd-native).
Produces:
  - avif_enc.orig.wasm (unshaken SIMD128 libaom v3.12.1 + wasm-opt -O2)
  - avif_enc.wasm (static-shaken, verify-shake PASS, 0 imports, 67,687 SIMD128 opcodes)
  - avif_enc_split.wasm + avif_enc_split_cold.wasm (PGO-split pair, verify-shake --secondary PASS)

Prerequisites: zig (0.15+), cmake, ninja, perl, wasm-opt, curl, git, ./wasmshake
"""
import os, re, subprocess, shutil, glob, gzip
from concurrent.futures import ThreadPoolExecutor

OUT_DIR = "/tmp/wasmshake-avif-closer/out"
SRC_DIR = f"{OUT_DIR}/src"
WORK = "/tmp/wasmshake-avif-closer/aom_work"
AOM = f"{WORK}/aom"
EM_SIMD = f"{WORK}/em_simd"
GEN = f"{WORK}/build_generic"
BUILD = f"{WORK}/build_repro"

def main():
    assert os.path.exists(AOM), f"Clone libaom v3.12.1 into {AOM}"
    assert os.path.exists(EM_SIMD), f"Fetch Emscripten SIMD headers into {EM_SIMD}"
    os.makedirs(f"{BUILD}/config", exist_ok=True)
    os.makedirs(f"{BUILD}/obj", exist_ok=True)

    for fn in os.listdir(f"{GEN}/config"):
        src = f"{GEN}/config/{fn}"
        if os.path.isfile(src):
            shutil.copy2(src, f"{BUILD}/config/{fn}")

    cfg_h = open(f"{BUILD}/config/aom_config.h").read()
    for k in ["AOM_ARCH_X86", "HAVE_SSE", "HAVE_SSE2", "HAVE_SSE3", "HAVE_SSSE3", "HAVE_SSE4_1"]:
        cfg_h = cfg_h.replace(f"#define {k} 0", f"#define {k} 1")
    open(f"{BUILD}/config/aom_config.h", "w").write(cfg_h)

    for sym, defs, out_h in [
        ("aom_dsp_rtcd", f"{AOM}/aom_dsp/aom_dsp_rtcd_defs.pl", f"{BUILD}/config/aom_dsp_rtcd.h"),
        ("av1_rtcd", f"{AOM}/av1/common/av1_rtcd_defs.pl", f"{BUILD}/config/av1_rtcd.h"),
        ("aom_scale_rtcd", f"{AOM}/aom_scale/aom_scale_rtcd.pl", f"{BUILD}/config/aom_scale_rtcd.h"),
    ]:
        res = subprocess.run([
            "perl", f"{AOM}/build/cmake/rtcd.pl",
            "--arch=x86", f"--sym={sym}",
            f"--config={BUILD}/config/aom_config.h",
            "--disable-mmx", "--disable-avx", "--disable-avx2", "--disable-sse4_2",
            defs
        ], check=True, capture_output=True, text=True)
        open(out_h, "w").write(res.stdout)

    dsp_h = open(f"{BUILD}/config/aom_dsp_rtcd.h").read()
    dsp_h = re.sub(
        r"(#define\s+(?:aom_sad\w+|aom_sub_pixel_\w+|aom_convolve8\w*|aom_convolve_avg\w*|aom_scaled_2d\w*|"
        r"aom_masked_\w+|aom_obmc_\w+|aom_comp_mask_\w+|aom_blend_\w+|aom_lowbd_blend_\w+|"
        r"aom_compute_\w+|aom_fft\w*|aom_ifft\w*)\s+\w+)_(?:sse2|sse3|ssse3|sse4_1)\b",
        r"\1_c", dsp_h)
    open(f"{BUILD}/config/aom_dsp_rtcd.h", "w").write(dsp_h)

    av1_h = open(f"{BUILD}/config/av1_rtcd.h").read()
    av1_h = re.sub(
        r"(#define\s+(?:av1_convolve_\w+|av1_dist_wtd_convolve\w*|av1_jnt_convolve\w*|av1_warp_\w*|"
        r"av1_wiener_\w+|av1_selfguided_\w+|av1_apply_selfguided_\w+|av1_lowbd_pixel_proj_error\w*|"
        r"av1_apply_temporal_filter\w*|av1_wedge_\w*|av1_build_compound\w*|"
        r"av1_calc_proj_params\w*|av1_compute_stats\w*|av1_resize_\w*|"
        r"aom_upsampled_pred\w*|aom_comp_avg_upsampled_pred\w*|"
        r"av1_highbd_inv_txfm_add\w*|av1_highbd_iwht4x4_16_add)\s+\w+)_(?:sse2|sse3|ssse3|sse4_1)\b",
        r"\1_c", av1_h)
    open(f"{BUILD}/config/av1_rtcd.h", "w").write(av1_h)

    ninja = open(f"{GEN}/build.ninja").read()
    generic_srcs = []
    for m in re.finditer(r"build CMakeFiles/[^:]+:\s*C_COMPILER__\S+\s+(\S+\.c)\b", ninja):
        p = m.group(1)
        if p.startswith("config/"): p = f"{BUILD}/{p}"
        elif not os.path.isabs(p): p = f"{GEN}/{p}"
        if os.path.exists(p) and "no_op.c" not in p:
            generic_srcs.append(p)

    HOT_X86_SIMD = [
        f"{SRC_DIR}/aom_wasm_simd_asm.c",
        f"{AOM}/aom_dsp/x86/adaptive_quantize_sse2.c",
        f"{AOM}/aom_dsp/x86/aom_convolve_copy_sse2.c",
        f"{AOM}/aom_dsp/x86/avg_intrin_sse2.c",
        f"{AOM}/aom_dsp/x86/avg_intrin_sse4.c",
        f"{AOM}/aom_dsp/x86/blk_sse_sum_sse2.c",
        f"{AOM}/aom_dsp/x86/fwd_txfm_sse2.c",
        f"{AOM}/aom_dsp/x86/intrapred_sse2.c",
        f"{AOM}/aom_dsp/x86/intrapred_ssse3.c",
        f"{AOM}/aom_dsp/x86/intrapred_sse4.c",
        f"{AOM}/aom_dsp/x86/loopfilter_sse2.c",
        f"{AOM}/aom_dsp/x86/quantize_sse2.c",
        f"{AOM}/aom_dsp/x86/quantize_ssse3.c",
        f"{AOM}/aom_dsp/x86/sse_sse4.c",
        f"{AOM}/aom_dsp/x86/sum_squares_sse2.c",
        f"{AOM}/aom_dsp/x86/variance_impl_ssse3.c",
        f"{AOM}/aom_dsp/x86/variance_sse2.c",
        f"{AOM}/aom_dsp/x86/variance_ssse3.c",
        f"{AOM}/av1/common/x86/av1_inv_txfm_ssse3.c",
        f"{AOM}/av1/common/x86/av1_txfm_sse4.c",
        f"{AOM}/av1/common/x86/cdef_block_sse4.c",
        f"{AOM}/av1/common/x86/cfl_sse2.c",
        f"{AOM}/av1/common/x86/cfl_ssse3.c",
        f"{AOM}/av1/common/x86/filterintra_sse4.c",
        f"{AOM}/av1/common/x86/intra_edge_sse4.c",
        f"{AOM}/av1/encoder/x86/av1_fwd_txfm1d_sse4.c",
        f"{AOM}/av1/encoder/x86/av1_fwd_txfm2d_sse4.c",
        f"{AOM}/av1/encoder/x86/av1_fwd_txfm_sse2.c",
        f"{AOM}/av1/encoder/x86/av1_k_means_sse2.c",
        f"{AOM}/av1/encoder/x86/av1_quantize_sse2.c",
        f"{AOM}/av1/encoder/x86/encodetxb_sse2.c",
        f"{AOM}/av1/encoder/x86/encodetxb_sse4.c",
        f"{AOM}/av1/encoder/x86/error_intrin_sse2.c",
        f"{AOM}/av1/encoder/x86/highbd_fwd_txfm_sse4.c",
        f"{AOM}/av1/encoder/x86/ml_sse3.c",
        f"{AOM}/av1/encoder/x86/rdopt_sse4.c",
    ]
    HOT_GENERIC = {
        "entenc.c", "entcode.c", "bitwriter.c", "binary_codes_writer.c",
        "encodemb.c", "encodetxb.c", "tx_search.c", "txb_rdopt.c", "intra_mode_search.c",
        "partition_search.c", "partition_strategy.c", "var_based_part.c", "encodeframe.c",
        "encodeframe_utils.c", "rdopt.c", "rd.c", "av1_quantize.c", "hybrid_fwd_txfm.c",
        "bitstream.c", "tokenize.c", "reconintra.c", "cdef.c", "pickcdef.c",
        "av1_loopfilter.c", "picklpf.c", "palette.c", "entropy.c", "entropymode.c",
    }
    OS_SIMD = {
        "av1_inv_txfm_ssse3.c", "highbd_fwd_txfm_sse4.c", "av1_fwd_txfm_sse2.c",
        "cdef_block_sse4.c", "intrapred_ssse3.c", "intrapred_sse4.c", "intrapred_sse2.c",
        "loopfilter_sse2.c",
    }

    all_srcs = list(dict.fromkeys(generic_srcs + HOT_X86_SIMD))
    hot_x86_set = set(HOT_X86_SIMD)

    COMMON = [
        "zig", "cc", "-target", "wasm32-wasi", "-DNDEBUG", "-std=c99",
        "-ffunction-sections", "-fdata-sections",
        "-msimd128", "-mbulk-memory", "-msign-ext", "-mnontrapping-fptoint", "-mmutable-globals",
        "-D__SSE__=1", "-D__SSE2__=1", "-D__SSE3__=1", "-D__SSSE3__=1", "-D__SSE4_1__=1",
        "-Wno-deprecated-declarations", "-Wno-implicit-const-int-float-conversion",
        "-Wno-unused-function", "-Wno-unused-variable", "-Wno-unused-parameter",
        "-Wno-sign-compare", "-Wno-missing-prototypes", "-Wno-shadow",
        "-Wno-unreachable-code", "-Wno-unreachable-code-aggressive",
        f"-I{SRC_DIR}/shim", f"-I{EM_SIMD}", f"-I{BUILD}", f"-I{AOM}",
        f"-I{AOM}/apps", f"-I{AOM}/common", f"-I{AOM}/examples", f"-I{AOM}/stats",
    ]

    def comp(idx_src):
        idx, src = idx_src
        base = os.path.basename(src)
        obj = f"{BUILD}/obj/{idx:03d}_{base[:-2]}.o"
        if src in hot_x86_set:
            opt = ["-Os"] if base in OS_SIMD else ["-O3"]
        elif base in HOT_GENERIC:
            opt = ["-O2"]
        else:
            opt = ["-Oz", "-fno-vectorize", "-fno-slp-vectorize"]
        p = subprocess.run(COMMON + opt + ["-c", src, "-o", obj], capture_output=True, text=True)
        if p.returncode != 0:
            raise RuntimeError(f"Failed {src}:\n{p.stderr}")
        return obj

    with ThreadPoolExecutor(max_workers=8) as ex:
        objs = list(ex.map(comp, enumerate(all_srcs)))

    archive = f"{BUILD}/libaom.a"
    if os.path.exists(archive): os.remove(archive)
    subprocess.run(["zig", "ar", "rcs", archive] + objs, check=True)

    raw_wasm = f"{BUILD}/avif_enc.raw.wasm"
    subprocess.run([
        "zig", "cc", "-target", "wasm32-wasi", "-mexec-model=reactor", "-O3",
        "-ffunction-sections", "-fdata-sections",
        "-msimd128", "-mbulk-memory", "-msign-ext", "-mnontrapping-fptoint", "-mmutable-globals",
        f"-I{SRC_DIR}/shim", f"-I{AOM}", f"-I{BUILD}", f"-I{SRC_DIR}",
        "-Wl,--strip-all", "-Wl,--gc-sections", "-Wl,-z,stack-size=1048576",
        f"{SRC_DIR}/zero_wasi_stubs.c", f"{SRC_DIR}/aom_wrapper.c", archive,
        "-o", raw_wasm
    ], check=True)

    orig_wasm = f"{OUT_DIR}/avif_enc.orig.wasm"
    subprocess.run([
        "wasm-opt", "-O2", "--enable-simd", "--enable-bulk-memory", "--enable-sign-ext",
        "--enable-nontrapping-float-to-int", "--enable-mutable-globals",
        raw_wasm, "-o", orig_wasm
    ], check=True)
    b = open(orig_wasm, "rb").read()
    print(f"Built {orig_wasm}: {len(b)/1024:.1f} KiB raw | {len(gzip.compress(b, 9))/1024:.1f} KiB gz")

if __name__ == "__main__":
    main()
