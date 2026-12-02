#include "session.h"

#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static void check_mode(struct lame_session *session, uint32_t width, uint32_t height) {
  uint32_t w, h, mhz;
  lame_session_mode(session, &w, &h, &mhz);
  assert(w == width && h == height && mhz == 60000);
}

static void wait_for_presentation(struct lame_session *session, bool expected) {
  for (int i = 0; i < 250; i++) {
    assert(lame_session_step(session) >= 0);
    if ((lame_session_can_present(session) != 0) == expected)
      return;
    usleep(10000);
  }
  abort();
}

int main(void) {
  struct lame_session *session = lame_session_create("/dev/null", "DP-3", "");
  assert(session);
  volatile sig_atomic_t stopping = 0;
  uint32_t width, height;
  assert(lame_session_start(session, &width, &height, &stopping) == 0);
  assert(width == 640 && height == 480);
  check_mode(session, 640, 480);
  assert(lame_session_presentation_clock(session) == CLOCK_MONOTONIC);
  assert(lame_session_capture_available(session));

  assert(lame_session_request_output(session, "1280x720@75") == 0);
  assert(lame_session_step(session) >= 0);
  check_mode(session, 640, 480);
  assert(lame_session_can_present(session));

  assert(setenv("LAME_MOCK_FAIL_MODESET", "1", 1) == 0);
  assert(lame_session_request_output(session, "1280x720@60") == 0);
  assert(lame_session_step(session) >= 0);
  check_mode(session, 640, 480);
  assert(lame_session_can_present(session));
  assert(unsetenv("LAME_MOCK_FAIL_MODESET") == 0);

  uint32_t *pixels = calloc(1280 * 720, sizeof(uint32_t));
  assert(pixels);
  assert(setenv("LAME_MOCK_DELAY_FLIP", "1", 1) == 0);
  assert(lame_session_present(session, pixels, -1, -1) == 0);
  struct lame_presentation_sample sample;
  assert(lame_session_presentation_pending(session));
  assert(!lame_session_take_presentation(session, &sample));
  assert(lame_session_request_output(session, "off") == 0);
  assert(lame_session_request_output(session, "1280x720@60") == 0);
  assert(lame_session_request_output(session, "") < 0);
  assert(lame_session_step(session) == 0);
  check_mode(session, 640, 480);
  wait_for_presentation(session, true);
  check_mode(session, 1280, 720);
  assert(!lame_session_presentation_pending(session));
  assert(lame_session_take_presentation(session, &sample));
  assert(!lame_session_take_presentation(session, &sample));
  struct timespec now;
  assert(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
  assert(sample.seconds <= (uint64_t)now.tv_sec && sample.seconds + 2 >= (uint64_t)now.tv_sec);
  assert(sample.nanoseconds < 1000000000 && sample.refresh == 16666666);
  assert(sample.sequence == 1 && sample.flags == 5);
  assert(unsetenv("LAME_MOCK_DELAY_FLIP") == 0);

  unsigned generation = lame_session_generation(session);
  uint64_t capture_epoch = lame_session_output_epoch(session);
  assert(lame_session_present(session, pixels, -1, -1) == 0);
  assert(lame_session_request_output(session, "off") == 0);
  assert(lame_session_step(session) >= 0);
  assert(lame_session_take_presentation(session, &sample));
  assert(lame_session_output_epoch(session) != capture_epoch);
  wait_for_presentation(session, false);
  assert(!lame_session_capture_available(session));
  assert(lame_session_generation(session) != generation);
  check_mode(session, 1280, 720);
  assert(lame_session_request_output(session, "on") == 0);
  wait_for_presentation(session, true);
  check_mode(session, 1280, 720);
  assert(lame_session_capture_available(session));

  const uint32_t cursor_pixels[] = {0x80800000, 0};
  const struct lame_cursor_overlay cursor = {
    .pixels = cursor_pixels, .x = 63, .y = 32, .width = 2, .height = 1,
  };
  pixels[32 * 1280 + 63] = 0xff0000ff;
  pixels[32 * 1280 + 64] = 0xff123456;
  assert(setenv("LAME_MOCK_EXPECT_CURSOR", "1", 1) == 0);
  assert(lame_session_present_cursor(session, pixels, -1, -1, &cursor) == 0);
  assert(unsetenv("LAME_MOCK_EXPECT_CURSOR") == 0);
  assert(!lame_session_take_presentation(session, &sample));
  wait_for_presentation(session, true);
  assert(lame_session_take_presentation(session, &sample));
  uint32_t *capture = calloc(1280 * 720, sizeof(uint32_t));
  assert(capture && lame_session_read_capture(session, false, capture) == 0);
  assert(capture[32 * 1280 + 63] == 0xff80007f);
  assert(capture[32 * 1280 + 64] == 0xff123456);
  assert(capture[32 * 1280 + 65] == 0xff000000);
  lame_session_set_lock(session, true, 0);
  assert(!lame_session_capture_available(session));
  assert(lame_session_read_capture(session, false, capture) < 0);
  lame_session_set_lock(session, false, 0);
  free(capture);

  assert(setenv("LAME_MOCK_UNPLUGGED", "1", 1) == 0);
  wait_for_presentation(session, false);
  assert(!lame_session_capture_available(session));
  assert(unsetenv("LAME_MOCK_UNPLUGGED") == 0);
  wait_for_presentation(session, true);
  check_mode(session, 1280, 720);

  assert(setenv("LAME_MOCK_MISSING_CONNECTOR", "1", 1) == 0);
  wait_for_presentation(session, false);
  assert(unsetenv("LAME_MOCK_MISSING_CONNECTOR") == 0);
  wait_for_presentation(session, true);
  check_mode(session, 1280, 720);

  assert(setenv("LAME_MOCK_LOST_DISPATCH", "1", 1) == 0);
  assert(lame_session_present(session, pixels, -1, -1) == 0);
  assert(lame_session_step(session) == 0);
  wait_for_presentation(session, true);
  check_mode(session, 1280, 720);
  assert(unsetenv("LAME_MOCK_LOST_DISPATCH") == 0);

  assert(setenv("LAME_MOCK_VT_DISABLE", "1", 1) == 0);
  wait_for_presentation(session, false);
  assert(!lame_session_capture_available(session));
  assert(unsetenv("LAME_MOCK_VT_DISABLE") == 0);
  wait_for_presentation(session, true);
  check_mode(session, 1280, 720);

  free(pixels);
  assert(lame_session_close(session) == 0);
  puts("Live mode transaction, rollback, flip drain, power, hotplug, FD recovery, and VT passed.");
}
