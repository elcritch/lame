#include "screenshotui.h"

#include <cairo.h>

static void text(cairo_t *cr, int x, int y, const char *label) {
  cairo_move_to(cr, x, y);
  cairo_show_text(cr, label);
}

static void button(cairo_t *cr, int x, int y, int width, const char *label,
                   int primary) {
  if (primary)
    cairo_set_source_rgb(cr, 0.28, 0.56, 0.94);
  else
    cairo_set_source_rgb(cr, 0.19, 0.24, 0.32);
  cairo_rectangle(cr, x, y, width, 29);
  cairo_fill(cr);
  cairo_set_source_rgb(cr, 1, 1, 1);
  cairo_text_extents_t extents;
  cairo_text_extents(cr, label, &extents);
  text(cr, x + (width - extents.width) / 2, y + 19, label);
}

int lame_screenshot_panel(uint32_t *pixels, int width, int height,
                          const char *title, const char *instructions,
                          const char *requester, const char *primary, const char *secondary) {
  cairo_surface_t *surface = cairo_image_surface_create_for_data(
      (unsigned char *)pixels, CAIRO_FORMAT_RGB24, width, height, width * 4);
  cairo_t *cr = cairo_create(surface);
  cairo_set_source_rgb(cr, 0.10, 0.13, 0.19);
  cairo_paint(cr);
  cairo_set_source_rgb(cr, 0.28, 0.56, 0.94);
  cairo_rectangle(cr, 0, 0, width, 3);
  cairo_fill(cr);
  cairo_select_font_face(cr, "sans-serif", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_BOLD);
  cairo_set_font_size(cr, 17);
  cairo_set_source_rgb(cr, 1, 1, 1);
  text(cr, 12, 26, title);
  cairo_select_font_face(cr, "sans-serif", CAIRO_FONT_SLANT_NORMAL, CAIRO_FONT_WEIGHT_NORMAL);
  cairo_set_font_size(cr, 12);
  cairo_set_source_rgb(cr, 0.86, 0.89, 0.94);
  text(cr, 12, 47, instructions);
  text(cr, 12, 65, requester);
  if (primary[0])
    button(cr, 12, 78, 76, primary, 1);
  if (secondary[0])
    button(cr, 96, 78, 76, secondary, 0);
  button(cr, width - 88, 78, 76, "Cancel", 0);
  int ok = cairo_status(cr) == CAIRO_STATUS_SUCCESS;
  cairo_destroy(cr);
  cairo_surface_flush(surface);
  cairo_surface_destroy(surface);
  return ok;
}

int lame_screenshot_write_png(const char *path, uint32_t *pixels, int width, int height) {
  cairo_surface_t *surface = cairo_image_surface_create_for_data(
      (unsigned char *)pixels, CAIRO_FORMAT_ARGB32, width, height, width * 4);
  int ok = cairo_surface_write_to_png(surface, path) == CAIRO_STATUS_SUCCESS;
  cairo_surface_destroy(surface);
  return ok;
}
