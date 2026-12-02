#ifndef LAME_SCREENSHOT_UI_H
#define LAME_SCREENSHOT_UI_H

#include <stdint.h>

typedef struct LameScreenshotPanel LameScreenshotPanel;

/* These strings are owned by the caller and must be released with g_free. */
char *lame_screenshot_default_panel_helper(void);
char *lame_screenshot_requester(const char *app_id);
LameScreenshotPanel *lame_screenshot_panel_start(
    const char *path, int width, int height, const char *title,
    const char *instructions, const char *requester, const char *primary, const char *secondary);

/* Return 1 with validated pixels, 0 while pending, or -1 on failure. */
int lame_screenshot_panel_poll(LameScreenshotPanel *panel, uint32_t *pixels);
void lame_screenshot_panel_stop(LameScreenshotPanel *panel);
int lame_screenshot_write_png(const char *path, const uint32_t *pixels, int width, int height);

#endif
