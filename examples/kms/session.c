#include "session.h"
#include "output.h"
#ifdef LAME_GPU
#include "renderer.h"
#endif

#include <errno.h>
#include <fcntl.h>
#include <libinput.h>
#include <libseat.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <xkbcommon/xkbcommon.h>

#if defined(__FreeBSD__)
#include <sys/socket.h>
#include <sys/un.h>
#endif

enum {
  max_devices = 32,
  pointer_capability = 1,
  keyboard_capability = 2,
  deactivate_wait_seconds = 2,
  connector_check_ms = 250,
  connector_probe_ms = 2000,
  device_retry_ms = 1000,
  input_scan_ms = 500,
  flip_timeout_ms = 750,
  max_output_request = 64,
};

struct input_fd {
  int fd, id;
};

struct input_path {
  struct libinput_device *device;
  dev_t filesystem, number;
  ino_t inode;
};

struct session_output {
  char *connector;
  char selected_connector[32];
  struct lame_output *output;
  bool attached, connected, power_requested, inherit_restore, resume_pending;
  uint32_t width, height, refresh_mhz;
  uint64_t epoch, next_check, next_probe, next_retry, flip_deadline;
  struct lame_presentation_sample presentation;
  bool presentation_ready, flipped;
};

struct lame_session {
  struct libseat *seat;
  struct lame_output_card *output_card;
  struct session_output outputs[LAME_MAX_OUTPUTS];
  unsigned output_count;
#ifdef LAME_GPU
  struct lame_renderer *renderer;
  bool renderer_attempted;
#endif
  struct libinput *input;
  struct libinput_device *gesture_device;
  uint32_t gesture_kind, gesture_time;
  struct xkb_state *keyboard;
  struct input_fd inputs[max_devices];
  struct input_path input_paths[max_devices];
  char *paths[max_devices], *card, *mode, *request;
  unsigned path_count, generation, pointers, keyboards;
  uint64_t lock_frame;
  uint32_t pointer_width, pointer_height, keymap_size;
  bool locked, idle_blank;
  int drm_fd, drm_id, keymap;
  bool enabled, pending_disable;
  int lost_access;
  struct timespec deactivate_deadline;
  uint64_t card_retry, next_input;
#if defined(__FreeBSD__)
  int devd;
  uint64_t devd_retry;
#endif
  double x, y;
  const char *error;
};

static int fail(struct lame_session *session, const char *context) {
  session->error = context;
  return -1;
}

static double clamp_position(double position, uint32_t size);

static int monotonic_time(uint64_t *ms) {
  struct timespec time;
  if (clock_gettime(CLOCK_MONOTONIC, &time) < 0)
    return -1;
  *ms = (uint64_t)time.tv_sec * 1000 + (uint64_t)time.tv_nsec / 1000000;
  return 0;
}

#if defined(__FreeBSD__)
static int open_devd(void) {
  const struct sockaddr_un address = {
    .sun_len = sizeof(address),
    .sun_family = AF_UNIX,
    .sun_path = "/var/run/devd.seqpacket.pipe",
  };
  int fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
  if (fd >= 0 && connect(fd, (const struct sockaddr *)&address, sizeof(address)) < 0) {
    close(fd);
    return -1;
  }
  return fd;
}

static bool matching_hotplug(struct lame_session *session, char *message) {
  bool drm = false, hotplug = false;
  char *save;
  if (*message++ != '!')
    return false;
  for (const char *part = strtok_r(message, " \n\t", &save); part;
       part = strtok_r(NULL, " \n\t", &save)) {
    if (!strcmp(part, "system=DRM"))
      drm = true;
    else if (!strcmp(part, "type=HOTPLUG"))
      hotplug = true;
    else if (!strncmp(part, "cdev=", 5) && !strncmp(session->card, "/dev/dri/", 9) &&
             strcmp(part + 5, session->card + 5))
      return false;
  }
  return drm && hotplug;
}

static bool read_hotplug(struct lame_session *session, uint64_t now) {
  if (session->devd < 0 && now >= session->devd_retry) {
    session->devd = open_devd();
    session->devd_retry = now + 10000;
  }
  if (session->devd < 0)
    return false;
  bool hotplug = false;
  for (unsigned i = 0; i < 16; i++) {
    char message[2048];
    ssize_t count = recv(session->devd, message, sizeof(message) - 1, 0);
    if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR))
      break;
    if (count <= 0) {
      close(session->devd);
      session->devd = -1;
      break;
    }
    message[count] = 0;
    if (matching_hotplug(session, message))
      hotplug = true;
  }
  return hotplug;
}
#else
static bool read_hotplug(struct lame_session *session, uint64_t now) {
  (void)session;
  (void)now;
  return false;
}
#endif

static int handle_device_error(struct lame_session *session, const char *context) {
  int error = errno;
  switch (error) {
  case EACCES:
  case EPERM:
  case ENODEV:
  case ENXIO:
  case EIO:
    break;
  default:
    return fail(session, context);
  }
  if (clock_gettime(CLOCK_MONOTONIC, &session->deactivate_deadline) < 0) {
    errno = error;
    return fail(session, context);
  }
  session->deactivate_deadline.tv_sec += deactivate_wait_seconds;
  session->lost_access = error;
  session->generation++;
  fprintf(stderr, "KMS paused awaiting libseat deactivation after %s failed: %s\n",
          context, strerror(error));
  return 0;
}

static int wait_for_deactivation(struct lame_session *session) {
  struct timespec now;
  if (clock_gettime(CLOCK_MONOTONIC, &now) < 0)
    return fail(session, "read the clock while waiting for libseat deactivation");
  struct timespec deadline = session->deactivate_deadline;
  if (now.tv_sec < deadline.tv_sec ||
      (now.tv_sec == deadline.tv_sec && now.tv_nsec < deadline.tv_nsec))
    return 0;
  errno = session->lost_access;
  return fail(session, "timed out waiting for libseat deactivation after device access loss");
}

static int open_device(struct lame_session *session, const char *path, int *out_fd) {
  int fd = -1;
  int id = libseat_open_device(session->seat, path, &fd);
  if (id < 0) {
    int error = errno;
    if (fd >= 0)
      close(fd);
    errno = error;
    return -1;
  }
  if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) {
    int error = errno;
    libseat_close_device(session->seat, id);
    if (fd >= 0)
      close(fd);
    errno = error;
    return -1;
  }
  *out_fd = fd;
  return id;
}

