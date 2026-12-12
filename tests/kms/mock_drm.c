#include <errno.h>
#include <fcntl.h>
#include <libseat.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

#ifdef LAME_MOCK_PRIVATE_TEST
#include <gbm.h>
#include <sys/socket.h>
#include <sys/un.h>

struct gbm_device *gbm_create_device(int fd) {
  (void)fd;
  errno = ENODEV;
  return NULL;
}

int __real_connect(int fd, const struct sockaddr *address, socklen_t length);

int __wrap_connect(int fd, const struct sockaddr *address, socklen_t length) {
  if (length == sizeof(struct sockaddr_un) && address->sa_family == AF_UNIX &&
      !strcmp(((const struct sockaddr_un *)address)->sun_path, "/var/run/devd.seqpacket.pipe")) {
    errno = ENOENT;
    return -1;
  }
  return __real_connect(fd, address, length);
}
#endif

enum { width = 640, height = 480, saved = 51, output_count = 2 };
static int opened, flipped, handles, painted;
static unsigned seat_state;
static bool released[32];
static bool fd_open, lost_dispatch;
static uint32_t pitches_by_handle[32];
static int pending_polls;
static uint32_t connectors[] = {21, 31}, encoders[] = {22, 32}, crtcs[] = {23, 33};
static uint32_t route[output_count], front[output_count], frame[output_count];
static drmModeModeInfo current_mode[output_count];
static unsigned submitted;
static struct {
  void *data;
  int fd;
  uint32_t previous_fb;
  unsigned order;
} flips[output_count];

static drmModeModeInfo mode = {
  .name = "640x480", .hdisplay = width, .vdisplay = height, .vrefresh = 60,
};

static int output_index(const uint32_t *ids, uint32_t id) {
  for (int i = 0; i < output_count; i++)
    if (ids[i] == id)
      return i;
  abort();
}

static void disable_crtc(int index) {
  front[index] = 0;
  for (int i = 0; i < output_count; i++)
    if (route[i] == crtcs[index])
      route[i] = 0;
}

struct libseat {
  const struct libseat_seat_listener *listener;
  void *data;
};

struct libseat *libseat_open_seat(const struct libseat_seat_listener *listener, void *data) {
  struct libseat *seat = malloc(sizeof(*seat));
  *seat = (struct libseat){listener, data};
  return seat;
}

int libseat_dispatch(struct libseat *seat, int timeout) {
  if (getenv("LAME_MOCK_STAY_INACTIVE")) {
    if (timeout > 0)
      usleep((useconds_t)timeout * 1000);
    return 0;
  }
  if (!seat_state) {
    seat->listener->enable_seat(seat, seat->data);
    seat_state = 1;
  } else if (seat_state == 1 && getenv("LAME_MOCK_VT_DISABLE")) {
    seat->listener->disable_seat(seat, seat->data);
    seat_state = 2;
  } else if (seat_state == 3 && !getenv("LAME_MOCK_VT_DISABLE")) {
    seat->listener->enable_seat(seat, seat->data);
    seat_state = 4;
  }
  return 0;
}

int libseat_open_device(struct libseat *seat, const char *path, int *fd) {
  (void)seat;
  if (strcmp(path, "/dev/null")) {
    errno = EPERM;
    return -1;
  }
  char name[] = "/tmp/lame-mock-buffer-XXXXXX";
  *fd = mkstemp(name);
  if (*fd < 0)
    return -1;
  unlink(name);
  handles = 0;
  memset(released, 0, sizeof(released));
  route[0] = crtcs[0];
  route[1] = getenv("LAME_MOCK_CLONED_OUTPUTS") ? crtcs[0] : 0;
  front[0] = saved;
  front[1] = 0;
  current_mode[0] = mode;
  memset(frame, 0, sizeof(frame));
  fd_open = true;
  fprintf(stderr, "mock seat device opened %d\n", ++opened);
  return *fd;
}

int libseat_close_device(struct libseat *seat, int device) {
  (void)seat; (void)device;
  if (!fd_open)
    abort();
  fd_open = false;
  memset(flips, 0, sizeof(flips));
  for (int i = 1; i <= handles; i++)
    if (!released[i])
      abort();
  return 0;
}

