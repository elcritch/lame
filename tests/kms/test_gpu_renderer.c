/* Exercise the render node and KMS framebuffer registration without a modeset. */
#include "kms/renderer.h"

#include <GLES2/gl2.h>
#include <drm_fourcc.h>
#include <fcntl.h>
#include <gbm.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <xf86drm.h>

static int sample(int x, int y, uint32_t expected) {
  uint8_t rgba[4] = {0};
  glReadPixels(x, y, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, rgba);
  uint32_t pixel = (uint32_t)rgba[3] << 24 | (uint32_t)rgba[0] << 16 |
                   (uint32_t)rgba[1] << 8 | (uint32_t)rgba[2];
  if (pixel != expected) {
    fprintf(stderr, "(%d, %d) expected %08x, got %08x\n", x, y, expected, pixel);
    return 1;
  }
  return 0;
}

static struct lame_image *import_explicit_image(struct lame_renderer *renderer, int card,
                                               uint32_t width, uint32_t height) {
  char *path = drmGetRenderDeviceNameFromFd(card);
  if (!path)
    return NULL;
  int fd = open(path, O_RDWR | O_CLOEXEC);
  free(path);
  if (fd < 0)
    return NULL;
  struct gbm_device *producer = gbm_create_device(fd);
  if (!producer) {
    close(fd);
    return NULL;
  }

  uint64_t modifier = DRM_FORMAT_MOD_LINEAR;
  struct gbm_bo *buffer = gbm_bo_create_with_modifiers(producer, width, height, GBM_FORMAT_XRGB8888,
                                                      &modifier, 1);
  struct lame_image *imported = NULL;
  if (buffer) {
    struct lame_dmabuf_plane plane = {
      .fd = gbm_bo_get_fd_for_plane(buffer, 0),
      .offset = gbm_bo_get_offset(buffer, 0),
      .stride = gbm_bo_get_stride_for_plane(buffer, 0),
    };
    if (plane.fd >= 0) {
      imported = lame_renderer_import(
        renderer, width, height, DRM_FORMAT_XRGB8888, modifier, &plane, 1, 0);
      close(plane.fd);
    }
    gbm_bo_destroy(buffer);
  }
  gbm_device_destroy(producer);
  close(fd);
  return imported;
}

static int wait_for_gpu(struct lame_renderer *renderer, void *fence) {
  int ready = fence ? 0 : 1;
  for (unsigned attempt = 0; !ready && attempt < 2000; attempt++) {
    ready = lame_renderer_fence_ready(renderer, fence);
    if (!ready)
      usleep(1000);
  }
  return ready;
}

static int check_explicit_modifier(struct lame_renderer *renderer, int card) {
  struct lame_image *image = import_explicit_image(renderer, card, 64, 32);
  if (image) {
    void *fence = NULL;
    struct lame_image *copy = lame_renderer_snapshot_fenced(renderer, image, 64, 32, &fence);
    int ready = wait_for_gpu(renderer, fence);
    if (fence)
      lame_renderer_destroy_fence(renderer, fence);
    lame_renderer_delete(renderer, image);
    if (copy) {
      lame_renderer_delete(renderer, copy);
      if (ready > 0) {
        printf("DMA-BUF GPU copy completed (%s)\n", fence ? "EGL fence" : "synchronous fallback");
        return 0;
      }
    }
  }
  fprintf(stderr, "failed to import and copy a DMA-BUF with an explicit linear modifier\n");
  return 1;
}

static int check_partial_redraw(struct lame_renderer *renderer, struct lame_gpu_target *target,
                                const struct lame_image *image) {
  const struct lame_damage damage = {18, 19, 15, 20};
  if (lame_gpu_target_begin_damage(target, &damage) < 0)
    return 1;
  lame_renderer_draw_surface(renderer, image, 0, 0, 128, 64, 1, 0, UINT32_MAX,
                             0, 0, 1, 1);
  if (lame_gpu_target_end(target, 27, 21) < 0)
    return 1;
  int failed = sample(17, 20, 0xff000000) | sample(18, 20, 0xffff0000) |
               sample(20, 20, 0xffff0000) | sample(27, 21, 0xff202020) |
               sample(33, 25, 0xff000000) | sample(3, 1, 0xff7f8000);

  const struct lame_damage empty = {0};
  if (lame_gpu_target_begin_damage(target, &empty) < 0 ||
      lame_gpu_target_end(target, -1, -1) < 0)
    return 1;
  return failed | sample(27, 21, 0xff202020) | sample(3, 1, 0xff7f8000);
}