static int open_input(const char *path, int flags, void *data) {
  struct lame_session *session = data;
  unsigned slot = 0;
  while (slot < max_devices && session->inputs[slot].fd >= 0)
    slot++;
  if (slot == max_devices)
    return -EMFILE;

  int fd;
  int id = open_device(session, path, &fd);
  if (id < 0)
    return -errno;
  int mode = fcntl(fd, F_GETFL);
  if (mode < 0 || fcntl(fd, F_SETFL, mode | (flags & O_NONBLOCK)) < 0) {
    int error = errno;
    libseat_close_device(session->seat, id);
    close(fd);
    return -error;
  }
  session->inputs[slot] = (struct input_fd){fd, id};
  return fd;
}

static void close_input(int fd, void *data) {
  struct lame_session *session = data;
  for (unsigned i = 0; i < max_devices; i++) {
    if (session->inputs[i].fd != fd)
      continue;
    int id = session->inputs[i].id;
    session->inputs[i].fd = -1;
    libseat_close_device(session->seat, id);
    close(fd);
    return;
  }
}

static const struct libinput_interface input_interface = {open_input, close_input};

static void close_keyboard(struct lame_session *session) {
  if (session->keyboard) {
    xkb_state_unref(session->keyboard);
    session->keyboard = NULL;
  }
  if (session->keymap >= 0) {
    close(session->keymap);
    session->keymap = -1;
  }
}

static int write_keymap(const char *text, uint32_t *size) {
  size_t len = strlen(text) + 1;
  if (len > UINT32_MAX) {
    errno = EOVERFLOW;
    return -1;
  }
  // Reopen the unlinked file read-only before passing a descriptor to clients.
  const char *dir = getenv("XDG_RUNTIME_DIR");
  if (!dir || !dir[0])
    dir = "/tmp";
  const char suffix[] = "/lame-keymap-XXXXXX";
  char *path = malloc(strlen(dir) + sizeof(suffix));
  if (!path)
    return -1;
  strcpy(path, dir);
  strcat(path, suffix);
  int write_fd = mkstemp(path);
  if (write_fd < 0) {
    free(path);
    return -1;
  }

  int read_fd = -1;
  size_t written = 0;
  while (written < len) {
    ssize_t count = write(write_fd, text + written, len - written);
    if (count < 0 && errno == EINTR)
      continue;
    if (count <= 0) {
      if (!count)
        errno = EIO;
      break;
    }
    written += (size_t)count;
  }
  if (written == len)
    read_fd = open(path, O_RDONLY | O_CLOEXEC);
  int error = errno;
  if (unlink(path) < 0 && read_fd >= 0) {
    error = errno;
    close(read_fd);
    read_fd = -1;
  }
  close(write_fd);
  free(path);
  if (read_fd < 0)
    errno = error;
  else
    *size = (uint32_t)len;
  return read_fd;
}

static int open_keyboard(struct lame_session *session) {
  struct xkb_context *context = xkb_context_new(XKB_CONTEXT_NO_FLAGS);
  if (!context)
    goto failed;
  struct xkb_keymap *keymap = xkb_keymap_new_from_names(context, NULL, XKB_KEYMAP_COMPILE_NO_FLAGS);
  xkb_context_unref(context);
  if (!keymap)
    goto failed;
  session->keyboard = xkb_state_new(keymap);
  char *text = xkb_keymap_get_as_string(keymap, XKB_KEYMAP_FORMAT_TEXT_V1);
  xkb_keymap_unref(keymap);
  if (!session->keyboard || !text) {
    free(text);
    goto failed;
  }
  session->keymap = write_keymap(text, &session->keymap_size);
  free(text);
  if (session->keymap < 0)
    return fail(session, "write keyboard keymap");
  return 0;
failed:
  errno = EIO;
  return fail(session, "compile keyboard keymap");
}

static void stop_input(struct lame_session *session) {
  session->gesture_device = NULL;
  if (session->input) {
    for (unsigned i = 0; i < session->path_count; i++) {
      struct input_path *slot = &session->input_paths[i];
      if (slot->device) {
        libinput_device_unref(slot->device);
        slot->device = NULL;
      }
    }
    libinput_unref(session->input);
    session->input = NULL;
  }
  session->pointers = session->keyboards = 0;
  close_keyboard(session);
}

static void rescan_input(struct lame_session *session) {
  for (unsigned i = 0; i < session->path_count; i++) {
    struct input_path *slot = &session->input_paths[i];
    struct stat identity;
    const char *path = session->paths[i];
    bool exists = stat(path, &identity) == 0 && S_ISCHR(identity.st_mode);
    if (slot->device &&
        (!exists || slot->filesystem != identity.st_dev ||
         slot->number != identity.st_rdev || slot->inode != identity.st_ino)) {
      libinput_path_remove_device(slot->device);
      libinput_device_unref(slot->device);
      slot->device = NULL;
    }
    if (slot->device || !exists)
      continue;
    struct libinput_device *device = libinput_path_add_device(session->input, path);
    if (device) {
      *slot = (struct input_path){
        libinput_device_ref(device), identity.st_dev, identity.st_rdev, identity.st_ino,
      };
    }
  }
}

static int start_input(struct lame_session *session) {
  if (session->input || !session->path_count)
    return 0;
  session->input = libinput_path_create_context(&input_interface, session);
  if (!session->input) {
    errno = ENOMEM;
    return fail(session, "create libinput context");
  }
  rescan_input(session);
  return 0;
}

static int close_drm(struct lame_session *session) {
  if (session->drm_fd < 0)
    return 0;
  int result = libseat_close_device(session->seat, session->drm_id);
  int error = errno;
  close(session->drm_fd);
  session->drm_fd = -1;
  lame_output_card_destroy(session->output_card);
  session->output_card = NULL;
  errno = error;
  return result;
}

static int release_output(struct lame_session *session, struct session_output *port, bool restore) {
  if (!port->attached)
    return 0;
  int result = lame_output_release(port->output, restore, !session->lost_access, session->locked);
  int error = errno;
  if (lame_output_take_presentation(port->output, &port->presentation))
    port->presentation_ready = true;
  // Keep the published connector across a seat switch or transient device failure.
  // Only a DRM connector query can remove it from the session lock quorum.
  port->attached = port->resume_pending = false;
  port->flip_deadline = 0;
  port->inherit_restore = !restore;
  port->epoch++;
  errno = error;
  return result;
}

