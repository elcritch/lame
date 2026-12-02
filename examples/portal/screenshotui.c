#include "screenshotui.h"

#include <limits.h>
#include <pango/pangoft2.h>
#include <png.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { PanelMargin = 12, ButtonWidth = 76, ButtonTop = 78, ButtonHeight = 29 };
static const uint32_t background = 0xff1a2130, accent = 0xff478ff0;
static const uint32_t button_background = 0xff303d52, light = 0xffffffff;
static const uint32_t muted = 0xffdbe3f0;

static void fill(uint32_t *pixels, int stride, int x, int y, int width, int height,
                 uint32_t color) {
  for (int row = y; row < y + height; ++row)
    for (int column = x; column < x + width; ++column)
      pixels[(size_t)row * stride + column] = color;
}

static uint32_t blend(uint32_t background, uint32_t foreground, unsigned coverage) {
  uint32_t pixel = 0xff000000;
  for (int shift = 0; shift < 24; shift += 8) {
    unsigned src = (foreground >> shift) & 255;
    unsigned dst = (background >> shift) & 255;
    pixel |= ((src * coverage + dst * (255 - coverage) + 127) / 255) << shift;
  }
  return pixel;
}

static int text(uint32_t *pixels, FT_Bitmap *mask, PangoLayout *layout,
                int x, int baseline, int available,
                int centered, uint32_t color, const char *label) {
  int width = mask->pitch;
  int height = mask->rows;
  pango_layout_set_width(layout, available * PANGO_SCALE);
  pango_layout_set_text(layout, label, -1);
  PangoRectangle ink, logical;
  pango_layout_get_pixel_extents(layout, &ink, &logical);
  if (centered)
    x += (available - logical.width) / 2;
  int y = baseline - PANGO_PIXELS(pango_layout_get_baseline(layout));
  memset(mask->buffer, 0, (size_t)mask->pitch * mask->rows);
  pango_ft2_render_layout(mask, layout, x, y);
  for (int row = MAX(0, y + ink.y); row < MIN(height, y + ink.y + ink.height); ++row) {
    for (int column = MAX(0, x + ink.x);
         column < MIN(width, x + ink.x + ink.width); ++column) {
      size_t offset = (size_t)row * width + column;
      unsigned coverage = mask->buffer[offset];
      if (coverage)
        pixels[offset] = blend(pixels[offset], color, coverage);
    }
  }
  return logical.width;
}

static void requester_name(char *name, const char *app_id) {
  // Bound layout input and keep line breaks and directional controls out of the label.
  for (int i = 0; i < 128 && *app_id; ++i) {
    gunichar c = g_utf8_get_char_validated(app_id, -1);
    if (c == (gunichar)-1 || c == (gunichar)-2) {
      c = 0xfffd;
      ++app_id;
    } else {
      app_id = g_utf8_next_char(app_id);
      GUnicodeType type = g_unichar_type(c);
      if (type == G_UNICODE_CONTROL || type == G_UNICODE_LINE_SEPARATOR ||
          type == G_UNICODE_PARAGRAPH_SEPARATOR ||
          (type == G_UNICODE_FORMAT && c != 0x200c && c != 0x200d))
        c = '?';
    }
    name += g_unichar_to_utf8(c, name);
  }
  if (*app_id)
    name += g_unichar_to_utf8(0x2026, name);
  *name = '\0';
}

static void button(uint32_t *pixels, FT_Bitmap *mask, PangoLayout *layout,
                   int x, const char *label, uint32_t color) {
  fill(pixels, mask->pitch, x, ButtonTop, ButtonWidth, ButtonHeight, color);
  text(pixels, mask, layout, x, ButtonTop + 19, ButtonWidth,
       1, light, label);
}

