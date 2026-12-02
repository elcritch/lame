#ifndef LAME_SCREENSHOT_UI_H
#define LAME_SCREENSHOT_UI_H

#include <stdint.h>

int lame_screenshot_panel(uint32_t *pixels, int width, int height,
                          const char *title, const char *instructions,
                          const char *requester, const char *primary, const char *secondary);
int lame_screenshot_write_png(const char *path, const uint32_t *pixels, int width, int height);

#endif
