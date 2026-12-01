/* Exercise the render node and KMS framebuffer registration without a modeset. */
#include "kms/renderer.h"

#include <GLES2/gl2.h>
#include <drm_fourcc.h>
#include <fcntl.h>
#include <gbm.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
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

static int import_explicit_modifier(struct lame_renderer *renderer, int card) {
  char *path = drmGetRenderDeviceNameFromFd(card);
  if (!path)
    return 1;
  int fd = open(path, O_RDWR | O_CLOEXEC);
  free(path);
  if (fd < 0)
    return 1;
  struct gbm_device *producer = gbm_create_device(fd);
  if (!producer) {
    close(fd);
    return 1;
  }

  uint64_t modifier = DRM_FORMAT_MOD_LINEAR;
  struct gbm_bo *buffer = gbm_bo_create_with_modifiers(producer, 64, 32, GBM_FORMAT_XRGB8888,
                                                      &modifier, 1);
  int failed = 1;
  if (buffer) {
    struct lame_dmabuf_plane plane = {
      .fd = gbm_bo_get_fd_for_plane(buffer, 0),
      .offset = gbm_bo_get_offset(buffer, 0),
      .stride = gbm_bo_get_stride_for_plane(buffer, 0),
    };
    if (plane.fd >= 0) {
      struct lame_image *imported = lame_renderer_import(
        renderer, 64, 32, DRM_FORMAT_XRGB8888, modifier, &plane, 1, 0);
      close(plane.fd);
      if (imported) {
        struct lame_image *copy = lame_renderer_snapshot(renderer, imported, 64, 32);
        if (copy) {
          failed = 0;
          lame_renderer_delete(renderer, copy);
        }
        lame_renderer_delete(renderer, imported);
      }
    }
    gbm_bo_destroy(buffer);
  }
  if (failed)
    fprintf(stderr, "failed to import and copy a DMA-BUF with an explicit linear modifier\n");
  gbm_device_destroy(producer);
  close(fd);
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
    if (lame_gpu_target_end(second, 20, 20) < 0) {
      perror("finish target");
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
    }
  }

  failed |= import_explicit_modifier(renderer, card);
  lame_renderer_delete(renderer, overlay);
  lame_renderer_delete(renderer, image);
  lame_gpu_target_destroy(second, 0);
  lame_gpu_target_destroy(first, 0);
  lame_renderer_destroy(renderer);
  close(card);
  return failed;
}