int lame_screenshot_panel(uint32_t *pixels, int width, int height,
                          const char *title, const char *instructions,
                          const char *requester, const char *primary, const char *secondary) {
  if (!pixels || width < 260 || width > INT_MAX / PANGO_SCALE ||
      height < ButtonTop + ButtonHeight ||
      (size_t)width > SIZE_MAX / 4 / (size_t)height)
    return 0;
  FT_Bitmap mask = {
    .width = width, .rows = height, .pitch = width, .num_grays = 256,
    .pixel_mode = FT_PIXEL_MODE_GRAY, .buffer = calloc(height, width),
  };
  if (!mask.buffer)
    return 0;

  PangoFontMap *font_map = pango_ft2_font_map_new();
  PangoContext *context = pango_font_map_create_context(font_map);
  PangoFontDescription *font = pango_font_description_new();
  pango_font_description_set_family(font, "sans-serif");
  pango_font_description_set_absolute_size(font, 12 * PANGO_SCALE);
  PangoFont *body_font = pango_context_load_font(context, font);
  if (!body_font) {
    pango_font_description_free(font);
    g_object_unref(context);
    g_object_unref(font_map);
    free(mask.buffer);
    return 0;
  }
  g_object_unref(body_font);
  PangoLayout *layout = pango_layout_new(context);
  pango_layout_set_auto_dir(layout, FALSE);
  pango_layout_set_single_paragraph_mode(layout, TRUE);
  pango_layout_set_ellipsize(layout, PANGO_ELLIPSIZE_END);

  fill(pixels, width, 0, 0, width, height, background);
  fill(pixels, width, 0, 0, width, 3, accent);
  const int available = width - 2 * PanelMargin;
  pango_font_description_set_weight(font, PANGO_WEIGHT_BOLD);
  pango_font_description_set_absolute_size(font, 17 * PANGO_SCALE);
  pango_layout_set_font_description(layout, font);
  text(pixels, &mask, layout, PanelMargin, 26, available, 0, light, title);

  pango_font_description_set_weight(font, PANGO_WEIGHT_NORMAL);
  pango_font_description_set_absolute_size(font, 12 * PANGO_SCALE);
  pango_layout_set_font_description(layout, font);
  text(pixels, &mask, layout, PanelMargin, 47, available, 0, muted, instructions);
  if (*requester) {
    char name[4 * 128 + 4];
    requester_name(name, requester);
    int prefix = text(pixels, &mask, layout, PanelMargin, 65, available,
                      0, muted, "Requested by ");
    text(pixels, &mask, layout, PanelMargin + prefix, 65, available - prefix,
         0, muted, name);
  } else {
    text(pixels, &mask, layout, PanelMargin, 65, available,
         0, muted, "Requested by a host application");
  }
  if (*primary)
    button(pixels, &mask, layout, PanelMargin, primary, accent);
  if (*secondary)
    button(pixels, &mask, layout, 96, secondary, button_background);
  button(pixels, &mask, layout, width - 88, "Cancel", button_background);

  g_object_unref(layout);
  pango_font_description_free(font);
  g_object_unref(context);
  g_object_unref(font_map);
  free(mask.buffer);
  return 1;
}

static uint8_t straight_channel(unsigned premultiplied, unsigned alpha) {
  if (alpha == 0)
    return 0;
  return (MIN(premultiplied, alpha) * 255 + alpha / 2) / alpha;
}

int lame_screenshot_write_png(const char *path, const uint32_t *pixels, int width, int height) {
  if (!pixels || width <= 0 || height <= 0 ||
      (size_t)width > SIZE_MAX / 4 / (size_t)height)
    return 0;

  uint8_t *row = malloc((size_t)width * 4);
  if (!row)
    return 0;
  FILE *file = fopen(path, "wb");
  if (!file) {
    free(row);
    return 0;
  }
  png_structp png = png_create_write_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, NULL);
  png_infop info = png ? png_create_info_struct(png) : NULL;
  int ok = 0;

  if (info && !setjmp(png_jmpbuf(png))) {
    png_init_io(png, file);
    png_set_IHDR(png, info, width, height, 8, PNG_COLOR_TYPE_RGBA,
                 PNG_INTERLACE_NONE, PNG_COMPRESSION_TYPE_DEFAULT, PNG_FILTER_TYPE_DEFAULT);
    png_set_sRGB(png, info, PNG_sRGB_INTENT_PERCEPTUAL);
    png_write_info(png, info);
    // The host gives us premultiplied ARGB words. PNG stores straight RGBA bytes.
    for (int y = 0; y < height; ++y) {
      for (int x = 0; x < width; ++x) {
        uint32_t pixel = pixels[(size_t)y * width + x];
        unsigned alpha = pixel >> 24;
        size_t offset = (size_t)x * 4;
        row[offset] = straight_channel((pixel >> 16) & 255, alpha);
        row[offset + 1] = straight_channel((pixel >> 8) & 255, alpha);
        row[offset + 2] = straight_channel(pixel & 255, alpha);
        row[offset + 3] = alpha;
      }
      png_write_row(png, row);
    }
    png_write_end(png, info);
    ok = 1;
  }
  png_destroy_write_struct(&png, &info);
  free(row);
  return fclose(file) == 0 && ok;
}
