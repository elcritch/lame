#ifndef LAME_KMS_PRESENTATION_H
#define LAME_KMS_PRESENTATION_H

#include <stdint.h>

struct lame_presentation_sample {
  uint64_t seconds, sequence;
  uint32_t nanoseconds, refresh, flags;
};

#endif
