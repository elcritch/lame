#ifndef LAME_KMS_CURSOR_H
#define LAME_KMS_CURSOR_H

#include <stdint.h>

struct lame_cursor_overlay {
  const uint32_t *pixels;
  int32_t x, y, width, height;
};

#endif
