#include "output.h"

#include <drm_fourcc.h>
#include <errno.h>
#include <inttypes.h>
#include <poll.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

struct scanout {
  uint32_t handle, fb, pitch;
  size_t size;
  void *map;
};

struct lame_output {
  int fd;
  char name[32];
  uint32_t connector, crtc;
  drmModeModeInfo mode;
  drmModeCrtc *saved_crtc;
  uint32_t *saved_connectors;
  int saved_count;
  struct scanout buffers[2];
  unsigned front;
  uint64_t flips;
  bool modeset, pending, presented;
};

static void destroy_buffer(int fd, struct scanout *buffer) {
  if (buffer->fb)
    drmModeRmFB(fd, buffer->fb);
  if (buffer->map)
    munmap(buffer->map, buffer->size);
  if (buffer->handle) {
    struct drm_mode_destroy_dumb request = {.handle = buffer->handle};
    drmIoctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &request);
  }
}

static int create_buffer(struct lame_output *output, struct scanout *buffer) {
  struct drm_mode_create_dumb request = {
    .width = output->mode.hdisplay,
    .height = output->mode.vdisplay,
    .bpp = 32,
  };
  if (drmIoctl(output->fd, DRM_IOCTL_MODE_CREATE_DUMB, &request) < 0)
    return -1;

  buffer->handle = request.handle;
  if (request.pitch < request.width * 4 || request.pitch % 4 ||
      request.size < (uint64_t)request.pitch * request.height ||
      request.size > SIZE_MAX) {
    errno = EOVERFLOW;
    return -1;
  }
  buffer->pitch = request.pitch;
  buffer->size = (size_t)request.size;

  uint32_t handles[4] = {buffer->handle};
  uint32_t pitches[4] = {buffer->pitch};
  uint32_t offsets[4] = {0};
  if (drmModeAddFB2(output->fd, request.width, request.height, DRM_FORMAT_XRGB8888,
                   handles, pitches, offsets, &buffer->fb, 0) < 0)
    return -1;

  struct drm_mode_map_dumb mapping = {.handle = buffer->handle};
  if (drmIoctl(output->fd, DRM_IOCTL_MODE_MAP_DUMB, &mapping) < 0)
    return -1;
  void *map = mmap(NULL, buffer->size, PROT_READ | PROT_WRITE, MAP_SHARED,
                   output->fd, (off_t)mapping.offset);
  if (map == MAP_FAILED)
    return -1;
  buffer->map = map;
  memset(map, 0, buffer->size);
  return 0;
}

static uint32_t connected_crtc(int fd, const drmModeConnector *connector) {
  if (!connector->encoder_id)
    return 0;
  drmModeEncoder *encoder = drmModeGetEncoder(fd, connector->encoder_id);
  if (!encoder)
    return 0;
  uint32_t crtc = encoder->crtc_id;
  drmModeFreeEncoder(encoder);
  return crtc;
}

static uint32_t choose_crtc(int fd, const drmModeRes *resources,
                            const drmModeConnector *connector) {
  uint32_t current = connected_crtc(fd, connector);
  if (current)
    return current;
  for (int i = 0; i < connector->count_encoders; i++) {
    drmModeEncoder *encoder = drmModeGetEncoder(fd, connector->encoders[i]);
    if (!encoder)
      continue;
    uint32_t possible = encoder->possible_crtcs;
    drmModeFreeEncoder(encoder);
    for (int j = 0; j < resources->count_crtcs && j < 32; j++) {
      if (!(possible & (1u << j)))
        continue;
      drmModeCrtc *crtc = drmModeGetCrtc(fd, resources->crtcs[j]);
      if (!crtc)
        continue;
      bool available = !crtc->mode_valid;
      drmModeFreeCrtc(crtc);
      if (available)
        return resources->crtcs[j];
    }
  }
  return 0;
}

