#include "output.h"
#ifdef LAME_GPU
#include "renderer.h"
#endif

#include <assert.h>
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
#include <time.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

struct scanout {
  uint32_t handle, fb, pitch;
  size_t size;
  void *map;
#ifdef LAME_GPU
  struct lame_gpu_target *gpu;
  struct lame_damage damage;
#endif
};

struct lock_frame {
  uint64_t token, epoch;
};

struct output_flip {
  struct lame_output_card *card;
  struct lame_output *output;
  struct output_flip *next;
};

struct lame_output_card {
  int fd;
  struct lame_output *outputs;
  struct output_flip *retired_flips;
  unsigned connector_count;
  const char *connector_names[];
};

enum { connector_name_size = 32 };

struct lame_output {
  struct lame_output_card *card;
  struct lame_output *next;
  struct output_flip *flip;
  char name[connector_name_size];
  uint32_t connector, crtc;
  drmModeModeInfo mode;
  drmModeCrtc *saved_crtc;
  uint32_t *saved_connectors;
  int saved_count;
  struct scanout buffers[2];
  struct lame_renderer *renderer;
  void *render_fence;
#ifdef LAME_GPU
  int cursor_x, cursor_y;
#endif
  unsigned front;
  uint64_t flips, sequence;
  int timestamp_clock;
  int64_t submitted_ns, submitted_offset;
  struct lame_presentation_sample sample;
  struct lock_frame pending_lock, completed_lock;
  bool sample_ready;
  bool modeset, powered, pending, presented;
};

static int64_t clock_ns(clockid_t clock);
static int dispatch_events(struct lame_output_card *card, int timeout_ms);
static int flip(struct lame_output *output, const struct scanout *buffer);

struct lame_output_card *lame_output_card_create_for_connectors(int fd, const char *const *names,
                                                               unsigned count) {
  if (count > LAME_MAX_OUTPUTS) {
    errno = E2BIG;
    return NULL;
  }
  struct lame_output_card *card = calloc(1, sizeof(*card) + count * sizeof(*names));
  if (!card)
    return NULL;
  card->fd = fd;
  card->connector_count = count;
  for (unsigned i = 0; i < count; i++)
    card->connector_names[i] = names[i];
  return card;
}

struct lame_output_card *lame_output_card_create(int fd) {
  return lame_output_card_create_for_connectors(fd, NULL, 0);
}

void lame_output_card_destroy(struct lame_output_card *card) {
  if (!card)
    return;
  assert(!card->outputs);
  while (card->retired_flips) {
    struct output_flip *flip = card->retired_flips;
    card->retired_flips = flip->next;
    free(flip);
  }
  free(card);
}

static void connector_name(const drmModeConnector *connector, char *name, size_t capacity) {
  const char *type = drmModeGetConnectorTypeName(connector->connector_type);
  snprintf(name, capacity, "%s-%u", type ? type : "Unknown", connector->connector_type_id);
}

static bool independently_configured(const struct lame_output_card *card, uint32_t id) {
  if (card->connector_count < 2)
    return false;
  drmModeConnector *connector = drmModeGetConnectorCurrent(card->fd, id);
  if (!connector)
    return false;
  char name[connector_name_size];
  connector_name(connector, name, sizeof(name));
  drmModeFreeConnector(connector);
  for (unsigned i = 0; i < card->connector_count; i++)
    if (!strcmp(card->connector_names[i], name))
      return true;
  return false;
}

static bool connector_claimed(const struct lame_output *output, uint32_t connector) {
  for (const struct lame_output *other = output->card->outputs; other; other = other->next) {
    if (other == output)
      continue;
    if (other->connector == connector)
      return true;
    // Keep unconfigured members of a clone group on their original CRTC.
    for (int i = 0; i < other->saved_count; i++)
      if (other->saved_connectors[i] == connector &&
          !independently_configured(output->card, connector))
        return true;
  }
  return false;
}

static bool crtc_claimed(const struct lame_output *output, uint32_t crtc) {
  for (const struct lame_output *other = output->card->outputs; other; other = other->next)
    if (other != output && other->crtc == crtc)
      return true;
  return false;
}

static void preserve_scanout(int fd, uint32_t fb) {
#ifdef DRM_IOCTL_MODE_CLOSEFB
  struct drm_mode_closefb request = {.fb_id = fb};
  if (drmIoctl(fd, DRM_IOCTL_MODE_CLOSEFB, &request) == 0) {
    fprintf(stderr, "KMS retained scanout framebuffer %u for handover\n", fb);
    return;
  }
  fprintf(stderr, "KMS could not retain scanout framebuffer %u: %s\n", fb, strerror(errno));
#else
  (void)fd;
  fprintf(stderr, "KMS CLOSEFB unavailable for scanout framebuffer %u\n", fb);
#endif
}

static void destroy_buffer(int fd, struct scanout *buffer, bool preserve) {
#ifdef LAME_GPU
  if (buffer->gpu) {
    lame_gpu_target_destroy(buffer->gpu, preserve);
    return;
  }
#endif
  if (buffer->fb) {
    if (preserve)
      preserve_scanout(fd, buffer->fb);
    else
      drmModeRmFB(fd, buffer->fb);
  }
  if (buffer->map)
    munmap(buffer->map, buffer->size);
  if (buffer->handle) {
    struct drm_mode_destroy_dumb request = {.handle = buffer->handle};
    drmIoctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &request);
  }
}

