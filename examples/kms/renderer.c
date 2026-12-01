#include "renderer.h"

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <drm_fourcc.h>
#include <errno.h>
#include <fcntl.h>
#include <gbm.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

enum { max_planes = 4 };

struct lame_image {
  GLuint texture;
  int channels;
  bool inverted, holds_renderer;
};

struct lame_renderer {
  int fd;
  struct gbm_device *gbm;
  EGLDisplay display;
  EGLContext context;
  PFNGLEGLIMAGETARGETTEXTURE2DOESPROC image_target;
  GLuint program;
  GLint channels;
  GLuint read_fbo;
  struct lame_image *cursor;
  int width, height;
  unsigned references;
};

struct lame_gpu_target {
  struct lame_renderer *renderer;
  struct gbm_bo *bo;
  struct lame_image *image;
  GLuint fbo;
  int card;
  uint32_t fb, width, height;
  uint32_t handles[max_planes];
};

struct buffer_plane {
  int fd;
  uint32_t offset, stride;
};

static const char vertex_shader[] =
  "attribute vec2 position;\n"
  "attribute vec2 uv;\n"
  "varying vec2 texcoord;\n"
  "void main() { gl_Position = vec4(position, 0.0, 1.0); texcoord = uv; }\n";

static const char fragment_shader[] =
  "precision highp float;\n"
  "uniform sampler2D image;\n"
  "uniform int channels;\n"
  "varying vec2 texcoord;\n"
  "void main() {\n"
  "  vec4 color = texture2D(image, texcoord);\n"
  "  if (channels == 1) color = color.bgra;\n"
  "  if (channels == 2) color = color.gbar;\n"
  "  gl_FragColor = color;\n"
  "}\n";

static bool has_extension(const char *list, const char *name) {
  if (!list)
    return false;
  size_t len = strlen(name);
  for (const char *entry = strstr(list, name); entry; entry = strstr(entry + len, name))
    if ((entry == list || entry[-1] == ' ') && (entry[len] == '\0' || entry[len] == ' '))
      return true;
  return false;
}

static GLuint compile_shader(GLenum type, const char *source) {
  GLuint shader = glCreateShader(type);
  if (!shader)
    return 0;
  glShaderSource(shader, 1, &source, NULL);
  glCompileShader(shader);
  GLint compiled = 0;
  glGetShaderiv(shader, GL_COMPILE_STATUS, &compiled);
  if (!compiled) {
    char log[1024] = {0};
    glGetShaderInfoLog(shader, sizeof(log), NULL, log);
    fprintf(stderr, "KMS GLES shader compilation failed: %s\n", log);
    glDeleteShader(shader);
    return 0;
  }
  return shader;
}

static GLuint create_program(void) {
  GLuint vertex = compile_shader(GL_VERTEX_SHADER, vertex_shader);
  GLuint fragment = compile_shader(GL_FRAGMENT_SHADER, fragment_shader);
  GLuint program = 0;
  if (vertex && fragment) {
    program = glCreateProgram();
    glAttachShader(program, vertex);
    glAttachShader(program, fragment);
    glBindAttribLocation(program, 0, "position");
    glBindAttribLocation(program, 1, "uv");
    glLinkProgram(program);
    GLint linked = 0;
    glGetProgramiv(program, GL_LINK_STATUS, &linked);
    if (!linked) {
      glDeleteProgram(program);
      program = 0;
    }
  }
  glDeleteShader(vertex);
  glDeleteShader(fragment);
  return program;
}

static bool make_current(struct lame_renderer *renderer) {
  if (eglGetCurrentContext() == renderer->context)
    return true;
  if (eglMakeCurrent(renderer->display, EGL_NO_SURFACE, EGL_NO_SURFACE, renderer->context))
    return true;
  errno = EIO;
  return false;
}

static struct lame_image *new_image(void) {
  struct lame_image *image = calloc(1, sizeof(*image));
  if (image) {
    glGenTextures(1, &image->texture);
    glBindTexture(GL_TEXTURE_2D, image->texture);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
  }
  return image;
}

static struct lame_image *allocate_image(const uint32_t *pixels, int32_t width, int32_t height) {
  struct lame_image *image = new_image();
  if (!image)
    return NULL;
  glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, width, height, 0, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
  if (glGetError() != GL_NO_ERROR) {
    glDeleteTextures(1, &image->texture);
    free(image);
    errno = EIO;
    return NULL;
  }
  return image;
}