static int release_card(struct lame_session *session, bool restore) {
  int error = 0;
  // Restore clone groups after their other connectors have been released,
  // including when the monitors came back in a different order after VT resume.
  for (int clones = 0; clones <= 1; clones++) {
    for (unsigned i = 0; i < session->output_count; i++) {
      struct session_output *port = &session->outputs[i];
      if (port->attached && lame_output_restores_clone_group(port->output) == clones &&
          release_output(session, port, restore) < 0 && !error)
        error = errno;
    }
  }
  if (close_drm(session) < 0) {
    int release_error = errno;
    fprintf(stderr, "KMS could not release device %s: %s\n", session->card, strerror(release_error));
    if (!error)
      error = release_error;
  }
  if (error)
    errno = error;
  return error ? -1 : 0;
}

void lame_session_set_pointer_bounds(struct lame_session *session, uint32_t width, uint32_t height) {
  if (!width || !height)
    return;
  if (!session->pointer_width) {
    session->x = width / 2.0;
    session->y = height / 2.0;
  } else {
    session->x = clamp_position(session->x, width);
    session->y = clamp_position(session->y, height);
  }
  session->pointer_width = width;
  session->pointer_height = height;
}

static void update_mode(struct lame_session *session, struct session_output *port) {
  port->epoch++;
  lame_output_mode(port->output, &port->width, &port->height, &port->refresh_mhz);
  if (session->output_count == 1 || !session->pointer_width)
    lame_session_set_pointer_bounds(session, port->width, port->height);
}

static int open_card(struct lame_session *session) {
  session->drm_id = open_device(session, session->card, &session->drm_fd);
  if (session->drm_id < 0)
    return fail(session, "open DRM device through libseat");
  const char *names[LAME_MAX_OUTPUTS];
  for (unsigned i = 0; i < session->output_count; i++)
    names[i] = session->outputs[i].connector;
  session->output_card = lame_output_card_create_for_connectors(session->drm_fd, names, session->output_count);
  if (!session->output_card) {
    int error = errno;
    close_drm(session);
    errno = error;
    return fail(session, "allocate the DRM output card");
  }
  return 0;
}

static int open_output(struct lame_session *session, struct session_output *port) {
  const char *connector = port->selected_connector[0] ? port->selected_connector : port->connector;
  bool power = port->power_requested && !session->idle_blank;
  struct lame_output *output = NULL;
#ifdef LAME_GPU
  bool first = !session->renderer_attempted;
  session->renderer_attempted = true;
  if (first) {
    session->renderer = lame_renderer_create(session->drm_fd);
    if (!session->renderer)
      fprintf(stderr, "KMS using CPU rendering: %s\n", strerror(errno));
  }
  if (session->renderer) {
    output = lame_output_open_gpu(session->output_card, connector, session->mode, port->output,
                                  power, true, session->locked, session->renderer);
    if (!output && first) {
      fprintf(stderr, "KMS GPU scanout unavailable, using CPU rendering: %s\n", strerror(errno));
      lame_renderer_destroy(session->renderer);
      session->renderer = NULL;
    }
  }
  if (!session->renderer)
#endif
    output = lame_output_open(session->output_card, connector, session->mode, port->output,
                              power, true, session->locked);
  if (!output)
    return fail(session, "configure a connected DRM/KMS output");
  if (port->inherit_restore)
    lame_output_inherit_restore(output, port->output);
  lame_output_destroy(port->output);
  port->output = output;
  snprintf(port->selected_connector, sizeof(port->selected_connector), "%s", lame_output_name(output));
  port->connected = port->attached = true;
  port->resume_pending = port->inherit_restore = false;
  port->next_check = port->next_probe = 0;
  update_mode(session, port);
  return 0;
}

static void enable_seat(struct libseat *seat, void *data) {
  (void)seat;
  ((struct lame_session *)data)->enabled = true;
}

static void disable_seat(struct libseat *seat, void *data) {
  (void)seat;
  struct lame_session *session = data;
  session->enabled = false;
  session->pending_disable = true;
}

static const struct libseat_seat_listener seat_listener = {enable_seat, disable_seat};

struct lame_session *lame_session_create(const char *card, const char *connector,
                                         const char *mode) {
  struct lame_session *session = calloc(1, sizeof(*session));
  if (!session)
    return NULL;
  session->drm_fd = session->keymap = -1;
#if defined(__FreeBSD__)
  session->devd = -1;
#endif
  for (unsigned i = 0; i < max_devices; i++)
    session->inputs[i].fd = -1;
  if (!(session->card = strdup(card)) || !(session->mode = strdup(mode)) ||
      lame_session_add_connector(session, connector) < 0) {
    int error = errno;
    (void)lame_session_close(session);
    errno = error;
    return NULL;
  }
  return session;
}

int lame_session_add_connector(struct lame_session *session, const char *name) {
  if (session->seat || !name || (session->output_count && !*name)) {
    errno = EINVAL;
    return fail(session, "add KMS connector before starting the seat");
  }
  if (session->output_count >= LAME_MAX_OUTPUTS) {
    errno = E2BIG;
    return fail(session, "KMS connector count");
  }
  for (unsigned i = 0; i < session->output_count; i++) {
    if (!strcmp(session->outputs[i].connector, name)) {
      errno = EINVAL;
      return fail(session, "duplicate KMS connector");
    }
  }
  char *copy = strdup(name);
  if (!copy)
    return fail(session, "store KMS connector name");
  session->outputs[session->output_count++] = (struct session_output){
    .connector = copy, .power_requested = true,
  };
  return 0;
}

int lame_session_add_input(struct lame_session *session, const char *path) {
  if (session->path_count == max_devices) {
    errno = E2BIG;
    return fail(session, "input device count");
  }
  char *copy = strdup(path);
  if (!copy)
    return fail(session, "store input device path");
  session->paths[session->path_count++] = copy;
  return 0;
}