static int check_shm_update(struct lame_renderer *renderer, struct lame_gpu_target *target) {
  const uint32_t original[12] = {
    0xffff0000, 0xffff0000, 0xffff0000, 0xffff0000,
    0xffff0000, 0xffff0000, 0xffff0000, 0xffff0000,
    0xffff0000, 0xffff0000, 0xffff0000, 0xffff0000,
  };
  const uint32_t patch[4] = {0xff0000ff, 0x80008000, 0xff00ffff, 0xffffffff};
  struct lame_image *image = lame_renderer_upload(renderer, original, 4, 3);
  int failed = 1;
  if (image && lame_renderer_update(renderer, image, patch, 3, 1, 2, 2) < 0 &&
      lame_renderer_update(renderer, image, patch, 1, 1, 2, 2) == 0 &&
      lame_gpu_target_begin(target) == 0) {
    lame_renderer_draw(renderer, image, 0, 0, 4, 3, 1, 0);
    if (lame_gpu_target_end(target, -1, -1) == 0) {
      failed = sample(0, 1, 0xffff0000) | sample(1, 1, 0xff0000ff) |
               sample(2, 1, 0xff008000) | sample(3, 1, 0xffff0000) |
               sample(1, 0, 0xffff0000) | sample(1, 2, 0xff00ffff) |
               sample(2, 2, 0xffffffff);
    }
  }
  lame_renderer_delete(renderer, image);
  if (failed)
    fprintf(stderr, "partial SHM texture update failed\n");
  return failed;
}

static uint64_t now_ns(void) {
  struct timespec time;
  if (clock_gettime(CLOCK_MONOTONIC, &time) < 0) {
    perror("clock_gettime");
    exit(1);
  }
  return (uint64_t)time.tv_sec * 1000000000 + time.tv_nsec;
}

static int compare_samples(const void *left, const void *right) {
  uint64_t a = *(const uint64_t *)left, b = *(const uint64_t *)right;
  return (a > b) - (a < b);
}

static void report_samples(const char *workload, uint64_t *samples, size_t count) {
  qsort(samples, count, sizeof(samples[0]), compare_samples);
  printf("%s: median %.3f ms, p95 %.3f ms\n", workload,
         samples[count / 2] / 1e6, samples[count * 95 / 100 - 1] / 1e6);
}

static int benchmark_redraw(struct lame_renderer *renderer, int card,
                            const struct lame_image *image, const struct lame_image *overlay) {
  enum { width = 3840, height = 2160, frames = 180, warmup = 24 };
  struct lame_gpu_target *targets[2] = {
    lame_gpu_target_create(renderer, card, width, height),
    lame_gpu_target_create(renderer, card, width, height),
  };
  int failed = 1;
  if (!targets[0] || !targets[1])
    goto done;

  printf("GLES renderer: %s\n", glGetString(GL_RENDERER));
  printf("Offscreen %dx%d, two scanout targets, %d timed frames per workload\n",
         width, height, frames);
  uint64_t samples[2][frames];
  for (int i = -warmup; i < frames; i++) {
    for (int sparse = 0; sparse < 2; sparse++) {
      const struct lame_damage area = {1800 + (i & 1), 1000, 129, 64};
      struct lame_gpu_target *target = targets[i & 1];
      uint64_t start = now_ns();
      if (lame_gpu_target_begin_damage(target, sparse ? &area : NULL) < 0)
        goto done;
      lame_renderer_draw_surface(renderer, image, 0, 0, width, height, 1, 0, UINT32_MAX,
                                 0, 0, 1, 1);
      lame_renderer_draw_surface(renderer, overlay, 1280, 720, 1280, 720, 1, 0, UINT32_MAX,
                                 0, 0, 1, 1);
      lame_renderer_draw(renderer, image, 1800 + (i & 1), 1000, 4, 2, 1, 0);
      if (lame_gpu_target_end(target, 1812 + (i & 1), 1004) < 0)
        goto done;
      if (i >= 0)
        samples[sparse][i] = now_ns() - start;
    }
  }
  report_samples("Full redraw", samples[0], frames);
  report_samples("129x64 redraw", samples[1], frames);
  failed = 0;

done:
  if (failed)
    perror("4K offscreen redraw");
  lame_gpu_target_destroy(targets[1], 0);
  lame_gpu_target_destroy(targets[0], 0);
  return failed;
}

static int benchmark_shm_upload(struct lame_renderer *renderer) {
  enum { width = 3840, height = 2160, patch_width = 129, patch_height = 64,
         frames = 180, warmup = 24 };
  uint32_t *pixels = calloc((size_t)width * height, sizeof(*pixels));
  if (!pixels)
    return 1;
  struct lame_image *image = lame_renderer_upload(renderer, pixels, width, height);
  uint64_t samples[2][frames];
  int failed = 1;
  if (!image)
    goto done;
  for (int i = -warmup; i < frames; i++) {
    uint64_t start = now_ns();
    struct lame_image *full = lame_renderer_upload(renderer, pixels, width, height);
    if (!full)
      goto done;
    glFinish();
    if (i >= 0)
      samples[0][i] = now_ns() - start;
    lame_renderer_delete(renderer, full);

    start = now_ns();
    if (lame_renderer_update(renderer, image, pixels, 1800, 1000, patch_width, patch_height) < 0)
      goto done;
    glFinish();
    if (i >= 0)
      samples[1][i] = now_ns() - start;
  }
  report_samples("4K SHM texture upload", samples[0], frames);
  report_samples("129x64 SHM texture update", samples[1], frames);
  failed = 0;

done:
  if (failed)
    perror("4K SHM texture benchmark");
  lame_renderer_delete(renderer, image);
  free(pixels);
  return failed;
}

