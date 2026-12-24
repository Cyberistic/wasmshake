#include <stddef.h>
#include <stdint.h>
#include "sharpyuv/sharpyuv.h"
#include "sharpyuv/sharpyuv_csp.h"
#include "src/dsp/cpu.h"

// Freestanding math functions for libwebp encoder quantizer/gamma tables (zero libc imports).
double fabs(double x) { return __builtin_fabs(x); }
double sqrt(double x) { return __builtin_sqrt(x); }
double floor(double x) { return __builtin_floor(x); }
double ceil(double x) { return __builtin_ceil(x); }

// ln(x) via IEEE-754 range reduction x = m * 2^e, m in [sqrt(0.5), sqrt(2)], artanh series.
double log(double x) {
  if (x <= 0.0) return -1e300;
  union { double d; uint64_t u; } v;
  v.d = x;
  int e = (int)((v.u >> 52) & 0x7ff) - 1023;
  v.u = (v.u & 0x000fffffffffffffULL) | 0x3ff0000000000000ULL;
  double m = v.d;
  if (m > 1.4142135623730951) { m *= 0.5; e += 1; }
  double t = (m - 1.0) / (m + 1.0);
  double t2 = t * t;
  double s = t * (2.0 + t2 * (2.0 / 3.0 + t2 * (2.0 / 5.0 + t2 * (2.0 / 7.0 +
             t2 * (2.0 / 9.0 + t2 * (2.0 / 11.0 + t2 * (2.0 / 13.0)))))));
  return s + (double)e * 0.693147180559945309417;
}

double log10(double x) {
  return log(x) * 0.434294481903251827651;
}

static double exp_d(double x) {
  if (x < -700.0) return 0.0;
  if (x > 700.0) return 1e300;
  double k_d = floor(x * 1.44269504088896340736 + 0.5);
  int k = (int)k_d;
  double r = x - k_d * 0.693147180559945309417;
  double p = 1.0 + r * (1.0 + r * (0.5 + r * (1.0 / 6.0 + r * (1.0 / 24.0 +
             r * (1.0 / 120.0 + r * (1.0 / 720.0 + r * (1.0 / 5040.0 +
             r * (1.0 / 40320.0))))))));
  union { double d; uint64_t u; } sc;
  sc.u = (uint64_t)(k + 1023) << 52;
  return p * sc.d;
}

double pow(double x, double y) {
  if (y == 0.0) return 1.0;
  if (x <= 0.0) return 0.0;
  return exp_d(y * log(x));
}

// Freestanding heapsort for qsort (O(n log n) worst-case, zero recursion).
static void swap_bytes(uint8_t* a, uint8_t* b, size_t sz) {
  for (size_t i = 0; i < sz; ++i) {
    uint8_t t = a[i];
    a[i] = b[i];
    b[i] = t;
  }
}

void qsort(void* base, size_t nmemb, size_t size,
           int (*compar)(const void*, const void*)) {
  if (nmemb < 2 || size == 0) return;
  uint8_t* arr = (uint8_t*)base;
  for (size_t start = nmemb / 2; start > 0;) {
    --start;
    size_t root = start;
    while (root * 2 + 1 < nmemb) {
      size_t child = root * 2 + 1;
      if (child + 1 < nmemb &&
          compar(arr + child * size, arr + (child + 1) * size) < 0) {
        ++child;
      }
      if (compar(arr + root * size, arr + child * size) < 0) {
        swap_bytes(arr + root * size, arr + child * size, size);
        root = child;
      } else {
        break;
      }
    }
  }
  for (size_t end = nmemb - 1; end > 0; --end) {
    swap_bytes(arr, arr + end * size, size);
    size_t root = 0;
    while (root * 2 + 1 < end) {
      size_t child = root * 2 + 1;
      if (child + 1 < end &&
          compar(arr + child * size, arr + (child + 1) * size) < 0) {
        ++child;
      }
      if (compar(arr + root * size, arr + child * size) < 0) {
        swap_bytes(arr + root * size, arr + child * size, size);
        root = child;
      } else {
        break;
      }
    }
  }
}

// SharpYuv stubs (use_sharp_yuv is disabled; fast YUV420 path is used).
void SharpYuvInit(VP8CPUInfo cpu_info_func) { (void)cpu_info_func; }
const SharpYuvConversionMatrix* SharpYuvGetConversionMatrix(
    SharpYuvMatrixType matrix_type) {
  (void)matrix_type;
  return NULL;
}
int SharpYuvConvert(const void* r_ptr, const void* g_ptr, const void* b_ptr,
                    int rgb_step, int rgb_stride, int rgb_bit_depth,
                    void* y_ptr, int y_stride,
                    void* u_ptr, int u_stride,
                    void* v_ptr, int v_stride,
                    int yuv_bit_depth, int width, int height,
                    const SharpYuvConversionMatrix* yuv_matrix) {
  (void)r_ptr; (void)g_ptr; (void)b_ptr;
  (void)rgb_step; (void)rgb_stride; (void)rgb_bit_depth;
  (void)y_ptr; (void)y_stride; (void)u_ptr; (void)u_stride;
  (void)v_ptr; (void)v_stride; (void)yuv_bit_depth;
  (void)width; (void)height; (void)yuv_matrix;
  return 0;
}
