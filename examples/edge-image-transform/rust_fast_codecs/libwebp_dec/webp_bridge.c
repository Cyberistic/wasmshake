#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include "src/webp/decode.h"
#include "src/webp/encode.h"

static void init_webp_enc_config(WebPConfig* cfg, float quality, int method, int lossless) {
  WebPConfigInit(cfg);
  if (quality < 0.0f) quality = 0.0f;
  if (quality > 100.0f) quality = 100.0f;
  if (method < 0) method = 0;
  if (method > 6) method = 6;
  cfg->quality = quality;
  cfg->method = method;
  cfg->lossless = lossless ? 1 : 0;
  cfg->sns_strength = 50;
  cfg->filter_strength = 60;
  cfg->filter_sharpness = 0;
  cfg->filter_type = 1;
  cfg->segments = 4;
  cfg->pass = 1;
  cfg->alpha_compression = 1;
  cfg->alpha_filtering = 1;
  cfg->alpha_quality = 100;
  cfg->thread_level = 0;
  cfg->use_sharp_yuv = 0;
}

void webp_free_buf(uint8_t* ptr) {
  if (ptr != NULL) {
    WebPFree(ptr);
  }
}

int webp_decode_rgba_configured(const uint8_t* data, size_t data_size,
                                uint8_t* out_rgba, size_t out_size, int out_stride,
                                int use_crop, int cx, int cy, int cw, int ch,
                                int use_scale, int sw, int sh) {
  WebPDecoderConfig config;
  if (!WebPInitDecoderConfig(&config)) return 0;
  config.output.colorspace = MODE_RGBA;
  config.output.u.RGBA.rgba = out_rgba;
  config.output.u.RGBA.size = out_size;
  config.output.u.RGBA.stride = out_stride;
  config.output.is_external_memory = 1;
  if (use_crop) {
    config.options.use_cropping = 1;
    config.options.crop_left = cx;
    config.options.crop_top = cy;
    config.options.crop_width = cw;
    config.options.crop_height = ch;
  }
  if (use_scale) {
    config.options.use_scaling = 1;
    config.options.scaled_width = sw;
    config.options.scaled_height = sh;
  }
  VP8StatusCode status = WebPDecode(data, data_size, &config);
  WebPFreeDecBuffer(&config.output);
  return (status == VP8_STATUS_OK) ? 1 : 0;
}

int webp_encode_rgba_configured(const uint8_t* rgba, int width, int height,
                                int is_opaque, float quality, int method, int lossless,
                                uint8_t** out_buf, size_t* out_len) {
  WebPConfig cfg;
  init_webp_enc_config(&cfg, quality, method, lossless);
  if (!WebPValidateConfig(&cfg)) return 0;

  WebPPicture pic;
  if (!WebPPictureInit(&pic)) return 0;
  pic.width = width;
  pic.height = height;
  pic.use_argb = lossless ? 1 : 0;

  int import_ok;
  if (is_opaque && !lossless) {
    import_ok = WebPPictureImportRGBX(&pic, rgba, width * 4);
  } else {
    import_ok = WebPPictureImportRGBA(&pic, rgba, width * 4);
  }
  if (!import_ok) {
    WebPPictureFree(&pic);
    return 0;
  }

  WebPMemoryWriter wrt;
  WebPMemoryWriterInit(&wrt);
  pic.writer = WebPMemoryWrite;
  pic.custom_ptr = &wrt;

  int ok = WebPEncode(&cfg, &pic);
  WebPPictureFree(&pic);
  if (!ok) {
    WebPMemoryWriterClear(&wrt);
    return 0;
  }
  *out_buf = wrt.mem;
  *out_len = wrt.size;
  return 1;
}

int webp_encode_yuv420_configured(uint8_t* y, int y_stride,
                                  uint8_t* u, uint8_t* v, int uv_stride,
                                  int width, int height,
                                  float quality, int method,
                                  uint8_t** out_buf, size_t* out_len) {
  WebPConfig cfg;
  init_webp_enc_config(&cfg, quality, method, 0);
  if (!WebPValidateConfig(&cfg)) return 0;

  WebPPicture pic;
  if (!WebPPictureInit(&pic)) return 0;
  pic.width = width;
  pic.height = height;
  pic.use_argb = 0;
  pic.colorspace = WEBP_YUV420;
  pic.y = y;
  pic.y_stride = y_stride;
  pic.u = u;
  pic.v = v;
  pic.uv_stride = uv_stride;

  WebPMemoryWriter wrt;
  WebPMemoryWriterInit(&wrt);
  pic.writer = WebPMemoryWrite;
  pic.custom_ptr = &wrt;

  int ok = WebPEncode(&cfg, &pic);
  if (!ok) {
    WebPMemoryWriterClear(&wrt);
    return 0;
  }
  *out_buf = wrt.mem;
  *out_len = wrt.size;
  return 1;
}

