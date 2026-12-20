#include "output.h"
#include "renderer.h"

#include <assert.h>
#include <drm_fourcc.h>
#include <errno.h>
#include <stdlib.h>
#include <unistd.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

/* Use mock DRM dumb allocations as framebuffer IDs. No EGL is needed here. */
struct lame_renderer { int unused; };
struct lame_gpu_target { int fd; uint32_t fb; };
static bool fail_draw;
static unsigned full_clears;
static bool defer_draw, fence_active;
static int fence_status;

struct lame_gpu_target *lame_gpu_target_create(struct lame_renderer *renderer, int fd,
                                              uint32_t width, uint32_t height) {
  (void)renderer;
  struct lame_gpu_target *target = malloc(sizeof(*target));
  assert(target);
  struct drm_mode_create_dumb request = {.width = width, .height = height, .bpp = 32};
  assert(drmIoctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &request) == 0);
  uint32_t handles[4] = {request.handle}, pitches[4] = {request.pitch}, offsets[4] = {0};
  assert(drmModeAddFB2(fd, width, height, DRM_FORMAT_XRGB8888, handles, pitches, offsets,
                       &target->fb, 0) == 0);
  target->fd = fd;
  return target;
}

void lame_gpu_target_destroy(struct lame_gpu_target *target, int preserve) {
  assert(!preserve);
  assert(drmModeRmFB(target->fd, target->fb) == 0);
  struct drm_mode_destroy_dumb request = {.handle = target->fb};
  assert(drmIoctl(target->fd, DRM_IOCTL_MODE_DESTROY_DUMB, &request) == 0);
  free(target);
}

uint32_t lame_gpu_target_fb(const struct lame_gpu_target *target) {
  return target->fb;
}

int lame_gpu_target_begin(struct lame_gpu_target *target) {
  assert(target);
  ++full_clears;
  return 0;
}

int lame_gpu_target_begin_damage(struct lame_gpu_target *target, const struct lame_damage *damage) {
  assert(target && damage);
  return 0;
}

int lame_gpu_target_read(struct lame_gpu_target *target, uint32_t *pixels) {
  *pixels = target->fb;
  return 0;
}

int lame_gpu_target_end(struct lame_gpu_target *target, int cursor_x, int cursor_y) {
  assert(target);
  assert((cursor_x < 0) == (cursor_y < 0));
  if (fail_draw) {
    errno = EIO;
    return -1;
  }
  return 0;
}

int lame_gpu_target_end_fenced(struct lame_gpu_target *target, int cursor_x, int cursor_y,
                               void **fence) {
  assert(!fence_active);
  if (lame_gpu_target_end(target, cursor_x, cursor_y) < 0)
    return -1;
  fence_active = defer_draw;
  *fence = defer_draw ? &fence_status : NULL;
  return 0;
}

int lame_renderer_fence_ready(struct lame_renderer *renderer, void *fence) {
  assert(renderer && fence_active && fence == &fence_status);
  return fence_status;
}

void lame_renderer_discard_fence(struct lame_renderer *renderer, void *fence) {
  assert(renderer && fence_active && fence == &fence_status);
  fence_active = false;
}

static void begin(struct lame_output *output, struct lame_damage delta, int cursor_x, int cursor_y,
                  struct lame_damage expected) {
  assert(lame_output_begin_gpu(output, &delta, cursor_x, cursor_y) == 0);
  assert(delta.x == expected.x && delta.y == expected.y &&
         delta.width == expected.width && delta.height == expected.height);
}

static void finish(struct lame_output_card *card, struct lame_output *output) {
  assert(lame_output_present_gpu(output) == 0);
  assert(lame_output_pending(output));
  struct lame_damage empty = {0};
  assert(lame_output_begin_gpu(output, &empty, -1, -1) == -1 && errno == EBUSY);
  assert(lame_output_card_dispatch(card) == 0);
  assert(lame_output_take_flip(output));
}

