#include "renderer.h"
#include "cursor.h"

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
#include <sys/stat.h>
#include <unistd.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

enum { max_planes = 4, max_formats = 256, max_import_bytes = 256 * 1024 * 1024 };

struct feedback_entry {
  uint32_t fourcc, padding;
  uint64_t modifier;
};

_Static_assert(sizeof(struct feedback_entry) == 16, "linux-dmabuf feedback entry size");

struct lame_image {
  GLuint texture;
  int32_t upload_width, upload_height;
  int channels;
  bool inverted, holds_renderer;
  size_t imported_bytes;
};

struct lame_renderer {
  int fd;
  struct gbm_device *gbm;
  EGLDisplay display;
  EGLContext context;
  bool fence_sync;
  PFNGLEGLIMAGETARGETTEXTURE2DOESPROC image_target;
  GLuint program;
  GLint channels, opacity;
  GLuint read_fbo;
  struct lame_image *cursor;
  int width, height;
  struct lame_damage clip;
  unsigned references;
  struct lame_dmabuf_format formats[max_formats];
  int format_count, format_table;
  dev_t device;
  size_t imported_bytes;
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

static const char vertex_shader[] =
  "attribute vec2 position;\n"
  "attribute vec2 uv;\n"
  "varying vec2 texcoord;\n"
  "void main() { gl_Position = vec4(position, 0.0, 1.0); texcoord = uv; }\n";

static const char fragment_shader[] =
  "precision highp float;\n"
  "uniform sampler2D image;\n"
  "uniform int channels;\n"
  "uniform float opacity;\n"
  "varying vec2 texcoord;\n"
  "void main() {\n"
  "  vec4 color = texture2D(image, texcoord);\n"
  "  if (channels == 1) color = color.bgra;\n"
  "  if (channels == 2) color = color.gbar;\n"
  "  if (channels == 3) color.a = 1.0;\n"
  "  gl_FragColor = color * opacity;\n"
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
  if (image) {
    host_channels(image);
    image->upload_width = width;
    image->upload_height = height;
  }
  return retain_image(renderer, image);
}