// Zero-copy planar YUV420/YUVA420 WebP -> WebP transcode (eliminates YUV->RGBA->YUV + JS copy!).
int webp_transcode_yuv_configured(const uint8_t* data, size_t data_size,
                                  int use_crop, int cx, int cy, int cw, int ch,
                                  int use_scale, int sw, int sh,
                                  float quality, int method,
                                  uint8_t** out_buf, size_t* out_len,
                                  int* orig_w, int* orig_h,
                                  int* final_w, int* final_h) {
  WebPBitstreamFeatures feat;
  if (WebPGetFeatures(data, data_size, &feat) != VP8_STATUS_OK) return 0;
  if (feat.width <= 0 || feat.height <= 0) return 0;

  int base_w = use_crop ? cw : feat.width;
  int base_h = use_crop ? ch : feat.height;
  int ow = use_scale ? sw : base_w;
  int oh = use_scale ? sh : base_h;
  if (ow <= 0 || oh <= 0) return 0;

  // Guard against DoS / excessive memory
  if ((uint64_t)feat.width * (uint64_t)feat.height > 20000000ULL) return 0;
  if ((uint64_t)ow * (uint64_t)oh > 20000000ULL) return 0;

  int has_alpha = feat.has_alpha ? 1 : 0;
  int uvw = (ow + 1) >> 1;
  int uvh = (oh + 1) >> 1;
  size_t y_size = (size_t)ow * (size_t)oh;
  size_t uv_size = (size_t)uvw * (size_t)uvh;

  uint8_t* y = (uint8_t*)malloc(y_size);
  uint8_t* u = (uint8_t*)malloc(uv_size);
  uint8_t* v = (uint8_t*)malloc(uv_size);
  uint8_t* a = has_alpha ? (uint8_t*)malloc(y_size) : NULL;
  if (!y || !u || !v || (has_alpha && !a)) {
    free(y); free(u); free(v); free(a);
    return 0;
  }

  WebPDecoderConfig dcfg;
  if (!WebPInitDecoderConfig(&dcfg)) {
    free(y); free(u); free(v); free(a);
    return 0;
  }
  if (use_crop) {
    dcfg.options.use_cropping = 1;
    dcfg.options.crop_left = cx;
    dcfg.options.crop_top = cy;
    dcfg.options.crop_width = cw;
    dcfg.options.crop_height = ch;
  }
  if (use_scale) {
    dcfg.options.use_scaling = 1;
    dcfg.options.scaled_width = ow;
    dcfg.options.scaled_height = oh;
  }
  dcfg.output.colorspace = has_alpha ? MODE_YUVA : MODE_YUV;
  dcfg.output.u.YUVA.y = y;
  dcfg.output.u.YUVA.y_stride = ow;
  dcfg.output.u.YUVA.y_size = y_size;
  dcfg.output.u.YUVA.u = u;
  dcfg.output.u.YUVA.u_stride = uvw;
  dcfg.output.u.YUVA.u_size = uv_size;
  dcfg.output.u.YUVA.v = v;
  dcfg.output.u.YUVA.v_stride = uvw;
  dcfg.output.u.YUVA.v_size = uv_size;
  if (has_alpha) {
    dcfg.output.u.YUVA.a = a;
    dcfg.output.u.YUVA.a_stride = ow;
    dcfg.output.u.YUVA.a_size = y_size;
  }
  dcfg.output.is_external_memory = 1;

  VP8StatusCode st = WebPDecode(data, data_size, &dcfg);
  WebPFreeDecBuffer(&dcfg.output);
  if (st != VP8_STATUS_OK) {
    free(y); free(u); free(v); free(a);
    return 0;
  }

  WebPConfig ecfg;
  init_webp_enc_config(&ecfg, quality, method, 0);
  if (!WebPValidateConfig(&ecfg)) {
    free(y); free(u); free(v); free(a);
    return 0;
  }

  WebPPicture pic;
  if (!WebPPictureInit(&pic)) {
    free(y); free(u); free(v); free(a);
    return 0;
  }
  pic.width = ow;
  pic.height = oh;
  pic.use_argb = 0;
  pic.colorspace = has_alpha ? WEBP_YUV420A : WEBP_YUV420;
  pic.y = y;
  pic.y_stride = ow;
  pic.u = u;
  pic.v = v;
  pic.uv_stride = uvw;
  if (has_alpha) {
    pic.a = a;
    pic.a_stride = ow;
  }

  WebPMemoryWriter wrt;
  WebPMemoryWriterInit(&wrt);
  pic.writer = WebPMemoryWrite;
  pic.custom_ptr = &wrt;

  int ok = WebPEncode(&ecfg, &pic);
  free(y);
  free(u);
  free(v);
  free(a);
  if (!ok) {
    WebPMemoryWriterClear(&wrt);
    return 0;
  }

  *out_buf = wrt.mem;
  *out_len = wrt.size;
  *orig_w = feat.width;
  *orig_h = feat.height;
  *final_w = ow;
  *final_h = oh;
  return 1;
}
