#ifndef LAME_KMS_SESSION_H
#define LAME_KMS_SESSION_H

#include <stdbool.h>
#include <signal.h>
#include <stdint.h>
#include "presentation.h"
#include "cursor.h"
#include "damage.h"

struct lame_session;
struct lame_renderer;

enum lame_input_kind {
  LAME_CAPABILITIES = 1,
  LAME_MOTION,
  LAME_POINTER_BUTTON,
  LAME_SCROLL,
  LAME_KEY,
  LAME_GESTURE,
};

/* The order matches GestureKind and GesturePhase in lame/input.nim. */
enum lame_gesture_kind { LAME_GESTURE_SWIPE, LAME_GESTURE_PINCH, LAME_GESTURE_HOLD };
enum lame_gesture_phase {
  LAME_GESTURE_BEGIN,
  LAME_GESTURE_UPDATE,
  LAME_GESTURE_END,
};

struct lame_input_event {
  int kind;
  uint32_t time, capabilities, code, state;
  int32_t x, y;
  uint64_t relative_time;
  int32_t dx, dy, dx_unaccel, dy_unaccel;
  uint32_t depressed, latched, locked, group;
  uint32_t gesture_kind, gesture_phase, gesture_fingers, gesture_cancelled;
  int32_t gesture_scale, gesture_rotation;
  /* Key events: the XKB keysym for the state before the key, and the
   * keysym of its first shift level in the same layout. Zero when none. */
  uint32_t keysym, base_keysym;
};


struct lame_session *lame_session_create(const char *card, const char *connector,
                                         const char *mode);
/* Add named connectors before start. Output indices follow registration order,
 * with the connector passed to create at index zero. */
int lame_session_add_connector(struct lame_session *session, const char *name);
void lame_session_set_pointer_bounds(struct lame_session *session, uint32_t width, uint32_t height);
int lame_session_add_input(struct lame_session *session, const char *path);
int lame_session_start(struct lame_session *session, uint32_t *width, uint32_t *height,
                       const volatile sig_atomic_t *stopping);
int lame_session_close(struct lame_session *session);
const char *lame_session_error(const struct lame_session *session);
int lame_session_step(struct lame_session *session);
int lame_session_input_fd(const struct lame_session *session);
int lame_session_flip_fd(const struct lame_session *session);
int lame_session_poll_timeout(const struct lame_session *session);
unsigned lame_session_generation(const struct lame_session *session);
uint64_t lame_session_output_epoch(const struct lame_session *session);
void lame_session_mode(const struct lame_session *session, uint32_t *width, uint32_t *height,
                       uint32_t *refresh_mhz);
int lame_session_request_output(struct lame_session *session, const char *request);
int lame_session_event(struct lame_session *session, struct lame_input_event *event);
void lame_session_set_pointer_position(struct lame_session *session, int32_t x, int32_t y);
int lame_session_keymap(const struct lame_session *session, uint32_t *size);
void lame_session_set_idle_blank(struct lame_session *session, bool blank);
void lame_session_set_lock(struct lame_session *session, bool locked, uint64_t frame);
uint64_t lame_session_take_lock_frame(struct lame_session *session);
int lame_session_can_present(const struct lame_session *session);
int lame_session_capture_available(const struct lame_session *session);
int lame_session_read_capture(struct lame_session *session, bool drawing, uint32_t *pixels);
int lame_session_presentation_clock(const struct lame_session *session);
int lame_session_presentation_pending(const struct lame_session *session);
int lame_session_take_presentation(struct lame_session *session, struct lame_presentation_sample *sample);

uint64_t lame_session_output_epoch_at(const struct lame_session *session, unsigned index);
int lame_session_connected_at(const struct lame_session *session, unsigned index);
void lame_session_mode_at(const struct lame_session *session, unsigned index,
                          uint32_t *width, uint32_t *height, uint32_t *refresh_mhz);
int lame_session_take_flip_at(struct lame_session *session, unsigned index);
uint64_t lame_session_take_lock_frame_at(struct lame_session *session, unsigned index);
int lame_session_can_present_at(const struct lame_session *session, unsigned index);
int lame_session_capture_available_at(const struct lame_session *session, unsigned index);
int lame_session_read_capture_at(struct lame_session *session, unsigned index, bool drawing, uint32_t *pixels);
int lame_session_presentation_pending_at(const struct lame_session *session, unsigned index);
int lame_session_take_presentation_at(struct lame_session *session, unsigned index,
                                      struct lame_presentation_sample *sample);
int lame_session_present_cursor_at(struct lame_session *session, unsigned index, const uint32_t *pixels,
                                   int cursor_x, int cursor_y, const struct lame_cursor_overlay *cursor);
#ifdef LAME_GPU
int lame_session_begin_gpu_at(struct lame_session *session, unsigned index, struct lame_damage *damage,
                              int cursor_x, int cursor_y);
int lame_session_present_gpu_at(struct lame_session *session, unsigned index);
struct lame_renderer *lame_session_renderer(const struct lame_session *session);
int lame_session_begin_gpu(struct lame_session *session, struct lame_damage *damage,
                           int cursor_x, int cursor_y);
int lame_session_present_gpu(struct lame_session *session);
#endif
int lame_session_present(struct lame_session *session, const uint32_t *pixels,
                         int cursor_x, int cursor_y);
int lame_session_present_cursor(struct lame_session *session, const uint32_t *pixels,
                                int cursor_x, int cursor_y, const struct lame_cursor_overlay *cursor);

#endif
