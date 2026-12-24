#ifndef SIMPLE_AVIF_MUX_H
#define SIMPLE_AVIF_MUX_H

#include <stdint.h>
#include <stddef.h>
#include <string.h>

typedef struct {
  uint8_t *data;
  size_t len;
  size_t cap;
} AvifBuf;

static inline void ab_u8(AvifBuf *b, uint8_t v) {
  if (b->len < b->cap) b->data[b->len] = v;
  b->len++;
}
static inline void ab_u16(AvifBuf *b, uint16_t v) {
  ab_u8(b, (uint8_t)(v >> 8));
  ab_u8(b, (uint8_t)(v & 0xff));
}
static inline void ab_u32(AvifBuf *b, uint32_t v) {
  ab_u8(b, (uint8_t)(v >> 24));
  ab_u8(b, (uint8_t)((v >> 16) & 0xff));
  ab_u8(b, (uint8_t)((v >> 8) & 0xff));
  ab_u8(b, (uint8_t)(v & 0xff));
}
static inline void ab_bytes(AvifBuf *b, const void *p, size_t n) {
  if (b->len + n <= b->cap) memcpy(b->data + b->len, p, n);
  b->len += n;
}
static inline void ab_tag(AvifBuf *b, const char tag[4]) {
  ab_bytes(b, tag, 4);
}
static inline size_t ab_box_begin(AvifBuf *b, const char tag[4]) {
  size_t pos = b->len;
  ab_u32(b, 0);
  ab_tag(b, tag);
  return pos;
}
static inline void ab_box_end(AvifBuf *b, size_t pos) {
  uint32_t sz = (uint32_t)(b->len - pos);
  if (pos + 4 <= b->cap) {
    b->data[pos + 0] = (uint8_t)(sz >> 24);
    b->data[pos + 1] = (uint8_t)((sz >> 16) & 0xff);
    b->data[pos + 2] = (uint8_t)((sz >> 8) & 0xff);
    b->data[pos + 3] = (uint8_t)(sz & 0xff);
  }
}

// Parse seq_profile, seq_level_idx_0, seq_tier_0 from AV1 Sequence Header OBU if present
static inline void parse_av1_seq_hdr(const uint8_t *obu, size_t len, uint8_t *profile, uint8_t *level, uint8_t *tier) {
  *profile = 0; *level = 4; *tier = 0;
  size_t i = 0;
  while (i < len) {
    uint8_t hdr = obu[i++];
    uint8_t obu_type = (hdr >> 3) & 0x0f;
    int has_ext = (hdr >> 2) & 1;
    int has_size = (hdr >> 1) & 1;
    if (has_ext && i < len) i++;
    size_t sz = 0;
    if (has_size) {
      int shift = 0;
      while (i < len) {
        uint8_t byte = obu[i++];
        sz |= (size_t)(byte & 0x7f) << shift;
        shift += 7;
        if (!(byte & 0x80)) break;
      }
    } else {
      sz = len - i;
    }
    if (obu_type == 1 && i + 2 <= len) { // OBU_SEQUENCE_HEADER
      uint8_t b0 = obu[i];
      uint8_t b1 = obu[i + 1];
      *profile = (b0 >> 5) & 7;
      int reduced = (b0 >> 3) & 1;
      if (reduced) {
        *level = (uint8_t)(((b0 & 7) << 2) | ((b1 >> 6) & 3));
        *tier = 0;
      } else {
        // full header: skip timing/decoder_model/etc. default to level 4 tier 0
        *level = 4;
        *tier = 0;
      }
      return;
    }
    i += sz;
  }
}

