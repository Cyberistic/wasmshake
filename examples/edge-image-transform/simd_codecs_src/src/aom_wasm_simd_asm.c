#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <wasm_simd128.h>
#include "aom/aom_integer.h"
#include "aom_dsp/txfm_common.h"

void aom_subtract_block_sse2(int rows, int cols, int16_t *diff,
                             ptrdiff_t diff_stride, const uint8_t *src,
                             ptrdiff_t src_stride, const uint8_t *pred,
                             ptrdiff_t pred_stride) {
  if (cols >= 16) {
    for (int r = 0; r < rows; ++r) {
      for (int c = 0; c < cols; c += 16) {
        v128_t s = wasm_v128_load(src + c);
        v128_t p = wasm_v128_load(pred + c);
        v128_t s_lo = wasm_u16x8_extend_low_u8x16(s);
        v128_t p_lo = wasm_u16x8_extend_low_u8x16(p);
        v128_t s_hi = wasm_u16x8_extend_high_u8x16(s);
        v128_t p_hi = wasm_u16x8_extend_high_u8x16(p);
        wasm_v128_store(diff + c, wasm_i16x8_sub(s_lo, p_lo));
        wasm_v128_store(diff + c + 8, wasm_i16x8_sub(s_hi, p_hi));
      }
      diff += diff_stride;
      src += src_stride;
      pred += pred_stride;
    }
  } else if (cols == 8) {
    for (int r = 0; r < rows; ++r) {
      v128_t s = wasm_u16x8_load8x8(src);
      v128_t p = wasm_u16x8_load8x8(pred);
      wasm_v128_store(diff, wasm_i16x8_sub(s, p));
      diff += diff_stride;
      src += src_stride;
      pred += pred_stride;
    }
  } else if (cols == 4) {
    for (int r = 0; r < rows; ++r) {
      v128_t s = wasm_v128_load32_zero(src);
      v128_t p = wasm_v128_load32_zero(pred);
      v128_t d = wasm_i16x8_sub(wasm_u16x8_extend_low_u8x16(s), wasm_u16x8_extend_low_u8x16(p));
      wasm_v128_store64_lane(diff, d, 0);
      diff += diff_stride;
      src += src_stride;
      pred += pred_stride;
    }
  } else {
    for (int r = 0; r < rows; ++r) {
      for (int c = 0; c < cols; ++c) diff[c] = (int16_t)src[c] - (int16_t)pred[c];
      diff += diff_stride;
      src += src_stride;
      pred += pred_stride;
    }
  }
}

int64_t av1_block_error_sse2(const tran_low_t *coeff, const tran_low_t *dqcoeff,
                             intptr_t block_size, int64_t *ssz) {
  v128_t err_acc = wasm_i64x2_const(0, 0);
  v128_t ssz_acc = wasm_i64x2_const(0, 0);
  intptr_t i = 0;
  for (; i + 4 <= block_size; i += 4) {
    v128_t c = wasm_v128_load(coeff + i);
    v128_t dq = wasm_v128_load(dqcoeff + i);
    v128_t d = wasm_i32x4_sub(c, dq);
    err_acc = wasm_i64x2_add(err_acc, wasm_i64x2_extmul_low_i32x4(d, d));
    err_acc = wasm_i64x2_add(err_acc, wasm_i64x2_extmul_high_i32x4(d, d));
    ssz_acc = wasm_i64x2_add(ssz_acc, wasm_i64x2_extmul_low_i32x4(c, c));
    ssz_acc = wasm_i64x2_add(ssz_acc, wasm_i64x2_extmul_high_i32x4(c, c));
  }
  int64_t err = wasm_i64x2_extract_lane(err_acc, 0) + wasm_i64x2_extract_lane(err_acc, 1);
  int64_t sq = wasm_i64x2_extract_lane(ssz_acc, 0) + wasm_i64x2_extract_lane(ssz_acc, 1);
  for (; i < block_size; ++i) {
    int64_t d = (int64_t)coeff[i] - (int64_t)dqcoeff[i];
    err += d * d;
    sq += (int64_t)coeff[i] * (int64_t)coeff[i];
  }
  *ssz = sq;
  return err;
}

static inline void fill_const_4x4(uint8_t *dst, ptrdiff_t stride, uint8_t v) {
  uint32_t w = (uint32_t)v * 0x01010101u;
  for (int r = 0; r < 4; ++r) { memcpy(dst, &w, 4); dst += stride; }
}
static inline void fill_const_8x8(uint8_t *dst, ptrdiff_t stride, uint8_t v) {
  v128_t vec = wasm_i8x16_splat((int8_t)v);
  for (int r = 0; r < 8; ++r) { wasm_v128_store64_lane(dst, vec, 0); dst += stride; }
}
static inline void fill_const_16x16(uint8_t *dst, ptrdiff_t stride, uint8_t v) {
  v128_t vec = wasm_i8x16_splat((int8_t)v);
  for (int r = 0; r < 16; ++r) { wasm_v128_store(dst, vec); dst += stride; }
}
static inline void fill_const_32x32(uint8_t *dst, ptrdiff_t stride, uint8_t v) {
  v128_t vec = wasm_i8x16_splat((int8_t)v);
  for (int r = 0; r < 32; ++r) {
    wasm_v128_store(dst, vec);
    wasm_v128_store(dst + 16, vec);
    dst += stride;
  }
}