int lame_renderer_update(struct lame_renderer *renderer, struct lame_image *image,
                         const uint32_t *pixels, int32_t x, int32_t y,
                         int32_t width, int32_t height) {
  if (!image || !pixels || x < 0 || y < 0 || width <= 0 || height <= 0 ||
      x > image->upload_width - width || y > image->upload_height - height) {
    errno = EINVAL;
    return -1;
  }
  if (!make_current(renderer))
    return -1;
  glBindTexture(GL_TEXTURE_2D, image->texture);
  glTexSubImage2D(GL_TEXTURE_2D, 0, x, y, width, height, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
  if (glGetError() != GL_NO_ERROR) {
    errno = EIO;
    return -1;
  }
  return 0;
}

void lame_renderer_delete(struct lame_renderer *renderer, struct lame_image *image) {
  if (image) {
    bool release = image->holds_renderer;
    renderer->imported_bytes -= image->imported_bytes;
    if (make_current(renderer))
      glDeleteTextures(1, &image->texture);
    free(image);
    if (release)
      lame_renderer_destroy(renderer);
  }
}

static void add_format(struct lame_renderer *renderer, uint32_t fourcc,
                       uint64_t modifier, int planes) {
  if (planes < 1 || planes > max_planes || renderer->format_count == max_formats)
    return;
  for (int i = 0; i < renderer->format_count; i++)
    if (renderer->formats[i].fourcc == fourcc && renderer->formats[i].modifier == modifier)
      return;
  renderer->formats[renderer->format_count++] = (struct lame_dmabuf_format){
    .fourcc = fourcc, .modifier = modifier, .planes = planes,
  };
}

static int create_format_table(const struct lame_renderer *renderer) {
  struct feedback_entry entries[max_formats];
  for (int i = 0; i < renderer->format_count; i++)
    entries[i] = (struct feedback_entry){
      .fourcc = renderer->formats[i].fourcc, .modifier = renderer->formats[i].modifier,
    };

  char path[] = "/tmp/lame-dmabuf.XXXXXX";
  int writable = mkstemp(path);
  if (writable < 0)
    return -1;
  if (fcntl(writable, F_SETFD, FD_CLOEXEC) < 0) {
    unlink(path);
    close(writable);
    return -1;
  }

  size_t bytes = renderer->format_count * sizeof(entries[0]), done = 0;
  while (done < bytes) {
    ssize_t count = write(writable, (const char *)entries + done, bytes - done);
    if (count < 0 && errno == EINTR)
      continue;
    if (count <= 0)
      break;
    done += count;
  }
  int fd = done == bytes ? open(path, O_RDONLY | O_CLOEXEC) : -1;
  unlink(path);
  close(writable);
  return fd;
}

static void query_formats(struct lame_renderer *renderer) {
  PFNEGLQUERYDMABUFFORMATSEXTPROC query =
    (PFNEGLQUERYDMABUFFORMATSEXTPROC)eglGetProcAddress("eglQueryDmaBufFormatsEXT");
  PFNEGLQUERYDMABUFMODIFIERSEXTPROC query_modifiers =
    (PFNEGLQUERYDMABUFMODIFIERSEXTPROC)eglGetProcAddress("eglQueryDmaBufModifiersEXT");
  EGLint count = 0, formats[max_formats];
  if (!query || !query_modifiers ||
      !query(renderer->display, max_formats, formats, &count))
    return;
  const uint32_t supported[] = {DRM_FORMAT_XRGB8888, DRM_FORMAT_ARGB8888,
                                DRM_FORMAT_XBGR8888, DRM_FORMAT_ABGR8888};
  for (unsigned i = 0; i < sizeof(supported) / sizeof(supported[0]); i++) {
    uint32_t format = supported[i];
    bool found = false;
    for (int j = 0; j < count && j < max_formats; j++)
      if ((uint32_t)formats[j] == format)
        found = true;
    if (!found)
      continue;

    EGLint modifiers_count = 0;
    EGLuint64KHR modifiers[max_formats];
    EGLBoolean external_only[max_formats];
    if (!query_modifiers(renderer->display, format, max_formats,
                         modifiers, external_only, &modifiers_count))
      continue;

    int previous = renderer->format_count;
    bool implicit = false;
    for (int j = 0; j < modifiers_count && j < max_formats; j++) {
      if (external_only[j])
        continue;
      if (modifiers[j] == DRM_FORMAT_MOD_INVALID) {
        implicit = true;
      } else {
        int planes = gbm_device_get_format_modifier_plane_count(renderer->gbm, format, modifiers[j]);
        if (modifiers[j] == DRM_FORMAT_MOD_LINEAR && planes < 1)
          planes = 1;
        add_format(renderer, format, modifiers[j], planes);
      }
    }
    // Keep implicit import available when the driver reports no explicit
    // layouts. VirGL can report DRM_FORMAT_MOD_INVALID as its only modifier.
    if (implicit || modifiers_count == 0 || renderer->format_count > previous)
      add_format(renderer, format, DRM_FORMAT_MOD_INVALID, 1);
  }
  if (renderer->format_count > 0) {
    struct stat status;
    if (fstat(renderer->fd, &status) == 0) {
      renderer->device = status.st_rdev;
      renderer->format_table = create_format_table(renderer);
    }
    fprintf(stderr, "KMS advertised %d DMA-BUF format/modifier pairs\n", renderer->format_count);
  }
}

int lame_renderer_dmabuf_format(const struct lame_renderer *renderer, int index,
                                struct lame_dmabuf_format *format) {
  if (index < 0 || index >= renderer->format_count)
    return 0;
  *format = renderer->formats[index];
  return 1;
}

int lame_renderer_dmabuf_device(const struct lame_renderer *renderer, uint8_t *bytes,
                                int capacity) {
  if (renderer->format_table < 0 || capacity < (int)sizeof(renderer->device))
    return 0;
  memcpy(bytes, &renderer->device, sizeof(renderer->device));
  return sizeof(renderer->device);
}

int lame_renderer_dmabuf_table(const struct lame_renderer *renderer, uint32_t *size) {
  *size = renderer->format_count * sizeof(struct feedback_entry);
  return renderer->format_table;
}

int lame_renderer_open_node(const struct lame_renderer *renderer) {
  char *path = drmGetRenderDeviceNameFromFd(renderer->fd);
  if (!path)
    return -1;
  int fd = open(path, O_RDWR | O_CLOEXEC);
  free(path);
  return fd;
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
  renderer->format_table = -1;
  renderer->gbm = gbm_create_device(fd);
  if (!renderer->gbm)
    goto failed;
  renderer->display = eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR, renderer->gbm, NULL);
  if (renderer->display == EGL_NO_DISPLAY || !eglInitialize(renderer->display, NULL, NULL))
    goto failed;
  const char *ext = eglQueryString(renderer->display, EGL_EXTENSIONS);
  renderer->fence_sync = has_extension(ext, "EGL_KHR_fence_sync");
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
  renderer->opacity = glGetUniformLocation(renderer->program, "opacity");
  glEnableVertexAttribArray(0);
  glEnableVertexAttribArray(1);
  glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
  glGenFramebuffers(1, &renderer->read_fbo);

  const int w = LAME_NATIVE_CURSOR_WIDTH, h = LAME_NATIVE_CURSOR_HEIGHT;
  uint32_t cursor[LAME_NATIVE_CURSOR_WIDTH * LAME_NATIVE_CURSOR_HEIGHT];
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++)
      cursor[y * w + x] = lame_cursor_pixel(x, y);
  renderer->cursor = allocate_image(cursor, w, h);
  if (!renderer->cursor)
    goto failed;
  host_channels(renderer->cursor);
  fprintf(stderr, "KMS GLES renderer %s\n", glGetString(GL_RENDERER));
  query_formats(renderer);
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
  if (renderer->format_table >= 0)
    close(renderer->format_table);
  close(renderer->fd);
  free(renderer);
}