int libseat_disable_seat(struct libseat *seat) {
  (void)seat;
  if (seat_state == 2) {
    seat_state = 3;
    fprintf(stderr, "mock seat deactivation acknowledged\n");
    return 0;
  }
  abort();
}

int libseat_close_seat(struct libseat *seat) {
  free(seat);
  fprintf(stderr, "mock seat closed with %d flips and %d rendered frames\n", flipped, painted);
  return 0;
}

int drmGetCap(int fd, uint64_t cap, uint64_t *value) {
  (void)fd;
  if (cap != DRM_CAP_DUMB_BUFFER && cap != DRM_CAP_TIMESTAMP_MONOTONIC)
    abort();
  if (cap == DRM_CAP_TIMESTAMP_MONOTONIC && getenv("LAME_MOCK_NO_TIMESTAMP")) {
    errno = ENOTSUP;
    return -1;
  }
  *value = !(cap == DRM_CAP_TIMESTAMP_MONOTONIC && getenv("LAME_MOCK_REALTIME_TIMESTAMP"));
  return 0;
}

static drmModeModeInfo advertised[] = {
  {.name = "1280x720", .hdisplay = 1280, .vdisplay = 720, .vrefresh = 60,
   .type = DRM_MODE_TYPE_PREFERRED},
  {.name = "640x480", .hdisplay = width, .vdisplay = height, .vrefresh = 60},
};

drmModeResPtr drmModeGetResources(int fd) {
  (void)fd;
  drmModeResPtr result = calloc(1, sizeof(*result));
  int count = getenv("LAME_MOCK_MULTI_OUTPUT") ? output_count : 1;
  result->count_connectors = result->count_crtcs = result->count_encoders = count;
  result->connectors = connectors;
  result->crtcs = crtcs;
  result->encoders = encoders;
  return result;
}

drmModeConnectorPtr drmModeGetConnector(int fd, uint32_t id) {
  (void)fd;
  if (getenv("LAME_MOCK_MISSING_CONNECTOR")) {
    errno = ENOENT;
    return NULL;
  }
  int index = output_index(connectors, id);
  drmModeConnectorPtr result = calloc(1, sizeof(*result));
  result->count_modes = 2;
  result->count_encoders = 1;
  result->modes = advertised;
  result->connector_type = DRM_MODE_CONNECTOR_DisplayPort;
  result->connector_type_id = 3 + index;
  result->encoders = &encoders[index];
  result->encoder_id = route[index] ? encoders[index] : 0;
  result->connector_id = id;
  const char *unplugged = getenv("LAME_MOCK_UNPLUGGED_PATH");
  const char *port = getenv("LAME_MOCK_UNPLUGGED_CONNECTOR");
  bool selected = !port || !strcmp(port, index == 0 ? "DP-3" : "DP-4");
  result->connection = getenv("LAME_MOCK_UNPLUGGED") || (selected && unplugged && access(unplugged, F_OK) == 0)
    ? DRM_MODE_DISCONNECTED : DRM_MODE_CONNECTED;
  return result;
}

drmModeConnectorPtr drmModeGetConnectorCurrent(int fd, uint32_t id) {
  return drmModeGetConnector(fd, id);
}

drmModeEncoderPtr drmModeGetEncoder(int fd, uint32_t id) {
  (void)fd;
  int index = output_index(encoders, id);
  drmModeEncoderPtr result = calloc(1, sizeof(*result));
  result->crtc_id = route[index];
  result->possible_crtcs = getenv("LAME_MOCK_MULTI_OUTPUT") ? 3 : 1;
  return result;
}

drmModeCrtcPtr drmModeGetCrtc(int fd, uint32_t id) {
  (void)fd;
  int index = output_index(crtcs, id);
  drmModeCrtcPtr result = calloc(1, sizeof(*result));
  result->crtc_id = id;
  result->mode_valid = front[index] != 0;
  result->mode = current_mode[index];
  result->buffer_id = front[index];
  return result;
}

void drmModeFreeResources(drmModeResPtr x) { free(x); }
void drmModeFreeConnector(drmModeConnectorPtr x) { free(x); }
void drmModeFreeEncoder(drmModeEncoderPtr x) { free(x); }
void drmModeFreeCrtc(drmModeCrtcPtr x) { free(x); }