static inline uint32_t sum_u8_16(const uint8_t *p) {
  v128_t v = wasm_v128_load(p);
  v128_t s16 = wasm_u16x8_extadd_pairwise_u8x16(v);
  v128_t s32 = wasm_u32x4_extadd_pairwise_u16x8(s16);
  v128_t hi = wasm_i32x4_shuffle(s32, s32, 2, 3, 0, 1);
  v128_t t = wasm_i32x4_add(s32, hi);
  return (uint32_t)wasm_i32x4_extract_lane(t, 0) + (uint32_t)wasm_i32x4_extract_lane(t, 1);
}

#define DEF_DC_128(N) \
void aom_dc_128_predictor_##N##x##N##_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) { \
  (void)above; (void)left; fill_const_##N##x##N(dst, stride, 128); \
}
DEF_DC_128(4)
DEF_DC_128(8)
DEF_DC_128(16)
DEF_DC_128(32)

void aom_dc_top_predictor_4x4_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)left;
  uint32_t s = (uint32_t)above[0] + above[1] + above[2] + above[3];
  fill_const_4x4(dst, stride, (uint8_t)((s + 2) >> 2));
}
void aom_dc_left_predictor_4x4_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)above;
  uint32_t s = (uint32_t)left[0] + left[1] + left[2] + left[3];
  fill_const_4x4(dst, stride, (uint8_t)((s + 2) >> 2));
}
void aom_dc_predictor_4x4_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  uint32_t s = (uint32_t)above[0] + above[1] + above[2] + above[3] + left[0] + left[1] + left[2] + left[3];
  fill_const_4x4(dst, stride, (uint8_t)((s + 4) >> 3));
}

void aom_dc_top_predictor_8x8_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)left;
  uint32_t s = 0; for (int i = 0; i < 8; ++i) s += above[i];
  fill_const_8x8(dst, stride, (uint8_t)((s + 4) >> 3));
}
void aom_dc_left_predictor_8x8_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)above;
  uint32_t s = 0; for (int i = 0; i < 8; ++i) s += left[i];
  fill_const_8x8(dst, stride, (uint8_t)((s + 4) >> 3));
}
void aom_dc_predictor_8x8_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  uint32_t s = 0; for (int i = 0; i < 8; ++i) s += above[i] + left[i];
  fill_const_8x8(dst, stride, (uint8_t)((s + 8) >> 4));
}

void aom_dc_top_predictor_16x16_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)left;
  fill_const_16x16(dst, stride, (uint8_t)((sum_u8_16(above) + 8) >> 4));
}
void aom_dc_left_predictor_16x16_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)above;
  fill_const_16x16(dst, stride, (uint8_t)((sum_u8_16(left) + 8) >> 4));
}
void aom_dc_predictor_16x16_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  fill_const_16x16(dst, stride, (uint8_t)((sum_u8_16(above) + sum_u8_16(left) + 16) >> 5));
}

void aom_dc_top_predictor_32x32_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)left;
  uint32_t s = sum_u8_16(above) + sum_u8_16(above + 16);
  fill_const_32x32(dst, stride, (uint8_t)((s + 16) >> 5));
}
void aom_dc_left_predictor_32x32_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)above;
  uint32_t s = sum_u8_16(left) + sum_u8_16(left + 16);
  fill_const_32x32(dst, stride, (uint8_t)((s + 16) >> 5));
}
void aom_dc_predictor_32x32_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  uint32_t s = sum_u8_16(above) + sum_u8_16(above + 16) + sum_u8_16(left) + sum_u8_16(left + 16);
  fill_const_32x32(dst, stride, (uint8_t)((s + 32) >> 6));
}

void aom_v_predictor_4x4_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)left; uint32_t w; memcpy(&w, above, 4);
  for (int r = 0; r < 4; ++r) { memcpy(dst, &w, 4); dst += stride; }
}
void aom_v_predictor_8x8_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)left; v128_t v = wasm_v128_load64_zero(above);
  for (int r = 0; r < 8; ++r) { wasm_v128_store64_lane(dst, v, 0); dst += stride; }
}
void aom_v_predictor_16x16_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)left; v128_t v = wasm_v128_load(above);
  for (int r = 0; r < 16; ++r) { wasm_v128_store(dst, v); dst += stride; }
}
void aom_v_predictor_32x32_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)left; v128_t v0 = wasm_v128_load(above), v1 = wasm_v128_load(above + 16);
  for (int r = 0; r < 32; ++r) { wasm_v128_store(dst, v0); wasm_v128_store(dst + 16, v1); dst += stride; }
}

void aom_h_predictor_4x4_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)above;
  for (int r = 0; r < 4; ++r) { uint32_t w = (uint32_t)left[r] * 0x01010101u; memcpy(dst, &w, 4); dst += stride; }
}
void aom_h_predictor_8x8_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)above;
  for (int r = 0; r < 8; ++r) { wasm_v128_store64_lane(dst, wasm_i8x16_splat((int8_t)left[r]), 0); dst += stride; }
}
void aom_h_predictor_16x16_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)above;
  for (int r = 0; r < 16; ++r) { wasm_v128_store(dst, wasm_i8x16_splat((int8_t)left[r])); dst += stride; }
}
void aom_h_predictor_32x32_sse2(uint8_t *dst, ptrdiff_t stride, const uint8_t *above, const uint8_t *left) {
  (void)above;
  for (int r = 0; r < 32; ++r) {
    v128_t v = wasm_i8x16_splat((int8_t)left[r]);
    wasm_v128_store(dst, v); wasm_v128_store(dst + 16, v); dst += stride;
  }
}
