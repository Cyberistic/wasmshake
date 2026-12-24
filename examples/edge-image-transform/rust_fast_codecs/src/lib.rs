use std::alloc::{alloc as std_alloc, alloc_zeroed as std_alloc_zeroed, dealloc as std_dealloc, Layout};

use jpeg_encoder::{ColorType as JpegColorType, Encoder as JpegEncoder, SamplingFactor};
use zune_core::bytestream::ZCursor;
use zune_core::colorspace::ColorSpace;
use zune_core::options::DecoderOptions;
use zune_png::PngDecoder;

// C allocator bridge for freestanding libwebp SIMD128 decoder (16-byte aligned size header).
const HDR_SIZE: usize = 16;

#[no_mangle]
pub unsafe extern "C" fn malloc(size: usize) -> *mut u8 {
    let total = match size.checked_add(HDR_SIZE) {
        Some(t) => t,
        None => return std::ptr::null_mut(),
    };
    let layout = match Layout::from_size_align(total, 16) {
        Ok(l) => l,
        Err(_) => return std::ptr::null_mut(),
    };
    let raw = std_alloc(layout);
    if raw.is_null() {
        return std::ptr::null_mut();
    }
    *(raw as *mut usize) = total;
    raw.add(HDR_SIZE)
}

#[no_mangle]
pub unsafe extern "C" fn calloc(count: usize, size: usize) -> *mut u8 {
    let bytes = match count.checked_mul(size) {
        Some(b) => b,
        None => return std::ptr::null_mut(),
    };
    let total = match bytes.checked_add(HDR_SIZE) {
        Some(t) => t,
        None => return std::ptr::null_mut(),
    };
    let layout = match Layout::from_size_align(total, 16) {
        Ok(l) => l,
        Err(_) => return std::ptr::null_mut(),
    };
    let raw = std_alloc_zeroed(layout);
    if raw.is_null() {
        return std::ptr::null_mut();
    }
    *(raw as *mut usize) = total;
    raw.add(HDR_SIZE)
}

#[no_mangle]
pub unsafe extern "C" fn free(ptr: *mut u8) {
    if ptr.is_null() {
        return;
    }
    let raw = ptr.sub(HDR_SIZE);
    let total = *(raw as *const usize);
    if let Ok(layout) = Layout::from_size_align(total, 16) {
        std_dealloc(raw, layout);
    }
}

extern "C" {
    fn WebPGetInfo(data: *const u8, data_size: usize, width: *mut i32, height: *mut i32) -> i32;
    fn webp_free_buf(ptr: *mut u8);
    fn webp_decode_rgba_configured(
        data: *const u8,
        data_size: usize,
        out_rgba: *mut u8,
        out_size: usize,
        out_stride: i32,
        use_crop: i32,
        cx: i32,
        cy: i32,
        cw: i32,
        ch: i32,
        use_scale: i32,
        sw: i32,
        sh: i32,
    ) -> i32;
    fn webp_encode_rgba_configured(
        rgba: *const u8,
        width: i32,
        height: i32,
        is_opaque: i32,
        quality: f32,
        method: i32,
        lossless: i32,
        out_buf: *mut *mut u8,
        out_len: *mut usize,
    ) -> i32;
    fn webp_encode_yuv420_configured(
        y: *mut u8,
        y_stride: i32,
        u: *mut u8,
        v: *mut u8,
        uv_stride: i32,
        width: i32,
        height: i32,
        quality: f32,
        method: i32,
        out_buf: *mut *mut u8,
        out_len: *mut usize,
    ) -> i32;
    fn webp_transcode_yuv_configured(
        data: *const u8,
        data_size: usize,
        use_crop: i32,
        cx: i32,
        cy: i32,
        cw: i32,
        ch: i32,
        use_scale: i32,
        sw: i32,
        sh: i32,
        quality: f32,
        method: i32,
        out_buf: *mut *mut u8,
        out_len: *mut usize,
        orig_w: *mut i32,
        orig_h: *mut i32,
        final_w: *mut i32,
        final_h: *mut i32,
    ) -> i32;
}

