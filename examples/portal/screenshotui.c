#include "screenshotui.h"

#include <gio/gio.h>
#include <limits.h>
#include <png.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#ifdef __FreeBSD__
#include <sys/sysctl.h>
#endif

enum { MaxPanelWidth = 420, PanelHeight = 119, MaxRequesterChars = 128 };

struct LameScreenshotPanel {
  GSubprocess *child;
  size_t expected, received;
  gboolean eof;
  gint64 deadline;
  uint8_t *rgba;
};

char *lame_screenshot_default_panel_helper(void) {
#if defined(__linux__) || defined(__FreeBSD__)
  char path[PATH_MAX];
#ifdef __linux__
  ssize_t length = readlink("/proc/self/exe", path, sizeof(path) - 1);
  if (length <= 0 || (size_t)length == sizeof(path) - 1)
    return NULL;
  path[length] = '\0';
#else
  int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PATHNAME, -1};
  size_t length = sizeof(path);
  if (sysctl(mib, G_N_ELEMENTS(mib), path, &length, NULL, 0) < 0 ||
      !length || path[length - 1] != '\0')
    return NULL;
#endif
  if (path[0] != '/')
    return NULL;
  g_autofree char *dir = g_path_get_dirname(path);
  return g_build_filename(dir, "lame-screenshot-panel", NULL);
#else
  return NULL;
#endif
}

static void requester_name(char *name, const char *app_id) {
  // Bound layout input and keep line breaks and directional controls out of the label.
  for (int i = 0; i < MaxRequesterChars && *app_id; ++i) {
    gunichar c = g_utf8_get_char_validated(app_id, -1);
    if (c == (gunichar)-1 || c == (gunichar)-2) {
      c = 0xfffd;
      ++app_id;
    } else {
      app_id = g_utf8_next_char(app_id);
      GUnicodeType type = g_unichar_type(c);
      if (type == G_UNICODE_CONTROL || type == G_UNICODE_LINE_SEPARATOR ||
          type == G_UNICODE_PARAGRAPH_SEPARATOR ||
          (type == G_UNICODE_FORMAT && c != 0x200c && c != 0x200d))
        c = '?';
    }
    name += g_unichar_to_utf8(c, name);
  }
  if (*app_id)
    name += g_unichar_to_utf8(0x2026, name);
  *name = '\0';
}


char *lame_screenshot_requester(const char *app_id) {
  char name[4 * MaxRequesterChars + 4];
  requester_name(name, app_id);
  return g_strdup(name);
}

LameScreenshotPanel *lame_screenshot_panel_start(
    const char *path, int width, int height, const char *title,
    const char *instructions, const char *requester, const char *primary, const char *secondary) {
  if (path[0] != '/' || width <= 0 || width > MaxPanelWidth || height != PanelHeight)
    return NULL;
  char width_arg[16], height_arg[16];
  snprintf(width_arg, sizeof(width_arg), "%d", width);
  snprintf(height_arg, sizeof(height_arg), "%d", height);
  const char *argv[] = {path, width_arg, height_arg, title, instructions, requester,
                        primary, secondary, NULL};
  g_autoptr(GSubprocessLauncher) launcher =
      g_subprocess_launcher_new(G_SUBPROCESS_FLAGS_STDOUT_PIPE | G_SUBPROCESS_FLAGS_STDERR_SILENCE);
  const char *const excluded_env[] = {
    "WAYLAND_SOCKET", "WAYLAND_DISPLAY", "DISPLAY", "XAUTHORITY", "XDG_RUNTIME_DIR",
    "DBUS_SESSION_BUS_ADDRESS", "DBUS_SYSTEM_BUS_ADDRESS",
  };
  for (size_t i = 0; i < G_N_ELEMENTS(excluded_env); ++i)
    g_subprocess_launcher_unsetenv(launcher, excluded_env[i]);
  GSubprocess *child = g_subprocess_launcher_spawnv(launcher, argv, NULL);
  if (!child)
    return NULL;

  LameScreenshotPanel *panel = g_new0(LameScreenshotPanel, 1);
  panel->child = child;
  panel->expected = (size_t)width * height * 4;
  panel->rgba = g_malloc(panel->expected + 1);
  panel->deadline = g_get_monotonic_time() + 5 * G_TIME_SPAN_SECOND;
  return panel;
}