// Spec-compliant MIAF / AVIF 1.0 still-image container for 8-bit 4:2:0 (optional alpha item)
static inline size_t mux_avif_single(
    uint8_t *out, size_t out_cap,
    const uint8_t *color_obu, size_t color_len,
    const uint8_t *alpha_obu, size_t alpha_len,
    uint32_t width, uint32_t height,
    uint8_t chroma_subsampling_x, uint8_t chroma_subsampling_y,
    uint8_t color_primaries, uint8_t transfer_chars, uint8_t matrix_coeffs, uint8_t full_range)
{
  AvifBuf b = { out, 0, out_cap };
  int has_alpha = (alpha_obu != NULL && alpha_len > 0);
  uint8_t prof = 0, lvl = 4, tier = 0;
  parse_av1_seq_hdr(color_obu, color_len, &prof, &lvl, &tier);

  // 1. ftyp box
  size_t ftyp = ab_box_begin(&b, "ftyp");
  ab_tag(&b, "avif");
  ab_u32(&b, 0);
  ab_tag(&b, "avif");
  ab_tag(&b, "mif1");
  ab_tag(&b, "miaf");
  ab_tag(&b, "MA1B");
  ab_box_end(&b, ftyp);

  // 2. meta box (FullBox version=0 flags=0)
  size_t meta = ab_box_begin(&b, "meta");
  ab_u32(&b, 0);

  // 2a. hdlr
  size_t hdlr = ab_box_begin(&b, "hdlr");
  ab_u32(&b, 0); // version+flags
  ab_u32(&b, 0); // pre_defined
  ab_tag(&b, "pict");
  ab_u32(&b, 0); ab_u32(&b, 0); ab_u32(&b, 0);
  ab_u8(&b, 0); // name ""
  ab_box_end(&b, hdlr);

  // 2b. pitm (primary item = 1)
  size_t pitm = ab_box_begin(&b, "pitm");
  ab_u32(&b, 0);
  ab_u16(&b, 1);
  ab_box_end(&b, pitm);

  // 2c. iloc (version=0, offset_size=4, length_size=4, base_offset_size=0, reserved=0)
  size_t iloc = ab_box_begin(&b, "iloc");
  ab_u32(&b, 0);
  ab_u8(&b, 0x44); // offset_size=4, length_size=4
  ab_u8(&b, 0x00); // base_offset_size=0
  ab_u16(&b, has_alpha ? 2 : 1);
  // item 1 (color)
  ab_u16(&b, 1); // item_ID
  ab_u16(&b, 0); // data_reference_index
  ab_u16(&b, 1); // extent_count
  size_t color_off_pos = b.len;
  ab_u32(&b, 0); // patched after mdat header
  ab_u32(&b, (uint32_t)color_len);
  size_t alpha_off_pos = 0;
  if (has_alpha) {
    ab_u16(&b, 2);
    ab_u16(&b, 0);
    ab_u16(&b, 1);
    alpha_off_pos = b.len;
    ab_u32(&b, 0);
    ab_u32(&b, (uint32_t)alpha_len);
  }
  ab_box_end(&b, iloc);

  // 2d. iinf
  size_t iinf = ab_box_begin(&b, "iinf");
  ab_u32(&b, 0);
  ab_u16(&b, has_alpha ? 2 : 1);
  // infe 1 (color)
  size_t infe1 = ab_box_begin(&b, "infe");
  ab_u32(&b, 0x02000000); // version=2, flags=0
  ab_u16(&b, 1);
  ab_u16(&b, 0);
  ab_tag(&b, "av01");
  ab_bytes(&b, "Color\0", 6);
  ab_box_end(&b, infe1);
  if (has_alpha) {
    size_t infe2 = ab_box_begin(&b, "infe");
    ab_u32(&b, 0x02000001); // version=2, flags=1 (hidden)
    ab_u16(&b, 2);
    ab_u16(&b, 0);
    ab_tag(&b, "av01");
    ab_bytes(&b, "Alpha\0", 6);
    ab_box_end(&b, infe2);
  }
  ab_box_end(&b, iinf);

  // 2e. iref (if alpha: auxl from 2 -> 1)
  if (has_alpha) {
    size_t iref = ab_box_begin(&b, "iref");
    ab_u32(&b, 0);
    size_t auxl = ab_box_begin(&b, "auxl");
    ab_u16(&b, 2);
    ab_u16(&b, 1);
    ab_u16(&b, 1);
    ab_box_end(&b, auxl);
    ab_box_end(&b, iref);
  }

  // 2f. iprp -> ipco + ipma
  size_t iprp = ab_box_begin(&b, "iprp");
  size_t ipco = ab_box_begin(&b, "ipco");

  // prop 1: ispe
  size_t ispe = ab_box_begin(&b, "ispe");
  ab_u32(&b, 0);
  ab_u32(&b, width);
  ab_u32(&b, height);
  ab_box_end(&b, ispe);

  // prop 2: pixi (color: 3 channels, 8 bits)
  size_t pixi = ab_box_begin(&b, "pixi");
  ab_u32(&b, 0);
  ab_u8(&b, 3); ab_u8(&b, 8); ab_u8(&b, 8); ab_u8(&b, 8);
  ab_box_end(&b, pixi);

  // prop 3: av1C (color)
  size_t av1c = ab_box_begin(&b, "av1C");
  ab_u8(&b, 0x81); // marker=1, version=1
  ab_u8(&b, (uint8_t)((prof << 5) | (lvl & 0x1f)));
  ab_u8(&b, (uint8_t)((tier << 7) | (0 << 6) | (0 << 5) | (0 << 4) |
                      ((chroma_subsampling_x & 1) << 3) | ((chroma_subsampling_y & 1) << 2) | 0));
  ab_u8(&b, 0x00);
  ab_box_end(&b, av1c);

  // prop 4: colr (nclx)
  size_t colr = ab_box_begin(&b, "colr");
  ab_tag(&b, "nclx");
  ab_u16(&b, color_primaries);
  ab_u16(&b, transfer_chars);
  ab_u16(&b, matrix_coeffs);
  ab_u8(&b, full_range ? 0x80 : 0x00);
  ab_box_end(&b, colr);

  if (has_alpha) {
    // prop 5: auxC (alpha)
    size_t auxc = ab_box_begin(&b, "auxC");
    ab_u32(&b, 0);
    const char *urn = "urn:mpeg:mpegB:cicp:systems:auxiliary:alpha";
    ab_bytes(&b, urn, strlen(urn) + 1);
    ab_box_end(&b, auxc);

    // prop 6: pixi (alpha: 1 channel, 8 bits)
    size_t pixia = ab_box_begin(&b, "pixi");
    ab_u32(&b, 0);
    ab_u8(&b, 1); ab_u8(&b, 8);
    ab_box_end(&b, pixia);

    // prop 7: av1C (alpha monochrome)
    uint8_t aprof = 0, alvl = 4, atier = 0;
    parse_av1_seq_hdr(alpha_obu, alpha_len, &aprof, &alvl, &atier);
    size_t av1ca = ab_box_begin(&b, "av1C");
    ab_u8(&b, 0x81);
    ab_u8(&b, (uint8_t)((aprof << 5) | (alvl & 0x1f)));
    ab_u8(&b, (uint8_t)((atier << 7) | (1 << 4) | (1 << 3) | (1 << 2))); // monochrome=1, sub_x=1, sub_y=1
    ab_u8(&b, 0x00);
    ab_box_end(&b, av1ca);
  }

  ab_box_end(&b, ipco);

  // ipma
  size_t ipma = ab_box_begin(&b, "ipma");
  ab_u32(&b, 0);
  ab_u32(&b, has_alpha ? 2 : 1);
  // item 1 -> props 1(ispe,non-ess), 2(pixi,non-ess), 3(av1C,ess), 4(colr,non-ess)
  ab_u16(&b, 1);
  ab_u8(&b, 4);
  ab_u8(&b, 1);        // ispe
  ab_u8(&b, 2);        // pixi
  ab_u8(&b, 0x80 | 3); // av1C (essential)
  ab_u8(&b, 4);        // colr
  if (has_alpha) {
    ab_u16(&b, 2);
    ab_u8(&b, 4);
    ab_u8(&b, 1);        // ispe
    ab_u8(&b, 0x80 | 5); // auxC (essential)
    ab_u8(&b, 6);        // pixi (alpha)
    ab_u8(&b, 0x80 | 7); // av1C (alpha, essential)
  }
  ab_box_end(&b, ipma);

  ab_box_end(&b, iprp);
  ab_box_end(&b, meta);

  // 3. mdat box
  size_t mdat = ab_box_begin(&b, "mdat");
  uint32_t color_off = (uint32_t)b.len;
  ab_bytes(&b, color_obu, color_len);
  uint32_t alpha_off = (uint32_t)b.len;
  if (has_alpha) ab_bytes(&b, alpha_obu, alpha_len);
  ab_box_end(&b, mdat);

  // Patch iloc offsets
  if (color_off_pos + 4 <= b.cap) {
    b.data[color_off_pos + 0] = (uint8_t)(color_off >> 24);
    b.data[color_off_pos + 1] = (uint8_t)((color_off >> 16) & 0xff);
    b.data[color_off_pos + 2] = (uint8_t)((color_off >> 8) & 0xff);
    b.data[color_off_pos + 3] = (uint8_t)(color_off & 0xff);
  }
  if (has_alpha && alpha_off_pos + 4 <= b.cap) {
    b.data[alpha_off_pos + 0] = (uint8_t)(alpha_off >> 24);
    b.data[alpha_off_pos + 1] = (uint8_t)((alpha_off >> 16) & 0xff);
    b.data[alpha_off_pos + 2] = (uint8_t)((alpha_off >> 8) & 0xff);
    b.data[alpha_off_pos + 3] = (uint8_t)(alpha_off & 0xff);
  }
  return b.len;
}

#endif