static mut OUT_BUF: Vec<u8> = Vec::new();
static mut OUT_W: u32 = 0;
static mut OUT_H: u32 = 0;
static mut ORIG_W: u32 = 0;
static mut ORIG_H: u32 = 0;

#[no_mangle]
pub extern "C" fn alloc(size: usize) -> *mut u8 {
    if size == 0 {
        return std::ptr::NonNull::dangling().as_ptr();
    }
    let layout = match Layout::from_size_align(size, 16) {
        Ok(l) => l,
        Err(_) => return std::ptr::null_mut(),
    };
    unsafe { std_alloc(layout) }
}

#[no_mangle]
pub extern "C" fn dealloc(ptr: *mut u8, size: usize) {
    if ptr.is_null() || size == 0 {
        return;
    }
    if let Ok(layout) = Layout::from_size_align(size, 16) {
        unsafe { std_dealloc(ptr, layout) };
    }
}

#[no_mangle]
pub extern "C" fn out_ptr() -> *const u8 {
    unsafe { (*std::ptr::addr_of!(OUT_BUF)).as_ptr() }
}

#[no_mangle]
pub extern "C" fn out_len() -> usize {
    unsafe { (*std::ptr::addr_of!(OUT_BUF)).len() }
}

#[no_mangle]
pub extern "C" fn out_width() -> u32 {
    unsafe { OUT_W }
}

#[no_mangle]
pub extern "C" fn out_height() -> u32 {
    unsafe { OUT_H }
}

#[no_mangle]
pub extern "C" fn orig_width() -> u32 {
    unsafe { ORIG_W }
}

#[no_mangle]
pub extern "C" fn orig_height() -> u32 {
    unsafe { ORIG_H }
}

#[no_mangle]
pub extern "C" fn release_output() {
    unsafe {
        *std::ptr::addr_of_mut!(OUT_BUF) = Vec::new();
        OUT_W = 0;
        OUT_H = 0;
        ORIG_W = 0;
        ORIG_H = 0;
    }
}

fn set_output(buf: Vec<u8>, w: u32, h: u32, ow: u32, oh: u32) {
    unsafe {
        *std::ptr::addr_of_mut!(OUT_BUF) = buf;
        OUT_W = w;
        OUT_H = h;
        ORIG_W = ow;
        ORIG_H = oh;
    }
}

// ============================================================================
// 1. PNG Decode (`zune-png` -> RGBA8)
// ============================================================================
#[no_mangle]
pub extern "C" fn png_decode(in_ptr: *const u8, in_len: usize) -> i32 {
    if in_ptr.is_null() || in_len < 8 {
        return 0;
    }
    let input = unsafe { std::slice::from_raw_parts(in_ptr, in_len) };
    let options = DecoderOptions::default()
        .png_set_strip_to_8bit(true)
        .png_set_add_alpha_channel(true)
        .set_max_width(20_000)
        .set_max_height(20_000);
    let mut decoder = PngDecoder::new_with_options(ZCursor::new(input), options);
    if decoder.decode_headers().is_err() {
        return 0;
    }
    let (w, h) = match decoder.dimensions() {
        Some(d) => d,
        None => return 0,
    };
    let pixels = match w.checked_mul(h) {
        Some(p) if p > 0 && p <= 20_000_000 => p,
        _ => return 0,
    };
    let cs = match decoder.colorspace() {
        Some(c) => c,
        None => return 0,
    };
    let raw = match decoder.decode_raw() {
        Ok(b) => b,
        Err(_) => return 0,
    };
    let rgba = match cs {
        ColorSpace::RGBA => raw,
        ColorSpace::RGB => {
            let mut out = Vec::with_capacity(pixels * 4);
            unsafe { out.set_len(pixels * 4); }
            let mut si = 0usize;
            let mut di = 0usize;
            while si + 3 <= raw.len() && di + 4 <= out.len() {
                out[di] = raw[si];
                out[di + 1] = raw[si + 1];
                out[di + 2] = raw[si + 2];
                out[di + 3] = 255;
                si += 3;
                di += 4;
            }
            out
        }
        ColorSpace::LumaA => {
            let mut out = Vec::with_capacity(pixels * 4);
            unsafe { out.set_len(pixels * 4); }
            let mut si = 0usize;
            let mut di = 0usize;
            while si + 2 <= raw.len() && di + 4 <= out.len() {
                let l = raw[si];
                out[di] = l;
                out[di + 1] = l;
                out[di + 2] = l;
                out[di + 3] = raw[si + 1];
                si += 2;
                di += 4;
            }
            out
        }
        ColorSpace::Luma => {
            let mut out = Vec::with_capacity(pixels * 4);
            unsafe { out.set_len(pixels * 4); }
            for (i, &l) in raw.iter().take(pixels).enumerate() {
                let di = i * 4;
                out[di] = l;
                out[di + 1] = l;
                out[di + 2] = l;
                out[di + 3] = 255;
            }
            out
        }
        _ => return 0,
    };
    set_output(rgba, w as u32, h as u32, w as u32, h as u32);
    1
}