static void host_channels(struct lame_image *image) {
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
  image->channels = 1;
#else
  image->channels = 2;
#endif
}

static struct lame_image *retain_image(struct lame_renderer *renderer, struct lame_image *image) {
  if (image) {
    image->holds_renderer = true;
    renderer->references++;
  }
  return image;
}

struct lame_image *lame_renderer_upload(struct lame_renderer *renderer, const uint32_t *pixels,
                                        int32_t width, int32_t height) {
  if (!make_current(renderer))
    return NULL;
  struct lame_image *image = allocate_image(pixels, width, height);
  if (image)
    host_channels(image);
  return retain_image(renderer, image);
}

void lame_renderer_delete(struct lame_renderer *renderer, struct lame_image *image) {
  if (image) {
    bool release = image->holds_renderer;
    if (make_current(renderer))
      glDeleteTextures(1, &image->texture);
    free(image);
    if (release)
      lame_renderer_destroy(renderer);
  }
}

struct lame_renderer *lame_renderer_create(int card) {
  char *path = drmGetRenderDeviceNameFromFd(card);
  if (!path) {
    errno = ENODEV;
    return NULL;
  }
  int fd = open(path, O_RDWR | O_CLOEXEC);
  int error = errno;
  free(path);
  if (fd < 0) {
    errno = error;
    return NULL;
  }

  struct lame_renderer *renderer = calloc(1, sizeof(*renderer));
  if (!renderer) {
    close(fd);
    return NULL;
  }
  renderer->fd = fd;
  renderer->references = 1;
  renderer->gbm = gbm_create_device(fd);
  if (!renderer->gbm)
    goto failed;
  renderer->display = eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR, renderer->gbm, NULL);
  if (renderer->display == EGL_NO_DISPLAY || !eglInitialize(renderer->display, NULL, NULL))
    goto failed;
  const char *ext = eglQueryString(renderer->display, EGL_EXTENSIONS);
  if (!has_extension(ext, "EGL_EXT_image_dma_buf_import") ||
      !has_extension(ext, "EGL_EXT_image_dma_buf_import_modifiers") ||
      !has_extension(ext, "EGL_KHR_no_config_context") ||
      !has_extension(ext, "EGL_KHR_surfaceless_context") ||
      !eglBindAPI(EGL_OPENGL_ES_API))
    goto failed;
  const EGLint attrs[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
  renderer->context = eglCreateContext(renderer->display, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, attrs);
  if (renderer->context == EGL_NO_CONTEXT || !make_current(renderer))
    goto failed;
  if (!has_extension((const char *)glGetString(GL_EXTENSIONS), "GL_OES_EGL_image"))
    goto failed;
  renderer->image_target = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)
    eglGetProcAddress("glEGLImageTargetTexture2DOES");
  renderer->program = create_program();
  if (!renderer->program || !renderer->image_target)
    goto failed;
  glUseProgram(renderer->program);
  glUniform1i(glGetUniformLocation(renderer->program, "image"), 0);
  renderer->channels = glGetUniformLocation(renderer->program, "channels");
  glEnableVertexAttribArray(0);
  glEnableVertexAttribArray(1);
  glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
  glGenFramebuffers(1, &renderer->read_fbo);

  uint32_t cursor[16 * 8] = {0};
  for (int y = 0; y < 16; y++) {
    int width = y <= 10 ? y * 2 / 3 + 1 : (y <= 13 ? 5 : 3);
    for (int x = 0; x < width; x++)
      cursor[y * 8 + x] = x == 0 || x == width - 1 || y == 15 ? 0xff202020 : 0xffffffff;
  }
  renderer->cursor = allocate_image(cursor, 8, 16);
  if (!renderer->cursor)
    goto failed;
  host_channels(renderer->cursor);
  fprintf(stderr, "KMS GLES renderer %s\n", glGetString(GL_RENDERER));
  return renderer;

failed:
  fprintf(stderr, "KMS EGL renderer unavailable (EGL error 0x%x)\n", eglGetError());
  lame_renderer_destroy(renderer);
  errno = ENOTSUP;
  return NULL;
}

