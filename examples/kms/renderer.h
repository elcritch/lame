#ifndef LAME_KMS_RENDERER_H
#define LAME_KMS_RENDERER_H

#include <stdint.h>

struct lame_renderer;
struct lame_image;
struct lame_gpu_target;

struct lame_renderer *lame_renderer_create(int card);
void lame_renderer_destroy(struct lame_renderer *renderer);

struct lame_image *lame_renderer_upload(struct lame_renderer *renderer, const uint32_t *pixels,
                                        int32_t width, int32_t height);
void lame_renderer_delete(struct lame_renderer *renderer, struct lame_image *image);
int lame_renderer_read(struct lame_renderer *renderer, struct lame_image *image,
                       uint32_t *pixels, int32_t width, int32_t height);
void lame_renderer_draw(struct lame_renderer *renderer, const struct lame_image *image,
                        int64_t x, int64_t y, int32_t width, int32_t height,
                        int32_t scale, int32_t transform);

struct lame_gpu_target *lame_gpu_target_create(struct lame_renderer *renderer, int card,
                                              uint32_t width, uint32_t height);
uint32_t lame_gpu_target_fb(const struct lame_gpu_target *target);
void lame_gpu_target_destroy(struct lame_gpu_target *target, int preserve);
int lame_gpu_target_begin(struct lame_gpu_target *target);
int lame_gpu_target_end(struct lame_gpu_target *target, int cursor_x, int cursor_y);

#endif