// ============================================================================
// 2. PNG Encode (`fdeflate` + SIMD128 opaque check + SIMD128 Sub/Up filter)
// ============================================================================
const fn make_crc_table() -> [u32; 256] {
    let mut table = [0u32; 256];
    let mut i = 0usize;
    while i < 256 {
        let mut c = i as u32;
        let mut k = 0;
        while k < 8 {
            if (c & 1) != 0 {
                c = 0xedb8_8320 ^ (c >> 1);
            } else {
                c >>= 1;
            }
            k += 1;
        }
        table[i] = c;
        i += 1;
    }
    table
}

static CRC_TABLE: [u32; 256] = make_crc_table();

#[inline]
fn crc32_update(mut crc: u32, data: &[u8]) -> u32 {
    for &b in data {
        crc = CRC_TABLE[((crc ^ (b as u32)) & 0xff) as usize] ^ (crc >> 8);
    }
    crc
}

fn write_png_chunk(out: &mut Vec<u8>, chunk_type: &[u8; 4], data: &[u8]) {
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    out.extend_from_slice(chunk_type);
    out.extend_from_slice(data);
    let crc = !crc32_update(crc32_update(0xffff_ffff, chunk_type), data);
    out.extend_from_slice(&crc.to_be_bytes());
}

fn is_all_opaque(rgba: &[u8]) -> bool {
    #[cfg(all(target_arch = "wasm32", target_feature = "simd128"))]
    unsafe {
        use core::arch::wasm32::*;
        let mut i = 0usize;
        let mask = u8x16(0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0, 255);
        let mut acc = mask;
        while i + 16 <= rgba.len() {
            let v = v128_load(rgba.as_ptr().add(i) as *const v128);
            acc = v128_and(acc, v);
            i += 16;
        }
        if !u8x16_all_true(u8x16_eq(acc, mask)) {
            return false;
        }
        while i + 4 <= rgba.len() {
            if rgba[i + 3] != 255 {
                return false;
            }
            i += 4;
        }
        true
    }
    #[cfg(not(all(target_arch = "wasm32", target_feature = "simd128")))]
    {
        let mut i = 3usize;
        while i < rgba.len() {
            if rgba[i] != 255 {
                return false;
            }
            i += 4;
        }
        true
    }
}

#[cfg(all(target_arch = "wasm32", target_feature = "simd128"))]
#[inline]
unsafe fn filter_sub_simd(src: &[u8], bpp: usize, dst: &mut [u8]) {
    use core::arch::wasm32::*;
    let len = src.len();
    for i in 0..bpp.min(len) {
        dst[i] = src[i];
    }
    let mut i = bpp;
    while i + 16 <= len {
        let vc = v128_load(src.as_ptr().add(i) as *const v128);
        let vl = v128_load(src.as_ptr().add(i - bpp) as *const v128);
        v128_store(dst.as_mut_ptr().add(i) as *mut v128, u8x16_sub(vc, vl));
        i += 16;
    }
    while i < len {
        dst[i] = src[i].wrapping_sub(src[i - bpp]);
        i += 1;
    }
}

