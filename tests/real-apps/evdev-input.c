/* Controlled clipboard test input for an already active spare VT. */
#include <sys/ioctl.h>
#ifdef __linux__
#include <linux/input.h>
#include <linux/vt.h>
#else
#include <sys/consio.h>
#include <dev/evdev/input.h>
#endif
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int vt;
static int console;

static int active_vt(void) {
#ifdef __linux__
  struct vt_stat state;
  return ioctl(console, VT_GETSTATE, &state) == 0 ? state.v_active : -1;
#else
  int active = 0;
  return ioctl(console, VT_GETACTIVE, &active) == 0 ? active : -1;
#endif
}

static int on_test_vt(void) {
  return active_vt() == vt;
}

static int device(const char *path, const char *name, int mode, unsigned type,
          unsigned code, unsigned other_code) {
  const char prefix[] = "/dev/input/event";
  if (!*name || strncmp(path, prefix, sizeof(prefix) - 1) != 0) {
    fputs("Expected an explicit evdev event device and name\n", stderr);
    return -1;
  }
  const char *suffix = path + sizeof(prefix) - 1;
  if (!*suffix || suffix[strspn(suffix, "0123456789")]) {
    fputs("Invalid evdev event device path\n", stderr);
    return -1;
  }
  int fd = open(path, mode | O_CLOEXEC | O_NOFOLLOW);
  if (fd < 0) {
    perror(path);
    return -1;
  }
  char device_name[256] = {0};
  uint8_t bits[(KEY_MAX + 8) / 8] = {0};
  if (ioctl(fd, EVIOCGNAME(sizeof(device_name)), device_name) < 0 ||
    !strstr(device_name, name) ||
    ioctl(fd, EVIOCGBIT(type, sizeof(bits)), bits) < 0 ||
    !(bits[code / 8] & (1u << (code % 8))) ||
    !(bits[other_code / 8] & (1u << (other_code % 8)))) {
    fprintf(stderr, "%s does not match the identified test device\n", path);
    close(fd);
    return -1;
  }
  return fd;
}

static int report(int fd, struct input_event *events, size_t count) {
  if (!on_test_vt()) {
    fputs("The spare test VT is no longer active\n", stderr);
    return -1;
  }
  const size_t size = count * sizeof(*events);
  if (write(fd, events, size) != (ssize_t)size) {
    perror("emit test input report");
    return -1;
  }
  usleep(10000);
  return 0;
}

static int move(int fd, int x, int y) {
  struct input_event events[] = {
    {.type = EV_REL, .code = REL_X, .value = x},
    {.type = EV_REL, .code = REL_Y, .value = y},
    {.type = EV_SYN, .code = SYN_REPORT},
  };
  return report(fd, events, sizeof(events) / sizeof(*events));
}

static int keys(int fd, const unsigned *codes, const int *states, size_t count) {
  struct input_event events[12] = {0};
  for (size_t i = 0; i < count; ++i) {
    events[2 * i] = (struct input_event){
      .type = EV_KEY, .code = codes[i], .value = states[i],
    };
    events[2 * i + 1] = (struct input_event){.type = EV_SYN, .code = SYN_REPORT};
  }
  return report(fd, events, 2 * count) != 0;
}

static int parse(const char *text, int min, int max, int *out) {
  char *end;
  errno = 0;
  const long value = strtol(text, &end, 10);
  if (errno || *end || !*text || value < min || value > max)
    return -1;
  *out = (int)value;
  return 0;
}

int main(int argc, char **argv) {
#ifdef __linux__
  if ((argc == 3 && !strcmp(argv[2], "active")) ||
      (argc == 4 && !strcmp(argv[2], "switch") && !parse(argv[3], 1, 63, &vt))) {
    console = open(argv[1], O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    int current = console < 0 ? -1 : active_vt();
    if (current < 1) {
      perror("get active VT");
      return 1;
    }
    if (argc == 3) {
      printf("%d\n", current);
      return 0;
    }
    if (ioctl(console, VT_ACTIVATE, vt) < 0 || ioctl(console, VT_WAITACTIVE, vt) < 0) {
      perror("switch active VT");
      return 1;
    }
    return 0;
  }
#endif
  if (argc < 8 || parse(argv[2], 1, 16, &vt) < 0) {
    fputs("Usage: evdev-input CONSOLE VT KEYBOARD KEYBOARD_NAME POINTER POINTER_NAME "
        "probe|reset|click|shift|paste|move [dx dy]\n", stderr);
    return 2;
  }
  const char *operation = argv[7];
  if (argc == 8 && strcmp(operation, "probe") == 0) {
    int keyboard = device(argv[3], argv[4], O_RDONLY, EV_KEY, KEY_LEFTSHIFT, KEY_V);
    int pointer = device(argv[5], argv[6], O_RDONLY, EV_REL, REL_X, REL_Y);
    if (keyboard >= 0)
      close(keyboard);
    if (pointer >= 0)
      close(pointer);
    return keyboard < 0 || pointer < 0;
  }

  console = open(argv[1], O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
  if (console < 0 || !on_test_vt()) {
    fputs("Controlled input requires the active spare test VT\n", stderr);
    return 1;
  }
  if (argc == 8 && (!strcmp(operation, "shift") || !strcmp(operation, "paste"))) {
    int fd = device(argv[3], argv[4], O_WRONLY, EV_KEY, KEY_LEFTSHIFT, KEY_V);
    if (fd < 0)
      return 1;
    if (!strcmp(operation, "shift"))
      return keys(fd, (unsigned[]){KEY_LEFTSHIFT, KEY_LEFTSHIFT}, (int[]){1, 0}, 2);
    return keys(fd, (unsigned[]){
      KEY_LEFTCTRL, KEY_LEFTSHIFT, KEY_V, KEY_V, KEY_LEFTSHIFT, KEY_LEFTCTRL,
    }, (int[]){1, 1, 1, 0, 0, 0}, 6);
  }

  int x, y;
  const int motion = argc == 10 && !strcmp(operation, "move") &&
    !parse(argv[8], -768, 768, &x) && !parse(argv[9], -768, 768, &y);
  const int reset = argc == 8 && !strcmp(operation, "reset");
  const int click = argc == 8 && !strcmp(operation, "click");
  if (!motion && !reset && !click)
    return 2;
  int fd = device(argv[5], argv[6], O_WRONLY, click ? EV_KEY : EV_REL,
          click ? BTN_LEFT : REL_X, click ? BTN_LEFT : REL_Y);
  if (fd < 0)
    return 1;
  if (click)
    return keys(fd, (unsigned[]){BTN_LEFT, BTN_LEFT}, (int[]){1, 0}, 2);
  if (motion)
    return move(fd, x, y) != 0;
  for (unsigned i = 0; i < 10; ++i)
    if (move(fd, -768, -768) != 0)
      return 1;
  return 0;
}
