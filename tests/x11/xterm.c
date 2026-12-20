/* Type into a real xterm and check the rendered prompt after each scroll. */
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/keysym.h>

static void pause_briefly(void) {
  const struct timespec delay = {0, 10000000};
  nanosleep(&delay, NULL);
}

static Window terminal_widget(Display *display, Window window) {
  XWindowAttributes attr;
  if (!XGetWindowAttributes(display, window, &attr) || attr.map_state != IsViewable ||
      attr.class != InputOutput || attr.width < 64 || attr.height < 20)
    return None;
  Window root, parent, *children;
  unsigned count;
  if (!XQueryTree(display, window, &root, &parent, &children, &count))
    return window;
  Window target = None;
  for (unsigned i = 0; i < count && target == None; ++i)
    target = terminal_widget(display, children[i]);
  if (children) XFree(children);
  return target == None ? window : target;
}

static Window find_xterm(Display *display) {
  Window root, parent, *children;
  unsigned count;
  if (!XQueryTree(display, DefaultRootWindow(display), &root, &parent, &children, &count))
    return None;
  Window target = None;
  for (unsigned i = 0; i < count && target == None; ++i) {
    char *title = NULL;
    if (XFetchName(display, children[i], &title) && title &&
        strcmp(title, "LAME scroll test") == 0)
      target = terminal_widget(display, children[i]);
    if (title) XFree(title);
  }
  if (children) XFree(children);
  return target;
}

static void type_command(Display *display, Window window, const char *text) {
  XEvent event = {0};
  event.xkey.type = KeyPress;
  event.xkey.display = display;
  event.xkey.window = window;
  event.xkey.root = DefaultRootWindow(display);
  event.xkey.same_screen = True;
  for (const char *c = text; *c; ++c) {
    event.xkey.keycode = XKeysymToKeycode(display, *c == '\n' ? XK_Return : (unsigned char)*c);
    assert(event.xkey.keycode);
    assert(XSendEvent(display, window, True, KeyPressMask, &event));
  }
  XSync(display, False);
}

static XImage *prompt_pixels(Display *display, Window window) {
  XWindowAttributes attr;
  assert(XGetWindowAttributes(display, window, &attr));
  assert(attr.width >= 64 && attr.height >= 20);
  /* Sample the middle characters of the last row. This excludes the cursor
     both before the shell draws the prompt and after it finishes drawing. */
  return XGetImage(display, window, 10, attr.height - 13, 24, 9, AllPlanes, ZPixmap);
}

static bool has_text(XImage *image) {
  unsigned long first = XGetPixel(image, 0, 0);
  for (int y = 0; y < image->height; ++y)
    for (int x = 0; x < image->width; ++x)
      if (XGetPixel(image, x, y) != first) return true;
  return false;
}

static bool same_prompt(XImage *a, XImage *b) {
  for (int y = 0; y < a->height; ++y)
    for (int x = 0; x < a->width; ++x)
      if (XGetPixel(a, x, y) != XGetPixel(b, x, y)) return false;
  return true;
}

int main(void) {
  Display *display = XOpenDisplay(NULL);
  assert(display);
  Window window = None;
  for (int i = 0; i < 500 && window == None; ++i) {
    window = find_xterm(display);
    if (window == None) pause_briefly();
  }
  assert(window != None);
  XImage *initial = NULL;
  for (int i = 0; i < 500; ++i) {
    initial = prompt_pixels(display, window);
    assert(initial);
    if (has_text(initial)) break;
    XDestroyImage(initial);
    initial = NULL;
    pause_briefly();
  }
  assert(initial);

  const char *commands[] = {
    "seq 160; touch first\n", "seq 30; touch second\n", "echo done; touch third\n"
  };
  const char *markers[] = {"first", "second", "third"};
  for (int command = 0; command < 3; ++command) {
    type_command(display, window, commands[command]);
    bool redrawn = false;
    for (int i = 0; i < 500; ++i) {
      if (access(markers[command], F_OK) == 0) {
        XImage *current = prompt_pixels(display, window);
        assert(current);
        redrawn = same_prompt(initial, current);
        XDestroyImage(current);
        if (redrawn) break;
      }
      pause_briefly();
    }
    if (!redrawn) {
      fprintf(stderr, "xterm command %d %s\n", command + 1,
              access(markers[command], F_OK) == 0 ? "ran without redrawing the prompt" : "did not run");
      return 1;
    }
  }
  XDestroyImage(initial);
  XCloseDisplay(display);
}