static drmModeConnector *choose_output(struct lame_output *output, const drmModeRes *resources,
                                       const char *requested) {
  for (int i = 0; i < resources->count_connectors; i++) {
    drmModeConnector *connector = drmModeGetConnector(output->fd, resources->connectors[i]);
    if (!connector)
      continue;
    const char *type = drmModeGetConnectorTypeName(connector->connector_type);
    char name[sizeof(output->name)];
    snprintf(name, sizeof(name), "%s-%u", type ? type : "Unknown", connector->connector_type_id);
    if ((!requested[0] || !strcmp(requested, name)) &&
        connector->connection == DRM_MODE_CONNECTED) {
      uint32_t crtc = choose_crtc(output->fd, resources, connector);
      if (crtc) {
        output->crtc = crtc;
        output->connector = connector->connector_id;
        snprintf(output->name, sizeof(output->name), "%s", name);
        return connector;
      }
    }
    drmModeFreeConnector(connector);
  }
  if (requested[0])
    fprintf(stderr, "KMS connector %s is unavailable or has no usable CRTC\n", requested);
  errno = ENODEV;
  return NULL;
}

static int save_crtc(struct lame_output *output, const drmModeRes *resources) {
  output->saved_crtc = drmModeGetCrtc(output->fd, output->crtc);
  if (!output->saved_crtc)
    return -1;
  output->saved_connectors = calloc((size_t)resources->count_connectors, sizeof(uint32_t));
  if (!output->saved_connectors)
    return -1;
  for (int i = 0; i < resources->count_connectors; i++) {
    drmModeConnector *connector = drmModeGetConnectorCurrent(output->fd, resources->connectors[i]);
    if (!connector)
      continue;
    if (connected_crtc(output->fd, connector) == output->crtc)
      output->saved_connectors[output->saved_count++] = connector->connector_id;
    drmModeFreeConnector(connector);
  }
  return 0;
}

static unsigned mode_refresh(const drmModeModeInfo *mode) {
  if (mode->vrefresh)
    return mode->vrefresh;
  uint64_t clocks = (uint64_t)mode->htotal * mode->vtotal;
  uint64_t clock_hz = (uint64_t)mode->clock * 1000;
  if (mode->flags & DRM_MODE_FLAG_INTERLACE)
    clock_hz *= 2;
  if (mode->flags & DRM_MODE_FLAG_DBLSCAN)
    clocks *= 2;
  if (mode->vscan > 1)
    clocks *= mode->vscan;
  return clocks ? (unsigned)((clock_hz + clocks / 2) / clocks) : 0;
}

static int choose_mode(struct lame_output *output, const drmModeConnector *connector,
                       const char *requested) {
  if (!requested[0] && output->saved_crtc->mode_valid) {
    output->mode = output->saved_crtc->mode;
    return 0;
  }
  const drmModeModeInfo *selected = NULL;
  if (requested[0]) {
    const char *at = strchr(requested, '@');
    size_t name_len = at ? (size_t)(at - requested) : strlen(requested);
    unsigned long hz = 0;
    if (at) {
      char *end;
      hz = strtoul(at + 1, &end, 10);
      if (!hz || hz > UINT32_MAX || end == at + 1 || *end) {
        errno = EINVAL;
        return -1;
      }
    }
    for (int i = 0; i < connector->count_modes; i++) {
      const drmModeModeInfo *mode = &connector->modes[i];
      if (strnlen(mode->name, sizeof(mode->name)) == name_len &&
          !memcmp(mode->name, requested, name_len) && (!hz || hz == mode_refresh(mode))) {
        selected = mode;
        break;
      }
    }
  } else if (connector->count_modes) {
    selected = &connector->modes[0];
    for (int i = 0; i < connector->count_modes; i++) {
      if (connector->modes[i].type & DRM_MODE_TYPE_PREFERRED) {
        selected = &connector->modes[i];
        break;
      }
    }
  }
  if (!selected) {
    fprintf(stderr, "KMS connector %s has no usable mode%s%s\n", output->name,
            requested[0] ? " matching " : "", requested);
    errno = ENODEV;
    return -1;
  }
  output->mode = *selected;
  return 0;
}

