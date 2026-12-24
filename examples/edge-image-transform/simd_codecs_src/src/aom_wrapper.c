#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <wasm_simd128.h>

#include "aom/aom_encoder.h"
#include "aom/aomcx.h"
#include "avif_mux.h"

static uint8_t *g_out_buf = NULL;
static size_t g_out_len = 0;

__attribute__((export_name("alloc")))
void *ws_alloc(size_t size) {
  return size ? malloc(size) : NULL;
}

__attribute__((export_name("dealloc")))
void ws_dealloc(void *ptr, size_t size) {
  (void)size;
  free(ptr);
}

__attribute__((export_name("out_ptr")))
const uint8_t *ws_out_ptr(void) {
  return g_out_buf;
}

__attribute__((export_name("out_len")))
size_t ws_out_len(void) {
  return g_out_len;
}

__attribute__((export_name("release_output")))
void ws_release_output(void) {
  free(g_out_buf);
  g_out_buf = NULL;
  g_out_len = 0;
}

// SIMD128 RGBA8888 -> BT.601 full-range YUV 4:2:0 (+ fast SIMD128 alpha scan)
static int rgba_to_yuv420_simd(const uint8_t *rgba, uint32_t w, uint32_t h,
                               uint8_t *y_plane, int y_stride,
                               uint8_t *u_plane, int u_stride,
                               uint8_t *v_plane, int v_stride,
                               uint8_t *a_plane, int a_stride) {
  const size_t n_px = (size_t)w * (size_t)h;
  v128_t alpha_mask = wasm_u32x4_splat(0xff000000u);
  v128_t acc_a = alpha_mask;
  size_t i = 0;
  for (; i + 4 <= n_px; i += 4) {
    acc_a = wasm_v128_and(acc_a, wasm_v128_load(rgba + i * 4));
  }
  int has_alpha = ((uint32_t)wasm_i32x4_extract_lane(acc_a, 0) &
                   (uint32_t)wasm_i32x4_extract_lane(acc_a, 1) &
                   (uint32_t)wasm_i32x4_extract_lane(acc_a, 2) &
                   (uint32_t)wasm_i32x4_extract_lane(acc_a, 3) & 0xff000000u) != 0xff000000u;
  if (!has_alpha) {
    for (; i < n_px; ++i) {
      if (rgba[i * 4 + 3] != 255) { has_alpha = 1; break; }
    }
  }

  // Vectorized Y (8 pixels per iteration using i16x8 multiply-add)
  const v128_t c_yr = wasm_i16x8_splat(77);
  const v128_t c_yg = wasm_i16x8_splat(150);
  const v128_t c_yb = wasm_i16x8_splat(29);
  const v128_t c_128 = wasm_i16x8_splat(128);
  const v128_t zero = wasm_i8x16_splat(0);

  for (uint32_t y = 0; y < h; ++y) {
    const uint8_t *src = rgba + (size_t)y * w * 4;
    uint8_t *yd = y_plane + (size_t)y * y_stride;
    uint8_t *ad = has_alpha ? (a_plane + (size_t)y * a_stride) : NULL;
    uint32_t x = 0;
    for (; x + 8 <= w; x += 8) {
      v128_t p0 = wasm_v128_load(src + x * 4);       // 4 RGBA px
      v128_t p1 = wasm_v128_load(src + x * 4 + 16);  // 4 RGBA px
      // Deinterleave 8 R, 8 G, 8 B into low 8 bytes of v128
      v128_t r8 = wasm_i8x16_shuffle(p0, p1, 0, 4, 8, 12, 16, 20, 24, 28, 0, 0, 0, 0, 0, 0, 0, 0);
      v128_t g8 = wasm_i8x16_shuffle(p0, p1, 1, 5, 9, 13, 17, 21, 25, 29, 0, 0, 0, 0, 0, 0, 0, 0);
      v128_t b8 = wasm_i8x16_shuffle(p0, p1, 2, 6, 10, 14, 18, 22, 26, 30, 0, 0, 0, 0, 0, 0, 0, 0);
      v128_t r16 = wasm_u16x8_extend_low_u8x16(r8);
      v128_t g16 = wasm_u16x8_extend_low_u8x16(g8);
      v128_t b16 = wasm_u16x8_extend_low_u8x16(b8);
      v128_t sum = wasm_i16x8_add(wasm_i16x8_add(wasm_i16x8_mul(r16, c_yr), wasm_i16x8_mul(g16, c_yg)),
                                  wasm_i16x8_add(wasm_i16x8_mul(b16, c_yb), c_128));
      v128_t y16 = wasm_u16x8_shr(sum, 8);
      v128_t y8 = wasm_u8x16_narrow_i16x8(y16, zero);
      wasm_v128_store64_lane(yd + x, y8, 0);
      if (ad) {
        v128_t a8 = wasm_i8x16_shuffle(p0, p1, 3, 7, 11, 15, 19, 23, 27, 31, 0, 0, 0, 0, 0, 0, 0, 0);
        wasm_v128_store64_lane(ad + x, a8, 0);
      }
    }
    for (; x < w; ++x) {
      int r = src[x * 4 + 0], g = src[x * 4 + 1], b = src[x * 4 + 2];
      int yv = (77 * r + 150 * g + 29 * b + 128) >> 8;
      yd[x] = (uint8_t)(yv < 0 ? 0 : (yv > 255 ? 255 : yv));
      if (ad) ad[x] = src[x * 4 + 3];
    }
  }

  // Vectorized U, V (4 chroma pixels = 8x2 RGBA block per iteration!)
  const v128_t c_ur = wasm_i16x8_splat(-43);
  const v128_t c_ug = wasm_i16x8_splat(-85);
  const v128_t c_ub = wasm_i16x8_splat(128);
  const v128_t c_vr = wasm_i16x8_splat(128);
  const v128_t c_vg = wasm_i16x8_splat(-107);
  const v128_t c_vb = wasm_i16x8_splat(-21);
  const v128_t c_2 = wasm_i16x8_splat(2);
  const v128_t c_32896 = wasm_i16x8_splat((int16_t)0); // use add 128 after shr

  uint32_t cw = (w + 1) >> 1;
  uint32_t ch = (h + 1) >> 1;
  for (uint32_t cy = 0; cy < ch; ++cy) {
    uint32_t y0 = cy * 2;
    uint32_t y1 = (y0 + 1 < h) ? (y0 + 1) : (h - 1);
    const uint8_t *r0 = rgba + (size_t)y0 * w * 4;
    const uint8_t *r1 = rgba + (size_t)y1 * w * 4;
    uint8_t *ud = u_plane + (size_t)cy * u_stride;
    uint8_t *vd = v_plane + (size_t)cy * v_stride;
    uint32_t cx = 0;
    uint32_t vec_cw = (w >> 3) << 2; // multiples of 4 chroma px = 8 luma px
    for (; cx < vec_cw; cx += 4) {
      size_t off = (size_t)cx * 8; // 2 luma px per chroma px * 4 bytes
      v128_t a0 = wasm_v128_load(r0 + off);
      v128_t a1 = wasm_v128_load(r0 + off + 16);
      v128_t b0 = wasm_v128_load(r1 + off);
      v128_t b1 = wasm_v128_load(r1 + off + 16);

      // Extract R, G, B for 8 pixels on row0 and row1, then pairwise-add horizontally & vertically
      v128_t r0_8 = wasm_i8x16_shuffle(a0, a1, 0, 4, 8, 12, 16, 20, 24, 28, 0, 0, 0, 0, 0, 0, 0, 0);
      v128_t g0_8 = wasm_i8x16_shuffle(a0, a1, 1, 5, 9, 13, 17, 21, 25, 29, 0, 0, 0, 0, 0, 0, 0, 0);
      v128_t b0_8 = wasm_i8x16_shuffle(a0, a1, 2, 6, 10, 14, 18, 22, 26, 30, 0, 0, 0, 0, 0, 0, 0, 0);
      v128_t r1_8 = wasm_i8x16_shuffle(b0, b1, 0, 4, 8, 12, 16, 20, 24, 28, 0, 0, 0, 0, 0, 0, 0, 0);
      v128_t g1_8 = wasm_i8x16_shuffle(b0, b1, 1, 5, 9, 13, 17, 21, 25, 29, 0, 0, 0, 0, 0, 0, 0, 0);
      v128_t b1_8 = wasm_i8x16_shuffle(b0, b1, 2, 6, 10, 14, 18, 22, 26, 30, 0, 0, 0, 0, 0, 0, 0, 0);

      // Pairwise sum adjacent pixels in each row (produces 4 i16 sums in low 4 lanes!)
      v128_t rsum = wasm_i16x8_add(wasm_u16x8_extadd_pairwise_u8x16(r0_8), wasm_u16x8_extadd_pairwise_u8x16(r1_8));
      v128_t gsum = wasm_i16x8_add(wasm_u16x8_extadd_pairwise_u8x16(g0_8), wasm_u16x8_extadd_pairwise_u8x16(g1_8));
      v128_t bsum = wasm_i16x8_add(wasm_u16x8_extadd_pairwise_u8x16(b0_8), wasm_u16x8_extadd_pairwise_u8x16(b1_8));

      v128_t r_avg = wasm_u16x8_shr(wasm_i16x8_add(rsum, c_2), 2);
      v128_t g_avg = wasm_u16x8_shr(wasm_i16x8_add(gsum, c_2), 2);
      v128_t b_avg = wasm_u16x8_shr(wasm_i16x8_add(bsum, c_2), 2);

      v128_t u16 = wasm_i16x8_add(
          wasm_i16x8_shr(wasm_i16x8_add(wasm_i16x8_add(wasm_i16x8_mul(r_avg, c_ur), wasm_i16x8_mul(g_avg, c_ug)),
                                        wasm_i16x8_add(wasm_i16x8_mul(b_avg, c_ub), c_128)), 8),
          c_128);
      v128_t v16 = wasm_i16x8_add(
          wasm_i16x8_shr(wasm_i16x8_add(wasm_i16x8_add(wasm_i16x8_mul(r_avg, c_vr), wasm_i16x8_mul(g_avg, c_vg)),
                                        wasm_i16x8_add(wasm_i16x8_mul(b_avg, c_vb), c_128)), 8),
          c_128);
      (void)c_32896;
      v128_t u8 = wasm_u8x16_narrow_i16x8(u16, zero);
      v128_t v8 = wasm_u8x16_narrow_i16x8(v16, zero);
      wasm_v128_store32_lane(ud + cx, u8, 0);
      wasm_v128_store32_lane(vd + cx, v8, 0);
    }
    for (; cx < cw; ++cx) {
      uint32_t x0 = cx * 2;
      uint32_t x1 = (x0 + 1 < w) ? (x0 + 1) : (w - 1);
      size_t p00 = x0 * 4, p10 = x1 * 4;
      int r = (r0[p00 + 0] + r0[p10 + 0] + r1[p00 + 0] + r1[p10 + 0] + 2) >> 2;
      int g = (r0[p00 + 1] + r0[p10 + 1] + r1[p00 + 1] + r1[p10 + 1] + 2) >> 2;
      int b = (r0[p00 + 2] + r0[p10 + 2] + r1[p00 + 2] + r1[p10 + 2] + 2) >> 2;
      int uv = ((-43 * r - 85 * g + 128 * b + 128) >> 8) + 128;
      int vv = ((128 * r - 107 * g - 21 * b + 128) >> 8) + 128;
      ud[cx] = (uint8_t)(uv < 0 ? 0 : (uv > 255 ? 255 : uv));
      vd[cx] = (uint8_t)(vv < 0 ? 0 : (vv > 255 ? 255 : vv));
    }
  }
  return has_alpha;
}

