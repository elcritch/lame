#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <stdio.h>
#include <stdlib.h>

static void checkpoint(Display *display, const char *phase) {
  XSync(display, False);
  puts(phase);
  fflush(stdout);
  if (getchar() == EOF) exit(2);
}

int main(void) {
  Display *display = XOpenDisplay(NULL);
  if (!display) return 1;
  Window root = DefaultRootWindow(display);
  Window window = XCreateSimpleWindow(display, root, 3, 5, 6, 4, 0, 0, 0x112233);
  GC gc = XCreateGC(display, window, 0, NULL);
  XSelectInput(display, window, ExposureMask);
  XMapWindow(display, window);
  XEvent event;
  XWindowEvent(display, window, ExposureMask, &event);
  if (event.type != Expose || event.xexpose.width != 6 || event.xexpose.height != 4)
    return 3;
  checkpoint(display, "mapped");
  XSetForeground(display, gc, 0x33aa22);
  XFillRectangle(display, window, gc, -1, 1, 4, 9);
  checkpoint(display, "drawn");
  XImage *image = XCreateImage(display, DefaultVisual(display, DefaultScreen(display)),
                               24, ZPixmap, 0, NULL, 3, 2, 32, 0);
  if (!image) return 4;
  image->data = calloc(2, (size_t)image->bytes_per_line);
  if (!image->data) return 5;
  for (int y = 0; y < 2; ++y)
    for (int x = 0; x < 3; ++x)
      XPutPixel(image, x, y, 0xe01100 + (unsigned long)(16 * y + x));
  XPutImage(display, window, gc, image, 0, 0, 4, 1, 3, 2);
  XDestroyImage(image);
  checkpoint(display, "uploaded");
  XUnmapWindow(display, window);
  checkpoint(display, "unmapped");
  XMapWindow(display, window);
  checkpoint(display, "remapped");
  XFreeGC(display, gc);
  XDestroyWindow(display, window);
  checkpoint(display, "destroyed");
  XCloseDisplay(display);
  return 0;
}