int lame_screenshot_panel_poll(LameScreenshotPanel *panel, uint32_t *pixels) {
  if (g_get_monotonic_time() >= panel->deadline)
    return -1;
  if (!panel->eof) {
    GInputStream *stream = g_subprocess_get_stdout_pipe(panel->child);
    g_autoptr(GError) error = NULL;
    size_t remaining = panel->expected + 1 - panel->received;
    gssize count = g_pollable_input_stream_read_nonblocking(
        G_POLLABLE_INPUT_STREAM(stream), panel->rgba + panel->received,
        MIN(remaining, 64 * 1024), NULL, &error);
    if (count < 0)
      return g_error_matches(error, G_IO_ERROR, G_IO_ERROR_WOULD_BLOCK) ? 0 : -1;
    panel->received += count;
    if (panel->received > panel->expected)
      return -1;
    if (count)
      return 0;
    panel->eof = TRUE;
    if (panel->received != panel->expected)
      return -1;
  }
  // Gio reaps the child in its worker context. Waiting after it has exited is immediate.
  if (g_subprocess_get_identifier(panel->child))
    return 0;
  if (!g_subprocess_wait_check(panel->child, NULL, NULL))
    return -1;

  for (size_t i = 0; i < panel->expected; i += 4) {
    const uint8_t *p = panel->rgba + i;
    if (p[3] != 255)
      return -1;
    pixels[i / 4] = 0xff000000u | ((uint32_t)p[0] << 16) | ((uint32_t)p[1] << 8) | p[2];
  }
  return 1;
}

void lame_screenshot_panel_stop(LameScreenshotPanel *panel) {
  if (!panel)
    return;
  if (g_subprocess_get_identifier(panel->child))
    g_subprocess_force_exit(panel->child);
  g_input_stream_close(g_subprocess_get_stdout_pipe(panel->child), NULL, NULL);
  g_object_unref(panel->child);
  g_free(panel->rgba);
  g_free(panel);
}

static uint8_t straight_channel(unsigned premultiplied, unsigned alpha) {
  if (alpha == 0)
    return 0;
  return (MIN(premultiplied, alpha) * 255 + alpha / 2) / alpha;
}

int lame_screenshot_write_png(const char *path, const uint32_t *pixels, int width, int height) {
  if (!pixels || width <= 0 || height <= 0 ||
      (size_t)width > SIZE_MAX / 4 / (size_t)height)
    return 0;

  uint8_t *row = malloc((size_t)width * 4);
  if (!row)
    return 0;
  FILE *file = fopen(path, "wb");
  if (!file) {
    free(row);
    return 0;
  }
  png_structp png = png_create_write_struct(PNG_LIBPNG_VER_STRING, NULL, NULL, NULL);
  png_infop info = png ? png_create_info_struct(png) : NULL;
  int ok = 0;

  if (info && !setjmp(png_jmpbuf(png))) {
    png_init_io(png, file);
    png_set_IHDR(png, info, width, height, 8, PNG_COLOR_TYPE_RGBA,
                 PNG_INTERLACE_NONE, PNG_COMPRESSION_TYPE_DEFAULT, PNG_FILTER_TYPE_DEFAULT);
    png_set_sRGB(png, info, PNG_sRGB_INTENT_PERCEPTUAL);
    png_write_info(png, info);
    // The host gives us premultiplied ARGB words. PNG stores straight RGBA bytes.
    for (int y = 0; y < height; ++y) {
      for (int x = 0; x < width; ++x) {
        uint32_t pixel = pixels[(size_t)y * width + x];
        unsigned alpha = pixel >> 24;
        size_t offset = (size_t)x * 4;
        row[offset] = straight_channel((pixel >> 16) & 255, alpha);
        row[offset + 1] = straight_channel((pixel >> 8) & 255, alpha);
        row[offset + 2] = straight_channel(pixel & 255, alpha);
        row[offset + 3] = alpha;
      }
      png_write_row(png, row);
    }
    png_write_end(png, info);
    ok = 1;
  }
  png_destroy_write_struct(&png, &info);
  free(row);
  return fclose(file) == 0 && ok;
}
