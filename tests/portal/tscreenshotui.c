#include "screenshotui.h"

#include <assert.h>
#include <png.h>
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

static void test_panel(void) {
  uint32_t first[Width * Height], second[Width * Height];
  const char *title = "Share a screenshot?";
  const char *instructions = "Choose what the application may capture.";
  assert(lame_screenshot_panel(first, Width, Height, title, instructions,
                               "org.example.Caf\303\251", "Region", "Window"));
  assert(first[0] == 0xff478ff0);
  assert(first[3 * Width] == background);
  assert(first[78 * Width + 12] == 0xff478ff0);
  assert(first[78 * Width + 96] == 0xff303d52);
  assert(first[78 * Width + Width - 88] == 0xff303d52);
  assert(has_text(first, 7, 23));
  assert(has_text(first, 33, 18));
  assert(has_text(first, 52, 18));
  for (int i = 0; i < Width * Height; ++i)
    assert(first[i] >> 24 == 255);

  assert(lame_screenshot_panel(second, Width, Height, title, instructions,
                               "org.example.Cafe\314\201", "Region", "Window"));
  assert(memcmp(first, second, sizeof(first)) == 0);
  assert(lame_screenshot_panel(second, Width, Height, title, instructions,
                               "org.example.Caf?", "Region", "Window"));
  assert(memcmp(first, second, sizeof(first)) != 0);

  assert(lame_screenshot_panel(second, Width, Height, title, instructions,
                               "", "Region", "Window"));
  assert(has_text(second, 52, 18));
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

int main(void) {
  test_panel();
  test_png();
  return 0;
}