static struct lame_image *import_image(struct lame_renderer *renderer, int32_t width,
                                       int32_t height, uint32_t format, uint64_t modifier,
                                       const struct lame_dmabuf_plane *planes, int count) {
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
      attrs[next++] = keys[i][4];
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

struct lame_image *lame_renderer_import(struct lame_renderer *renderer, int32_t width,
                                        int32_t height, uint32_t format, uint64_t modifier,
                                        const struct lame_dmabuf_plane *planes, int count,
                                        uint32_t flags) {
  if (count < 1 || count > max_planes || width <= 0 || height <= 0) {
    errno = EINVAL;
    return NULL;
  }
  uint64_t bytes = (uint64_t)width * height * 4;
  if (bytes > max_import_bytes - renderer->imported_bytes) {
    errno = ENOMEM;
    return NULL;
  }
  struct lame_image *image = import_image(renderer, width, height, format, modifier, planes, count);
  if (image) {
    image->inverted = (flags & 1) != 0;
    if (format == DRM_FORMAT_XRGB8888 || format == DRM_FORMAT_XBGR8888)
      image->channels = 3;
    renderer->imported_bytes += bytes;
    image->imported_bytes = bytes;
  }
  return retain_image(renderer, image);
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
  glDisable(GL_SCISSOR_TEST);
  renderer->width = width;
  renderer->height = height;
  renderer->clip = (struct lame_damage){.width = width, .height = height};
}

static void submit_commands(struct lame_renderer *renderer, void **fence) {
  if (fence && renderer->fence_sync) {
    *fence = eglCreateSync(renderer->display, EGL_SYNC_FENCE, NULL);
    if (*fence) {
      glFlush();
      return;
    }
  }
  glFinish();
}

struct lame_image *lame_renderer_snapshot_fenced(struct lame_renderer *renderer,
                                                 struct lame_image *image, int32_t width,
                                                 int32_t height, void **fence) {
  if (fence)
    *fence = NULL;
  if (!make_current(renderer))
    return NULL;
  struct lame_image *copy = allocate_image(NULL, width, height);
  if (!copy)
    return NULL;
  if (!attach_image(renderer->read_fbo, copy)) {
    lame_renderer_delete(renderer, copy);
    return NULL;
  }
  begin_draw(renderer, renderer->read_fbo, width, height);
  glDisable(GL_BLEND);
  lame_renderer_draw(renderer, image, 0, 0, width, height, 1, 0);
  glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, 0, 0);
  if (glGetError() != GL_NO_ERROR) {
    lame_renderer_delete(renderer, copy);
    errno = EIO;
    return NULL;
  }
  submit_commands(renderer, fence);
  return retain_image(renderer, copy);
}