struct lame_output *lame_output_open(int fd, const char *connector_name,
                                     const char *mode_name, uint32_t *width,
                                     uint32_t *height) {
  uint64_t dumb = 0;
  if (drmGetCap(fd, DRM_CAP_DUMB_BUFFER, &dumb) < 0)
    return NULL;
  if (!dumb) {
    errno = ENOTSUP;
    return NULL;
  }
  struct lame_output *output = calloc(1, sizeof(*output));
  if (!output)
    return NULL;
  output->fd = fd;

  drmModeRes *resources = drmModeGetResources(fd);
  if (!resources)
    goto failed;
  drmModeConnector *connector = choose_output(output, resources, connector_name);
  int selected = connector ? save_crtc(output, resources) : -1;
  if (selected == 0)
    selected = choose_mode(output, connector, mode_name);
  int saved_errno = errno;
  if (connector)
    drmModeFreeConnector(connector);
  drmModeFreeResources(resources);
  errno = saved_errno;
  if (selected < 0)
    goto failed;
  const uint32_t w = output->mode.hdisplay, h = output->mode.vdisplay;
  // Match the server's framebuffer limits before performing a modeset.
  if (!w || !h || w > 16384 || h > 16384 || (uint64_t)w * h * 4 > 128u * 1024 * 1024) {
    errno = EOVERFLOW;
    goto failed;
  }

  for (unsigned i = 0; i < 2; i++)
    if (create_buffer(output, &output->buffers[i]) < 0)
      goto failed;

  uint32_t *connectors = output->saved_count ? output->saved_connectors : &output->connector;
  int count = output->saved_count ? output->saved_count : 1;
  if (drmModeSetCrtc(fd, output->crtc, output->buffers[0].fb, 0, 0,
                     connectors, count, &output->mode) < 0)
    goto failed;

  output->modeset = true;
  fprintf(stderr, "KMS output %s connector=%u crtc=%u mode=%ux%u@%u source=%s saved_fb=%u\n",
          output->name, output->connector, output->crtc, w, h, mode_refresh(&output->mode),
          mode_name[0] ? "requested" : (output->saved_crtc->mode_valid ? "active" : "advertised"),
          output->saved_crtc->buffer_id);
  *width = w;
  *height = h;
  return output;

failed:
  {
    int error = errno;
    (void)lame_output_close(output, false);
    errno = error;
    return NULL;
  }
}

static void preserve_scanout(const struct lame_output *output, unsigned index) {
  const struct scanout *buffer = &output->buffers[index];
#ifdef DRM_IOCTL_MODE_CLOSEFB
  struct drm_mode_closefb request = {.fb_id = buffer->fb};
  if (drmIoctl(output->fd, DRM_IOCTL_MODE_CLOSEFB, &request) == 0) {
    fprintf(stderr, "KMS retained scanout framebuffer %u for handover\n", buffer->fb);
    return;
  }
  fprintf(stderr, "KMS could not retain scanout framebuffer %u: %s\n",
          buffer->fb, strerror(errno));
#else
  fprintf(stderr, "KMS CLOSEFB unavailable for scanout framebuffer %u\n", buffer->fb);
#endif
}

int lame_output_close(struct lame_output *output, bool drain_flip) {
  if (!output)
    return 0;
  int error = 0;
  if (output->modeset) {
    if (output->pending && drain_flip) {
      struct pollfd fd = {.fd = output->fd, .events = POLLIN};
      if (poll(&fd, 1, 100) > 0 && (fd.revents & POLLIN))
        lame_output_dispatch(output);
    }
    drmModeCrtc *saved = output->saved_crtc;
    if (saved->mode_valid) {
      if (!saved->buffer_id || !output->saved_count) {
        error = ENOENT;
      } else if (drmModeSetCrtc(output->fd, output->crtc, saved->buffer_id, saved->x, saved->y,
                                output->saved_connectors, output->saved_count, &saved->mode) < 0) {
        error = errno;
      }
    } else if (drmModeSetCrtc(output->fd, output->crtc, 0, 0, 0, NULL, 0, NULL) < 0) {
      error = errno;
    }
    if (error) {
      fprintf(stderr, "KMS restore failed for %s crtc=%u saved_fb=%u: %s\n",
              output->name, output->crtc, saved->buffer_id, strerror(error));
    } else {
      fprintf(stderr, "KMS restored %s crtc=%u saved_fb=%u state=%s\n",
              output->name, output->crtc, saved->buffer_id,
              saved->mode_valid ? "active" : "inactive");
    }
    fprintf(stderr, "KMS completed %" PRIu64 " page flips on %s\n", output->flips, output->name);
  }
  for (unsigned i = 0; i < 2; i++) {
    struct scanout *buffer = &output->buffers[i];
    if (error && (i == output->front || output->pending)) {
      preserve_scanout(output, i);
      if (buffer->map)
        munmap(buffer->map, buffer->size);
    } else {
      destroy_buffer(output->fd, buffer);
    }
  }
  if (output->saved_crtc)
    drmModeFreeCrtc(output->saved_crtc);
  free(output->saved_connectors);
  free(output);
  if (error)
    errno = error;
  return error ? -1 : 0;
}

