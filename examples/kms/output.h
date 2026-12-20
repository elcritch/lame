#ifndef LAME_KMS_OUTPUT_H
#define LAME_KMS_OUTPUT_H

#include <stdbool.h>
#include <stdint.h>
#include "presentation.h"
#include "cursor.h"
#include "damage.h"

struct lame_output;
struct lame_output_card;
struct lame_renderer;
enum { LAME_MAX_OUTPUTS = 32 }; /* DRM encoder possible_crtcs is a 32-bit mask. */

/* The card borrows the seat's DRM fd. Release its outputs and close the fd before destruction. */
struct lame_output_card *lame_output_card_create(int fd);
/* Named connectors can use independent CRTCs even if the previous desktop
 * cloned them. The card borrows the strings until destruction. */
struct lame_output_card *lame_output_card_create_for_connectors(int fd, const char *const *names,
                                                               unsigned count);
void lame_output_card_destroy(struct lame_output_card *card);
/* Dispatch once per card, then collect each output's flip and presentation. */
int lame_output_card_dispatch(struct lame_output_card *card);

struct lame_output *lame_output_open(struct lame_output_card *card, const char *connector,
                                    const char *mode, const struct lame_output *previous,
                                    bool power, bool probe, bool locked);
#ifdef LAME_GPU
struct lame_output *lame_output_open_gpu(struct lame_output_card *card, const char *connector,
                                        const char *mode, const struct lame_output *previous,
                                        bool power, bool probe, bool locked, struct lame_renderer *renderer);
int lame_output_begin_gpu(struct lame_output *output, struct lame_damage *damage,
                          int cursor_x, int cursor_y);
int lame_output_present_gpu(struct lame_output *output);
#endif
/* Release before destruction. The detached output can still supply reconnect state. */
int lame_output_release(struct lame_output *output, bool restore, bool drain_flip, bool locked);
void lame_output_destroy(struct lame_output *output);
void lame_output_inherit_restore(struct lame_output *output, struct lame_output *previous);
bool lame_output_restores_clone_group(const struct lame_output *output);
const char *lame_output_name(const struct lame_output *output);
uint32_t lame_output_connector(const struct lame_output *output);
void lame_output_mode(const struct lame_output *output, uint32_t *width, uint32_t *height,
                      uint32_t *refresh_mhz);
int lame_output_connected(const struct lame_output *output, bool probe);
int lame_output_card_connected(const struct lame_output_card *card, const struct lame_output *previous);
bool lame_output_pending(const struct lame_output *output);
bool lame_output_rendering(const struct lame_output *output);
void lame_output_cancel_render(struct lame_output *output);
bool lame_output_powered(const struct lame_output *output);
int lame_output_set_power(struct lame_output *output, bool power, bool locked);
int lame_output_resume(struct lame_output *output, bool locked);
int lame_output_change_mode(struct lame_output *output, const char *mode);
bool lame_output_take_flip(struct lame_output *output);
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
