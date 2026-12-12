#include "session.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static void wait_for_presentation(struct lame_session *session, bool expected) {
  for (int i = 0; i < 250; i++) {
    assert(lame_session_step(session) >= 0);
    if ((lame_session_can_present(session) != 0) == expected)
      return;
    usleep(10000);
  }
  abort();
}

static void submit(struct lame_session *session, const uint32_t *pixels) {
  assert(lame_session_can_present(session));
  assert(lame_session_present(session, pixels, -1, -1) == 0);
  assert(lame_session_presentation_pending(session));
  assert(!lame_session_take_lock_frame(session));
}

static void complete(struct lame_session *session, uint64_t frame) {
  assert(lame_session_step(session) == 1);
  assert(lame_session_take_lock_frame(session) == frame);
  assert(!lame_session_take_lock_frame(session));
  struct lame_presentation_sample sample;
  assert(!lame_session_take_presentation(session, &sample));
}

int main(void) {
  assert(setenv("LAME_MOCK_NO_TIMESTAMP", "1", 1) == 0);
  assert(setenv("LAME_MOCK_MULTI_OUTPUT", "1", 1) == 0);
  struct lame_session *session = lame_session_create("/dev/null", "DP-3", "");
  assert(session);
  assert(lame_session_add_connector(session, "DP-4") == 0);
  assert(lame_session_add_connector(session, "DP-4") < 0);
  volatile sig_atomic_t stopping = 0;
  uint32_t width, height;
  assert(lame_session_start(session, &width, &height, &stopping) == 0);
  assert(lame_session_presentation_clock(session) < 0);
  assert(!lame_session_capture_available(session));

  const size_t count = 1280 * 720;
  uint32_t *desktop = malloc(count * sizeof(*desktop));
  uint32_t *black = calloc(count, sizeof(*black));
  assert(desktop && black);
  for (size_t i = 0; i < count; i++)
    desktop[i] = UINT32_C(0xff51381c);

  // Both outputs share the DRM fd. A flip completes only its own lock token.
  lame_session_set_lock(session, true, 30);
  assert(lame_session_present_cursor_at(session, 1, black, -1, -1, NULL) == 0);
  submit(session, black);
  assert(lame_session_step(session) == 1);
  assert(lame_session_take_flip_at(session, 1) && !lame_session_take_flip_at(session, 0));
  assert(lame_session_take_lock_frame_at(session, 1) == 30);
  assert(!lame_session_take_lock_frame(session));
  assert(lame_session_presentation_pending(session));
  complete(session, 30);
  assert(!lame_session_take_lock_frame_at(session, 1));
  lame_session_set_lock(session, false, 0);

  // Paint both scanout buffers, then hold a desktop flip across the lock request.
  submit(session, desktop);
  complete(session, 0);
  assert(setenv("LAME_MOCK_HOLD_FLIP", "1", 1) == 0);
  submit(session, desktop);
  lame_session_set_lock(session, true, 41);
  assert(lame_session_step(session) == 0);
  assert(!lame_session_take_lock_frame(session));
  assert(unsetenv("LAME_MOCK_HOLD_FLIP") == 0);
  complete(session, 0);

  // A locked wake must clear a buffer before reprogramming the CRTC.
  assert(setenv("LAME_MOCK_EXPECT_BLACK_MODESET", "1", 1) == 0);
  assert(lame_session_request_output(session, "off") == 0);
  wait_for_presentation(session, false);
  assert(lame_session_can_present_at(session, 1));
  assert(!lame_session_take_lock_frame(session));
  assert(lame_session_request_output(session, "on") == 0);
  wait_for_presentation(session, true);
  assert(!lame_session_take_lock_frame(session));

  // Blanking is gated on confirmation. Clearing the idle flag wakes a black
  // scanout without pausing input or overriding a manual off request.
  lame_session_set_idle_blank(session, true);
  assert(lame_session_step(session) >= 0 && lame_session_can_present(session));
  lame_session_set_lock(session, true, 0);
  unsigned generation = lame_session_generation(session);
  lame_session_set_idle_blank(session, true);
  assert(lame_session_step(session) >= 0 && !lame_session_can_present(session));
  assert(!lame_session_can_present_at(session, 1));
  assert(lame_session_generation(session) == generation);
  lame_session_set_idle_blank(session, false);
  wait_for_presentation(session, true);
  assert(lame_session_generation(session) == generation);
  lame_session_set_idle_blank(session, true);
  assert(lame_session_request_output(session, "off") == 0);
  assert(lame_session_step(session) >= 0);
  lame_session_set_idle_blank(session, false);
  assert(lame_session_step(session) >= 0 && !lame_session_can_present(session));
  assert(lame_session_request_output(session, "on") == 0);
  wait_for_presentation(session, true);
  lame_session_set_lock(session, true, 41);

  // If the pending lock token changes, only a new frame can confirm it.
  submit(session, black);
  lame_session_set_lock(session, true, 42);
  complete(session, 0);

  // Even the current lock token is invalid when a mode change replaces its scanout.
  submit(session, black);
  uint64_t epoch = lame_session_output_epoch(session);
  assert(lame_session_request_output(session, "1280x720@60") == 0);
  wait_for_presentation(session, true);
  assert(lame_session_output_epoch(session) != epoch);
  assert(!lame_session_take_lock_frame(session));
  submit(session, black);
  complete(session, 42);

  // A connector recovery starts black and requires a fresh completion.
  assert(setenv("LAME_MOCK_UNPLUGGED", "1", 1) == 0);
  wait_for_presentation(session, false);
  assert(unsetenv("LAME_MOCK_UNPLUGGED") == 0);
  wait_for_presentation(session, true);
  assert(!lame_session_take_lock_frame(session));
  submit(session, black);
  complete(session, 42);

  // A lost DRM event must invalidate the old device's pending lock frame.
  submit(session, black);
  assert(setenv("LAME_MOCK_LOST_DISPATCH", "1", 1) == 0);
  assert(lame_session_step(session) == 0);
  assert(unsetenv("LAME_MOCK_LOST_DISPATCH") == 0);
  assert(!lame_session_take_lock_frame(session));
  wait_for_presentation(session, true);
  assert(!lame_session_take_lock_frame(session));
  submit(session, black);
  complete(session, 42);

  // Releasing the seat drops drained completion evidence and the saved desktop.
  submit(session, black);
  assert(setenv("LAME_MOCK_VT_DISABLE", "1", 1) == 0);
  wait_for_presentation(session, false);
  assert(!lame_session_take_lock_frame(session));
  assert(lame_session_connected_at(session, 0) && lame_session_connected_at(session, 1));
  assert(!lame_session_can_present_at(session, 1));
  assert(unsetenv("LAME_MOCK_VT_DISABLE") == 0);
  wait_for_presentation(session, true);
  assert(!lame_session_take_lock_frame(session));
  submit(session, black);
  complete(session, 42);

  free(black);
  free(desktop);
  assert(lame_session_close(session) == 0);
  puts("Independent KMS lock completions, locked power, modeset, reconnect, and VT passed.");
}