int main(void) {
  char path[] = "/tmp/lame-mock-gpu-XXXXXX";
  int fd = mkstemp(path);
  assert(fd >= 0 && unlink(path) == 0);
  struct lame_output_card *card = lame_output_card_create(fd);
  assert(card);
  struct lame_renderer renderer = {0};
  struct lame_output *output = lame_output_open_gpu(card, "DP-3", "640x480", NULL, true, false, false,
                                                    &renderer);
  assert(output);
  const struct lame_damage empty = {0};
  const struct lame_damage full = {.width = 640, .height = 480};
  const struct lame_damage first = {10, 20, 2, 2};
  const struct lame_damage second = {12, 21, 2, 3};
  begin(output, empty, -1, -1, full);
  uint32_t front = 0, back = 0;
  assert(lame_output_read_pixels(output, false, &front) == 0);
  assert(lame_output_read_pixels(output, true, &back) == 0);
  assert(front && back && front != back);
  assert(lame_output_present_gpu(output) == 0);
  uint32_t scanout = 0;
  assert(lame_output_read_pixels(output, false, &scanout) == 0 && scanout == front);
  assert(lame_output_read_pixels(output, true, &scanout) == -1 && errno == EBUSY);
  assert(lame_output_card_dispatch(card) == 0);
  assert(lame_output_take_flip(output));
  assert(lame_output_read_pixels(output, false, &scanout) == 0 && scanout == back);
  begin(output, empty, -1, -1, full);
  finish(card, output);
  begin(output, first, -1, -1, first);
  finish(card, output);
  begin(output, second, -1, -1, (struct lame_damage){10, 20, 4, 4});
  finish(card, output);
  begin(output, empty, -1, -1, second);
  finish(card, output);
  begin(output, empty, -1, -1, empty);
  finish(card, output);

  begin(output, empty, 638, 476, (struct lame_damage){638, 476, 2, 4});
  finish(card, output);
  begin(output, empty, 630, 472, (struct lame_damage){630, 472, 10, 8});
  finish(card, output);
  const struct lame_damage erase_cursor = {630, 472, 10, 8};
  begin(output, empty, -1, -1, erase_cursor);
  fail_draw = true;
  assert(lame_output_present_gpu(output) == -1 && errno == EIO);
  assert(!lame_output_pending(output));
  fail_draw = false;
  begin(output, empty, -1, -1, erase_cursor);
  finish(card, output);

  assert(lame_output_set_power(output, false, false) == 0);
  unsigned before = full_clears;
  assert(lame_output_set_power(output, true, true) == 0);
  assert(full_clears == before + 1);
  begin(output, empty, -1, -1, full);
  finish(card, output);
  assert(lame_output_change_mode(output, "1280x720@60") == 0);
  begin(output, empty, -1, -1, (struct lame_damage){0, 0, 1280, 720});
  finish(card, output);

  defer_draw = true;
  begin(output, empty, -1, -1, (struct lame_damage){0, 0, 1280, 720});
  assert(lame_output_present_gpu(output) == 0);
  lame_output_tag_lock_frame(output, 91, 2);
  assert(lame_output_pending(output) && lame_output_rendering(output));
  assert(lame_output_card_dispatch(card) == 0);
  assert(!lame_output_take_flip(output) && !lame_output_can_present(output));
  assert(!lame_output_take_lock_frame(output, 2));
  assert(lame_output_set_power(output, false, false) == -1 && errno == EBUSY);
  assert(lame_output_change_mode(output, "640x480") == -1 && errno == EBUSY);
  fence_status = 1;
  assert(lame_output_card_dispatch(card) == 0);
  assert(lame_output_take_flip(output) && !fence_active);
  assert(lame_output_take_lock_frame(output, 2) == 91);

  begin(output, first, -1, -1, first);
  assert(lame_output_present_gpu(output) == 0);
  fence_status = -1;
  assert(lame_output_card_dispatch(card) == -1 && errno == EIO);
  assert(!fence_active && !lame_output_pending(output));
  const struct lame_damage resized = {0, 0, 1280, 720};
  begin(output, empty, -1, -1, resized);
  assert(lame_output_present_gpu(output) == 0);
  lame_output_cancel_render(output);
  assert(!fence_active && lame_output_can_present(output));
  begin(output, empty, -1, -1, resized);
  assert(lame_output_present_gpu(output) == 0);
  assert(lame_output_release(output, true, true, false) == 0);
  assert(!fence_active);
  lame_output_destroy(output);
  assert(close(fd) == 0);
  lame_output_card_destroy(card);
}