static int acknowledge_disable(struct lame_session *session) {
  // The provider must get its acknowledgement even if restoration failed.
  bool was_active = session->drm_fd >= 0;
  stop_input(session);
  (void)release_card(session, true);
  session->lost_access = 0;
  session->pending_disable = false;
  if (libseat_disable_seat(session->seat) < 0)
    return fail(session, "acknowledge libseat deactivation");
  session->generation++;
  if (was_active)
    fprintf(stderr, "KMS seat deactivation acknowledged\n");
  return 0;
}

int lame_session_start(struct lame_session *session, uint32_t *width, uint32_t *height,
                       const volatile sig_atomic_t *stopping) {
  session->seat = libseat_open_seat(&seat_listener, session);
  if (!session->seat)
    return fail(session, "open libseat session");
  for (unsigned i = 0; i < 50 && !session->enabled && !*stopping; i++) {
    if (libseat_dispatch(session->seat, 100) < 0 && errno != EINTR)
      return fail(session, "wait for libseat activation");
    if (session->pending_disable && acknowledge_disable(session) < 0)
      return -1;
  }
  if (*stopping) {
    errno = EINTR;
    return fail(session, "wait for libseat activation");
  }
  if (!session->enabled) {
    errno = ETIMEDOUT;
    return fail(session, "wait for libseat activation");
  }
  if (open_card(session) < 0)
    return -1;
  for (unsigned i = 0; i < session->output_count; i++)
    if (open_output(session, &session->outputs[i]) < 0)
      return -1;
  if (start_input(session) < 0)
    return -1;
  *width = session->outputs[0].width;
  *height = session->outputs[0].height;
  return 0;
}

int lame_session_close(struct lame_session *session) {
  if (!session)
    return 0;
  stop_input(session);
  int error = release_card(session, true) < 0 ? errno : 0;
  for (unsigned i = 0; i < session->output_count; i++) {
    lame_output_destroy(session->outputs[i].output);
    free(session->outputs[i].connector);
  }
#ifdef LAME_GPU
  lame_renderer_destroy(session->renderer);
#endif
#if defined(__FreeBSD__)
  if (session->devd >= 0)
    close(session->devd);
#endif
  if (session->seat) {
    if (session->pending_disable && libseat_disable_seat(session->seat) < 0 && !error)
      error = errno;
    if (libseat_close_seat(session->seat) < 0 && !error)
      error = errno;
  }
  for (unsigned i = 0; i < session->path_count; i++)
    free(session->paths[i]);
  free(session->card);
  free(session->mode);
  free(session->request);
  free(session);
  if (error)
    errno = error;
  return error ? -1 : 0;
}

const char *lame_session_error(const struct lame_session *session) {
  return session->error;
}

unsigned lame_session_generation(const struct lame_session *session) {
  return session->generation;
}

uint64_t lame_session_output_epoch_at(const struct lame_session *session, unsigned index) {
  return session->outputs[index].epoch;
}

int lame_session_connected_at(const struct lame_session *session, unsigned index) {
  return session->outputs[index].connected;
}

void lame_session_mode_at(const struct lame_session *session, unsigned index,
                          uint32_t *width, uint32_t *height, uint32_t *refresh_mhz) {
  const struct session_output *port = &session->outputs[index];
  *width = port->width;
  *height = port->height;
  *refresh_mhz = port->refresh_mhz;
}

int lame_session_request_output(struct lame_session *session, const char *request) {
  if (!request || !request[0] || strnlen(request, max_output_request) == max_output_request) {
    errno = EINVAL;
    return fail(session, "invalid KMS output request");
  }
  char *copy = strdup(request);
  if (!copy)
    return fail(session, "store KMS output request");
  free(session->request);
  session->request = copy;
  return 0;
}

static void pause_input(struct lame_session *session) {
  stop_input(session);
  session->generation++;
}

static bool can_dispatch_input(const struct lame_session *session) {
  if (!session->enabled || session->lost_access)
    return false;
  for (unsigned i = 0; i < session->output_count; i++) {
    const struct session_output *port = &session->outputs[i];
    // A blanked lock screen still receives the input that wakes it.
    if (port->attached && port->connected && port->power_requested &&
        (session->idle_blank || (!port->resume_pending && lame_output_powered(port->output))))
      return true;
  }
  return false;
}

static void recover_display(struct lame_session *session, struct session_output *port,
                            uint64_t now, const char *reason) {
  fprintf(stderr, "KMS unavailable after %s; retrying %s\n", reason,
          port ? port->selected_connector : session->card);
  if (!port || session->output_count == 1) {
    (void)release_card(session, false);
    session->card_retry = now + device_retry_ms;
  } else {
    (void)release_output(session, port, false);
    port->next_retry = now + device_retry_ms;
  }
}

static int handle_display_error(struct lame_session *session, struct session_output *port,
                                uint64_t now, const char *context) {
  if (errno == EIO || errno == ENODEV || errno == ENXIO || errno == ENOENT) {
    recover_display(session, port, now, context);
    return 0;
  }
  return handle_device_error(session, context);
}

static int check_connector(struct lame_session *session, struct session_output *port,
                           uint64_t now, bool hotplug) {
  if (!hotplug && now < port->next_check)
    return 0;
  port->next_check = now + connector_check_ms;
  if (hotplug)
    port->next_probe = now + connector_probe_ms;
  int status = lame_output_connected(port->output, hotplug);
  if (!port->connected && status == 0 && now >= port->next_probe) {
    port->next_probe = now + connector_probe_ms;
    status = lame_output_connected(port->output, true);
  }
  if (status < 0 && errno == EAGAIN)
    return 0;
  if (status < 0)
    return handle_display_error(session, port, now, "check KMS connector connection");
  if (port->connected && !status) {
    port->epoch++;
    port->connected = false;
    port->resume_pending = false;
    port->next_probe = now + connector_probe_ms;
    fprintf(stderr, "KMS connector %s disconnected\n", port->selected_connector);
  } else if (!port->connected && status) {
    port->connected = port->resume_pending = true;
    port->next_retry = 0;
    fprintf(stderr, "KMS connector %s reconnected\n", port->selected_connector);
  }
  return 0;
}

