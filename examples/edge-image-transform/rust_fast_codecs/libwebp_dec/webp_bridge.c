#include <stdint.h>
#include <stddef.h>
#include "src/webp/decode.h"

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
