use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

const HOT_FILES: &[&str] = &[
    // Decoder hot VP8 + SIMD128 DSP
    "src/dec/frame_dec.c",
    "src/dec/io_dec.c",
    "src/dec/quant_dec.c",
    "src/dec/tree_dec.c",
    "src/dec/vp8_dec.c",
    "src/dsp/dec.c",
    "src/dsp/dec_clip_tables.c",
    "src/dsp/dec_sse2.c",
    "src/dsp/filters.c",
    "src/dsp/filters_sse2.c",
    "src/dsp/rescaler.c",
    "src/dsp/rescaler_sse2.c",
    "src/dsp/upsampling.c",
    "src/dsp/upsampling_sse2.c",
    "src/dsp/yuv.c",
    "src/dsp/yuv_sse2.c",
    "src/utils/bit_reader_utils.c",
    "src/utils/rescaler_utils.c",
    // Encoder hot VP8 + SIMD128 DSP
    "src/dsp/cost.c",
    "src/dsp/cost_sse2.c",
    "src/dsp/enc.c",
    "src/dsp/enc_sse2.c",
    "src/dsp/ssim.c",
    "src/dsp/ssim_sse2.c",
    "src/enc/analysis_enc.c",
    "src/enc/cost_enc.c",
    "src/enc/filter_enc.c",
    "src/enc/frame_enc.c",
    "src/enc/iterator_enc.c",
    "src/enc/picture_csp_enc.c",
    "src/enc/quant_enc.c",
    "src/enc/syntax_enc.c",
    "src/enc/token_enc.c",
    "src/enc/tree_enc.c",
    "src/enc/webp_enc.c",
    "src/utils/bit_writer_utils.c",
];

const COLD_FILES: &[&str] = &[
    // Decoder cold (VP8L lossless, alpha, headers)
    "src/dec/alpha_dec.c",
    "src/dec/buffer_dec.c",
    "src/dec/idec_dec.c",
    "src/dec/vp8l_dec.c",
    "src/dec/webp_dec.c",
    "src/dsp/alpha_processing.c",
    "src/dsp/alpha_processing_sse2.c",
    "src/dsp/cpu.c",
    "src/dsp/lossless.c",
    "src/dsp/lossless_sse2.c",
    "src/utils/color_cache_utils.c",
    "src/utils/filters_utils.c",
    "src/utils/huffman_utils.c",
    "src/utils/quant_levels_dec_utils.c",
    "src/utils/random_utils.c",
    "src/utils/thread_utils.c",
    "src/utils/utils.c",
    // Encoder cold (VP8L lossless, alpha, picture helpers)
    "src/dsp/lossless_enc.c",
    "src/dsp/lossless_enc_sse2.c",
    "src/enc/alpha_enc.c",
    "src/enc/backward_references_cost_enc.c",
    "src/enc/backward_references_enc.c",
    "src/enc/config_enc.c",
    "src/enc/histogram_enc.c",
    "src/enc/near_lossless_enc.c",
    "src/enc/picture_enc.c",
    "src/enc/picture_psnr_enc.c",
    "src/enc/picture_rescale_enc.c",
    "src/enc/picture_tools_enc.c",
    "src/enc/predictor_enc.c",
    "src/enc/vp8l_enc.c",
    "src/utils/huffman_encode_utils.c",
    "src/utils/palette.c",
    "src/utils/quant_levels_utils.c",
    "freestanding_support.c",
    "webp_bridge.c",
];

const COMMON_CFLAGS: &[&str] = &[
    "-msimd128",
    "-mbulk-memory",
    "-msign-ext",
    "-mnontrapping-fptoint",
    "-mmutable-globals",
    "-DNDEBUG",
    "-DEMSCRIPTEN=1",
    "-D__SSE2__=1",
    "-DWEBP_DISABLE_STATS=1",
    "-DWEBP_REDUCE_CSP=1",
    "-Wno-unused-function",
    "-Wno-unused-variable",
];

