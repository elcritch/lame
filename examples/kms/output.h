#ifndef LAME_KMS_OUTPUT_H
#define LAME_KMS_OUTPUT_H

#include <stdbool.h>
#include <stdint.h>

struct lame_output;

struct lame_output *lame_output_open(int fd, const char *connector,
                                     const char *mode, uint32_t *width,
                                     uint32_t *height);
int lame_output_close(struct lame_output *output, bool drain_flip);
int lame_output_dispatch(struct lame_output *output);
int lame_output_can_present(const struct lame_output *output);
int lame_output_present(struct lame_output *output, const uint32_t *pixels,
                        int cursor_x, int cursor_y);

#endif