static void page_flip(int fd, unsigned frame, unsigned sec, unsigned usec, void *data) {
  (void)fd;
  (void)frame;
  (void)sec;
  (void)usec;
  struct lame_output *output = data;
  output->front ^= 1;
  output->pending = false;
  output->presented = true;
  if (++output->flips == 1)
    fprintf(stderr, "KMS first page flip on %s crtc=%u sequence=%u\n",
            output->name, output->crtc, frame);
}

int lame_output_dispatch(struct lame_output *output) {
  struct pollfd fd = {.fd = output->fd, .events = POLLIN};
  int ready = poll(&fd, 1, 0);
  if (ready < 0)
    return errno == EINTR ? 0 : -1;
  if (fd.revents & (POLLERR | POLLHUP | POLLNVAL)) {
    errno = fd.revents & POLLNVAL ? EBADF : (fd.revents & POLLHUP ? ENODEV : EIO);
    return -1;
  }
  if (fd.revents & POLLIN) {
    drmEventContext events = {.version = 2, .page_flip_handler = page_flip};
    if (drmHandleEvent(output->fd, &events) < 0)
      return errno == EINTR ? 0 : -1;
  }
  int presented = output->presented;
  output->presented = false;
  return presented;
}

int lame_output_can_present(const struct lame_output *output) {
  return output && !output->pending;
}

static void paint_cursor(const struct lame_output *output, struct scanout *buffer,
                         int x, int y) {
  if (x < 0 || y < 0)
    return;
  for (int dy = 0; dy < 16 && y + dy < output->mode.vdisplay; dy++) {
    uint8_t *row = (uint8_t *)buffer->map + (size_t)(y + dy) * buffer->pitch;
    int right = dy <= 10 ? dy * 2 / 3 + 1 : (dy <= 13 ? 5 : 3);
    for (int dx = 0; dx < right && x + dx < output->mode.hdisplay; dx++) {
      uint8_t color = dx == 0 || dx == right - 1 || dy == 15 ? 0x20 : 0xff;
      uint8_t *pixel = row + (size_t)(x + dx) * 4;
      pixel[0] = pixel[1] = pixel[2] = color;
      pixel[3] = 0;
    }
  }
}

int lame_output_present(struct lame_output *output, const uint32_t *pixels,
                        int cursor_x, int cursor_y) {
  if (!lame_output_can_present(output)) {
    errno = EBUSY;
    return -1;
  }
  struct scanout *buffer = &output->buffers[output->front ^ 1];
  size_t width = output->mode.hdisplay;
  for (size_t y = 0; y < output->mode.vdisplay; y++) {
    uint8_t *row = (uint8_t *)buffer->map + y * buffer->pitch;
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    memcpy(row, pixels + y * width, width * sizeof(*pixels));
#else
    for (size_t x = 0; x < width; x++) {
      uint32_t pixel = pixels[y * width + x];
      row[x * 4] = (uint8_t)pixel;
      row[x * 4 + 1] = (uint8_t)(pixel >> 8);
      row[x * 4 + 2] = (uint8_t)(pixel >> 16);
      row[x * 4 + 3] = 0;
    }
#endif
  }
  paint_cursor(output, buffer, cursor_x, cursor_y);
  if (drmModePageFlip(output->fd, output->crtc, buffer->fb, DRM_MODE_PAGE_FLIP_EVENT, output) < 0)
    return -1;
  output->pending = true;
  return 0;
}