#[cfg(not(all(target_arch = "wasm32", target_feature = "simd128")))]
#[inline]
fn filter_sub_simd(src: &[u8], bpp: usize, dst: &mut [u8]) {
    let len = src.len();
    for i in 0..bpp.min(len) {
        dst[i] = src[i];
    }
    for i in bpp..len {
        dst[i] = src[i].wrapping_sub(src[i - bpp]);
    }
}

#[no_mangle]
pub extern "C" fn png_encode(rgba_ptr: *const u8, width: u32, height: u32) -> i32 {
    if rgba_ptr.is_null() || width == 0 || height == 0 {
        return 0;
    }
    let w = width as usize;
    let h = height as usize;
    let rgba_len = match w.checked_mul(h).and_then(|p| p.checked_mul(4)) {
        Some(n) => n,
        None => return 0,
    };
    let rgba = unsafe { std::slice::from_raw_parts(rgba_ptr, rgba_len) };
    let opaque = is_all_opaque(rgba);
    let (color_type, bpp): (u8, usize) = if opaque { (2, 3) } else { (6, 4) };
    let row_bytes = w * bpp;
    let stride = 1 + row_bytes;
    let mut filtered = Vec::with_capacity(stride * h);
    unsafe { filtered.set_len(stride * h); }

    if opaque {
        let mut cur_rgb = Vec::with_capacity(row_bytes);
        unsafe { cur_rgb.set_len(row_bytes); }
        for y in 0..h {
            let src_row = &rgba[y * w * 4..(y + 1) * w * 4];
            let mut si = 0usize;
            let mut di = 0usize;
            while si < src_row.len() {
                cur_rgb[di] = src_row[si];
                cur_rgb[di + 1] = src_row[si + 1];
                cur_rgb[di + 2] = src_row[si + 2];
                si += 4;
                di += 3;
            }
            let out_row = &mut filtered[y * stride..(y + 1) * stride];
            out_row[0] = 1; // Sub (SIMD128!)
            #[cfg(all(target_arch = "wasm32", target_feature = "simd128"))]
            unsafe { filter_sub_simd(&cur_rgb, 3, &mut out_row[1..]); }
            #[cfg(not(all(target_arch = "wasm32", target_feature = "simd128")))]
            filter_sub_simd(&cur_rgb, 3, &mut out_row[1..]);
        }
    } else {
        for y in 0..h {
            let cur_row = &rgba[y * row_bytes..(y + 1) * row_bytes];
            let out_row = &mut filtered[y * stride..(y + 1) * stride];
            out_row[0] = 1; // Sub (SIMD128!)
            #[cfg(all(target_arch = "wasm32", target_feature = "simd128"))]
            unsafe { filter_sub_simd(cur_row, 4, &mut out_row[1..]); }
            #[cfg(not(all(target_arch = "wasm32", target_feature = "simd128")))]
            filter_sub_simd(cur_row, 4, &mut out_row[1..]);
        }
    }

    let idat = fdeflate::compress_to_vec(&filtered);
    let mut out = Vec::with_capacity(8 + 25 + 12 + idat.len() + 12);
    out.extend_from_slice(&[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    let mut ihdr = [0u8; 13];
    ihdr[0..4].copy_from_slice(&width.to_be_bytes());
    ihdr[4..8].copy_from_slice(&height.to_be_bytes());
    ihdr[8] = 8; // bit depth
    ihdr[9] = color_type;
    write_png_chunk(&mut out, b"IHDR", &ihdr);
    write_png_chunk(&mut out, b"IDAT", &idat);
    write_png_chunk(&mut out, b"IEND", &[]);
    set_output(out, width, height, width, height);
    1
}

// ============================================================================
// 3. JPEG Encode (`jpeg-encoder` 4:2:0 + optimized Huffman tables)
// ============================================================================
#[no_mangle]
pub extern "C" fn jpeg_encode(rgba_ptr: *const u8, width: u32, height: u32, quality: u8) -> i32 {
    if rgba_ptr.is_null() || width == 0 || height == 0 || width > 65535 || height > 65535 {
        return 0;
    }
    let w = width as usize;
    let h = height as usize;
    let rgba_len = match w.checked_mul(h).and_then(|p| p.checked_mul(4)) {
        Some(n) => n,
        None => return 0,
    };
    let rgba = unsafe { std::slice::from_raw_parts(rgba_ptr, rgba_len) };
    let q = quality.clamp(1, 100);
    let mut out = Vec::with_capacity(w * h / 4 + 4096);
    let mut enc = JpegEncoder::new(&mut out, q);
    enc.set_sampling_factor(SamplingFactor::R_4_2_0);
    // Keep standard single-scan interleaved baseline (`Ns=3`): `set_optimized_huffman_tables(true)`
    // emits 3 non-interleaved planar SOS scans (`Ns=1`), which breaks streaming scanline decode
    // and forces `jpeg_fast.wasm` to fall back to full-frame `mozjpeg_dec.wasm`.
    enc.set_optimized_huffman_tables(false);
    if enc.encode(rgba, width as u16, height as u16, JpegColorType::Rgba).is_err() {
        return 0;
    }
    set_output(out, width, height, width, height);
    1
}

// ============================================================================
// 4. WebP Decode (`libwebp` SIMD128 C decoder -> RGBA8, optional crop+scale)
// ============================================================================
#[no_mangle]
pub extern "C" fn webp_decode_opts(
    in_ptr: *const u8,
    in_len: usize,
    crop_x: u32,
    crop_y: u32,
    crop_w: u32,
    crop_h: u32,
    dst_w: u32,
    dst_h: u32,
) -> i32 {
    if in_ptr.is_null() || in_len < 12 {
        return 0;
    }
    let mut ow: i32 = 0;
    let mut oh: i32 = 0;
    let ok = unsafe { WebPGetInfo(in_ptr, in_len, &mut ow, &mut oh) };
    if ok == 0 || ow <= 0 || oh <= 0 {
        return 0;
    }
    let _orig_pixels = match (ow as usize).checked_mul(oh as usize) {
        Some(p) if p > 0 && p <= 20_000_000 => p,
        _ => return 0,
    };
    let use_crop = if crop_w > 0
        && crop_h > 0
        && (crop_x != 0 || crop_y != 0 || crop_w != ow as u32 || crop_h != oh as u32)
    {
        1
    } else {
        0
    };
    let base_w = if use_crop != 0 { crop_w as usize } else { ow as usize };
    let base_h = if use_crop != 0 { crop_h as usize } else { oh as usize };
    let eff_w = if dst_w > 0 { dst_w as usize } else { base_w };
    let eff_h = if dst_h > 0 { dst_h as usize } else { base_h };
    let use_scale = if dst_w > 0 && dst_h > 0 && (eff_w != base_w || eff_h != base_h) {
        1
    } else {
        0
    };
    let out_pixels = match eff_w.checked_mul(eff_h) {
        Some(p) if p > 0 && p <= 20_000_000 => p,
        _ => return 0,
    };
    let out_bytes = match out_pixels.checked_mul(4) {
        Some(b) => b,
        None => return 0,
    };
    let stride = match eff_w.checked_mul(4) {
        Some(s) if s <= i32::MAX as usize => s as i32,
        _ => return 0,
    };
    let mut rgba: Vec<u8> = Vec::with_capacity(out_bytes);
    unsafe { rgba.set_len(out_bytes); }
    let res = unsafe {
        webp_decode_rgba_configured(
            in_ptr,
            in_len,
            rgba.as_mut_ptr(),
            out_bytes,
            stride,
            use_crop,
            crop_x as i32,
            crop_y as i32,
            crop_w as i32,
            crop_h as i32,
            use_scale,
            eff_w as i32,
            eff_h as i32,
        )
    };
    if res == 0 {
        return 0;
    }
    set_output(rgba, eff_w as u32, eff_h as u32, ow as u32, oh as u32);
    1
}

#[no_mangle]
pub extern "C" fn webp_decode(in_ptr: *const u8, in_len: usize) -> i32 {
    webp_decode_opts(in_ptr, in_len, 0, 0, 0, 0, 0, 0)
}

// ============================================================================
// 5. WebP Encode (`libwebp 1.6.0` SIMD128 C encoder: RGBA/RGBX & Planar YUV420)
// ============================================================================
#[no_mangle]
pub extern "C" fn webp_encode_opts(
    rgba_ptr: *const u8,
    width: u32,
    height: u32,
    quality: u8,
    method: u8,
    lossless: u8,
) -> i32 {
    if rgba_ptr.is_null() || width == 0 || height == 0 || width > 16383 || height > 16383 {
        return 0;
    }
    let w = width as usize;
    let h = height as usize;
    let rgba_len = match w.checked_mul(h).and_then(|p| p.checked_mul(4)) {
        Some(n) if n <= 20_000_000 * 4 => n,
        _ => return 0,
    };
    let rgba = unsafe { std::slice::from_raw_parts(rgba_ptr, rgba_len) };
    let is_opaque = if lossless == 0 && is_all_opaque(rgba) { 1 } else { 0 };
    let mut out_ptr: *mut u8 = std::ptr::null_mut();
    let mut out_len: usize = 0;
    let ok = unsafe {
        webp_encode_rgba_configured(
            rgba_ptr,
            width as i32,
            height as i32,
            is_opaque,
            quality.min(100) as f32,
            method.min(6) as i32,
            if lossless != 0 { 1 } else { 0 },
            &mut out_ptr,
            &mut out_len,
        )
    };
    if ok == 0 || out_ptr.is_null() || out_len == 0 {
        unsafe { webp_free_buf(out_ptr); }
        return 0;
    }
    let mut out = Vec::with_capacity(out_len);
    unsafe {
        std::ptr::copy_nonoverlapping(out_ptr, out.as_mut_ptr(), out_len);
        out.set_len(out_len);
        webp_free_buf(out_ptr);
    }
    set_output(out, width, height, width, height);
    1
}

#[no_mangle]
pub extern "C" fn webp_encode(rgba_ptr: *const u8, width: u32, height: u32, quality: u8) -> i32 {
    webp_encode_opts(rgba_ptr, width, height, quality, 1, 0)
}

#[no_mangle]
pub extern "C" fn webp_encode_yuv420_planes(
    y_ptr: *mut u8,
    u_ptr: *mut u8,
    v_ptr: *mut u8,
    y_stride: u32,
    uv_stride: u32,
    width: u32,
    height: u32,
    quality: u8,
    method: u8,
) -> i32 {
    if y_ptr.is_null()
        || u_ptr.is_null()
        || v_ptr.is_null()
        || width == 0
        || height == 0
        || width > 16383
        || height > 16383
    {
        return 0;
    }
    let uv_w = (width + 1) >> 1;
    if y_stride < width || uv_stride < uv_w {
        return 0;
    }
    let mut out_ptr: *mut u8 = std::ptr::null_mut();
    let mut out_len: usize = 0;
    let ok = unsafe {
        webp_encode_yuv420_configured(
            y_ptr,
            y_stride as i32,
            u_ptr,
            v_ptr,
            uv_stride as i32,
            width as i32,
            height as i32,
            quality.min(100) as f32,
            method.min(6) as i32,
            &mut out_ptr,
            &mut out_len,
        )
    };
    if ok == 0 || out_ptr.is_null() || out_len == 0 {
        unsafe { webp_free_buf(out_ptr); }
        return 0;
    }
    let mut out = Vec::with_capacity(out_len);
    unsafe {
        std::ptr::copy_nonoverlapping(out_ptr, out.as_mut_ptr(), out_len);
        out.set_len(out_len);
        webp_free_buf(out_ptr);
    }
    set_output(out, width, height, width, height);
    1
}

#[no_mangle]
pub extern "C" fn webp_encode_yuv420(
    yuv_ptr: *mut u8,
    width: u32,
    height: u32,
    quality: u8,
    method: u8,
) -> i32 {
    if yuv_ptr.is_null() || width == 0 || height == 0 || width > 16383 || height > 16383 {
        return 0;
    }
    let w = width as usize;
    let h = height as usize;
    let uv_w = (w + 1) >> 1;
    let uv_h = (h + 1) >> 1;
    let y_bytes = match w.checked_mul(h) {
        Some(n) if n <= 20_000_000 => n,
        _ => return 0,
    };
    let uv_bytes = match uv_w.checked_mul(uv_h) {
        Some(n) => n,
        None => return 0,
    };
    unsafe {
        let u_ptr = yuv_ptr.add(y_bytes);
        let v_ptr = u_ptr.add(uv_bytes);
        webp_encode_yuv420_planes(
            yuv_ptr,
            u_ptr,
            v_ptr,
            width,
            uv_w as u32,
            width,
            height,
            quality,
            method,
        )
    }
}

// ============================================================================
// 6. Zero-Copy Planar YUV420/YUVA420 WebP -> WebP Transcode
// ============================================================================
#[no_mangle]
pub extern "C" fn webp_transcode_opts(
    in_ptr: *const u8,
    in_len: usize,
    crop_x: u32,
    crop_y: u32,
    crop_w: u32,
    crop_h: u32,
    dst_w: u32,
    dst_h: u32,
    quality: u8,
    method: u8,
) -> i32 {
    if in_ptr.is_null() || in_len < 12 {
        return 0;
    }
    let mut ow: i32 = 0;
    let mut oh: i32 = 0;
    if unsafe { WebPGetInfo(in_ptr, in_len, &mut ow, &mut oh) } == 0 || ow <= 0 || oh <= 0 {
        return 0;
    }
    let use_crop = if crop_w > 0
        && crop_h > 0
        && (crop_x != 0 || crop_y != 0 || crop_w != ow as u32 || crop_h != oh as u32)
    {
        1
    } else {
        0
    };
    let base_w = if use_crop != 0 { crop_w as usize } else { ow as usize };
    let base_h = if use_crop != 0 { crop_h as usize } else { oh as usize };
    let eff_w = if dst_w > 0 { dst_w as usize } else { base_w };
    let eff_h = if dst_h > 0 { dst_h as usize } else { base_h };
    let use_scale = if dst_w > 0 && dst_h > 0 && (eff_w != base_w || eff_h != base_h) {
        1
    } else {
        0
    };
    let mut out_ptr: *mut u8 = std::ptr::null_mut();
    let mut out_len: usize = 0;
    let mut got_ow: i32 = 0;
    let mut got_oh: i32 = 0;
    let mut got_fw: i32 = 0;
    let mut got_fh: i32 = 0;
    let ok = unsafe {
        webp_transcode_yuv_configured(
            in_ptr,
            in_len,
            use_crop,
            crop_x as i32,
            crop_y as i32,
            crop_w as i32,
            crop_h as i32,
            use_scale,
            eff_w as i32,
            eff_h as i32,
            quality.min(100) as f32,
            method.min(6) as i32,
            &mut out_ptr,
            &mut out_len,
            &mut got_ow,
            &mut got_oh,
            &mut got_fw,
            &mut got_fh,
        )
    };
    if ok == 0 || out_ptr.is_null() || out_len == 0 {
        unsafe { webp_free_buf(out_ptr); }
        return 0;
    }
    let mut out = Vec::with_capacity(out_len);
    unsafe {
        std::ptr::copy_nonoverlapping(out_ptr, out.as_mut_ptr(), out_len);
        out.set_len(out_len);
        webp_free_buf(out_ptr);
    }
    set_output(out, got_fw as u32, got_fh as u32, got_ow as u32, got_oh as u32);
    1
}
