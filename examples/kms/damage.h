#ifndef LAME_KMS_DAMAGE_H
#define LAME_KMS_DAMAGE_H

#include <stdint.h>

/* A rectangle in output coordinates. Zero width and height are empty. */
struct lame_damage {
  int32_t x, y, width, height;
};

#endif