static int benchmark_snapshot(struct lame_renderer *renderer, int card) {
  enum { width = 3840, height = 2160, frames = 180, warmup = 24 };
  struct lame_image *image = import_explicit_image(renderer, card, width, height);
  int failed = 1;
  if (!image)
    goto done;
  uint64_t samples[frames];
  for (int i = -warmup; i < frames; i++) {
    uint64_t start = now_ns();
    struct lame_image *copy = lame_renderer_snapshot(renderer, image, width, height);
    if (!copy)
      goto done;
    if (i >= 0)
      samples[i] = now_ns() - start;
    lame_renderer_delete(renderer, copy);
  }
  report_samples("4K DMA-BUF snapshot", samples, frames);
  failed = 0;

done:
  if (failed)
    perror("4K DMA-BUF snapshot benchmark");
  lame_renderer_delete(renderer, image);
  return failed;
}

int main(int argc, char **argv) {
  const char *card_name = argc > 1 ? argv[1] : "/dev/dri/card0";
  int card = open(card_name, O_RDWR | O_CLOEXEC);
  if (card < 0) {
    perror(card_name);
    return 1;
  }
  struct lame_renderer *renderer = lame_renderer_create(card);
  if (!renderer) {
    perror("create GPU renderer");
    close(card);
    return 1;
  }
  struct lame_gpu_target *first = lame_gpu_target_create(renderer, card, 128, 64);
  struct lame_gpu_target *second = lame_gpu_target_create(renderer, card, 128, 64);
  const uint32_t pattern[8] = {
    0xffff0000, 0xff00ff00, 0xff00ff00, 0xff00ff00,
    0xff0000ff, 0xffffffff, 0xffffffff, 0xffffffff,
  };
  const uint32_t premultiplied = 0x80008000;
  struct lame_image *image = lame_renderer_upload(renderer, pattern, 4, 2);
  struct lame_image *overlay = lame_renderer_upload(renderer, &premultiplied, 1, 1);

  int failed = 1;
  if (!first || !second || !image || !overlay) {
    perror("allocate GPU buffers");
  } else if (lame_gpu_target_fb(first) == lame_gpu_target_fb(second)) {
    fprintf(stderr, "expected two distinct KMS framebuffers\n");
  } else if (lame_gpu_target_begin(second) < 0) {
    perror("begin target");
  } else {
    lame_renderer_draw(renderer, image, 2, 1, 2, 4, 1, 1);
    lame_renderer_draw(renderer, image, -1, 0, 2, 1, 2, 0);
    lame_renderer_draw(renderer, overlay, 3, 1, 1, 1, 1, 0);
    lame_renderer_draw_surface(renderer, image, -1, 10, 4, 4, 1, 1, UINT32_MAX,
                               0.125, 0.0625, 0.75, 0.375);
    lame_renderer_draw(renderer, image, 8, 10, 4, 2, 1, 0);
    lame_renderer_draw_surface(renderer, overlay, 8, 10, 1, 1, 1, 0, 0x80000000,
                               0, 0, 0, 0);
    lame_renderer_draw_surface(renderer, overlay, 7, 10, 1, 1, 1, 0, 0,
                               0, 0, 0, 0);
    lame_renderer_draw_surface(renderer, overlay, 6, 10, 1, 1, 1, 0, 0x80000000,
                               0, 0, 1, 1);
    void *fence = NULL;
    if (lame_gpu_target_end_fenced(second, 20, 20, &fence) < 0) {
      perror("finish target");
    } else if (wait_for_gpu(renderer, fence) <= 0) {
      fprintf(stderr, "waiting for scanout fence failed\n");
    } else {
      failed = sample(0, 0, 0xff00ff00) |
               sample(2, 1, 0xff0000ff) | sample(3, 1, 0xff7f8000) |
               sample(2, 4, 0xffffffff) | sample(3, 4, 0xff00ff00) |
               sample(4, 4, 0xff000000) | sample(20, 20, 0xff202020) |
               sample(0, 10, 0xff0000ff) | sample(1, 10, 0xffff0000) |
               sample(0, 12, 0xffffffff) | sample(2, 13, 0xff00ff00) |
               sample(3, 13, 0xff000000) | sample(0, 14, 0xff000000) |
               sample(8, 10, 0xffbf4000) | sample(7, 10, 0xff000000) |
               sample(6, 10, 0xff004000);
      failed |= check_partial_redraw(renderer, second, image);
      failed |= check_shm_update(renderer, second);
    }
    if (fence)
      lame_renderer_discard_fence(renderer, fence);
  }

  failed |= check_explicit_modifier(renderer, card);
  if (!failed && argc > 2 && !strcmp(argv[2], "--benchmark-4k")) {
    failed |= benchmark_redraw(renderer, card, image, overlay);
    failed |= benchmark_shm_upload(renderer);
    failed |= benchmark_snapshot(renderer, card);
  }
  lame_renderer_delete(renderer, overlay);
  lame_renderer_delete(renderer, image);
  lame_gpu_target_destroy(second, 0);
  lame_gpu_target_destroy(first, 0);
  lame_renderer_destroy(renderer);
  close(card);
  return failed;
}
