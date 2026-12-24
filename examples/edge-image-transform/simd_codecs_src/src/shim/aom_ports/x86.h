#ifndef AOM_AOM_PORTS_X86_H_
#define AOM_AOM_PORTS_X86_H_

#include <stdint.h>
#include "config/aom_config.h"

#ifdef __cplusplus
extern "C" {
#endif

#define HAS_MMX 0x01
#define HAS_SSE 0x02
#define HAS_SSE2 0x04
#define HAS_SSE3 0x08
#define HAS_SSSE3 0x10
#define HAS_SSE4_1 0x20
#define HAS_AVX 0x40
#define HAS_AVX2 0x80
#define HAS_SSE4_2 0x100

static inline int x86_simd_caps(void) {
  return HAS_SSE | HAS_SSE2 | HAS_SSE3 | HAS_SSSE3 | HAS_SSE4_1;
}

static inline unsigned int x86_readtsc(void) { return 0; }
static inline uint64_t x86_readtsc64(void) { return 0; }
static inline unsigned int x86_readtscp(void) { return 0; }
static inline unsigned int x86_tsc_start(void) { return 0; }
static inline unsigned int x86_tsc_end(void) { return 0; }
#define x86_pause_hint() ((void)0)
static inline unsigned int x87_set_double_precision(void) { return 0; }
static inline void x87_set_control_word(unsigned int mode) { (void)mode; }
static inline unsigned int x87_get_control_word(void) { return 0; }

#ifdef __cplusplus
}
#endif

#endif  // AOM_AOM_PORTS_X86_H_
