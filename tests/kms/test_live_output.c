#include "output.h"
#include "session.h"

#include <assert.h>
#include <errno.h>
#include <libinput.h>
#include <libseat.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <xf86drmMode.h>

static bool input_queued;

enum libinput_event_type libinput_next_event_type(struct libinput *input) {
  assert(input);
  return input_queued ? LIBINPUT_EVENT_POINTER_MOTION : LIBINPUT_EVENT_NONE;
}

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

static void test_live_session(void) {
  struct lame_session *session = lame_session_create("/dev/null", "DP-3", "");
  assert(session);
  assert(lame_session_add_input(session, "/dev/null/missing") == 0);
  volatile sig_atomic_t stopping = 0;
  uint32_t width, height;
  assert(lame_session_start(session, &width, &height, &stopping) == 0);
  assert(width == 640 && height == 480);
  check_mode(session, 640, 480);
  assert(lame_session_presentation_clock(session) == CLOCK_MONOTONIC);
  assert(lame_session_capture_available(session));
  assert(lame_session_step(session) >= 0);
  assert(lame_session_input_fd(session) >= 0);
  assert(lame_session_poll_timeout(session) > 0);
  input_queued = true;
  assert(lame_session_poll_timeout(session) == 0);
  input_queued = false;
  assert(lame_session_flip_fd(session) == -1);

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
  assert(lame_session_flip_fd(session) >= 0);
  assert(!lame_session_take_presentation(session, &sample));
  assert(lame_session_request_output(session, "off") == 0);
  assert(lame_session_request_output(session, "1280x720@60") == 0);
  assert(lame_session_request_output(session, "") < 0);
  assert(lame_session_step(session) == 0);
  check_mode(session, 640, 480);
  wait_for_presentation(session, true);
  check_mode(session, 1280, 720);
  assert(!lame_session_presentation_pending(session));
  assert(lame_session_flip_fd(session) == -1);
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

static void test_shared_card(void) {
  assert(setenv("LAME_MOCK_MULTI_OUTPUT", "1", 1) == 0);
  struct libseat *seat = libseat_open_seat(NULL, NULL);
  int fd;
  int device = libseat_open_device(seat, "/dev/null", &fd);
  assert(device >= 0);
  struct lame_output_card *card = lame_output_card_create(fd);
  assert(card);
  struct lame_output *left = lame_output_open(card, "", "", NULL, true, false, false);
  assert(left && !strcmp(lame_output_name(left), "DP-3"));
  assert(!lame_output_open(card, "DP-3", "", NULL, true, false, false) && errno == ENODEV);

  // An idle CRTC still belongs to the output that powered it off.
  assert(lame_output_set_power(left, false, false) == 0);
  struct lame_output *right = lame_output_open(card, "", "640x480", NULL, true, false, false);
  assert(right && !strcmp(lame_output_name(right), "DP-4"));
  assert(lame_output_set_power(left, true, false) == 0);

  uint32_t *pixels = calloc(640 * 480, sizeof(*pixels));
  assert(pixels);
  assert(lame_output_present(right, pixels, -1, -1) == 0);
  lame_output_tag_lock_frame(right, 41, 7);
  assert(lame_output_present(left, pixels, -1, -1) == 0);
  lame_output_tag_lock_frame(left, 41, 8);
  assert(!lame_output_take_lock_frame(right, 7));
  assert(lame_output_resume(left, false) < 0 && errno == EBUSY);
  // Teardown sees the right output's completion before the flip it is draining.
  assert(lame_output_release(left, true, true, false) == 0);
  struct lame_presentation_sample sample;
  assert(lame_output_take_presentation(left, &sample) && sample.sequence == 1);
  assert(!lame_output_take_lock_frame(left, 8));
  assert(lame_output_take_lock_frame(right, 7) == 41);
  assert(lame_output_take_flip(right));
  assert(!lame_output_take_flip(right));
  assert(lame_output_take_presentation(right, &sample) && sample.sequence == 1);
  assert(lame_output_can_present(right));

  struct lame_output *previous = left;
  left = lame_output_open(card, "DP-3", "", previous, true, false, false);
  assert(left);
  lame_output_destroy(previous);
  assert(lame_output_present(left, pixels, -1, -1) == 0);
  lame_output_tag_lock_frame(left, 42, 9);
  assert(lame_output_release(left, true, false, false) < 0 && errno == EBUSY);
  lame_output_destroy(left);

  // The retired cookie can still arrive on the shared fd during the next output's flip.
  assert(lame_output_present(right, pixels, -1, -1) == 0);
  lame_output_tag_lock_frame(right, 43, 7);
  assert(lame_output_card_dispatch(card) == 0);
  assert(lame_output_pending(right));
  assert(!lame_output_take_lock_frame(right, 7));
  assert(!lame_output_take_flip(right));
  assert(!lame_output_take_presentation(right, &sample));
  assert(lame_output_card_dispatch(card) == 0);
  assert(lame_output_can_present(right));
  assert(lame_output_take_flip(right));
  assert(lame_output_take_presentation(right, &sample) && sample.sequence == 2);
  assert(lame_output_take_lock_frame(right, 7) == 43);
  assert(lame_output_release(right, true, true, false) == 0);
  lame_output_destroy(right);
  free(pixels);

  assert(libseat_close_device(seat, device) == 0);
  assert(close(fd) == 0);
  lame_output_card_destroy(card);
  assert(libseat_close_seat(seat) == 0);
  assert(unsetenv("LAME_MOCK_MULTI_OUTPUT") == 0);
  puts("Shared DRM card claims, flip routing, drain, and independent recovery passed.");
}

static void check_routes(int fd, bool split) {
  drmModeRes *resources = drmModeGetResources(fd);
  assert(resources && resources->count_connectors == 2);
  for (int i = 0; i < resources->count_connectors; i++) {
    drmModeConnector *connector = drmModeGetConnectorCurrent(fd, resources->connectors[i]);
    assert(connector && connector->encoder_id);
    drmModeEncoder *encoder = drmModeGetEncoder(fd, connector->encoder_id);
    // DP-4 acquired the first CRTC, DP-3 gets the spare when independently requested.
    assert(encoder && encoder->crtc_id == resources->crtcs[split ? 1 - i : 0]);
    drmModeFreeEncoder(encoder);
    drmModeFreeConnector(connector);
  }
  drmModeFreeResources(resources);
}

static void test_cloned_output(bool split) {
  assert(setenv("LAME_MOCK_MULTI_OUTPUT", "1", 1) == 0);
  assert(setenv("LAME_MOCK_CLONED_OUTPUTS", "1", 1) == 0);
  struct libseat *seat = libseat_open_seat(NULL, NULL);
  int fd;
  int device = libseat_open_device(seat, "/dev/null", &fd);
  assert(device >= 0);
  const char *names[] = {"DP-4", "DP-3"};
  struct lame_output_card *card = lame_output_card_create_for_connectors(fd, names, split ? 2 : 1);
  assert(card);
  struct lame_output *output = lame_output_open(card, "DP-4", "", NULL, true, false, false);
  assert(output);
  assert(lame_output_set_power(output, false, false) == 0);
  struct lame_output *other = lame_output_open(card, "DP-3", "", NULL, true, false, false);
  if (split)
    assert(other);
  else
    assert(!other && errno == ENODEV);
  assert(lame_output_set_power(output, true, false) == 0);
  check_routes(fd, split);
  if (other) {
    assert(lame_output_release(other, true, true, false) == 0);
    lame_output_destroy(other);
  }
  assert(lame_output_release(output, true, true, false) == 0);
  check_routes(fd, false);
  lame_output_destroy(output);
  assert(libseat_close_device(seat, device) == 0);
  assert(close(fd) == 0);
  lame_output_card_destroy(card);
  assert(libseat_close_seat(seat) == 0);
  assert(unsetenv("LAME_MOCK_CLONED_OUTPUTS") == 0);
  assert(unsetenv("LAME_MOCK_MULTI_OUTPUT") == 0);
  puts("Clone routing and restoration passed.");
}

int main(void) {
  test_live_session();
  test_shared_card();
  test_cloned_output(false);
  test_cloned_output(true);
}
