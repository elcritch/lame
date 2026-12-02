#ifndef LAME_SCREENSHOT_BUS_H
#define LAME_SCREENSHOT_BUS_H

#include <gio/gio.h>

typedef struct LameScreenshotBus LameScreenshotBus;

LameScreenshotBus *lame_screenshot_open(const char *address, const char *runtime,
                                       unsigned int targets);
void lame_screenshot_close(LameScreenshotBus *bus);
GDBusConnection *lame_screenshot_connection(LameScreenshotBus *bus);
GMainContext *lame_screenshot_context(LameScreenshotBus *bus);
void lame_screenshot_dispatch(LameScreenshotBus *bus);
int lame_screenshot_take(LameScreenshotBus *bus, int *interactive, int *checked,
                         unsigned int *target);
const char *lame_screenshot_app_id(const LameScreenshotBus *bus);
int lame_screenshot_cancelled(const LameScreenshotBus *bus);
char *lame_screenshot_create_image(const LameScreenshotBus *bus);
int lame_screenshot_finish(LameScreenshotBus *bus, unsigned int response,
                           const char *image);

#endif
