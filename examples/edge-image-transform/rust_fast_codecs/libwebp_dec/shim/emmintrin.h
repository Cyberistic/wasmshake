#ifndef WASM_SIMD128_EMMINTRIN_H
#define WASM_SIMD128_EMMINTRIN_H

#include <wasm_simd128.h>
#include <stdint.h>

typedef v128_t __m128i;
typedef v128_t __m128;

#define _MM_SHUFFLE(z, y, x, w) (((z) << 6) | ((y) << 4) | ((x) << 2) | (w))

static __inline__ __attribute__((always_inline)) __m128i _mm_setzero_si128(void) {
  return wasm_i64x2_const(0, 0);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_set1_epi8(char a) {
  return wasm_i8x16_splat(a);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_set1_epi16(short a) {
  return wasm_i16x8_splat(a);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_set1_epi32(int a) {
  return wasm_i32x4_splat(a);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_set_epi16(short e7, short e6, short e5, short e4,
                                        short e3, short e2, short e1, short e0) {
  return wasm_i16x8_make(e0, e1, e2, e3, e4, e5, e6, e7);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_set_epi32(int e3, int e2, int e1, int e0) {
  return wasm_i32x4_make(e0, e1, e2, e3);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_cvtsi32_si128(int a) {
  return wasm_i32x4_make(a, 0, 0, 0);
}
static __inline__ __attribute__((always_inline)) int _mm_cvtsi128_si32(__m128i a) {
  return wasm_i32x4_extract_lane(a, 0);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_loadu_si128(const __m128i* p) {
  return wasm_v128_load(p);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_load_si128(const __m128i* p) {
  return wasm_v128_load(p);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_loadl_epi64(const __m128i* p) {
  return wasm_v128_load64_zero(p);
}
static __inline__ __attribute__((always_inline)) void _mm_storeu_si128(__m128i* p, __m128i a) {
  wasm_v128_store(p, a);
}
static __inline__ __attribute__((always_inline)) void _mm_store_si128(__m128i* p, __m128i a) {
  wasm_v128_store(p, a);
}
static __inline__ __attribute__((always_inline)) void _mm_storel_epi64(__m128i* p, __m128i a) {
  wasm_v128_store64_lane(p, a, 0);
}
static __inline__ __attribute__((always_inline)) void _mm_maskmoveu_si128(__m128i a, __m128i mask, char* mem) {
  uint8_t av[16], mv[16];
  wasm_v128_store(av, a);
  wasm_v128_store(mv, mask);
  for (int i = 0; i < 16; ++i) {
    if (mv[i] & 0x80) mem[i] = (char)av[i];
  }
}

static __inline__ __attribute__((always_inline)) __m128i _mm_add_epi8(__m128i a, __m128i b) { return wasm_i8x16_add(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_add_epi16(__m128i a, __m128i b) { return wasm_i16x8_add(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_add_epi32(__m128i a, __m128i b) { return wasm_i32x4_add(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_add_epi64(__m128i a, __m128i b) { return wasm_i64x2_add(a, b); }

static __inline__ __attribute__((always_inline)) __m128i _mm_adds_epi8(__m128i a, __m128i b) { return wasm_i8x16_add_sat(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_adds_epi16(__m128i a, __m128i b) { return wasm_i16x8_add_sat(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_adds_epu8(__m128i a, __m128i b) { return wasm_u8x16_add_sat(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_adds_epu16(__m128i a, __m128i b) { return wasm_u16x8_add_sat(a, b); }

static __inline__ __attribute__((always_inline)) __m128i _mm_sub_epi8(__m128i a, __m128i b) { return wasm_i8x16_sub(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_sub_epi16(__m128i a, __m128i b) { return wasm_i16x8_sub(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_sub_epi32(__m128i a, __m128i b) { return wasm_i32x4_sub(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_sub_epi64(__m128i a, __m128i b) { return wasm_i64x2_sub(a, b); }

static __inline__ __attribute__((always_inline)) __m128i _mm_subs_epi8(__m128i a, __m128i b) { return wasm_i8x16_sub_sat(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_subs_epi16(__m128i a, __m128i b) { return wasm_i16x8_sub_sat(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_subs_epu8(__m128i a, __m128i b) { return wasm_u8x16_sub_sat(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_subs_epu16(__m128i a, __m128i b) { return wasm_u16x8_sub_sat(a, b); }

static __inline__ __attribute__((always_inline)) __m128i _mm_and_si128(__m128i a, __m128i b) { return wasm_v128_and(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_andnot_si128(__m128i a, __m128i b) { return wasm_v128_andnot(b, a); }
static __inline__ __attribute__((always_inline)) __m128i _mm_or_si128(__m128i a, __m128i b) { return wasm_v128_or(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_xor_si128(__m128i a, __m128i b) { return wasm_v128_xor(a, b); }

static __inline__ __attribute__((always_inline)) __m128i _mm_avg_epu8(__m128i a, __m128i b) { return wasm_u8x16_avgr(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_max_epu8(__m128i a, __m128i b) { return wasm_u8x16_max(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_min_epu8(__m128i a, __m128i b) { return wasm_u8x16_min(a, b); }

static __inline__ __attribute__((always_inline)) __m128i _mm_cmpeq_epi8(__m128i a, __m128i b) { return wasm_i8x16_eq(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_cmpeq_epi16(__m128i a, __m128i b) { return wasm_i16x8_eq(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_cmpeq_epi32(__m128i a, __m128i b) { return wasm_i32x4_eq(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_cmpgt_epi8(__m128i a, __m128i b) { return wasm_i8x16_gt(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_cmpgt_epi16(__m128i a, __m128i b) { return wasm_i16x8_gt(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_cmpgt_epi32(__m128i a, __m128i b) { return wasm_i32x4_gt(a, b); }
static __inline__ __attribute__((always_inline)) int _mm_movemask_epi8(__m128i a) { return wasm_i8x16_bitmask(a); }

static __inline__ __attribute__((always_inline)) __m128i _mm_mullo_epi16(__m128i a, __m128i b) { return wasm_i16x8_mul(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_mulhi_epi16(__m128i a, __m128i b) {
  v128_t lo = wasm_i32x4_extmul_low_i16x8(a, b);
  v128_t hi = wasm_i32x4_extmul_high_i16x8(a, b);
  return wasm_i16x8_shuffle(lo, hi, 1, 3, 5, 7, 9, 11, 13, 15);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_mulhi_epu16(__m128i a, __m128i b) {
  v128_t lo = wasm_u32x4_extmul_low_u16x8(a, b);
  v128_t hi = wasm_u32x4_extmul_high_u16x8(a, b);
  return wasm_i16x8_shuffle(lo, hi, 1, 3, 5, 7, 9, 11, 13, 15);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_madd_epi16(__m128i a, __m128i b) {
  return wasm_i32x4_dot_i16x8(a, b);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_mul_epu32(__m128i a, __m128i b) {
  v128_t ae = wasm_i32x4_shuffle(a, a, 0, 2, 0, 2);
  v128_t be = wasm_i32x4_shuffle(b, b, 0, 2, 0, 2);
  return wasm_u64x2_extmul_low_u32x4(ae, be);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_sad_epu8(__m128i a, __m128i b) {
  v128_t d = wasm_i8x16_sub(wasm_u8x16_max(a, b), wasm_u8x16_min(a, b));
  v128_t s16 = wasm_u16x8_extadd_pairwise_u8x16(d);
  v128_t s32 = wasm_u32x4_extadd_pairwise_u16x8(s16);
  v128_t s32_hi = wasm_i32x4_shuffle(s32, s32, 1, 0, 3, 2);
  v128_t sum = wasm_i32x4_add(s32, s32_hi);
  return wasm_v128_and(sum, wasm_i64x2_const(0xffff, 0xffff));
}

static __inline__ __attribute__((always_inline)) __m128i _mm_packs_epi16(__m128i a, __m128i b) { return wasm_i8x16_narrow_i16x8(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_packus_epi16(__m128i a, __m128i b) { return wasm_u8x16_narrow_i16x8(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_packs_epi32(__m128i a, __m128i b) { return wasm_i16x8_narrow_i32x4(a, b); }

static __inline__ __attribute__((always_inline)) __m128i _mm_unpacklo_epi8(__m128i a, __m128i b) {
  return wasm_i8x16_shuffle(a, b, 0, 16, 1, 17, 2, 18, 3, 19, 4, 20, 5, 21, 6, 22, 7, 23);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_unpackhi_epi8(__m128i a, __m128i b) {
  return wasm_i8x16_shuffle(a, b, 8, 24, 9, 25, 10, 26, 11, 27, 12, 28, 13, 29, 14, 30, 15, 31);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_unpacklo_epi16(__m128i a, __m128i b) {
  return wasm_i16x8_shuffle(a, b, 0, 8, 1, 9, 2, 10, 3, 11);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_unpackhi_epi16(__m128i a, __m128i b) {
  return wasm_i16x8_shuffle(a, b, 4, 12, 5, 13, 6, 14, 7, 15);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_unpacklo_epi32(__m128i a, __m128i b) {
  return wasm_i32x4_shuffle(a, b, 0, 4, 1, 5);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_unpackhi_epi32(__m128i a, __m128i b) {
  return wasm_i32x4_shuffle(a, b, 2, 6, 3, 7);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_unpacklo_epi64(__m128i a, __m128i b) {
  return wasm_i64x2_shuffle(a, b, 0, 2);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_unpackhi_epi64(__m128i a, __m128i b) {
  return wasm_i64x2_shuffle(a, b, 1, 3);
}

#define _mm_insert_epi16(a, i, imm) wasm_i16x8_replace_lane((a), (imm) & 7, (short)(i))
#define _mm_shuffle_epi32(a, imm) \
  wasm_i32x4_shuffle((a), (a), ((imm) & 3), (((imm) >> 2) & 3), (((imm) >> 4) & 3), (((imm) >> 6) & 3))
#define _mm_shufflelo_epi16(a, imm) \
  wasm_i16x8_shuffle((a), (a), ((imm) & 3), (((imm) >> 2) & 3), (((imm) >> 4) & 3), (((imm) >> 6) & 3), 4, 5, 6, 7)
#define _mm_shufflehi_epi16(a, imm) \
  wasm_i16x8_shuffle((a), (a), 0, 1, 2, 3, 4 + ((imm) & 3), 4 + (((imm) >> 2) & 3), 4 + (((imm) >> 4) & 3), 4 + (((imm) >> 6) & 3))

static __inline__ __attribute__((always_inline)) __m128i _mm_slli_epi16(__m128i a, int count) {
  return ((uint32_t)count >= 16) ? wasm_i64x2_const(0, 0) : wasm_i16x8_shl(a, (uint32_t)count);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_srli_epi16(__m128i a, int count) {
  return ((uint32_t)count >= 16) ? wasm_i64x2_const(0, 0) : wasm_u16x8_shr(a, (uint32_t)count);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_srai_epi16(__m128i a, int count) {
  return wasm_i16x8_shr(a, ((uint32_t)count >= 16) ? 15u : (uint32_t)count);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_slli_epi32(__m128i a, int count) {
  return ((uint32_t)count >= 32) ? wasm_i64x2_const(0, 0) : wasm_i32x4_shl(a, (uint32_t)count);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_srli_epi32(__m128i a, int count) {
  return ((uint32_t)count >= 32) ? wasm_i64x2_const(0, 0) : wasm_u32x4_shr(a, (uint32_t)count);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_srai_epi32(__m128i a, int count) {
  return wasm_i32x4_shr(a, ((uint32_t)count >= 32) ? 31u : (uint32_t)count);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_slli_epi64(__m128i a, int count) {
  return ((uint32_t)count >= 64) ? wasm_i64x2_const(0, 0) : wasm_i64x2_shl(a, (uint32_t)count);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_srli_epi64(__m128i a, int count) {
  return ((uint32_t)count >= 64) ? wasm_i64x2_const(0, 0) : wasm_u64x2_shr(a, (uint32_t)count);
}

#define _WASM_BSL_LANE(k, n) (((k) < (n) || (n) >= 16) ? 0 : (16 + (k) - (n)))
#define _mm_slli_si128(a, n) ( \
  ((n) <= 0) ? (a) : \
  ((n) >= 16) ? wasm_i64x2_const(0, 0) : \
  wasm_i8x16_shuffle(wasm_i64x2_const(0, 0), (a), \
    _WASM_BSL_LANE(0, (n)),  _WASM_BSL_LANE(1, (n)),  _WASM_BSL_LANE(2, (n)),  _WASM_BSL_LANE(3, (n)), \
    _WASM_BSL_LANE(4, (n)),  _WASM_BSL_LANE(5, (n)),  _WASM_BSL_LANE(6, (n)),  _WASM_BSL_LANE(7, (n)), \
    _WASM_BSL_LANE(8, (n)),  _WASM_BSL_LANE(9, (n)),  _WASM_BSL_LANE(10, (n)), _WASM_BSL_LANE(11, (n)), \
    _WASM_BSL_LANE(12, (n)), _WASM_BSL_LANE(13, (n)), _WASM_BSL_LANE(14, (n)), _WASM_BSL_LANE(15, (n))) \
)

#define _WASM_BSR_LANE(k, n) (((n) >= 16 || (k) + (n) >= 16) ? 16 : ((k) + (n)))
#define _mm_srli_si128(a, n) ( \
  ((n) <= 0) ? (a) : \
  ((n) >= 16) ? wasm_i64x2_const(0, 0) : \
  wasm_i8x16_shuffle((a), wasm_i64x2_const(0, 0), \
    _WASM_BSR_LANE(0, (n)),  _WASM_BSR_LANE(1, (n)),  _WASM_BSR_LANE(2, (n)),  _WASM_BSR_LANE(3, (n)), \
    _WASM_BSR_LANE(4, (n)),  _WASM_BSR_LANE(5, (n)),  _WASM_BSR_LANE(6, (n)),  _WASM_BSR_LANE(7, (n)), \
    _WASM_BSR_LANE(8, (n)),  _WASM_BSR_LANE(9, (n)),  _WASM_BSR_LANE(10, (n)), _WASM_BSR_LANE(11, (n)), \
    _WASM_BSR_LANE(12, (n)), _WASM_BSR_LANE(13, (n)), _WASM_BSR_LANE(14, (n)), _WASM_BSR_LANE(15, (n))) \
)


static __inline__ __attribute__((always_inline)) __m128i _mm_max_epi16(__m128i a, __m128i b) { return wasm_i16x8_max(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_min_epi16(__m128i a, __m128i b) { return wasm_i16x8_min(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_cmplt_epi8(__m128i a, __m128i b) { return wasm_i8x16_lt(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_cmplt_epi16(__m128i a, __m128i b) { return wasm_i16x8_lt(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_cmplt_epi32(__m128i a, __m128i b) { return wasm_i32x4_lt(a, b); }
static __inline__ __attribute__((always_inline)) __m128i _mm_set_epi8(
    char e15, char e14, char e13, char e12, char e11, char e10, char e9, char e8,
    char e7, char e6, char e5, char e4, char e3, char e2, char e1, char e0) {
  return wasm_i8x16_make(e0, e1, e2, e3, e4, e5, e6, e7, e8, e9, e10, e11, e12, e13, e14, e15);
}
static __inline__ __attribute__((always_inline)) __m128i _mm_set1_epi64x(long long a) { return wasm_i64x2_splat(a); }
static __inline__ __attribute__((always_inline)) __m128i _mm_set_epi64x(long long e1, long long e0) { return wasm_i64x2_make(e0, e1); }
static __inline__ __attribute__((always_inline)) __m128i _mm_cvtsi64_si128(long long a) { return wasm_i64x2_make(a, 0); }
static __inline__ __attribute__((always_inline)) long long _mm_cvtsi128_si64(__m128i a) { return wasm_i64x2_extract_lane(a, 0); }
static __inline__ __attribute__((always_inline)) __m128i _mm_avg_epu16(__m128i a, __m128i b) { return wasm_u16x8_avgr(a, b); }
#define _mm_extract_epi16(a, imm) ((int)(uint16_t)wasm_u16x8_extract_lane((a), (imm) & 7))

#endif