static int apply_request(struct lame_session *session) {
  struct session_output *port = &session->outputs[0];
  if (!session->request || (port->attached && lame_output_pending(port->output)))
    return 0;
  char *request = session->request;
  session->request = NULL;
  int result = 0;
  bool off = !strcmp(request, "off");
  bool on = !strcmp(request, "on");
  if (off || on) {
    if (port->attached && port->connected) {
      bool power = on && !session->idle_blank;
      if (power && port->resume_pending) {
        result = lame_output_resume(port->output, session->locked);
        if (!result) {
          port->resume_pending = false;
          update_mode(session, port);
        }
      } else {
        bool changed = lame_output_powered(port->output) != power;
        result = lame_output_set_power(port->output, power, session->locked);
        if (!result && changed)
          port->epoch++;
      }
    }
    if (!result || errno == EACCES || errno == EPERM)
      port->power_requested = on;
  } else if (!port->attached || !port->connected || port->resume_pending ||
             !lame_output_powered(port->output)) {
    errno = ENODEV;
    result = -1;
  } else {
    result = lame_output_change_mode(port->output, request);
    if (!result)
      update_mode(session, port);
  }
  int error = errno;
  if (result < 0)
    fprintf(stderr, "KMS output request %s rejected: %s\n", request, strerror(error));
  free(request);
  if (result < 0 && (error == EACCES || error == EPERM)) {
    errno = error;
    return handle_device_error(session, "apply KMS output request");
  }
  return 0;
}

static int settle_output(struct lame_session *session, struct session_output *port, uint64_t now) {
  if (lame_output_pending(port->output))
    return 0;
  if ((!port->connected || !port->power_requested || session->idle_blank) &&
      lame_output_powered(port->output)) {
    if (lame_output_set_power(port->output, false, session->locked) < 0) {
      if (errno == EACCES || errno == EPERM)
        return handle_device_error(session, "disable KMS output");
      recover_display(session, port, now, "disable KMS output");
    } else {
      port->epoch++;
    }
    return 0;
  }
  if (!port->connected || !port->power_requested)
    return 0;
  if (!session->idle_blank && (port->resume_pending || !lame_output_powered(port->output)) &&
      now >= port->next_retry) {
    port->next_retry = now + device_retry_ms;
    if (lame_output_resume(port->output, session->locked) < 0) {
      if (errno == EACCES || errno == EPERM)
        return handle_device_error(session, "resume KMS output");
      return 0;
    }
    port->resume_pending = false;
    update_mode(session, port);
  }
  return 0;
}

static int step_outputs(struct lame_session *session, uint64_t now, bool hotplug) {
  if (!session->output_card) {
    if (apply_request(session) < 0)
      return -1;
    if (now < session->card_retry)
      return 0;
    session->card_retry = now + device_retry_ms;
    if (open_card(session) < 0)
      return 0;
  }
  if (lame_output_card_dispatch(session->output_card) < 0)
    return handle_display_error(session, NULL, now, "dispatch KMS page flip");

  bool presented = false;
  bool any_attached = false;
  for (unsigned i = 0; i < session->output_count; i++) {
    struct session_output *port = &session->outputs[i];
    if (!port->attached && (hotplug || now >= port->next_retry)) {
      port->next_retry = now + device_retry_ms;
      if (open_output(session, port) == 0) {
        fprintf(stderr, "KMS output %s available\n", port->selected_connector);
      } else if (port->connected && port->output &&
                 lame_output_card_connected(session->output_card, port->output) == 0) {
        port->connected = false;
        port->epoch++;
      }
    }
    if (port->attached && check_connector(session, port, now, hotplug) < 0)
      return -1;
    if (!session->output_card || session->lost_access)
      return 0;
    if (i == 0 && !port->attached && apply_request(session) < 0)
      return -1;
    if (!port->attached)
      continue;

    if (lame_output_take_flip(port->output)) {
      presented = port->flipped = true;
      if (lame_output_take_presentation(port->output, &port->presentation))
        port->presentation_ready = true;
    }
    if (!lame_output_pending(port->output)) {
      port->flip_deadline = 0;
    } else if (!port->flip_deadline) {
      port->flip_deadline = now + flip_timeout_ms;
    } else if (now >= port->flip_deadline) {
      recover_display(session, port, now, "waiting for a KMS page flip");
      if (!session->output_card)
        return 0;
      continue;
    }
    if ((i == 0 && apply_request(session) < 0) || settle_output(session, port, now) < 0)
      return -1;
    if (!session->output_card || session->lost_access)
      return 0;
    any_attached |= port->attached;
  }
  if (!any_attached && now >= session->card_retry) {
    // All configured outputs may have been lost with the underlying device.
    (void)close_drm(session);
    session->card_retry = now + device_retry_ms;
  }
  return presented;
}

int lame_session_step(struct lame_session *session) {
  for (unsigned i = 0; i < session->output_count; i++) {
    session->outputs[i].presentation_ready = false;
    session->outputs[i].flipped = false;
  }
  if (libseat_dispatch(session->seat, 0) < 0 && errno != EINTR)
    return fail(session, "dispatch libseat");
  if (session->pending_disable && acknowledge_disable(session) < 0)
    return -1;
  if (!session->enabled)
    return 0;
  if (session->lost_access)
    return wait_for_deactivation(session);

  uint64_t now;
  if (monotonic_time(&now) < 0)
    return fail(session, "read the KMS event loop clock");
  bool had_input = can_dispatch_input(session);
  int presented = step_outputs(session, now, read_hotplug(session, now));
  if (presented < 0)
    return -1;
  if (!can_dispatch_input(session)) {
    if (had_input)
      pause_input(session);
    return 0;
  }
  if (session->path_count && now >= session->next_input) {
    session->next_input = now + input_scan_ms;
    if (session->input)
      rescan_input(session);
    else if (start_input(session) < 0)
      fprintf(stderr, "KMS could not reopen input %s: %s\n", session->error, strerror(errno));
  }
  if (session->input) {
    int status = libinput_dispatch(session->input);
    if (status < 0) {
      errno = -status;
      return handle_device_error(session, "dispatch libinput");
    }
  }
  return presented;
}

int lame_session_take_flip_at(struct lame_session *session, unsigned index) {
  bool flipped = session->outputs[index].flipped;
  session->outputs[index].flipped = false;
  return flipped;
}

int lame_session_input_fd(const struct lame_session *session) {
  return session->input && can_dispatch_input(session) ? libinput_get_fd(session->input) : -1;
}