static off_t buffer_offset(uint32_t handle) {
  return (off_t)(handle - 1) * 8 * 1024 * 1024;
}

int drmIoctl(int fd, unsigned long request, void *arg) {
  if (request == DRM_IOCTL_MODE_CREATE_DUMB) {
    struct drm_mode_create_dumb *buffer = arg;
    if (((buffer->width != width || buffer->height != height) &&
         (buffer->width != 1280 || buffer->height != 720)) || buffer->bpp != 32 || handles >= 31)
      abort();
    buffer->handle = ++handles;
    buffer->pitch = buffer->width * 4 + 72;
    pitches_by_handle[buffer->handle] = buffer->pitch;
    buffer->size = buffer->pitch * buffer->height;
    return ftruncate(fd, buffer_offset(buffer->handle) + buffer->size);
  }
  if (request == DRM_IOCTL_MODE_MAP_DUMB) {
    struct drm_mode_map_dumb *buffer = arg;
    buffer->offset = buffer_offset(buffer->handle);
    return 0;
  }
  if (request == DRM_IOCTL_MODE_DESTROY_DUMB) {
    struct drm_mode_destroy_dumb *buffer = arg;
    if (released[buffer->handle])
      abort();
    released[buffer->handle] = true;
    return 0;
  }
#ifdef DRM_IOCTL_MODE_CLOSEFB
  if (request == DRM_IOCTL_MODE_CLOSEFB) {
    struct drm_mode_closefb *buffer = arg;
    for (int i = 0; i < output_count; i++) {
      if (buffer->fb_id == front[i] || (flips[i].data && buffer->fb_id == flips[i].previous_fb)) {
        fprintf(stderr, "mock CLOSEFB retained framebuffer %u\n", buffer->fb_id);
        return 0;
      }
    }
    abort();
  }
#endif
  abort();
}

int drmModeAddFB2(int fd, uint32_t w, uint32_t h, uint32_t format, const uint32_t hnd[4],
                  const uint32_t pitches[4], const uint32_t offsets[4], uint32_t *id, uint32_t flags) {
  (void)fd; (void)flags; (void)format;
  if (((w != width || h != height) && (w != 1280 || h != 720)) ||
      pitches[0] != pitches_by_handle[hnd[0]] || offsets[0])
    abort();
  *id = hnd[0];
  return 0;
}

int drmModeRmFB(int fd, uint32_t id) {
  (void)fd;
  for (int i = 0; i < output_count; i++)
    if (front[i] == id)
      disable_crtc(i);
  return 0;
}

int drmModeSetCrtc(int fd, uint32_t id, uint32_t buffer_id, uint32_t x, uint32_t y,
                   uint32_t *selected, int count, drmModeModeInfoPtr requested) {
  (void)fd;
  int index = output_index(crtcs, id);
  if (x || y)
    abort();
  if (flips[index].data) {
    errno = EBUSY;
    return -1;
  }
  if (!buffer_id) {
    if (count || selected || requested)
      abort();
    disable_crtc(index);
    fprintf(stderr, "mock CRTC disabled\n");
    return 0;
  }
  if (count < 1 || count > output_count || !selected || !requested)
    abort();
  if (getenv("LAME_MOCK_FAIL_MODESET") && requested->hdisplay == 1280) {
    errno = EINVAL;
    return -1;
  }
  if (buffer_id == saved && getenv("LAME_MOCK_FAIL_RESTORE")) {
    errno = EACCES;
    return -1;
  }
  if (getenv("LAME_MOCK_EXPECT_BLACK_MODESET")) {
    if (buffer_id == saved)
      abort();
    for (unsigned y = 0; y < requested->vdisplay; y++) {
      uint32_t row[1280];
      size_t bytes = requested->hdisplay * sizeof(row[0]);
      off_t offset = buffer_offset(buffer_id) + y * pitches_by_handle[buffer_id];
      if (requested->hdisplay > 1280 || pread(fd, row, bytes, offset) != (ssize_t)bytes)
        abort();
      for (unsigned x = 0; x < requested->hdisplay; x++)
        if (row[x] & UINT32_C(0x00ffffff))
          abort();
    }
  }
  disable_crtc(index);
  for (int i = 0; i < count; i++) {
    int port = output_index(connectors, selected[i]);
    if (route[port])
      abort();
    route[port] = id;
  }
  front[index] = buffer_id;
  current_mode[index] = *requested;
  fprintf(stderr, "mock CRTC %s\n", buffer_id == saved ? "restored" : "set");
  return 0;
}