struct lame_image *lame_renderer_snapshot(struct lame_renderer *renderer,
                                          struct lame_image *image, int32_t width, int32_t height) {
  return lame_renderer_snapshot_fenced(renderer, image, width, height, NULL);
}

int lame_renderer_fence_ready(struct lame_renderer *renderer, void *fence) {
  EGLint status = eglClientWaitSync(renderer->display, fence, 0, 0);
  if (status == EGL_CONDITION_SATISFIED)
    return 1;
  return status == EGL_TIMEOUT_EXPIRED ? 0 : -1;
}

void lame_renderer_destroy_fence(struct lame_renderer *renderer, void *fence) {
  /* Disconnect can retire a fence before polling reports completion. */
  if (eglClientWaitSync(renderer->display, fence, 0, EGL_FOREVER) !=
        EGL_CONDITION_SATISFIED && make_current(renderer))
    glFinish();
  eglDestroySync(renderer->display, fence);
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
  struct lame_dmabuf_plane planes[max_planes];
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
    planes[exported++] = (struct lame_dmabuf_plane){fd, offsets[i], pitches[i]};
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
  return lame_gpu_target_begin_damage(target, NULL);
}

int lame_gpu_target_begin_damage(struct lame_gpu_target *target, const struct lame_damage *damage) {
  struct lame_renderer *renderer = target->renderer;
  if (!make_current(renderer))
    return -1;
  begin_draw(renderer, target->fbo, target->width, target->height);
  if (damage)
    renderer->clip = *damage;
  if (renderer->clip.width > 0 && renderer->clip.height > 0) {
    if (renderer->clip.width != renderer->width || renderer->clip.height != renderer->height) {
      // The vertices already map logical y=0 to GL's bottom row.
      glScissor(renderer->clip.x, renderer->clip.y, renderer->clip.width, renderer->clip.height);
      glEnable(GL_SCISSOR_TEST);
    }
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
  }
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

void lame_renderer_draw_surface(struct lame_renderer *renderer, const struct lame_image *image,
                                int64_t x, int64_t y, int64_t width, int64_t height,
                                int32_t scale, int32_t transform, uint32_t opacity,
                                double source_x, double source_y,
                                double source_width, double source_height) {
  if (width <= 0 || height <= 0 || opacity == 0)
    return;
  int64_t right = x + width, bottom = y + height;
  struct lame_damage clip = renderer->clip;
  if (clip.width <= 0 || clip.height <= 0 || right <= clip.x || bottom <= clip.y ||
      x >= clip.x + clip.width || y >= clip.y + clip.height)
    return;
  double adjust = 0;
  if (source_width <= 0) {
    // Match the CPU renderer's first source pixel in each scale-by-scale block.
    adjust = 0.5 / scale - 0.5;
    source_x = source_y = 0;
    source_width = source_height = 1;
  }
  double left = x < 0 ? 0 : x, top = y < 0 ? 0 : y;
  double clip_right = right > renderer->width ? renderer->width : right;
  double clip_bottom = bottom > renderer->height ? renderer->height : bottom;
  double corners[4][2] = {{left, top}, {clip_right, top}, {left, clip_bottom},
                          {clip_right, clip_bottom}};
  GLfloat vertices[4][4];
  for (int i = 0; i < 4; i++) {
    double sx = corners[i][0], sy = corners[i][1];
    double u, v;
    double source_s = source_x + (sx - x + adjust) * source_width / width;
    double source_t = source_y + (sy - y + adjust) * source_height / height;
    transform_uv(transform, source_s, source_t, &u, &v);
    vertices[i][0] = sx * 2 / renderer->width - 1;
    vertices[i][1] = sy * 2 / renderer->height - 1;
    vertices[i][2] = u;
    vertices[i][3] = image->inverted ? 1 - v : v;
  }
  glUniform1i(renderer->channels, image->channels);
  glUniform1f(renderer->opacity, (GLfloat)((double)opacity / UINT32_MAX));
  glBindTexture(GL_TEXTURE_2D, image->texture);
  glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, sizeof(vertices[0]), &vertices[0][0]);
  glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, sizeof(vertices[0]), &vertices[0][2]);
  glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
}