void lame_renderer_destroy(struct lame_renderer *renderer) {
  if (!renderer || --renderer->references != 0)
    return;
  if (renderer->context != EGL_NO_CONTEXT && make_current(renderer)) {
    lame_renderer_delete(renderer, renderer->cursor);
    glDeleteFramebuffers(1, &renderer->read_fbo);
    if (renderer->program)
      glDeleteProgram(renderer->program);
    eglMakeCurrent(renderer->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
  }
  if (renderer->context != EGL_NO_CONTEXT)
    eglDestroyContext(renderer->display, renderer->context);
  if (renderer->display != EGL_NO_DISPLAY)
    eglTerminate(renderer->display);
  if (renderer->gbm)
    gbm_device_destroy(renderer->gbm);
  close(renderer->fd);
  free(renderer);
}

static struct lame_image *import_image(struct lame_renderer *renderer, int32_t width,
                                       int32_t height, uint32_t format, uint64_t modifier,
                                       const struct buffer_plane *planes, int count) {
  static const EGLAttrib keys[max_planes][5] = {
    {EGL_DMA_BUF_PLANE0_FD_EXT, EGL_DMA_BUF_PLANE0_OFFSET_EXT, EGL_DMA_BUF_PLANE0_PITCH_EXT,
     EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT, EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT},
    {EGL_DMA_BUF_PLANE1_FD_EXT, EGL_DMA_BUF_PLANE1_OFFSET_EXT, EGL_DMA_BUF_PLANE1_PITCH_EXT,
     EGL_DMA_BUF_PLANE1_MODIFIER_LO_EXT, EGL_DMA_BUF_PLANE1_MODIFIER_HI_EXT},
    {EGL_DMA_BUF_PLANE2_FD_EXT, EGL_DMA_BUF_PLANE2_OFFSET_EXT, EGL_DMA_BUF_PLANE2_PITCH_EXT,
     EGL_DMA_BUF_PLANE2_MODIFIER_LO_EXT, EGL_DMA_BUF_PLANE2_MODIFIER_HI_EXT},
    {EGL_DMA_BUF_PLANE3_FD_EXT, EGL_DMA_BUF_PLANE3_OFFSET_EXT, EGL_DMA_BUF_PLANE3_PITCH_EXT,
     EGL_DMA_BUF_PLANE3_MODIFIER_LO_EXT, EGL_DMA_BUF_PLANE3_MODIFIER_HI_EXT},
  };
  if (!make_current(renderer))
    return NULL;
  EGLAttrib attrs[7 + 10 * max_planes] = {EGL_WIDTH, width, EGL_HEIGHT, height,
                                         EGL_LINUX_DRM_FOURCC_EXT, format};
  int next = 6;
  for (int i = 0; i < count; i++) {
    attrs[next++] = keys[i][0];
    attrs[next++] = planes[i].fd;
    attrs[next++] = keys[i][1];
    attrs[next++] = planes[i].offset;
    attrs[next++] = keys[i][2];
    attrs[next++] = planes[i].stride;
    if (modifier != DRM_FORMAT_MOD_INVALID) {
      attrs[next++] = keys[i][3];
      attrs[next++] = (uint32_t)modifier;
      attrs[next++] = (uint32_t)(modifier >> 32);
    }
  }
  attrs[next] = EGL_NONE;
  EGLImage backing = eglCreateImage(renderer->display, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT,
                                    NULL, attrs);
  if (backing == EGL_NO_IMAGE) {
    errno = EINVAL;
    return NULL;
  }
  struct lame_image *image = new_image();
  if (image)
    renderer->image_target(GL_TEXTURE_2D, backing);
  eglDestroyImage(renderer->display, backing);
  if (glGetError() != GL_NO_ERROR) {
    lame_renderer_delete(renderer, image);
    errno = EINVAL;
    return NULL;
  }
  return image;
}

static bool attach_image(GLuint fbo, const struct lame_image *image) {
  glBindFramebuffer(GL_FRAMEBUFFER, fbo);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, image->texture, 0);
  if (glCheckFramebufferStatus(GL_FRAMEBUFFER) == GL_FRAMEBUFFER_COMPLETE)
    return true;
  errno = EIO;
  return false;
}