int lame_session_flip_fd(const struct lame_session *session) {
  if (!session->enabled || session->lost_access)
    return -1;
  for (unsigned i = 0; i < session->output_count; i++) {
    const struct session_output *port = &session->outputs[i];
    if (port->attached && lame_output_pending(port->output) && !lame_output_rendering(port->output))
      return session->drm_fd;
  }
  return -1;
}

int lame_session_poll_timeout(const struct lame_session *session) {
  // libinput can have buffered events even after its fd stops being readable.
  if (session->input && can_dispatch_input(session) &&
      libinput_next_event_type(session->input) != LIBINPUT_EVENT_NONE)
    return 0;
  if (session->enabled && !session->lost_access) {
    for (unsigned i = 0; i < session->output_count; i++) {
      const struct session_output *port = &session->outputs[i];
      if (port->attached && lame_output_rendering(port->output))
        return 1; // EGL fences have no portable poll descriptor.
    }
  }
  return 8;
}

static uint32_t capabilities(const struct lame_session *session) {
  return (session->pointers ? pointer_capability : 0) |
         (session->keyboards ? keyboard_capability : 0);
}

static int update_capabilities(struct lame_session *session, struct libinput_event *event,
                               bool added, struct lame_input_event *result) {
  uint32_t before = capabilities(session);
  struct libinput_device *device = libinput_event_get_device(event);
  if (!added) {
    if (device == session->gesture_device) {
      result->gesture_kind = session->gesture_kind;
      result->gesture_phase = LAME_GESTURE_END;
      result->gesture_cancelled = 1;
      result->time = session->gesture_time;
      session->gesture_device = NULL;
    }
    for (unsigned i = 0; i < session->path_count; i++) {
      struct input_path *slot = &session->input_paths[i];
      if (slot->device == device) {
        libinput_device_unref(device);
        slot->device = NULL;
        break;
      }
    }
  }
  if (libinput_device_has_capability(device, LIBINPUT_DEVICE_CAP_POINTER)) {
    if (added)
      session->pointers++;
    else if (session->pointers)
      session->pointers--;
  }
  if (libinput_device_has_capability(device, LIBINPUT_DEVICE_CAP_KEYBOARD)) {
    if (added) {
      if (!session->keyboards && open_keyboard(session) < 0)
        return -1;
      session->keyboards++;
    } else if (session->keyboards && !--session->keyboards) {
      close_keyboard(session);
    }
  }
  result->capabilities = capabilities(session);
  if (result->capabilities == before && !result->gesture_cancelled)
    return 0;
  result->kind = LAME_CAPABILITIES;
  result->x = (int32_t)(session->x * 256);
  result->y = (int32_t)(session->y * 256);
  return 1;
}

static double clamp_position(double position, uint32_t size) {
  double max = size - 1.0 / 256;
  return position < 0 ? 0 : (position > max ? max : position);
}

void lame_session_set_pointer_position(struct lame_session *session, int32_t x, int32_t y) {
  session->x = clamp_position((double)x / 256, session->pointer_width);
  session->y = clamp_position((double)y / 256, session->pointer_height);
}

static int32_t fixed_motion(double pixels) {
  double fixed = pixels * 256;
  if (fixed < INT32_MIN)
    return INT32_MIN;
  if (fixed > INT32_MAX)
    return INT32_MAX;
  return (int32_t)fixed;
}

static int pointer_event(struct lame_session *session, enum libinput_event_type type,
                         struct libinput_event_pointer *event, struct lame_input_event *result) {
  result->time = libinput_event_pointer_get_time(event);
  switch (type) {
  case LIBINPUT_EVENT_POINTER_MOTION: {
    double dx = libinput_event_pointer_get_dx(event);
    double dy = libinput_event_pointer_get_dy(event);
    session->x += dx;
    session->y += dy;
    result->relative_time = libinput_event_pointer_get_time_usec(event);
    result->dx = fixed_motion(dx);
    result->dy = fixed_motion(dy);
    result->dx_unaccel = fixed_motion(libinput_event_pointer_get_dx_unaccelerated(event));
    result->dy_unaccel = fixed_motion(libinput_event_pointer_get_dy_unaccelerated(event));
    break;
  }
  case LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE:
    session->x = libinput_event_pointer_get_absolute_x_transformed(event, session->pointer_width);
    session->y = libinput_event_pointer_get_absolute_y_transformed(event, session->pointer_height);
    break;
  case LIBINPUT_EVENT_POINTER_BUTTON: {
    result->state = libinput_event_pointer_get_button_state(event) == LIBINPUT_BUTTON_STATE_PRESSED;
    uint32_t count = libinput_event_pointer_get_seat_button_count(event);
    if (count != result->state)
      return 0;
    result->kind = LAME_POINTER_BUTTON;
    result->code = libinput_event_pointer_get_button(event);
    return 1;
  }
  default:
    result->kind = LAME_SCROLL;
    if (libinput_event_pointer_has_axis(event, LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL))
      result->x = (int32_t)(libinput_event_pointer_get_scroll_value(
          event, LIBINPUT_POINTER_AXIS_SCROLL_HORIZONTAL) * 256);
    if (libinput_event_pointer_has_axis(event, LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL))
      result->y = (int32_t)(libinput_event_pointer_get_scroll_value(
          event, LIBINPUT_POINTER_AXIS_SCROLL_VERTICAL) * 256);
    return result->x || result->y;
  }
  session->x = clamp_position(session->x, session->pointer_width);
  session->y = clamp_position(session->y, session->pointer_height);
  result->kind = LAME_MOTION;
  result->x = (int32_t)(session->x * 256);
  result->y = (int32_t)(session->y * 256);
  return 1;
}