void lame_renderer_draw(struct lame_renderer *renderer, const struct lame_image *image,
                        int64_t x, int64_t y, int32_t width, int32_t height,
                        int32_t scale, int32_t transform) {
  lame_renderer_draw_surface(renderer, image, x, y, width, height, scale, transform,
                             UINT32_MAX, 0, 0, 0, 0);
}

int lame_gpu_target_end_fenced(struct lame_gpu_target *target, int cursor_x, int cursor_y,
                               void **fence) {
  struct lame_renderer *renderer = target->renderer;
  if (fence)
    *fence = NULL;
  if (renderer->clip.width > 0 && renderer->clip.height > 0) {
    if (cursor_x >= 0 && cursor_y >= 0)
      lame_renderer_draw(renderer, renderer->cursor, cursor_x, cursor_y,
                         LAME_NATIVE_CURSOR_WIDTH, LAME_NATIVE_CURSOR_HEIGHT, 1, 0);
    glDisable(GL_SCISSOR_TEST);
    submit_commands(renderer, fence);
  }
  if (glGetError() == GL_NO_ERROR)
    return 0;
  if (fence && *fence) {
    eglDestroySync(renderer->display, *fence);
    *fence = NULL;
  }
  errno = EIO;
  return -1;
}

int lame_gpu_target_end(struct lame_gpu_target *target, int cursor_x, int cursor_y) {
  return lame_gpu_target_end_fenced(target, cursor_x, cursor_y, NULL);
}

void lame_renderer_discard_fence(struct lame_renderer *renderer, void *fence) {
  // Scanout targets are owned by this GL context. No client buffer release
  // depends on the fence when the host abandons a pending frame.
  eglDestroySync(renderer->display, fence);
}

int lame_gpu_target_read(struct lame_gpu_target *target, uint32_t *pixels) {
  if (!make_current(target->renderer))
    return -1;
  GLint previous;
  glGetIntegerv(GL_FRAMEBUFFER_BINDING, &previous);
  glBindFramebuffer(GL_FRAMEBUFFER, target->fbo);
  glReadPixels(0, 0, target->width, target->height, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
  glBindFramebuffer(GL_FRAMEBUFFER, previous);
  if (glGetError() != GL_NO_ERROR) {
    errno = EIO;
    return -1;
  }
  /* The draw transform places logical y=0 in the first GL row. */
  for (size_t i = 0; i < (size_t)target->width * target->height; i++) {
    const uint8_t *rgba = (const uint8_t *)&pixels[i];
    pixels[i] = UINT32_C(0xff000000) | (uint32_t)rgba[0] << 16 |
                (uint32_t)rgba[1] << 8 | (uint32_t)rgba[2];
  }
  return 0;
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
  if (image->channels == 0 || image->channels == 3) {
    for (size_t i = 0; i < (size_t)width * height; i++) {
      const uint8_t *rgba = (const uint8_t *)&pixels[i];
      uint32_t alpha = image->channels == 3 ? 255 : rgba[3];
      pixels[i] = alpha << 24 | (uint32_t)rgba[0] << 16 |
                  (uint32_t)rgba[1] << 8 | (uint32_t)rgba[2];
    }
  }
  return 0;
}