static void begin_draw(struct lame_renderer *renderer, GLuint fbo, int width, int height) {
  glBindFramebuffer(GL_FRAMEBUFFER, fbo);
  glViewport(0, 0, width, height);
  renderer->width = width;
  renderer->height = height;
}

struct lame_gpu_target *lame_gpu_target_create(struct lame_renderer *renderer, int card,
                                              uint32_t width, uint32_t height) {
  struct lame_gpu_target *target = calloc(1, sizeof(*target));
  if (!target)
    return NULL;
  target->renderer = renderer;
  target->card = card;
  target->width = width;
  target->height = height;

  const uint32_t usage = GBM_BO_USE_SCANOUT | GBM_BO_USE_RENDERING | GBM_BO_USE_LINEAR;
  target->bo = gbm_bo_create(renderer->gbm, width, height, GBM_FORMAT_XRGB8888, usage);
  if (!target->bo)
    goto failed;

  int count = gbm_bo_get_plane_count(target->bo);
  if (count < 1 || count > max_planes) {
    errno = ENOTSUP;
    goto failed;
  }
  uint64_t modifier = gbm_bo_get_modifier(target->bo);
  struct buffer_plane planes[max_planes];
  uint32_t pitches[max_planes] = {0}, offsets[max_planes] = {0};
  uint64_t modifiers[max_planes] = {0};
  int exported = 0;

  for (int i = 0; i < count; i++) {
    int fd = gbm_bo_get_fd_for_plane(target->bo, i);
    if (fd < 0)
      goto close_planes;
    pitches[i] = gbm_bo_get_stride_for_plane(target->bo, i);
    offsets[i] = gbm_bo_get_offset(target->bo, i);
    modifiers[i] = modifier;
    planes[exported++] = (struct buffer_plane){fd, offsets[i], pitches[i]};
    if (drmPrimeFDToHandle(card, fd, &target->handles[i]) < 0)
      goto close_planes;
  }
  target->image = import_image(renderer, width, height, DRM_FORMAT_XRGB8888, modifier, planes, count);

close_planes:
  {
    int error = errno;
    for (int i = 0; i < exported; i++)
      close(planes[i].fd);
    errno = error;
  }
  if (!target->image)
    goto failed;

  int result;
  if (modifier == DRM_FORMAT_MOD_INVALID || modifier == DRM_FORMAT_MOD_LINEAR) {
    // Implicit linear scanout works with drivers that omit the ADDFB2 modifier capability.
    result = drmModeAddFB2(card, width, height, DRM_FORMAT_XRGB8888, target->handles, pitches,
                          offsets, &target->fb, 0);
  } else {
    result = drmModeAddFB2WithModifiers(card, width, height, DRM_FORMAT_XRGB8888, target->handles,
                                       pitches, offsets, modifiers, &target->fb, DRM_MODE_FB_MODIFIERS);
  }
  if (result < 0)
    goto failed;
  glGenFramebuffers(1, &target->fbo);
  if (!attach_image(target->fbo, target->image))
    goto failed;
  if (lame_gpu_target_begin(target) < 0 || lame_gpu_target_end(target, -1, -1) < 0)
    goto failed;
  return target;

failed:
  {
    int error = errno;
    lame_gpu_target_destroy(target, 0);
    errno = error;
    return NULL;
  }
}

uint32_t lame_gpu_target_fb(const struct lame_gpu_target *target) {
  return target->fb;
}

void lame_gpu_target_destroy(struct lame_gpu_target *target, int preserve) {
  if (!target)
    return;
  if (target->fb) {
    if (!preserve) {
      drmModeRmFB(target->card, target->fb);
    } else {
#ifdef DRM_IOCTL_MODE_CLOSEFB
      struct drm_mode_closefb request = {.fb_id = target->fb};
      if (drmIoctl(target->card, DRM_IOCTL_MODE_CLOSEFB, &request) == 0)
        fprintf(stderr, "KMS retained GPU scanout framebuffer %u for handover\n", target->fb);
      else
        fprintf(stderr, "KMS could not retain GPU scanout framebuffer %u: %s\n",
                target->fb, strerror(errno));
#endif
    }
  }
  for (int i = 0; i < max_planes && target->handles[i]; i++) {
    bool first = true;
    for (int j = 0; j < i; j++)
      if (target->handles[i] == target->handles[j])
        first = false;
    if (first)
      drmCloseBufferHandle(target->card, target->handles[i]);
  }
  if (target->fbo && make_current(target->renderer))
    glDeleteFramebuffers(1, &target->fbo);
  lame_renderer_delete(target->renderer, target->image);
  if (target->bo)
    gbm_bo_destroy(target->bo);
  free(target);
}