int drmModePageFlip(int fd, uint32_t id, uint32_t fb, uint32_t flags, void *data) {
  int index = output_index(crtcs, id);
  if (flags != DRM_MODE_PAGE_FLIP_EVENT || !front[index] || !fb || fb > (uint32_t)handles ||
      fb == front[index] || flips[index].data || released[fb])
    abort();
  uint32_t pixel = 0;
  if (pread(fd, &pixel, sizeof(pixel), buffer_offset(fb) + 32 * pitches_by_handle[fb] + 63 * 4) != sizeof(pixel))
    abort();
  if (pixel)
    painted++;
  if (getenv("LAME_MOCK_EXPECT_CURSOR")) {
    uint8_t bytes[8];
    if (pread(fd, bytes, sizeof(bytes), buffer_offset(fb) + 32 * pitches_by_handle[fb] + 63 * 4) != sizeof(bytes) ||
        bytes[0] != 0x7f || bytes[1] != 0 || bytes[2] != 0x80 ||
        bytes[4] != 0x56 || bytes[5] != 0x34 || bytes[6] != 0x12)
      abort();
  }
  flips[index].previous_fb = front[index];
  flips[index].data = data;
  flips[index].fd = fd;
  flips[index].order = ++submitted;
  if (getenv("LAME_MOCK_TRACE_FLIPS"))
    fprintf(stderr, "mock submit %u\n", submitted);
  front[index] = fb;
  pending_polls = 0;
  return 0;
}

int drmHandleEvent(int fd, drmEventContextPtr ctx) {
  int index = -1;
  const char *hold_second = getenv("LAME_MOCK_HOLD_SECOND_FLIP_PATH");
  for (int i = 0; i < output_count; i++) {
    if (i == 1 && hold_second && access(hold_second, F_OK) == 0)
      continue;
    if (flips[i].data && (index < 0 || flips[i].order < flips[index].order))
      index = i;
  }
  const char *hold = getenv("LAME_MOCK_HOLD_FLIP_PATH");
  if (index < 0 || getenv("LAME_MOCK_HOLD_FLIP") || (hold && access(hold, F_OK) == 0) ||
      (getenv("LAME_MOCK_DELAY_FLIP") && pending_polls++ < 10))
    return 0;
  if (getenv("LAME_MOCK_LOST_DISPATCH") && !lost_dispatch) {
    lost_dispatch = true;
    errno = EIO;
    return -1;
  }
  if (fd != flips[index].fd || !ctx->page_flip_handler)
    abort();
  struct timespec time;
  clockid_t clock = getenv("LAME_MOCK_REALTIME_TIMESTAMP") ? CLOCK_REALTIME : CLOCK_MONOTONIC;
  if (clock_gettime(clock, &time) < 0)
    abort();
  unsigned seconds = (unsigned)time.tv_sec, microseconds = (unsigned)(time.tv_nsec / 1000);
  flipped++;
  if (getenv("LAME_MOCK_TRACE_PIXELS")) {
    uint32_t fb = front[index], pixel;
    off_t offset = buffer_offset(fb) + 32 * pitches_by_handle[fb] + 63 * 4;
    if (pread(fd, &pixel, sizeof(pixel), offset) != sizeof(pixel))
      abort();
    fprintf(stderr, "mock scanout %u %06x\n", crtcs[index], pixel & 0x00ffffff);
  }
  ctx->page_flip_handler(fd, ++frame[index], seconds, microseconds, flips[index].data);
  if (getenv("LAME_MOCK_TRACE_FLIPS"))
    fprintf(stderr, "mock flip %d %u %u\n", flipped, seconds, microseconds * 1000);
  flips[index].data = NULL;
  return 0;
}
