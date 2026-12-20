#ifndef LAME_KMS_RENDERER_H
#define LAME_KMS_RENDERER_H

#include <stdint.h>
#include "damage.h"

struct lame_renderer;
struct lame_image;
struct lame_gpu_target;

enum { LAME_NATIVE_CURSOR_WIDTH = 8, LAME_NATIVE_CURSOR_HEIGHT = 16 };

struct lame_dmabuf_plane {
  int fd;
  uint32_t offset, stride;
};

struct lame_dmabuf_format {
  uint32_t fourcc;
  uint64_t modifier;
  int planes;
};

struct lame_renderer *lame_renderer_create(int card);
void lame_renderer_destroy(struct lame_renderer *renderer);
int lame_renderer_open_node(const struct lame_renderer *renderer);

int lame_renderer_dmabuf_format(const struct lame_renderer *renderer, int index,
                                struct lame_dmabuf_format *format);
int lame_renderer_dmabuf_device(const struct lame_renderer *renderer, uint8_t *bytes, int capacity);
int lame_renderer_dmabuf_table(const struct lame_renderer *renderer, uint32_t *size);
struct lame_image *lame_renderer_import(struct lame_renderer *renderer, int32_t width,
                                        int32_t height, uint32_t format, uint64_t modifier,
                                        const struct lame_dmabuf_plane *planes, int count,
                                        uint32_t flags);
struct lame_image *lame_renderer_snapshot(struct lame_renderer *renderer,
                                          struct lame_image *image, int32_t width, int32_t height);

/* A null returned fence means the copy completed synchronously. */
struct lame_image *lame_renderer_snapshot_fenced(struct lame_renderer *renderer,
                                                 struct lame_image *image, int32_t width,
                                                 int32_t height, void **fence);
int lame_renderer_fence_ready(struct lame_renderer *renderer, void *fence);
void lame_renderer_destroy_fence(struct lame_renderer *renderer, void *fence);

struct lame_image *lame_renderer_upload(struct lame_renderer *renderer, const uint32_t *pixels,
                                        int32_t width, int32_t height);
/* Updates a packed, host-order rectangle of a compositor-owned SHM texture. */
int lame_renderer_update(struct lame_renderer *renderer, struct lame_image *image,
                         const uint32_t *pixels, int32_t x, int32_t y,
                         int32_t width, int32_t height);
void lame_renderer_delete(struct lame_renderer *renderer, struct lame_image *image);
int lame_renderer_read(struct lame_renderer *renderer, struct lame_image *image,
                       uint32_t *pixels, int32_t width, int32_t height);
void lame_renderer_draw(struct lame_renderer *renderer, const struct lame_image *image,
                        int64_t x, int64_t y, int32_t width, int32_t height,
                        int32_t scale, int32_t transform);
/* Source bounds are normalized in transformed texture coordinates. Zero width uses buffer scale. */
void lame_renderer_draw_surface(struct lame_renderer *renderer, const struct lame_image *image,
                                int64_t x, int64_t y, int64_t width, int64_t height,
                                int32_t scale, int32_t transform, uint32_t opacity,
                                double source_x, double source_y,
                                double source_width, double source_height);

struct lame_gpu_target *lame_gpu_target_create(struct lame_renderer *renderer, int card,
                                              uint32_t width, uint32_t height);
uint32_t lame_gpu_target_fb(const struct lame_gpu_target *target);
void lame_gpu_target_destroy(struct lame_gpu_target *target, int preserve);
int lame_gpu_target_begin(struct lame_gpu_target *target);
/* A clipped output rectangle, or NULL for a complete redraw. */
int lame_gpu_target_begin_damage(struct lame_gpu_target *target, const struct lame_damage *damage);
int lame_gpu_target_end(struct lame_gpu_target *target, int cursor_x, int cursor_y);
/* Wait for a returned fence before submitting this target to KMS. */
int lame_gpu_target_end_fenced(struct lame_gpu_target *target, int cursor_x, int cursor_y,
                               void **fence);
void lame_renderer_discard_fence(struct lame_renderer *renderer, void *fence);
/* Reads the color target into packed, opaque, host-order ARGB pixels. */
int lame_gpu_target_read(struct lame_gpu_target *target, uint32_t *pixels);

#endif
