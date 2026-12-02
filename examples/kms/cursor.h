#ifndef LAME_KMS_CURSOR_H
#define LAME_KMS_CURSOR_H

#include <stdint.h>

static inline uint32_t lame_cursor_pixel(int x, int y) {
  int width = y <= 10 ? y * 2 / 3 + 1 : (y <= 13 ? 5 : 3);
  if (x >= width)
    return 0;
  return x == 0 || x == width - 1 || y == 15 ? 0xff202020 : 0xffffffff;
}

struct lame_cursor_overlay {
  const uint32_t *pixels;
  int32_t x, y, width, height;
};

#endif