static int create_buffer(const struct lame_output *output, const drmModeModeInfo *mode,
                         struct scanout *buffer) {
  int fd = output->card->fd;
#ifdef LAME_GPU
  if (output->renderer) {
    buffer->gpu = lame_gpu_target_create(output->renderer, fd, mode->hdisplay, mode->vdisplay);
    if (!buffer->gpu)
      return -1;
    buffer->fb = lame_gpu_target_fb(buffer->gpu);
    buffer->damage = (struct lame_damage){.width = mode->hdisplay, .height = mode->vdisplay};
    return 0;
  }
#endif
  struct drm_mode_create_dumb request = {
    .width = mode->hdisplay,
    .height = mode->vdisplay,
    .bpp = 32,
  };
  if (drmIoctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &request) < 0)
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
  if (drmModeAddFB2(fd, request.width, request.height, DRM_FORMAT_XRGB8888,
                   handles, pitches, offsets, &buffer->fb, 0) < 0)
    return -1;

  struct drm_mode_map_dumb mapping = {.handle = buffer->handle};
  if (drmIoctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &mapping) < 0)
    return -1;
  void *map = mmap(NULL, buffer->size, PROT_READ | PROT_WRITE, MAP_SHARED,
                   fd, (off_t)mapping.offset);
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

static uint32_t choose_crtc(const struct lame_output *output, const drmModeRes *resources,
                            const drmModeConnector *connector) {
  int fd = output->card->fd;
  uint32_t current = connected_crtc(fd, connector);
  if (current && !crtc_claimed(output, current))
    return current;
  for (int i = 0; i < connector->count_encoders; i++) {
    drmModeEncoder *encoder = drmModeGetEncoder(fd, connector->encoders[i]);
    if (!encoder)
      continue;
    uint32_t possible = encoder->possible_crtcs;
    drmModeFreeEncoder(encoder);
    for (int j = 0; j < resources->count_crtcs && j < 32; j++) {
      if (!(possible & (1u << j)) || crtc_claimed(output, resources->crtcs[j]))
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
                                       const char *requested, bool probe) {
  for (int i = 0; i < resources->count_connectors; i++) {
    uint32_t id = resources->connectors[i];
    if (connector_claimed(output, id))
      continue;
    drmModeConnector *connector = drmModeGetConnectorCurrent(output->card->fd, id);
    if (!connector)
      continue;
    char name[sizeof(output->name)];
    connector_name(connector, name, sizeof(name));
    bool matches = !requested[0] || !strcmp(requested, name);
    if (matches && probe && requested[0] && connector->connection != DRM_MODE_CONNECTED) {
      drmModeFreeConnector(connector);
      connector = drmModeGetConnector(output->card->fd, id);
      if (!connector)
        continue;
    }
    if (matches && connector->connection == DRM_MODE_CONNECTED) {
      uint32_t crtc = choose_crtc(output, resources, connector);
      if (crtc) {
        output->crtc = crtc;
        output->connector = connector->connector_id;
        snprintf(output->name, sizeof(output->name), "%s", name);
        return connector;
      }
    }
    drmModeFreeConnector(connector);
  }
  if (requested[0] && probe)
    fprintf(stderr, "KMS connector %s is unavailable or has no usable CRTC\n", requested);
  errno = ENODEV;
  return NULL;
}

static int save_crtc(struct lame_output *output, const drmModeRes *resources) {
  output->saved_crtc = drmModeGetCrtc(output->card->fd, output->crtc);
  if (!output->saved_crtc)
    return -1;
  output->saved_connectors = calloc((size_t)resources->count_connectors, sizeof(uint32_t));
  if (!output->saved_connectors)
    return -1;
  for (int i = 0; i < resources->count_connectors; i++) {
    drmModeConnector *connector = drmModeGetConnectorCurrent(output->card->fd, resources->connectors[i]);
    if (!connector)
      continue;
    if (connected_crtc(output->card->fd, connector) == output->crtc)
      output->saved_connectors[output->saved_count++] = connector->connector_id;
    drmModeFreeConnector(connector);
  }
  return 0;
}

static uint32_t mode_refresh_mhz(const drmModeModeInfo *mode) {
  uint64_t clocks = (uint64_t)mode->htotal * mode->vtotal;
  uint64_t clock_mhz = (uint64_t)mode->clock * 1000000;
  if (mode->flags & DRM_MODE_FLAG_INTERLACE)
    clock_mhz *= 2;
  if (mode->flags & DRM_MODE_FLAG_DBLSCAN)
    clocks *= 2;
  if (mode->vscan > 1)
    clocks *= mode->vscan;
  if (!clocks || !clock_mhz)
    return mode->vrefresh ? mode->vrefresh * 1000 : 60000;
  return (uint32_t)((clock_mhz + clocks / 2) / clocks);
}

static unsigned mode_refresh(const drmModeModeInfo *mode) {
  return (mode_refresh_mhz(mode) + 500) / 1000;
}

static int choose_mode(const drmModeConnector *connector, const char *requested,
                       drmModeModeInfo *result) {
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
    errno = ENOTSUP;
    return -1;
  }
  *result = *selected;
  return 0;
}

static bool same_mode(const drmModeModeInfo *a, const drmModeModeInfo *b) {
  return a->clock == b->clock && a->hdisplay == b->hdisplay &&
    a->hsync_start == b->hsync_start && a->hsync_end == b->hsync_end &&
    a->htotal == b->htotal && a->hskew == b->hskew &&
    a->vdisplay == b->vdisplay && a->vsync_start == b->vsync_start &&
    a->vsync_end == b->vsync_end && a->vtotal == b->vtotal &&
    a->vscan == b->vscan && a->flags == b->flags && a->vrefresh == b->vrefresh;
}

static int set_crtc(struct lame_output *output, uint32_t fb, drmModeModeInfo *mode) {
  int fd = output->card->fd;
  if (output->saved_count <= 1)
    return drmModeSetCrtc(fd, output->crtc, fb, 0, 0, &output->connector, 1, mode);

  uint32_t *connectors = calloc((size_t)output->saved_count + 1, sizeof(*connectors));
  if (!connectors)
    return -1;
  bool selected = false;
  int count = 0;
  for (int i = 0; i < output->saved_count; i++) {
    uint32_t connector = output->saved_connectors[i];
    if (connector == output->connector || (!independently_configured(output->card, connector) &&
                                           !connector_claimed(output, connector)))
      connectors[count++] = connector;
    selected |= connector == output->connector;
  }
  if (!selected)
    connectors[count++] = output->connector;
  int result = drmModeSetCrtc(fd, output->crtc, fb, 0, 0, connectors, count, mode);
  int error = errno;
  free(connectors);
  errno = error;
  return result;
}

static int disable_crtc(struct lame_output *output) {
  return drmModeSetCrtc(output->card->fd, output->crtc, 0, 0, 0, NULL, 0, NULL);
}

static int activate_scanout(struct lame_output *output, bool locked) {
  unsigned front = output->front;
  if (locked) {
    // Avoid reusing a desktop framebuffer when the connector starts scanning again.
    front ^= 1;
    struct scanout *buffer = &output->buffers[front];
#ifdef LAME_GPU
    if (buffer->gpu) {
      if (lame_gpu_target_begin(buffer->gpu) < 0 ||
          lame_gpu_target_end(buffer->gpu, -1, -1) < 0)
        return -1;
    } else
#endif
    {
      memset(buffer->map, 0, buffer->size);
    }
  }
  if (set_crtc(output, output->buffers[front].fb, &output->mode) < 0)
    return -1;
  output->front = front;
  return 0;
}

static int install_mode(struct lame_output *output, drmModeModeInfo *mode, bool power) {
  const uint32_t w = mode->hdisplay, h = mode->vdisplay;
  // Match the server's framebuffer limits before performing a modeset.
  if (!w || !h || w > 16384 || h > 16384 || (uint64_t)w * h * 4 > 128u * 1024 * 1024) {
    errno = EOVERFLOW;
    return -1;
  }
  struct scanout candidate[2] = {0};
  for (unsigned i = 0; i < 2; i++)
    if (create_buffer(output, mode, &candidate[i]) < 0)
      goto failed;
  // Keep the old scanout and mode available until the candidate modeset commits.
  if (power && set_crtc(output, candidate[0].fb, mode) < 0)
    goto failed;
  for (unsigned i = 0; i < 2; i++) {
    destroy_buffer(output->card->fd, &output->buffers[i], false);
    output->buffers[i] = candidate[i];
  }
  output->front = 0;
#ifdef LAME_GPU
  output->cursor_x = output->cursor_y = -1;
#endif
  output->mode = *mode;
  output->powered = power;
  output->modeset |= power;
  output->presented = false;
  return 0;

failed:
  {
    int error = errno;
    for (unsigned i = 0; i < 2; i++)
      destroy_buffer(output->card->fd, &candidate[i], false);
    errno = error;
    return -1;
  }
}

static int choose_reconnect_mode(const drmModeConnector *connector,
                                 const drmModeModeInfo *previous, drmModeModeInfo *mode) {
  for (int i = 0; i < connector->count_modes; i++) {
    if (same_mode(&connector->modes[i], previous)) {
      *mode = connector->modes[i];
      return 0;
    }
  }
  return choose_mode(connector, "", mode);
}

static struct lame_output *open_output(struct lame_output_card *card, const char *connector_name,
                                       const char *mode_name, const struct lame_output *previous,
                                       bool power, bool probe, bool locked, struct lame_renderer *renderer) {
  int fd = card->fd;
  if (!renderer) {
    uint64_t dumb = 0;
    if (drmGetCap(fd, DRM_CAP_DUMB_BUFFER, &dumb) < 0)
      return NULL;
    if (!dumb) {
      errno = ENOTSUP;
      return NULL;
    }
  }
  struct lame_output *output = calloc(1, sizeof(*output));
  if (!output)
    return NULL;
  output->card = card;
  output->renderer = renderer;
  output->flip = calloc(1, sizeof(*output->flip));
  if (!output->flip)
    goto failed;
  *output->flip = (struct output_flip){.card = card, .output = output};
  uint64_t monotonic = 0;
  output->timestamp_clock = -1;
  if (drmGetCap(fd, DRM_CAP_TIMESTAMP_MONOTONIC, &monotonic) == 0 && monotonic <= 1)
    output->timestamp_clock = monotonic ? CLOCK_MONOTONIC : CLOCK_REALTIME;

  drmModeRes *resources = drmModeGetResources(fd);
  if (!resources)
    goto failed;
  drmModeConnector *connector = choose_output(output, resources, connector_name, probe);
  int selected = connector ? save_crtc(output, resources) : -1;
  drmModeModeInfo mode = {0};
  if (selected == 0) {
    if (previous) {
      selected = choose_reconnect_mode(connector, &previous->mode, &mode);
    } else if (!mode_name[0] && output->saved_crtc->mode_valid) {
      mode = output->saved_crtc->mode;
    } else {
      selected = choose_mode(connector, mode_name, &mode);
      if (selected < 0)
        fprintf(stderr, "KMS connector %s has no usable mode%s%s\n", output->name,
                mode_name[0] ? " matching " : "", mode_name);
    }
  }
  int saved_errno = errno;
  if (connector)
    drmModeFreeConnector(connector);
  drmModeFreeResources(resources);
  errno = saved_errno;
  if (selected < 0)
    goto failed;
  if (locked) {
    // Drop scanout inherited from another VT even when our output is powered off.
    if (disable_crtc(output) < 0)
      goto failed;
    output->modeset = true;
  }
  if (install_mode(output, &mode, power) < 0)
    goto failed;

  output->next = card->outputs;
  card->outputs = output;
  fprintf(stderr, "KMS output %s connector=%u crtc=%u mode=%ux%u@%u source=%s saved_fb=%u\n",
          output->name, output->connector, output->crtc, mode.hdisplay, mode.vdisplay,
          mode_refresh(&mode),
          previous ? "reconnected" : (mode_name[0] ? "requested" :
          (output->saved_crtc->mode_valid ? "active" : "advertised")),
          output->saved_crtc->buffer_id);
  return output;

failed:
  {
    int error = errno;
    output->card = NULL;
    lame_output_destroy(output);
    errno = error;
    return NULL;
  }
}

struct lame_output *lame_output_open(struct lame_output_card *card, const char *connector,
                                    const char *mode, const struct lame_output *previous,
                                    bool power, bool probe, bool locked) {
  return open_output(card, connector, mode, previous, power, probe, locked, NULL);
}

#ifdef LAME_GPU
struct lame_output *lame_output_open_gpu(struct lame_output_card *card, const char *connector,
                                        const char *mode, const struct lame_output *previous,
                                        bool power, bool probe, bool locked, struct lame_renderer *renderer) {
  return open_output(card, connector, mode, previous, power, probe, locked, renderer);
}
#endif

static int restore_crtc(struct lame_output *output) {
  int fd = output->card->fd;
  drmModeCrtc *saved = output->saved_crtc;
  if (!saved->mode_valid)
    return drmModeSetCrtc(fd, output->crtc, 0, 0, 0, NULL, 0, NULL);
  if (!saved->buffer_id || !output->saved_count) {
    errno = ENOENT;
    return -1;
  }

  uint32_t *connectors = calloc((size_t)output->saved_count, sizeof(*connectors));
  if (!connectors)
    return -1;
  int count = 0;
  for (int i = 0; i < output->saved_count; i++) {
    uint32_t connector = output->saved_connectors[i];
    if (!connector_claimed(output, connector))
      connectors[count++] = connector;
  }
  int result = count ? drmModeSetCrtc(fd, output->crtc, saved->buffer_id, saved->x, saved->y,
                                     connectors, count, &saved->mode) :
                       drmModeSetCrtc(fd, output->crtc, 0, 0, 0, NULL, 0, NULL);
  int error = errno;
  free(connectors);
  errno = error;
  return result;
}

static void detach_output(struct lame_output *output) {
  struct lame_output_card *card = output->card;
  struct lame_output **link = &card->outputs;
  while (*link != output)
    link = &(*link)->next;
  *link = output->next;
  output->next = NULL;
  output->card = NULL;
  if (output->pending) {
    // The fd can still deliver this event after the output is destroyed.
    output->flip->output = NULL;
    output->flip->next = card->retired_flips;
    card->retired_flips = output->flip;
    output->flip = NULL;
  }
}

static void drain_output_flip(struct lame_output *output) {
  const int64_t ns_per_ms = 1000000;
  const int64_t timeout_ns = 100 * ns_per_ms;
  int64_t start = clock_ns(CLOCK_MONOTONIC);
  int64_t remaining = timeout_ns;
  while (output->pending && start >= 0 && remaining > 0) {
    int timeout_ms = (int)((remaining + ns_per_ms - 1) / ns_per_ms);
    if (dispatch_events(output->card, timeout_ms) < 0)
      break;
    int64_t now = clock_ns(CLOCK_MONOTONIC);
    if (now < start)
      break;
    remaining = timeout_ns - (now - start);
  }
}

int lame_output_release(struct lame_output *output, bool restore, bool drain_flip, bool locked) {
  if (!output || !output->card)
    return 0;
  lame_output_cancel_render(output);
  int error = 0;
  if ((restore || locked) && output->modeset && output->pending && drain_flip)
    drain_output_flip(output);
  if (locked && output->powered) {
    if (output->pending)
      error = EBUSY;
    else if (disable_crtc(output) < 0)
      error = errno;
    if (error)
      fprintf(stderr, "KMS could not disable locked output %s: %s\n",
              output->name, strerror(error));
  } else if (restore && output->modeset && !locked) {
    drmModeCrtc *saved = output->saved_crtc;
    if (restore_crtc(output) < 0)
      error = errno;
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
    bool preserve = !locked && error && output->powered && (i == output->front || output->pending);
    destroy_buffer(output->card->fd, buffer, preserve);
    *buffer = (struct scanout){0};
  }
  detach_output(output);
  output->pending_lock = output->completed_lock = (struct lock_frame){0};
  output->powered = output->pending = output->presented = false;
  if (error)
    errno = error;
  return error ? -1 : 0;
}

void lame_output_destroy(struct lame_output *output) {
  if (!output)
    return;
  assert(!output->card);
  if (output->saved_crtc)
    drmModeFreeCrtc(output->saved_crtc);
  free(output->saved_connectors);
  free(output->flip);
  free(output);
}

void lame_output_inherit_restore(struct lame_output *output, struct lame_output *previous) {
  if (!previous || output->crtc != previous->crtc || output->connector != previous->connector)
    return;
  drmModeFreeCrtc(output->saved_crtc);
  free(output->saved_connectors);
  output->saved_crtc = previous->saved_crtc;
  output->saved_connectors = previous->saved_connectors;
  output->saved_count = previous->saved_count;
  output->modeset |= previous->modeset;
  previous->saved_crtc = NULL;
  previous->saved_connectors = NULL;
  previous->saved_count = 0;
}

bool lame_output_restores_clone_group(const struct lame_output *output) {
  return output && output->saved_count > 1;
}

const char *lame_output_name(const struct lame_output *output) {
  return output->name;
}

uint32_t lame_output_connector(const struct lame_output *output) {
  return output ? output->connector : 0;
}

void lame_output_mode(const struct lame_output *output, uint32_t *width, uint32_t *height,
                      uint32_t *refresh_mhz) {
  *width = output->mode.hdisplay;
  *height = output->mode.vdisplay;
  *refresh_mhz = mode_refresh_mhz(&output->mode);
}

int lame_output_connected(const struct lame_output *output, bool probe) {
  drmModeConnector *connector = probe ? drmModeGetConnector(output->card->fd, output->connector) :
    drmModeGetConnectorCurrent(output->card->fd, output->connector);
  if (!connector)
    return -1;
  drmModeConnection status = connector->connection;
  drmModeFreeConnector(connector);
  if (status == DRM_MODE_UNKNOWNCONNECTION) {
    errno = EAGAIN;
    return -1;
  }
  return status == DRM_MODE_CONNECTED;
}

// A detached output still identifies its connector. A failed modeset alone
// cannot establish whether the monitor has gone away.
int lame_output_card_connected(const struct lame_output_card *card, const struct lame_output *previous) {
  drmModeRes *resources = drmModeGetResources(card->fd);
  if (!resources)
    return -1;
  int status = 0;
  for (int i = 0; i < resources->count_connectors; i++) {
    drmModeConnector *connector = drmModeGetConnectorCurrent(card->fd, resources->connectors[i]);
    if (!connector) {
      status = -1;
      continue;
    }
    // A dock can assign a new DRM object ID to the same named connector.
    char name[connector_name_size];
    connector_name(connector, name, sizeof(name));
    drmModeConnection connection = connector->connection;
    drmModeFreeConnector(connector);
    if (!strcmp(name, previous->name)) {
      status = connection == DRM_MODE_CONNECTED;
      if (connection == DRM_MODE_UNKNOWNCONNECTION)
        status = -1;
      break;
    }
  }
  drmModeFreeResources(resources);
  return status;
}

bool lame_output_pending(const struct lame_output *output) {
  return output->pending || output->render_fence;
}

bool lame_output_rendering(const struct lame_output *output) {
  return output->render_fence != NULL;
}

bool lame_output_powered(const struct lame_output *output) {
  return output && output->powered;
}

static void invalidate_scanout(struct lame_output *output) {
#ifdef LAME_GPU
  if (output->renderer) {
    for (unsigned i = 0; i < 2; i++)
      output->buffers[i].damage = (struct lame_damage){
        .width = output->mode.hdisplay, .height = output->mode.vdisplay,
      };
  }
#else
  (void)output;
#endif
}

void lame_output_cancel_render(struct lame_output *output) {
#ifdef LAME_GPU
  if (output->render_fence) {
    lame_renderer_discard_fence(output->renderer, output->render_fence);
    output->render_fence = NULL;
    output->pending_lock = (struct lock_frame){0};
    invalidate_scanout(output);
  }
#else
  (void)output;
#endif
}

int lame_output_set_power(struct lame_output *output, bool power, bool locked) {
  if (output->powered == power)
    return 0;
  if (lame_output_pending(output)) {
    errno = EBUSY;
    return -1;
  }
  if ((power ? activate_scanout(output, locked) : disable_crtc(output)) < 0)
    return -1;
  if (power)
    invalidate_scanout(output);
  output->powered = power;
  output->modeset = true;
  fprintf(stderr, "KMS output %s power %s\n", output->name, power ? "on" : "off");
  return 0;
}

int lame_output_resume(struct lame_output *output, bool locked) {
  if (lame_output_pending(output)) {
    errno = EBUSY;
    return -1;
  }
  drmModeConnector *connector = drmModeGetConnectorCurrent(output->card->fd, output->connector);
  if (!connector)
    return -1;
  drmModeModeInfo mode;
  int result = choose_reconnect_mode(connector, &output->mode, &mode);
  int error = errno;
  drmModeFreeConnector(connector);
  errno = error;
  if (result < 0)
    return -1;
  if (!same_mode(&output->mode, &mode)) {
    if (install_mode(output, &mode, true) < 0)
      return -1;
  } else if (output->powered) {
    if (activate_scanout(output, locked) < 0)
      return -1;
    invalidate_scanout(output);
  } else if (lame_output_set_power(output, true, locked) < 0) {
    return -1;
  }
  fprintf(stderr, "KMS output %s resumed at %ux%u@%u\n", output->name,
          mode.hdisplay, mode.vdisplay, mode_refresh(&mode));
  return 0;
}

int lame_output_change_mode(struct lame_output *output, const char *request) {
  if (lame_output_pending(output)) {
    errno = EBUSY;
    return -1;
  }
  drmModeConnector *connector = drmModeGetConnectorCurrent(output->card->fd, output->connector);
  if (!connector)
    return -1;
  drmModeModeInfo mode;
  int result = choose_mode(connector, request, &mode);
  int error = errno;
  drmModeFreeConnector(connector);
  errno = error;
  if (result < 0)
    return -1;
  if (!same_mode(&output->mode, &mode) && install_mode(output, &mode, true) < 0)
    return -1;
  fprintf(stderr, "KMS output %s changed mode to %ux%u@%u\n", output->name,
          mode.hdisplay, mode.vdisplay, mode_refresh(&mode));
  return 0;
}

#define NSEC_PER_SEC INT64_C(1000000000)

static int64_t clock_ns(clockid_t clock) {
  struct timespec time;
  if (clock_gettime(clock, &time) < 0 || time.tv_sec < 0 ||
      (uint64_t)time.tv_sec > (uint64_t)(INT64_MAX - time.tv_nsec) / NSEC_PER_SEC)
    return -1;
  return (int64_t)time.tv_sec * NSEC_PER_SEC + time.tv_nsec;
}

static int64_t read_presentation_clock(int clock, int64_t *offset) {
  *offset = 0;
  if (clock < 0)
    return -1;
  int64_t before = clock_ns(CLOCK_MONOTONIC);
  if (before < 0 || clock == CLOCK_MONOTONIC)
    return before;
  int64_t realtime = clock_ns(CLOCK_REALTIME);
  int64_t after = clock_ns(CLOCK_MONOTONIC);
  // Reject a bracket wide enough that scheduling delays dominate the estimate.
  if (realtime < 0 || after < before || after - before > 1000000)
    return -1;
  *offset = realtime - (before + (after - before) / 2);
  return after;
}

static bool sample_flip(struct lame_output *output, unsigned sec, unsigned usec) {
  if (output->submitted_ns < 0 || usec >= 1000000)
    return false;
  int64_t offset;
  int64_t now = read_presentation_clock(output->timestamp_clock, &offset);
  if (now < 0 || (offset > 0 && now > INT64_MAX - offset))
    return false;

  // A realtime clock step during the flip makes the conversion ambiguous.
  int64_t previous_offset = output->submitted_offset;
  uint64_t drift = offset >= previous_offset ?
    (uint64_t)offset - (uint64_t)previous_offset : (uint64_t)previous_offset - (uint64_t)offset;
  if (drift > 5000000)
    return false;

  // The legacy event transports only the low 32 seconds bits.
  int64_t reference_sec = (now + offset) / NSEC_PER_SEC;
  int64_t delta = (int64_t)sec - (uint32_t)reference_sec;
  if (delta > INT32_MAX)
    delta -= INT64_C(1) << 32;
  else if (delta < INT32_MIN)
    delta += INT64_C(1) << 32;
  int64_t event_sec = reference_sec + delta;
  int64_t fraction = (int64_t)usec * 1000;
  if (event_sec < 0 || event_sec > (INT64_MAX - fraction) / NSEC_PER_SEC)
    return false;
  int64_t event_ns = event_sec * NSEC_PER_SEC + fraction;
  if (event_ns < offset || (offset < 0 && event_ns > INT64_MAX + offset))
    return false;
  event_ns -= offset;
  // A kernel vblank estimate can be slightly earlier than the submission.
  if (event_ns > now || event_ns < output->submitted_ns - 100000000)
    return false;

  uint32_t refresh_mhz = mode_refresh_mhz(&output->mode);
  uint64_t period = refresh_mhz ? UINT64_C(1000000000000) / refresh_mhz : 0;
  output->sample = (struct lame_presentation_sample) {
    .seconds = (uint64_t)(event_ns / NSEC_PER_SEC),
    .sequence = output->sequence,
    .nanoseconds = (uint32_t)(event_ns % NSEC_PER_SEC),
    .refresh = period <= UINT32_MAX ? (uint32_t)period : 0,
    .flags = 0x1 | 0x4, // Synchronized DRM flip with a completion event.
  };
  return true;
}

static void page_flip(int fd, unsigned frame, unsigned sec, unsigned usec, void *data) {
  (void)fd;
  struct output_flip *flip = data;
  struct lame_output *output = flip->output;
  if (!output) {
    struct output_flip **link = &flip->card->retired_flips;
    while (*link != flip)
      link = &(*link)->next;
    *link = flip->next;
    free(flip);
    return;
  }
  output->front ^= 1;
  output->pending = false;
  output->completed_lock = output->pending_lock;
  output->pending_lock = (struct lock_frame){0};
  output->presented = true;
  if (output->flips == 0) {
    output->sequence = frame;
    fprintf(stderr, "KMS first page flip on %s crtc=%u sequence=%u\n",
            output->name, output->crtc, frame);
  } else {
    output->sequence += frame - (uint32_t)output->sequence;
  }
  output->flips++;
  output->sample_ready = sample_flip(output, sec, usec);
}

void lame_output_tag_lock_frame(struct lame_output *output, uint64_t frame, uint64_t epoch) {
  // Submissions and DRM event dispatch run on the same thread.
  output->pending_lock = (struct lock_frame){.token = frame, .epoch = epoch};
}

uint64_t lame_output_take_lock_frame(struct lame_output *output, uint64_t epoch) {
  struct lock_frame completed = output->completed_lock;
  output->completed_lock = (struct lock_frame){0};
  return completed.epoch == epoch ? completed.token : 0;
}

int lame_output_presentation_clock(const struct lame_output *output) {
  return output && output->timestamp_clock >= 0 ? CLOCK_MONOTONIC : -1;
}

bool lame_output_take_presentation(struct lame_output *output, struct lame_presentation_sample *sample) {
  if (!output || !output->sample_ready)
    return false;
  *sample = output->sample;
  output->sample_ready = false;
  return true;
}

static int dispatch_events(struct lame_output_card *card, int timeout_ms) {
  struct pollfd fd = {.fd = card->fd, .events = POLLIN};
  int ready = poll(&fd, 1, timeout_ms);
  if (ready < 0)
    return errno == EINTR ? 0 : -1;
  if (fd.revents & (POLLERR | POLLHUP | POLLNVAL)) {
    errno = fd.revents & POLLNVAL ? EBADF : (fd.revents & POLLHUP ? ENODEV : EIO);
    return -1;
  }
  if (fd.revents & POLLIN) {
    drmEventContext events = {.version = 2, .page_flip_handler = page_flip};
    if (drmHandleEvent(card->fd, &events) < 0)
      return errno == EINTR ? 0 : -1;
  }
  return 0;
}

int lame_output_card_dispatch(struct lame_output_card *card) {
#ifdef LAME_GPU
  for (struct lame_output *output = card->outputs; output; output = output->next) {
    if (!output->render_fence)
      continue;
    int ready = lame_renderer_fence_ready(output->renderer, output->render_fence);
    if (ready == 0)
      continue;
    if (ready < 0) {
      lame_output_cancel_render(output);
      errno = EIO;
      return -1;
    }
    lame_renderer_discard_fence(output->renderer, output->render_fence);
    output->render_fence = NULL;
    if (flip(output, &output->buffers[output->front ^ 1]) < 0) {
      output->pending_lock = (struct lock_frame){0};
      invalidate_scanout(output);
      return -1;
    }
  }
#endif
  return dispatch_events(card, 0);
}

bool lame_output_take_flip(struct lame_output *output) {
  bool presented = output->presented;
  output->presented = false;
  return presented;
}

int lame_output_can_present(const struct lame_output *output) {
  return lame_output_powered(output) && !lame_output_pending(output);
}

static void paint_cursor(const struct lame_output *output, struct scanout *buffer,
                         int x, int y) {
  if (x < 0 || y < 0)
    return;
  for (int dy = 0; dy < 16 && y + dy < output->mode.vdisplay; dy++) {
    uint8_t *row = (uint8_t *)buffer->map + (size_t)(y + dy) * buffer->pitch;
    for (int dx = 0; dx < 8 && x + dx < output->mode.hdisplay; dx++) {
      uint32_t color = lame_cursor_pixel(dx, dy);
      if (color) {
        uint8_t *pixel = row + (size_t)(x + dx) * 4;
        pixel[0] = pixel[1] = pixel[2] = (uint8_t)color;
        pixel[3] = 0;
      }
    }
  }
}

static void paint_cursor_overlay(const struct lame_output *output, struct scanout *buffer,
                                 const struct lame_cursor_overlay *cursor) {
  if (cursor->x < 0 || cursor->y < 0 ||
      cursor->x >= output->mode.hdisplay || cursor->y >= output->mode.vdisplay)
    return;
  int width = output->mode.hdisplay - cursor->x;
  int height = output->mode.vdisplay - cursor->y;
  if (width > cursor->width)
    width = cursor->width;
  if (height > cursor->height)
    height = cursor->height;
  for (int y = 0; y < height; y++) {
    const uint32_t *source = cursor->pixels + (size_t)y * cursor->width;
    uint8_t *destination = (uint8_t *)buffer->map + (size_t)(cursor->y + y) * buffer->pitch +
      (size_t)cursor->x * 4;
    for (int x = 0; x < width; x++, destination += 4) {
      uint32_t pixel = source[x];
      if (!(pixel >> 24))
        continue;
      unsigned inverse = 255 - (pixel >> 24);
      for (unsigned channel = 0; channel < 3; channel++) {
        unsigned foreground = (pixel >> (8 * channel)) & 255;
        unsigned value = foreground + (destination[channel] * inverse + 127) / 255;
        destination[channel] = value <= 255 ? value : 255;
      }
    }
  }
}

static int flip(struct lame_output *output, const struct scanout *buffer) {
  output->submitted_ns =
    read_presentation_clock(output->timestamp_clock, &output->submitted_offset);
  if (drmModePageFlip(output->card->fd, output->crtc, buffer->fb, DRM_MODE_PAGE_FLIP_EVENT, output->flip) < 0)
    return -1;
  output->pending = true;
  return 0;
}

#ifdef LAME_GPU
static void add_damage(struct lame_damage *bounds, struct lame_damage damage,
                       int width, int height) {
  int x = damage.x < 0 ? 0 : damage.x;
  int y = damage.y < 0 ? 0 : damage.y;
  int64_t right = (int64_t)damage.x + damage.width;
  int64_t bottom = (int64_t)damage.y + damage.height;
  if (right > width)
    right = width;
  if (bottom > height)
    bottom = height;
  if (right <= x || bottom <= y)
    return;
  if (bounds->width > 0) {
    int old_right = bounds->x + bounds->width;
    int old_bottom = bounds->y + bounds->height;
    x = x < bounds->x ? x : bounds->x;
    y = y < bounds->y ? y : bounds->y;
    right = right > old_right ? right : old_right;
    bottom = bottom > old_bottom ? bottom : old_bottom;
  }
  *bounds = (struct lame_damage){x, y, right - x, bottom - y};
}

int lame_output_begin_gpu(struct lame_output *output, struct lame_damage *damage,
                          int cursor_x, int cursor_y) {
  if (!lame_output_can_present(output) || !output->renderer) {
    errno = EBUSY;
    return -1;
  }
  int width = output->mode.hdisplay, height = output->mode.vdisplay;
  struct lame_damage changes = {0};
  add_damage(&changes, *damage, width, height);
  if (cursor_x != output->cursor_x || cursor_y != output->cursor_y) {
    const int w = LAME_NATIVE_CURSOR_WIDTH, h = LAME_NATIVE_CURSOR_HEIGHT;
    if (output->cursor_x >= 0 && output->cursor_y >= 0)
      add_damage(&changes, (struct lame_damage){output->cursor_x, output->cursor_y, w, h},
                 width, height);
    if (cursor_x >= 0 && cursor_y >= 0)
      add_damage(&changes, (struct lame_damage){cursor_x, cursor_y, w, h}, width, height);
    output->cursor_x = cursor_x;
    output->cursor_y = cursor_y;
  }
  // Both scanout buffers miss this scene change until rendered individually.
  for (unsigned i = 0; i < 2; i++)
    add_damage(&output->buffers[i].damage, changes, width, height);
  struct scanout *buffer = &output->buffers[output->front ^ 1];
  *damage = buffer->damage;
  return lame_gpu_target_begin_damage(buffer->gpu, damage);
}

int lame_output_present_gpu(struct lame_output *output) {
  if (!lame_output_can_present(output) || !output->renderer) {
    errno = EBUSY;
    return -1;
  }
  struct scanout *buffer = &output->buffers[output->front ^ 1];
  if (lame_gpu_target_end_fenced(buffer->gpu, output->cursor_x, output->cursor_y,
                                 &output->render_fence) < 0)
    return -1;
  if (!output->render_fence && flip(output, buffer) < 0)
    return -1;
  buffer->damage = (struct lame_damage){0};
  return 0;
}
#endif

int lame_output_present_cursor(struct lame_output *output, const uint32_t *pixels,
                               int cursor_x, int cursor_y, const struct lame_cursor_overlay *cursor) {
  if (!lame_output_can_present(output) || output->renderer) {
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
  if (cursor && cursor->pixels)
    paint_cursor_overlay(output, buffer, cursor);
  else
    paint_cursor(output, buffer, cursor_x, cursor_y);
  return flip(output, buffer);
}

int lame_output_present(struct lame_output *output, const uint32_t *pixels,
                        int cursor_x, int cursor_y) {
  return lame_output_present_cursor(output, pixels, cursor_x, cursor_y, NULL);
}

int lame_output_read_pixels(struct lame_output *output, bool drawing, uint32_t *pixels) {
  if (!lame_output_powered(output) || (drawing && (lame_output_pending(output) || !output->renderer))) {
    errno = EBUSY;
    return -1;
  }
  struct scanout *buffer = &output->buffers[output->front ^ (unsigned)drawing];
#ifdef LAME_GPU
  if (buffer->gpu)
    return lame_gpu_target_read(buffer->gpu, pixels);
#endif
  size_t width = output->mode.hdisplay;
  for (size_t y = 0; y < output->mode.vdisplay; y++) {
    const uint8_t *row = (const uint8_t *)buffer->map + y * buffer->pitch;
    for (size_t x = 0; x < width; x++, row += 4)
      *pixels++ = UINT32_C(0xff000000) | (uint32_t)row[2] << 16 | (uint32_t)row[1] << 8 | row[0];
  }
  return 0;
}