fn compile_c(
    cc: &str,
    cc_prefix_args: &[&str],
    libwebp_dir: &Path,
    rel: &str,
    opt: &str,
    extra_flag: Option<&str>,
    out_obj: &Path,
) {
    let src = libwebp_dir.join(rel);
    println!("cargo:rerun-if-changed={}", src.display());
    let mut cmd = Command::new(cc);
    cmd.args(cc_prefix_args).arg(opt).args(COMMON_CFLAGS);
    if let Some(f) = extra_flag {
        cmd.arg(f);
    }
    cmd.arg(format!("-I{}", libwebp_dir.join("shim").display()))
        .arg(format!("-I{}", libwebp_dir.display()))
        .arg("-c")
        .arg(&src)
        .arg("-o")
        .arg(out_obj);
    let status = cmd.status().unwrap_or_else(|e| panic!("failed to run {cc}: {e}"));
    assert!(status.success(), "C compilation failed for {rel}");
}

fn find_rust_lld() -> Option<PathBuf> {
    let rustc = env::var("RUSTC").unwrap_or_else(|_| "rustc".to_string());
    let sysroot_out = Command::new(&rustc).args(["--print", "sysroot"]).output().ok()?;
    if !sysroot_out.status.success() {
        return None;
    }
    let sysroot = PathBuf::from(String::from_utf8_lossy(&sysroot_out.stdout).trim());
    let rustlib = sysroot.join("lib").join("rustlib");
    let entries = std::fs::read_dir(&rustlib).ok()?;
    for entry in entries.flatten() {
        let cand = entry.path().join("bin").join("rust-lld");
        if cand.is_file() {
            return Some(cand);
        }
    }
    None
}

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let libwebp_dir = manifest_dir.join("libwebp_dec");
    println!("cargo:rerun-if-changed={}", libwebp_dir.join("shim").display());

    let use_zig = Command::new("zig")
        .arg("version")
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false);
    let (cc, cc_args): (&str, &[&str]) = if use_zig {
        ("zig", &["cc", "-target", "wasm32-freestanding"])
    } else {
        ("clang", &["--target=wasm32"])
    };

    let obj_dir = out_dir.join("libwebp_obj");
    std::fs::create_dir_all(&obj_dir).unwrap();
    let mut final_objs = Vec::new();

    // Cross-TU LTO across all hot VP8 decoder + encoder files via rust-lld -flavor wasm -r --lto-O3.
    let rust_lld = find_rust_lld();
    let mut did_lto = false;
    if let Some(ref lld_path) = rust_lld {
        let mut hot_bcs = Vec::new();
        for rel in HOT_FILES {
            let stem = Path::new(rel).file_stem().unwrap().to_str().unwrap();
            let bc = obj_dir.join(format!("hot_{stem}.bc"));
            compile_c(cc, cc_args, &libwebp_dir, rel, "-O3", Some("-flto"), &bc);
            hot_bcs.push(bc);
        }
        let hot_obj = obj_dir.join("libwebp_hot_lto.o");
        let lld_ok = Command::new(lld_path)
            .args(["-flavor", "wasm", "-r", "--lto-O3"])
            .args(&hot_bcs)
            .arg("-o")
            .arg(&hot_obj)
            .status()
            .map(|s| s.success())
            .unwrap_or(false);
        if lld_ok {
            final_objs.push(hot_obj);
            did_lto = true;
        }
    }

    if !did_lto {
        for rel in HOT_FILES {
            let stem = Path::new(rel).file_stem().unwrap().to_str().unwrap();
            let obj = obj_dir.join(format!("hot_{stem}.o"));
            compile_c(cc, cc_args, &libwebp_dir, rel, "-O3", None, &obj);
            final_objs.push(obj);
        }
    }

    for rel in COLD_FILES {
        let stem = Path::new(rel).file_stem().unwrap().to_str().unwrap();
        let obj = obj_dir.join(format!("cold_{stem}.o"));
        compile_c(cc, cc_args, &libwebp_dir, rel, "-Os", None, &obj);
        final_objs.push(obj);
    }

    let archive = out_dir.join("libwebp_dec_simd.a");
    let _ = std::fs::remove_file(&archive);
    let mut ar_cmd = if use_zig {
        let mut c = Command::new("zig");
        c.args(["ar", "rcs"]);
        c
    } else {
        let mut c = Command::new("llvm-ar");
        c.arg("rcs");
        c
    };
    ar_cmd.arg(&archive).args(&final_objs);
    let status = ar_cmd.status().expect("failed to archive libwebp_dec_simd.a");
    assert!(status.success(), "archiving libwebp_dec_simd.a failed");

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=webp_dec_simd");
}
