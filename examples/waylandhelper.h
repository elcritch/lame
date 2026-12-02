#ifndef LAME_WAYLAND_HELPER_H
#define LAME_WAYLAND_HELPER_H

#include <sys/types.h>

/* Returns an error number, or zero with an owned socket and child process. */
int lame_spawn_wayland_helper(char *const argv[], const char *display, int *fd, pid_t *pid);

/* Return 1 when reaped, 0 while running, or a negative error number. */
int lame_reap_wayland_helper(pid_t pid);

/* Give a live child time to handle SIGTERM, then kill and reap it. */
int lame_stop_wayland_helper(pid_t pid);

#endif