int lame_gpu_target_begin(struct lame_gpu_target *target) {
  if (!make_current(target->renderer))
    return -1;
  begin_draw(target->renderer, target->fbo, target->width, target->height);
  glClearColor(0, 0, 0, 1);
  glClear(GL_COLOR_BUFFER_BIT);
  glEnable(GL_BLEND);
  return 0;
}

static void transform_uv(int32_t transform, double x, double y, double *u, double *v) {
  switch (transform) {
    case 1: *u = y; *v = 1 - x; break;
    case 2: *u = 1 - x; *v = 1 - y; break;
    case 3: *u = 1 - y; *v = x; break;
    case 4: *u = 1 - x; *v = y; break;
    case 5: *u = y; *v = x; break;
    case 6: *u = x; *v = 1 - y; break;
    case 7: *u = 1 - y; *v = 1 - x; break;
    default: *u = x; *v = y; break;
  }
}

void lame_renderer_draw(struct lame_renderer *renderer, const struct lame_image *image,
                        int64_t x, int64_t y, int32_t width, int32_t height,
                        int32_t scale, int32_t transform) {
  int64_t right = x + width, bottom = y + height;
  if (right <= 0 || bottom <= 0 || x >= renderer->width || y >= renderer->height)
    return;
  double left = x < 0 ? 0 : x, top = y < 0 ? 0 : y;
  double clip_right = right > renderer->width ? renderer->width : right;
  double clip_bottom = bottom > renderer->height ? renderer->height : bottom;
  double corners[4][2] = {{left, top}, {clip_right, top}, {left, clip_bottom},
                          {clip_right, clip_bottom}};
  GLfloat vertices[4][4];
  for (int i = 0; i < 4; i++) {
    double sx = corners[i][0], sy = corners[i][1];
    // Match the CPU renderer's first source pixel in each scale-by-scale block.
    double adjust = 0.5 / scale - 0.5;
    double u, v;
    transform_uv(transform, (sx - x + adjust) / width, (sy - y + adjust) / height, &u, &v);
    vertices[i][0] = sx * 2 / renderer->width - 1;
    vertices[i][1] = sy * 2 / renderer->height - 1;
    vertices[i][2] = u;
    vertices[i][3] = image->inverted ? 1 - v : v;
  }
  glUniform1i(renderer->channels, image->channels);
  glBindTexture(GL_TEXTURE_2D, image->texture);
  glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, sizeof(vertices[0]), &vertices[0][0]);
  glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, sizeof(vertices[0]), &vertices[0][2]);
  glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
}

int lame_gpu_target_end(struct lame_gpu_target *target, int cursor_x, int cursor_y) {
  struct lame_renderer *renderer = target->renderer;
  if (cursor_x >= 0 && cursor_y >= 0)
    lame_renderer_draw(renderer, renderer->cursor, cursor_x, cursor_y, 8, 16, 1, 0);
  // Complete writes before handing this BO to legacy KMS page flip.
  glFinish();
  if (glGetError() == GL_NO_ERROR)
    return 0;
  errno = EIO;
  return -1;
}

int lame_renderer_read(struct lame_renderer *renderer, struct lame_image *image,
                       uint32_t *pixels, int32_t width, int32_t height) {
  if (!make_current(renderer) || !attach_image(renderer->read_fbo, image))
    return -1;
  glReadPixels(0, 0, width, height, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
  if (glGetError() != GL_NO_ERROR) {
    errno = EIO;
    return -1;
  }
  if (image->channels == 0) {
    for (size_t i = 0; i < (size_t)width * height; i++) {
      const uint8_t *rgba = (const uint8_t *)&pixels[i];
      pixels[i] = (uint32_t)rgba[3] << 24 | (uint32_t)rgba[0] << 16 |
                  (uint32_t)rgba[1] << 8 | (uint32_t)rgba[2];
    }
  }
  return 0;
}
