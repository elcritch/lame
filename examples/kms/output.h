#ifndef LAME_KMS_OUTPUT_H
#define LAME_KMS_OUTPUT_H

#include <stdbool.h>
#include <stdint.h>
#include "presentation.h"
#include "cursor.h"
#include "damage.h"

struct lame_output;
struct lame_renderer;

struct lame_output *lame_output_open(int fd, const char *connector, const char *mode,
                                    const struct lame_output *previous, bool power, bool probe, bool locked);
#ifdef LAME_GPU
struct lame_output *lame_output_open_gpu(int fd, const char *connector, const char *mode,
                                        const struct lame_output *previous, bool power, bool probe, bool locked,
                                        struct lame_renderer *renderer);
int lame_output_begin_gpu(struct lame_output *output, struct lame_damage *damage,
                          int cursor_x, int cursor_y);
int lame_output_present_gpu(struct lame_output *output);
#endif
int lame_output_release(struct lame_output *output, bool restore, bool drain_flip, bool locked);
void lame_output_destroy(struct lame_output *output);
void lame_output_inherit_restore(struct lame_output *output, struct lame_output *previous);
const char *lame_output_name(const struct lame_output *output);
uint32_t lame_output_connector(const struct lame_output *output);
void lame_output_mode(const struct lame_output *output, uint32_t *width, uint32_t *height,
                      uint32_t *refresh_mhz);
int lame_output_connected(const struct lame_output *output, bool probe);
bool lame_output_pending(const struct lame_output *output);
bool lame_output_powered(const struct lame_output *output);
int lame_output_set_power(struct lame_output *output, bool power, bool locked);
int lame_output_resume(struct lame_output *output, bool locked);
int lame_output_change_mode(struct lame_output *output, const char *mode);
int lame_output_dispatch(struct lame_output *output);
void lame_output_tag_lock_frame(struct lame_output *output, uint64_t frame, uint64_t epoch);
uint64_t lame_output_take_lock_frame(struct lame_output *output, uint64_t epoch);
int lame_output_presentation_clock(const struct lame_output *output);
bool lame_output_take_presentation(struct lame_output *output, struct lame_presentation_sample *sample);
int lame_output_can_present(const struct lame_output *output);
int lame_output_read_pixels(struct lame_output *output, bool drawing, uint32_t *pixels);
int lame_output_present(struct lame_output *output, const uint32_t *pixels,
                        int cursor_x, int cursor_y);
int lame_output_present_cursor(struct lame_output *output, const uint32_t *pixels,
                               int cursor_x, int cursor_y, const struct lame_cursor_overlay *cursor);

#endif
