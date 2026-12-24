use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

const HOT_FILES: &[&str] = &[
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
];

const COLD_FILES: &[&str] = &[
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
    "webp_bridge.c",
];

fn compile_c(cc: &str, cc_prefix_args: &[&str], libwebp_dir: &Path, rel: &str, opt: &str, out_obj: &Path) {
    let src = libwebp_dir.join(rel);
    println!("cargo:rerun-if-changed={}", src.display());
    let mut cmd = Command::new(cc);
    cmd.args(cc_prefix_args)
        .arg(opt)
        .args([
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
        ])
        .arg(format!("-I{}", libwebp_dir.join("shim").display()))
        .arg(format!("-I{}", libwebp_dir.display()))
        .arg("-c")
        .arg(&src)
        .arg("-o")
        .arg(out_obj);
    let status = cmd.status().unwrap_or_else(|e| panic!("failed to run {cc}: {e}"));
    assert!(status.success(), "C compilation failed for {rel}");
}

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let libwebp_dir = manifest_dir.join("libwebp_dec");
    println!("cargo:rerun-if-changed={}", libwebp_dir.join("shim").display());

    // Prefer `zig cc -target wasm32-freestanding` (universal Clang+LLVM wasm32+simd128),
    // falling back to `clang --target=wasm32` if zig is unavailable.
    let use_zig = Command::new("zig").arg("version").output().map(|o| o.status.success()).unwrap_or(false);
    let (cc, cc_args): (&str, &[&str]) = if use_zig {
        ("zig", &["cc", "-target", "wasm32-freestanding"])
    } else {
        ("clang", &["--target=wasm32"])
    };

    let obj_dir = out_dir.join("libwebp_obj");
    std::fs::create_dir_all(&obj_dir).unwrap();
    let mut objs = Vec::new();

    for (files, opt) in [(HOT_FILES, "-O3"), (COLD_FILES, "-Os")] {
        for rel in files {
            let stem = Path::new(rel).file_stem().unwrap().to_str().unwrap();
            let obj = obj_dir.join(format!("{stem}.o"));
            compile_c(cc, cc_args, &libwebp_dir, rel, opt, &obj);
            objs.push(obj);
        }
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
    ar_cmd.arg(&archive).args(&objs);
    let status = ar_cmd.status().expect("failed to archive libwebp_dec_simd.a");
    assert!(status.success(), "archiving libwebp_dec_simd.a failed");

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=webp_dec_simd");
}