static int gesture_event(struct lame_session *session, enum libinput_event_type type,
                         struct libinput_event *event, struct lame_input_event *result) {
  switch (type) {
  case LIBINPUT_EVENT_GESTURE_SWIPE_BEGIN:
  case LIBINPUT_EVENT_GESTURE_SWIPE_UPDATE:
  case LIBINPUT_EVENT_GESTURE_SWIPE_END:
    result->gesture_kind = LAME_GESTURE_SWIPE;
    break;
  case LIBINPUT_EVENT_GESTURE_PINCH_BEGIN:
  case LIBINPUT_EVENT_GESTURE_PINCH_UPDATE:
  case LIBINPUT_EVENT_GESTURE_PINCH_END:
    result->gesture_kind = LAME_GESTURE_PINCH;
    break;
  default:
    result->gesture_kind = LAME_GESTURE_HOLD;
    break;
  }
  const bool begin = type == LIBINPUT_EVENT_GESTURE_SWIPE_BEGIN ||
    type == LIBINPUT_EVENT_GESTURE_PINCH_BEGIN || type == LIBINPUT_EVENT_GESTURE_HOLD_BEGIN;
  const bool end = type == LIBINPUT_EVENT_GESTURE_SWIPE_END ||
    type == LIBINPUT_EVENT_GESTURE_PINCH_END || type == LIBINPUT_EVENT_GESTURE_HOLD_END;
  struct libinput_device *device = libinput_event_get_device(event);
  if (begin) {
    /* A seat delivers one gesture at a time, even with multiple touchpads. */
    if (session->gesture_device && session->gesture_device != device)
      return 0;
    session->gesture_device = device;
    session->gesture_kind = result->gesture_kind;
  } else if (session->gesture_device != device || session->gesture_kind != result->gesture_kind) {
    return 0;
  }

  struct libinput_event_gesture *gesture = libinput_event_get_gesture_event(event);
  result->kind = LAME_GESTURE;
  result->time = libinput_event_gesture_get_time(gesture);
  session->gesture_time = result->time;
  if (begin) {
    result->gesture_phase = LAME_GESTURE_BEGIN;
    result->gesture_fingers = (uint32_t)libinput_event_gesture_get_finger_count(gesture);
  } else if (end) {
    result->gesture_phase = LAME_GESTURE_END;
    result->gesture_cancelled = libinput_event_gesture_get_cancelled(gesture);
    session->gesture_device = NULL;
  } else {
    result->gesture_phase = LAME_GESTURE_UPDATE;
    result->dx = fixed_motion(libinput_event_gesture_get_dx(gesture));
    result->dy = fixed_motion(libinput_event_gesture_get_dy(gesture));
    if (result->gesture_kind == LAME_GESTURE_PINCH) {
      result->gesture_scale = fixed_motion(libinput_event_gesture_get_scale(gesture));
      result->gesture_rotation = fixed_motion(libinput_event_gesture_get_angle_delta(gesture));
    }
  }
  return 1;
}

static int keyboard_event(struct lame_session *session, struct libinput_event_keyboard *event,
                          struct lame_input_event *result) {
  result->state = libinput_event_keyboard_get_key_state(event) == LIBINPUT_KEY_STATE_PRESSED;
  uint32_t count = libinput_event_keyboard_get_seat_key_count(event);
  if (count != result->state || !session->keyboard)
    return 0;
  result->kind = LAME_KEY;
  result->time = libinput_event_keyboard_get_time(event);
  result->code = libinput_event_keyboard_get_key(event);
  struct xkb_state *keyboard = session->keyboard;
  xkb_keycode_t keycode = result->code + 8;
  result->keysym = xkb_state_key_get_one_sym(keyboard, keycode);
  xkb_layout_index_t layout = xkb_state_key_get_layout(keyboard, keycode);
  const xkb_keysym_t *syms = NULL;
  if (layout != XKB_LAYOUT_INVALID &&
      xkb_keymap_key_get_syms_by_level(xkb_state_get_keymap(keyboard), keycode, layout, 0,
                                       &syms) == 1)
    result->base_keysym = syms[0];
  xkb_state_update_key(keyboard, keycode, result->state ? XKB_KEY_DOWN : XKB_KEY_UP);

  result->depressed = xkb_state_serialize_mods(keyboard, XKB_STATE_MODS_DEPRESSED);
  result->latched = xkb_state_serialize_mods(keyboard, XKB_STATE_MODS_LATCHED);
  result->locked = xkb_state_serialize_mods(keyboard, XKB_STATE_MODS_LOCKED);
  result->group = xkb_state_serialize_layout(keyboard, XKB_STATE_LAYOUT_EFFECTIVE);
  return 1;
}

int lame_session_event(struct lame_session *session, struct lame_input_event *result) {
  if (!session->input || !can_dispatch_input(session))
    return 0;
  struct libinput_event *event;
  int status = 0;
  // Bound the work spent skipping events that the seat protocol does not emit.
  for (unsigned i = 0; !status && i < 32 && (event = libinput_get_event(session->input)); i++) {
    *result = (struct lame_input_event){0};
    enum libinput_event_type type = libinput_event_get_type(event);
    switch (type) {
    case LIBINPUT_EVENT_DEVICE_ADDED:
    case LIBINPUT_EVENT_DEVICE_REMOVED:
      status = update_capabilities(session, event, type == LIBINPUT_EVENT_DEVICE_ADDED, result);
      break;
    case LIBINPUT_EVENT_POINTER_MOTION:
    case LIBINPUT_EVENT_POINTER_MOTION_ABSOLUTE:
    case LIBINPUT_EVENT_POINTER_BUTTON:
    case LIBINPUT_EVENT_POINTER_SCROLL_WHEEL:
    case LIBINPUT_EVENT_POINTER_SCROLL_FINGER:
    case LIBINPUT_EVENT_POINTER_SCROLL_CONTINUOUS:
      status = pointer_event(session, type, libinput_event_get_pointer_event(event), result);
      break;
    case LIBINPUT_EVENT_KEYBOARD_KEY:
      status = keyboard_event(session, libinput_event_get_keyboard_event(event), result);
      break;
    case LIBINPUT_EVENT_GESTURE_SWIPE_BEGIN:
    case LIBINPUT_EVENT_GESTURE_SWIPE_UPDATE:
    case LIBINPUT_EVENT_GESTURE_SWIPE_END:
    case LIBINPUT_EVENT_GESTURE_PINCH_BEGIN:
    case LIBINPUT_EVENT_GESTURE_PINCH_UPDATE:
    case LIBINPUT_EVENT_GESTURE_PINCH_END:
    case LIBINPUT_EVENT_GESTURE_HOLD_BEGIN:
    case LIBINPUT_EVENT_GESTURE_HOLD_END:
      status = gesture_event(session, type, event, result);
      break;
    default:
      break;
    }
    libinput_event_destroy(event);
  }
  return status;
}

int lame_session_keymap(const struct lame_session *session, uint32_t *size) {
  *size = session->keymap_size;
  return session->keymap;
}

