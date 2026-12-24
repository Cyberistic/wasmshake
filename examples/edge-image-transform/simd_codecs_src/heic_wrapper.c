#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include "libheif/heif.h"

static uint8_t *g_rgba = NULL;
static uint32_t g_w = 0, g_h = 0;

__attribute__((export_name("alloc"))) void *ws_alloc(size_t n) { return n ? malloc(n) : NULL; }
__attribute__((export_name("dealloc"))) void ws_dealloc(void *p, size_t n) { (void)n; free(p); }
__attribute__((export_name("out_ptr"))) const uint8_t *ws_out_ptr(void) { return g_rgba; }
__attribute__((export_name("out_width"))) uint32_t ws_out_width(void) { return g_w; }
__attribute__((export_name("out_height"))) uint32_t ws_out_height(void) { return g_h; }
__attribute__((export_name("release_output"))) void ws_release(void) { free(g_rgba); g_rgba = NULL; g_w = g_h = 0; }

__attribute__((export_name("heic_decode")))
uint32_t ws_heic_decode(const uint8_t *data, size_t len) {
  ws_release();
  struct heif_context *ctx = heif_context_alloc();
  if (!ctx) return 0;
  heif_context_set_max_decoding_threads(ctx, 0);
  struct heif_error err = heif_context_read_from_memory_without_copy(ctx, data, len, NULL);
  if (err.code != heif_error_Ok) { heif_context_free(ctx); return 0; }
  struct heif_image_handle *handle = NULL;
  err = heif_context_get_primary_image_handle(ctx, &handle);
  if (err.code != heif_error_Ok || !handle) { heif_context_free(ctx); return 0; }
  struct heif_image *img = NULL;
  err = heif_decode_image(handle, &img, heif_colorspace_RGB, heif_chroma_interleaved_RGBA, NULL);
  if (err.code != heif_error_Ok || !img) {
    heif_image_handle_release(handle);
    heif_context_free(ctx);
    return 0;
  }
  int w = heif_image_get_width(img, heif_channel_interleaved);
  int h = heif_image_get_height(img, heif_channel_interleaved);
  int stride = 0;
  const uint8_t *plane = heif_image_get_plane_readonly(img, heif_channel_interleaved, &stride);
  if (plane && w > 0 && h > 0) {
    g_rgba = (uint8_t *)malloc((size_t)w * (size_t)h * 4);
    if (g_rgba) {
      for (int y = 0; y < h; ++y) {
        memcpy(g_rgba + (size_t)y * (size_t)w * 4, plane + (size_t)y * (size_t)stride, (size_t)w * 4);
      }
      g_w = (uint32_t)w;
      g_h = (uint32_t)h;
    }
  }
  heif_image_release(img);
  heif_image_handle_release(handle);
  heif_context_free(ctx);
  return g_rgba ? 1 : 0;
}