static int encode_plane_obu(aom_image_t *img, uint32_t w, uint32_t h,
                            int cq_level, int speed, int usage_mode, int monochrome,
                            uint8_t **out_obu, size_t *out_obu_len) {
  aom_codec_iface_t *iface = aom_codec_av1_cx();
  aom_codec_enc_cfg_t cfg;
  unsigned int usage = (usage_mode == 1) ? AOM_USAGE_REALTIME : AOM_USAGE_ALL_INTRA;
  if (aom_codec_enc_config_default(iface, &cfg, usage) != AOM_CODEC_OK) return 0;

  cfg.g_w = w;
  cfg.g_h = h;
  cfg.g_bit_depth = AOM_BITS_8;
  cfg.g_input_bit_depth = 8;
  cfg.g_profile = 0;
  cfg.g_threads = 1;
  cfg.g_pass = AOM_RC_ONE_PASS;
  cfg.g_lag_in_frames = 0;
  cfg.rc_end_usage = AOM_Q;
  cfg.rc_min_quantizer = cq_level;
  cfg.rc_max_quantizer = cq_level;
  cfg.kf_mode = AOM_KF_AUTO;
  cfg.kf_min_dist = 0;
  cfg.kf_max_dist = 0;
  cfg.monochrome = monochrome ? 1 : 0;
  cfg.g_timebase.num = 1;
  cfg.g_timebase.den = 1;

  aom_codec_ctx_t codec;
  if (aom_codec_enc_init(&codec, iface, &cfg, 0) != AOM_CODEC_OK) return 0;

  aom_codec_control(&codec, AOME_SET_CPUUSED, speed);
  aom_codec_control(&codec, AOME_SET_CQ_LEVEL, cq_level);
  aom_codec_control(&codec, AV1E_SET_COLOR_PRIMARIES, AOM_CICP_CP_BT_709);
  aom_codec_control(&codec, AV1E_SET_TRANSFER_CHARACTERISTICS, AOM_CICP_TC_SRGB);
  aom_codec_control(&codec, AV1E_SET_MATRIX_COEFFICIENTS, AOM_CICP_MC_BT_601);
  aom_codec_control(&codec, AV1E_SET_COLOR_RANGE, AOM_CR_FULL_RANGE);
  aom_codec_control(&codec, AV1E_SET_ENABLE_CDEF, 1);
  if (usage == AOM_USAGE_ALL_INTRA) {
    aom_codec_control(&codec, AV1E_SET_ENABLE_RESTORATION, 0);
  }

  uint8_t *obu = NULL;
  size_t obu_len = 0;
  if (aom_codec_encode(&codec, img, 0, 1, AOM_EFLAG_FORCE_KF) != AOM_CODEC_OK) {
    aom_codec_destroy(&codec);
    return 0;
  }
  {
    aom_codec_iter_t iter = NULL;
    const aom_codec_cx_pkt_t *pkt = NULL;
    while ((pkt = aom_codec_get_cx_data(&codec, &iter)) != NULL) {
      if (pkt->kind == AOM_CODEC_CX_FRAME_PKT) {
        uint8_t *nb = (uint8_t *)realloc(obu, obu_len + pkt->data.frame.sz);
        if (!nb) { free(obu); aom_codec_destroy(&codec); return 0; }
        obu = nb;
        memcpy(obu + obu_len, pkt->data.frame.buf, pkt->data.frame.sz);
        obu_len += pkt->data.frame.sz;
      }
    }
  }
  if (aom_codec_encode(&codec, NULL, 0, 0, 0) != AOM_CODEC_OK) {
    free(obu);
    aom_codec_destroy(&codec);
    return 0;
  }
  {
    aom_codec_iter_t iter = NULL;
    const aom_codec_cx_pkt_t *pkt = NULL;
    while ((pkt = aom_codec_get_cx_data(&codec, &iter)) != NULL) {
      if (pkt->kind == AOM_CODEC_CX_FRAME_PKT) {
        uint8_t *nb = (uint8_t *)realloc(obu, obu_len + pkt->data.frame.sz);
        if (!nb) { free(obu); aom_codec_destroy(&codec); return 0; }
        obu = nb;
        memcpy(obu + obu_len, pkt->data.frame.buf, pkt->data.frame.sz);
        obu_len += pkt->data.frame.sz;
      }
    }
  }
  aom_codec_destroy(&codec);
  if (!obu || obu_len == 0) { free(obu); return 0; }
  *out_obu = obu;
  *out_obu_len = obu_len;
  return 1;
}

