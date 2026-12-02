#include "screenshotui.h"

#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <glib.h>
#include <png.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { Width = 296, Height = 119 };
static const uint32_t background = 0xff1a2130;

static int has_text(const uint32_t *panel, int y, int height) {
  for (int row = y; row < y + height; ++row)
    for (int column = 12; column < Width - 12; ++column)
      if (panel[row * Width + column] != background)
        return 1;
  return 0;
}

static int run_fixture(char **argv) {
  assert(strcmp(argv[1], "296") == 0 && strcmp(argv[2], "119") == 0);
  const char *mode = argv[3];
  assert(strcmp(argv[4], "Instructions with spaces") == 0);
  assert(strcmp(argv[5], "org.example.Caf\303\251") == 0);
  assert(strcmp(argv[6], "") == 0 && strcmp(argv[7], "Window") == 0);
  assert(!getenv("WAYLAND_SOCKET") && !getenv("XDG_RUNTIME_DIR") &&
         !getenv("DISPLAY") && !getenv("DBUS_SESSION_BUS_ADDRESS"));
  assert(fcntl(137, F_GETFD) < 0 && errno == EBADF);
  assert(fgetc(stdin) == EOF);

  if (strcmp(mode, "crash") == 0)
    raise(SIGKILL);
  uint8_t bytes[Width * Height * 4 + 1];
  for (size_t i = 0; i < sizeof(bytes) - 1; i += 4) {
    bytes[i] = 0x47;
    bytes[i + 1] = 0x8f;
    bytes[i + 2] = 0xf0;
    bytes[i + 3] = 255;
  }
  bytes[sizeof(bytes) - 1] = 0;
  size_t size = sizeof(bytes) - 1;
  if (strcmp(mode, "short") == 0)
    --size;
  if (strcmp(mode, "long") == 0)
    ++size;
  if (strcmp(mode, "transparent") == 0)
    bytes[size - 1] = 0;
  assert(fwrite(bytes, 1, size, stdout) == size);
  if (strcmp(mode, "sleep") == 0) {
    assert(fclose(stdout) == 0);
    sleep(60);
  }
  return strcmp(mode, "nonzero") == 0;
}

static int render(const char *helper, const char *title, const char *instructions,
                  const char *requester, const char *primary, uint32_t *pixels) {
  LameScreenshotPanel *panel = lame_screenshot_panel_start(
      helper, Width, Height, title, instructions, requester, primary, "Window");
  assert(panel);
  const gint64 deadline = g_get_monotonic_time() + 6 * G_TIME_SPAN_SECOND;
  int status;
  do {
    assert(g_get_monotonic_time() < deadline);
    status = lame_screenshot_panel_poll(panel, pixels);
    if (!status)
      g_usleep(1000);
  } while (!status);
  lame_screenshot_panel_stop(panel);
  return status;
}

static void test_protocol(const char *fixture) {
  assert(setenv("WAYLAND_SOCKET", "137", 1) == 0);
  assert(setenv("XDG_RUNTIME_DIR", "/example/runtime", 1) == 0);
  assert(setenv("DISPLAY", ":23", 1) == 0);
  assert(setenv("DBUS_SESSION_BUS_ADDRESS", "unix:path=/example/bus", 1) == 0);
  int fd = open("/dev/null", O_RDONLY);
  assert(fd >= 0);
  assert(dup2(fd, 137) == 137 && close(fd) == 0);

  char *name = lame_screenshot_requester("org.example.Caf\303\251\n\342\200\256");
  assert(strcmp(name, "org.example.Caf\303\251??") == 0);
  g_free(name);
  name = lame_screenshot_requester("");
  assert(!*name);
  g_free(name);

  assert(!lame_screenshot_panel_start("/dev/null/missing", Width, Height,
                                      "", "", "", "", ""));
  uint32_t pixels[Width * Height];
  const char *modes[] = {"success", "short", "long", "transparent", "nonzero", "crash", "sleep"};
  for (size_t i = 0; i < G_N_ELEMENTS(modes); ++i) {
    int status = render(fixture, modes[i], "Instructions with spaces",
                        "org.example.Caf\303\251", "", pixels);
    assert(status == (i == 0 ? 1 : -1));
    if (i == 0) {
      for (size_t j = 0; j < G_N_ELEMENTS(pixels); ++j)
        assert(pixels[j] == 0xff478ff0);
    }
  }
  assert(close(137) == 0);
}

static void test_figdraw(const char *helper) {
  uint32_t first[Width * Height], second[Width * Height];
  const char *title = "Share a screenshot?";
  const char *instructions = "Choose what the application may capture.";
  assert(render(helper, title, instructions, "org.example.Caf\303\251", "Region", first) == 1);
  assert(first[0] == 0xff478ff0);
  assert(first[3 * Width] == background);
  assert(first[78 * Width + 12] == 0xff478ff0);
  assert(first[78 * Width + 96] == 0xff303d52);
  assert(first[78 * Width + Width - 88] == 0xff303d52);
  assert(has_text(first, 7, 23));
  assert(has_text(first, 33, 18));
  assert(has_text(first, 52, 18));
  assert(render(helper, title, instructions, "org.example.Caf?", "Region", second) == 1);
  assert(memcmp(first, second, sizeof(first)) != 0);
}

static void test_png(void) {
  const uint32_t pixels[] = {0x80402010, 0x03010200, 0x00000000, 0xffe75c11};
  const uint8_t expected[] = {128, 64, 32, 128, 85, 170, 0, 3, 0, 0, 0, 0, 231, 92, 17, 255};
  char path[] = "screenshot-test.XXXXXX";
  int fd = mkstemp(path);
  assert(fd >= 0 && close(fd) == 0);
  assert(lame_screenshot_write_png(path, pixels, 2, 2));
  assert(!lame_screenshot_write_png(".", pixels, 2, 2));

  png_image image = {.version = PNG_IMAGE_VERSION};
  assert(png_image_begin_read_from_file(&image, path));
  assert(image.width == 2 && image.height == 2);
  assert(image.format & PNG_FORMAT_FLAG_ALPHA);
  image.format = PNG_FORMAT_RGBA;
  uint8_t actual[sizeof(expected)];
  assert(png_image_finish_read(&image, NULL, actual, 0, NULL));
  assert(memcmp(actual, expected, sizeof(expected)) == 0);
  png_image_free(&image);
  assert(unlink(path) == 0);
}

int main(int argc, char **argv) {
  if (argc == 8)
    return run_fixture(argv);
  assert(argc == 1);
  g_autofree char *fixture = realpath(argv[0], NULL);
  assert(fixture);
  test_protocol(fixture);
  const char *helper = getenv("LAME_SCREENSHOT_PANEL_HELPER");
  if (helper && *helper)
    test_figdraw(helper);
  test_png();
  return 0;
}