void lame_session_set_idle_blank(struct lame_session *session, bool blank) {
  session->idle_blank = blank && session->locked && !session->lock_frame;
}

void lame_session_set_lock(struct lame_session *session, bool locked, uint64_t frame) {
  if (locked != session->locked) {
    for (unsigned i = 0; i < session->output_count; i++) {
      struct session_output *port = &session->outputs[i];
      if (port->attached)
        lame_output_cancel_render(port->output);
    }
  }
  session->locked = locked;
  session->lock_frame = locked ? frame : 0;
  if (!locked || frame)
    session->idle_blank = false;
}

uint64_t lame_session_take_lock_frame_at(struct lame_session *session, unsigned index) {
  struct session_output *port = &session->outputs[index];
  if (!session->enabled || !port->attached || !port->connected || !port->power_requested ||
      port->resume_pending || session->lost_access || !lame_output_powered(port->output))
    return 0;
  uint64_t frame = lame_output_take_lock_frame(port->output, port->epoch);
  return frame == session->lock_frame ? frame : 0;
}

int lame_session_can_present_at(const struct lame_session *session, unsigned index) {
  const struct session_output *port = &session->outputs[index];
  return port->attached && port->connected && !session->idle_blank && !(index == 0 && session->request) &&
    !session->lost_access && !port->resume_pending && lame_output_can_present(port->output);
}

int lame_session_capture_available_at(const struct lame_session *session, unsigned index) {
  const struct session_output *port = &session->outputs[index];
  return session->enabled && port->attached && port->connected && port->power_requested && !session->idle_blank &&
    !session->locked && !port->resume_pending && !session->lost_access &&
    lame_output_powered(port->output) && lame_output_presentation_clock(port->output) == CLOCK_MONOTONIC;
}

int lame_session_read_capture_at(struct lame_session *session, unsigned index, bool drawing, uint32_t *pixels) {
  if (!lame_session_capture_available_at(session, index)) {
    errno = EBUSY;
    return -1;
  }
  return lame_output_read_pixels(session->outputs[index].output, drawing, pixels);
}

int lame_session_presentation_clock(const struct lame_session *session) {
  return lame_output_presentation_clock(session->outputs[0].output);
}

int lame_session_presentation_pending_at(const struct lame_session *session, unsigned index) {
  const struct session_output *port = &session->outputs[index];
  return port->attached && lame_output_pending(port->output);
}

int lame_session_take_presentation_at(struct lame_session *session, unsigned index,
                                      struct lame_presentation_sample *sample) {
  struct session_output *port = &session->outputs[index];
  if (!port->presentation_ready)
    return 0;
  *sample = port->presentation;
  port->presentation_ready = false;
  return 1;
}

static int submitted_frame(struct lame_session *session, struct session_output *port, int status) {
  if (status < 0) {
    int error = errno;
    uint64_t now;
    if (monotonic_time(&now) < 0)
      return fail(session, "read the KMS presentation clock");
    errno = error;
    bool had_input = can_dispatch_input(session);
    int result = handle_display_error(session, port, now, "submit KMS page flip");
    if (had_input && !can_dispatch_input(session))
      pause_input(session);
    return result;
  }
  lame_output_tag_lock_frame(port->output, session->lock_frame, port->epoch);
  return 0;
}

int lame_session_present(struct lame_session *session, const uint32_t *pixels,
                         int cursor_x, int cursor_y) {
  return lame_session_present_cursor_at(session, 0, pixels, cursor_x, cursor_y, NULL);
}

int lame_session_present_cursor_at(struct lame_session *session, unsigned index, const uint32_t *pixels,
                                   int cursor_x, int cursor_y, const struct lame_cursor_overlay *cursor) {
  struct session_output *port = &session->outputs[index];
  return submitted_frame(session, port,
    lame_output_present_cursor(port->output, pixels, cursor_x, cursor_y, cursor));
}

#ifdef LAME_GPU
struct lame_renderer *lame_session_renderer(const struct lame_session *session) {
  return session->renderer;
}

int lame_session_begin_gpu_at(struct lame_session *session, unsigned index, struct lame_damage *damage,
                              int cursor_x, int cursor_y) {
  if (lame_output_begin_gpu(session->outputs[index].output, damage, cursor_x, cursor_y) < 0)
    return fail(session, "begin GPU rendering");
  return 0;
}

int lame_session_present_gpu_at(struct lame_session *session, unsigned index) {
  struct session_output *port = &session->outputs[index];
  return submitted_frame(session, port, lame_output_present_gpu(port->output));
}
#endif

uint64_t lame_session_output_epoch(const struct lame_session *session) {
  return lame_session_output_epoch_at(session, 0);
}

void lame_session_mode(const struct lame_session *session,
                       uint32_t *width, uint32_t *height, uint32_t *refresh_mhz) {
  lame_session_mode_at(session, 0, width, height, refresh_mhz);
}

uint64_t lame_session_take_lock_frame(struct lame_session *session) {
  return lame_session_take_lock_frame_at(session, 0);
}

int lame_session_can_present(const struct lame_session *session) {
  return lame_session_can_present_at(session, 0);
}

int lame_session_capture_available(const struct lame_session *session) {
  return lame_session_capture_available_at(session, 0);
}

int lame_session_read_capture(struct lame_session *session, bool drawing, uint32_t *pixels) {
  return lame_session_read_capture_at(session, 0, drawing, pixels);
}

int lame_session_presentation_pending(const struct lame_session *session) {
  return lame_session_presentation_pending_at(session, 0);
}

int lame_session_take_presentation(struct lame_session *session,
                                   struct lame_presentation_sample *sample) {
  return lame_session_take_presentation_at(session, 0, sample);
}

int lame_session_present_cursor(struct lame_session *session, const uint32_t *pixels,
                                int cursor_x, int cursor_y, const struct lame_cursor_overlay *cursor) {
  return lame_session_present_cursor_at(session, 0, pixels, cursor_x, cursor_y, cursor);
}

#ifdef LAME_GPU
int lame_session_begin_gpu(struct lame_session *session, struct lame_damage *damage,
                           int cursor_x, int cursor_y) {
  return lame_session_begin_gpu_at(session, 0, damage, cursor_x, cursor_y);
}

int lame_session_present_gpu(struct lame_session *session) {
  return lame_session_present_gpu_at(session, 0);
}
#endif
