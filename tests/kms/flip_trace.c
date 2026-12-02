/* Capture the kernel timestamps delivered to standalone's libdrm v2 handler. */
#include <dlfcn.h>
#include <errno.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <xf86drm.h>

typedef void (*flip_handler)(int, unsigned, unsigned, unsigned, void *);
static _Thread_local flip_handler forward_flip;
static FILE *trace;

static void record_flip(int fd, unsigned sequence, unsigned sec, unsigned usec, void *data) {
  int saved = errno;
  fprintf(trace, "%u\t%" PRIu64 "\n", sequence, (uint64_t)sec * 1000000 + usec);
  fflush(trace);
  errno = saved;
  forward_flip(fd, sequence, sec, usec, data);
}

int drmHandleEvent(int fd, drmEventContextPtr context) {
  static int (*handle)(int, drmEventContextPtr);
  if (!handle) {
    handle = (int (*)(int, drmEventContextPtr))dlsym(RTLD_NEXT, "drmHandleEvent");
    if (!handle) {
      errno = ENOSYS;
      return -1;
    }
    const char *path = getenv("LAME_FLIP_TRACE");
    if (path) {
      trace = fopen(path, "ae");
      if (!trace)
        perror("open LAME_FLIP_TRACE");
    }
  }
  if (!trace || !context || context->version != 2 || !context->page_flip_handler)
    return handle(fd, context);

  drmEventContext traced = {
    .version = 2,
    .vblank_handler = context->vblank_handler,
    .page_flip_handler = record_flip,
  };
  flip_handler previous = forward_flip;
  forward_flip = context->page_flip_handler;
  int result = handle(fd, &traced);
  forward_flip = previous;
  return result;
}