__attribute__((export_name("avif_encode")))
uint32_t ws_avif_encode(const uint8_t *rgba, uint32_t w, uint32_t h,
                        uint32_t quality, uint32_t speed) {
  ws_release_output();
  if (!rgba || w == 0 || h == 0) return 0;
  if (quality > 100) quality = 100;
  if (speed > 9) speed = 9;
  int cq_level = (int)(((100 - quality) * 63 + 50) / 100);
  if (cq_level < 0) cq_level = 0;
  if (cq_level > 63) cq_level = 63;

  aom_image_t img;
  if (!aom_img_alloc(&img, AOM_IMG_FMT_I420, w, h, 32)) return 0;
  img.cp = AOM_CICP_CP_BT_709;
  img.tc = AOM_CICP_TC_SRGB;
  img.mc = AOM_CICP_MC_BT_601;
  img.range = AOM_CR_FULL_RANGE;

  // Fast SIMD128 alpha scan first so opaque images avoid malloc(w*h) completely!
  const size_t n_px = (size_t)w * (size_t)h;
  v128_t alpha_mask = wasm_u32x4_splat(0xff000000u);
  v128_t acc_a = alpha_mask;
  size_t si = 0;
  for (; si + 4 <= n_px; si += 4) {
    acc_a = wasm_v128_and(acc_a, wasm_v128_load(rgba + si * 4));
  }
  int has_alpha = ((uint32_t)wasm_i32x4_extract_lane(acc_a, 0) &
                   (uint32_t)wasm_i32x4_extract_lane(acc_a, 1) &
                   (uint32_t)wasm_i32x4_extract_lane(acc_a, 2) &
                   (uint32_t)wasm_i32x4_extract_lane(acc_a, 3) & 0xff000000u) != 0xff000000u;
  if (!has_alpha) {
    for (; si < n_px; ++si) {
      if (rgba[si * 4 + 3] != 255) { has_alpha = 1; break; }
    }
  }

  uint8_t *a_buf = has_alpha ? (uint8_t *)malloc(n_px) : NULL;
  if (has_alpha && !a_buf) { aom_img_free(&img); return 0; }

  rgba_to_yuv420_simd(rgba, w, h,
                      img.planes[0], img.stride[0],
                      img.planes[1], img.stride[1],
                      img.planes[2], img.stride[2],
                      a_buf, (int)w);

  uint8_t *color_obu = NULL;
  size_t color_len = 0;
  int ok = encode_plane_obu(&img, w, h, cq_level, (int)speed, 0, 0, &color_obu, &color_len);
  aom_img_free(&img);
  if (!ok) { free(a_buf); return 0; }

  uint8_t *alpha_obu = NULL;
  size_t alpha_len = 0;
  if (has_alpha) {
    aom_image_t alpha_img;
    if (aom_img_alloc(&alpha_img, AOM_IMG_FMT_I420, w, h, 32)) {
      for (uint32_t y = 0; y < h; ++y) {
        memcpy(alpha_img.planes[0] + (size_t)y * alpha_img.stride[0], a_buf + (size_t)y * w, w);
      }
      memset(alpha_img.planes[1], 128, (size_t)((h + 1) >> 1) * (size_t)alpha_img.stride[1]);
      memset(alpha_img.planes[2], 128, (size_t)((h + 1) >> 1) * (size_t)alpha_img.stride[2]);
      encode_plane_obu(&alpha_img, w, h, cq_level, (int)speed, 0, 1, &alpha_obu, &alpha_len);
      aom_img_free(&alpha_img);
    }
  }
  free(a_buf);

  size_t needed = mux_avif_single(NULL, 0, color_obu, color_len, alpha_obu, alpha_len, w, h, 1, 1, 1, 13, 6, 1);
  g_out_buf = (uint8_t *)malloc(needed);
  if (!g_out_buf) {
    free(color_obu);
    free(alpha_obu);
    return 0;
  }
  g_out_len = mux_avif_single(g_out_buf, needed, color_obu, color_len, alpha_obu, alpha_len, w, h, 1, 1, 1, 13, 6, 1);
  free(color_obu);
  free(alpha_obu);
  return (uint32_t)g_out_len;
}
