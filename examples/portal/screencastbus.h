#ifndef LAME_SCREENCAST_BUS_H
#define LAME_SCREENCAST_BUS_H

#include <gio/gio.h>
#include <stdint.h>

typedef struct LameScreencastBus LameScreencastBus;

/* Call on the compositor thread. Pass the Screenshot connection and context
 * together when sharing its portal backend name, or pass NULL for both. */
LameScreencastBus *lame_screencast_open(const char *address,
                                       GDBusConnection *connection,
                                       GMainContext *context);
void lame_screencast_close(LameScreencastBus *bus);
void lame_screencast_dispatch(LameScreencastBus *bus);
int lame_screencast_take(LameScreencastBus *bus);
const char *lame_screencast_app_id(const LameScreencastBus *bus);
int lame_screencast_pending(const LameScreencastBus *bus);
void lame_screencast_finish(LameScreencastBus *bus, unsigned int response,
                            unsigned int width, unsigned int height,
                            unsigned int logical_width, unsigned int logical_height);
int lame_screencast_wants_frame(const LameScreencastBus *bus);
int lame_screencast_frame_due(const LameScreencastBus *bus);
/* Submit one completed, cursor-free native 0xAARRGGBB framebuffer. Stride is
 * measured in bytes. */
void lame_screencast_frame(LameScreencastBus *bus, const uint32_t *pixels,
                           unsigned int width, unsigned int height,
                           unsigned int stride);
void lame_screencast_revoke(LameScreencastBus *bus);
void lame_screencast_set_available(LameScreencastBus *bus, int available);

#endif
