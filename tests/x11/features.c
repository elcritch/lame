#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ipc.h>
#include <sys/shm.h>
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XShm.h>
#include <X11/extensions/Xrender.h>

static int last_error;

static int observe_error(Display *display, XErrorEvent *event) {
  (void)display;
  last_error = event->error_code;
  if (last_error != BadAccess && last_error != BadDrawable)
    fprintf(stderr, "X error %u in request %u.%u\n", event->error_code,
            event->request_code, event->minor_code);
  return 0;
}

static unsigned long pixel(Display *display, Drawable drawable, int x, int y) {
  XImage *image = XGetImage(display, drawable, x, y, 1, 1, AllPlanes, ZPixmap);
  assert(image);
  unsigned long result = XGetPixel(image, 0, 0);
  XDestroyImage(image);
  return result;
}

static void check_clipping(Display *display, Window window) {
  GC gc = XCreateGC(display, window, 0, NULL);
  GC copy = XCreateGC(display, window, 0, NULL);
  XSetForeground(display, gc, 0);
  XFillRectangle(display, window, gc, 0, 0, 7, 7);
  XRectangle rects[] = {{-1, 1, 2, 2}, {3, 3, 1, 1}};
  XSetClipRectangles(display, gc, 2, -1, rects, 2, Unsorted);
  XSetForeground(display, gc, 0xff0000);
  XFillRectangle(display, window, gc, 0, 0, 7, 7);
  assert(pixel(display, window, 1, 0) == 0xff0000);
  assert(pixel(display, window, 2, 1) == 0xff0000);
  assert(pixel(display, window, 3, 1) == 0);
  assert(pixel(display, window, 5, 2) == 0xff0000);

  XCopyGC(display, gc, GCClipMask | GCClipXOrigin | GCClipYOrigin, copy);
  XSetClipRectangles(display, gc, 0, 0, rects, 0, YXBanded);
  XDrawPoint(display, window, gc, 4, 4);
  assert(pixel(display, window, 4, 4) == 0);
  XSetClipMask(display, gc, None);
  XDrawPoint(display, window, gc, 4, 4);
  assert(pixel(display, window, 4, 4) == 0xff0000);
  XSetForeground(display, copy, 0x00ff00);
  XDrawLine(display, window, copy, 0, 0, 6, 0);
  assert(pixel(display, window, 1, 0) == 0x00ff00);
  assert(pixel(display, window, 3, 0) == 0);
  XSetClipOrigin(display, copy, -1, 1);
  XDrawLine(display, window, copy, 0, 4, 6, 4);
  assert(pixel(display, window, 2, 4) == 0x00ff00);
  assert(pixel(display, window, 4, 4) == 0xff0000);
  XFreeGC(display, copy);
  XFreeGC(display, gc);
}

static void check_render(Display *display, Window window) {
  int major, minor;
  assert(XRenderQueryVersion(display, &major, &minor));
  XRenderPictFormat *rgb = XRenderFindVisualFormat(display, DefaultVisual(display, 0));
  XRenderPictFormat *argb = XRenderFindStandardFormat(display, PictStandardARGB32);
  assert(rgb && argb);
  Pixmap pixmap = XCreatePixmap(display, window, 2, 2, 32);
  Picture source = XRenderCreatePicture(display, pixmap, argb, 0, NULL);
  Picture dest = XRenderCreatePicture(display, window, rgb, 0, NULL);
  XRenderColor blue = { .blue = UINT16_MAX, .alpha = UINT16_MAX };
  XRenderColor red = { .red = 0x8080, .alpha = 0x8080 };
  XFreePixmap(display, pixmap); /* Pictures retain their drawable. */
  XRenderFillRectangle(display, PictOpSrc, source, &red, 0, 0, 2, 2);
  XRenderFillRectangle(display, PictOpSrc, dest, &blue, 0, 0, 2, 2);
  XRenderComposite(display, PictOpOver, source, None, dest, 0, 0, 0, 0, 0, 0, 2, 2);
  assert(pixel(display, window, 0, 0) == 0x80007f);

  XRenderPictFormat *alpha = XRenderFindStandardFormat(display, PictStandardA8);
  assert(alpha);
  GlyphSet glyphs = XRenderCreateGlyphSet(display, alpha);
  const Glyph glyph = 1;
  const XGlyphInfo metrics = { .width = 1, .height = 1, .xOff = 1 };
  const char samples[4] = { (char)0xff, 0, 0, 0 };
  XRenderAddGlyphs(display, glyphs, &glyph, &metrics, 1, samples, sizeof(samples));
  const XRenderColor white = { UINT16_MAX, UINT16_MAX, UINT16_MAX, UINT16_MAX };
  Picture ink = XRenderCreateSolidFill(display, &white);
  XRenderCompositeString8(display, PictOpOver, ink, dest, alpha, glyphs,
                         0, 0, 3, 3, "\1", 1);
  assert(pixel(display, window, 3, 3) == 0xffffff);
  XRenderFreePicture(display, ink);
  XRenderFreeGlyphSet(display, glyphs);
  XRenderFreePicture(display, source);
  XRenderFreePicture(display, dest);
}

static void check_shm(Display *display, Window window, GC gc) {
  XShmSegmentInfo segment = { .readOnly = False };
  assert(XShmQueryExtension(display));
  XImage *image = XShmCreateImage(display, DefaultVisual(display, 0), 24, ZPixmap,
                                  NULL, &segment, 2, 2);
  assert(image);
  segment.shmid = shmget(IPC_PRIVATE, 4096, IPC_CREAT | 0600);
  assert(segment.shmid >= 0);
  segment.shmaddr = shmat(segment.shmid, NULL, 0);
  assert(segment.shmaddr != (char *)-1);
  image->data = segment.shmaddr;
  assert(XShmAttach(display, &segment));
  XSync(display, False);
  assert(shmctl(segment.shmid, IPC_RMID, NULL) == 0);
  XPutPixel(image, 0, 0, 0x1278ef);
  assert(XShmPutImage(display, window, gc, image, 0, 0, 0, 0, 2, 2, True));
  XEvent event;
  XNextEvent(display, &event);
  assert(event.type == XShmGetEventBase(display) + ShmCompletion);
  assert(pixel(display, window, 0, 0) == 0x1278ef);
  assert(XShmGetImage(display, window, image, 0, 0, AllPlanes));
  assert(XGetPixel(image, 0, 0) == 0x1278ef);
  assert(XShmDetach(display, &segment));
  XSync(display, False);
  assert(shmdt(segment.shmaddr) == 0);
  image->data = NULL;
  XDestroyImage(image);
}

static void check_temporary_pixmap(Display *display) {
  Display *helper = XOpenDisplay(NULL);
  assert(helper);
  Window root = DefaultRootWindow(helper);
  Pixmap background = XCreatePixmap(helper, root, 1, 1, 24);
  XSetCloseDownMode(helper, RetainTemporary);
  XSetSelectionOwner(helper, XA_PRIMARY, root, CurrentTime);
  XSync(helper, False);
  assert(XGetSelectionOwner(display, XA_PRIMARY) == root);
  XCloseDisplay(helper);
  /* Wait for the server to process the helper disconnect. */
  for (int i = 0; i < 32 && XGetSelectionOwner(display, XA_PRIMARY) != None; ++i) {}
  assert(XGetSelectionOwner(display, XA_PRIMARY) == None);
  int x, y;
  unsigned width, height, border, depth;
  assert(XGetGeometry(display, background, &root, &x, &y, &width, &height, &border, &depth));
  XKillClient(display, AllTemporary);
  assert(!XGetGeometry(display, background, &root, &x, &y, &width, &height, &border, &depth));
  assert(last_error == BadDrawable);
  last_error = 0;
}

static void check_window_backgrounds(Display *display) {
  Window root = DefaultRootWindow(display);
  Pixmap tile = XCreatePixmap(display, root, 2, 1, 24);
  GC gc = XCreateGC(display, tile, 0, NULL);
  XSetForeground(display, gc, 0x123456);
  XDrawPoint(display, tile, gc, 0, 0);
  XSetForeground(display, gc, 0xabcdef);
  XDrawPoint(display, tile, gc, 1, 0);
  XFreeGC(display, gc);

  XSetWindowAttributes attributes = {.background_pixmap = tile};
  Window menu = XCreateWindow(display, root, 1, 1, 4, 4, 0, CopyFromParent,
                              InputOutput, CopyFromParent, CWBackPixmap, &attributes);
  attributes.background_pixmap = ParentRelative;
  Window item = XCreateWindow(display, menu, 1, 1, 2, 2, 0, CopyFromParent,
                              InputOutput, CopyFromParent, CWBackPixmap, &attributes);
  XSetWindowBackgroundPixmap(display, root, tile);
  /* The windows keep their references after the client frees the pixmap ID. */
  XFreePixmap(display, tile);
  XClearWindow(display, root);
  XMapWindow(display, menu);
  XMapWindow(display, item);
  assert(pixel(display, root, 3, 0) == 0xabcdef);
  assert(pixel(display, menu, 2, 3) == 0x123456);
  assert(pixel(display, item, 0, 0) == 0xabcdef);
  assert(pixel(display, item, 1, 0) == 0x123456);

  XMoveResizeWindow(display, item, 0, 1, 3, 2);
  assert(pixel(display, item, 2, 0) == 0x123456);
  XSetWindowBackgroundPixmap(display, item, None);
  XClearWindow(display, item);
  assert(pixel(display, item, 0, 0) == 0xabcdef);
  XSetWindowBackground(display, menu, 0x660099);
  XSetWindowBackgroundPixmap(display, item, ParentRelative);
  XClearWindow(display, item);
  assert(pixel(display, item, 1, 1) == 0x660099);
  XDestroyWindow(display, menu);
  XSetWindowBackground(display, root, 0);
  XClearWindow(display, root);
  assert(last_error == 0);
}

static void check_menu_drawing(Display *display) {
  Window root = DefaultRootWindow(display);
  Pixmap surface = XCreatePixmap(display, root, 8, 8, 24);
  GC gc = XCreateGC(display, surface, 0, NULL);
  XSetForeground(display, gc, 0xa06020);
  XPoint arrow[] = {{1, 1}, {5, 3}, {-5, 3}};
  XFillPolygon(display, surface, gc, arrow, 3, Convex, CoordModePrevious);
  assert(pixel(display, surface, 2, 4) == 0xa06020);
  assert(pixel(display, surface, 5, 1) == 0);
  assert(pixel(display, surface, 2, 7) == 0);

  XImage *image = XCreateImage(display, DefaultVisual(display, DefaultScreen(display)),
                              24, XYPixmap, 0, NULL, 2, 2, 32, 0);
  assert(image);
  image->data = calloc(24 * 2, image->bytes_per_line);
  assert(image->data);
  XPutPixel(image, 0, 0, 0xabad1d);
  XPutPixel(image, 1, 1, 0x127c35);
  XPutImage(display, surface, gc, image, 0, 0, 3, 4, 2, 2);
  assert(pixel(display, surface, 3, 4) == 0xabad1d);
  assert(pixel(display, surface, 4, 5) == 0x127c35);
  assert(pixel(display, surface, 3, 5) == 0);
  XDestroyImage(image);
  XFreeGC(display, gc);
  XFreePixmap(display, surface);
  assert(last_error == 0);
}

static void check_copy_exposures(Display *display, Display *observer) {
  Window root = DefaultRootWindow(display);
  Window window = XCreateSimpleWindow(display, root, 0, 0, 8, 8, 0, 0, 0x123456);
  XMapWindow(display, window);
  Pixmap source = XCreatePixmap(display, root, 4, 4, 24);
  Pixmap bitmap = XCreatePixmap(display, root, 4, 4, 1);
  GC gc = XCreateGC(display, window, 0, NULL);
  GC quiet = XCreateGC(display, window, 0, NULL);
  XEvent event;

  XCopyArea(display, window, window, gc, 0, 1, 8, 7, 0, 0);
  XSync(display, False);
  assert(XCheckTypedEvent(display, NoExpose, &event));
  assert(event.xnoexpose.drawable == window && event.xnoexpose.major_code == 62);

  XSetForeground(display, gc, 0xabcdef);
  XFillRectangle(display, window, gc, 0, 0, 8, 8);
  XSelectInput(observer, window, ExposureMask);
  XSync(observer, False);
  XRectangle clip = {3, 1, 3, 4};
  XSetClipRectangles(display, gc, 0, 0, &clip, 1, Unsorted);
  XCopyArea(display, source, window, gc, 2, 0, 4, 4, 2, 1);
  XSync(display, False);
  assert(XCheckTypedEvent(display, GraphicsExpose, &event));
  const XGraphicsExposeEvent *area = &event.xgraphicsexpose;
  assert(area->drawable == window && area->major_code == 62 && area->minor_code == 0);
  assert(area->x == 4 && area->y == 1 && area->width == 2 && area->height == 4);
  assert(area->count == 0);
  assert(pixel(display, window, 3, 1) == 0);
  assert(pixel(display, window, 4, 1) == 0x123456);
  assert(pixel(display, window, 2, 1) == 0xabcdef);
  XSync(observer, False);
  assert(!XCheckTypedEvent(observer, GraphicsExpose, &event));
  assert(!XCheckTypedEvent(observer, NoExpose, &event));

  XSetClipMask(display, gc, None);
  XCopyPlane(display, bitmap, window, gc, 0, 0, 4, 4, 0, 0, 1);
  XSync(display, False);
  assert(XCheckTypedEvent(display, NoExpose, &event));
  assert(event.xnoexpose.drawable == window && event.xnoexpose.major_code == 63);

  XSetGraphicsExposures(display, gc, False);
  XCopyGC(display, gc, GCGraphicsExposures, quiet);
  XCopyArea(display, window, window, gc, 0, 1, 8, 7, 0, 0);
  XCopyPlane(display, bitmap, window, quiet, 0, 0, 5, 5, 0, 0, 1);
  XSync(display, False);
  assert(!XCheckTypedEvent(display, NoExpose, &event));
  assert(!XCheckTypedEvent(display, GraphicsExpose, &event));
  assert(last_error == 0);
  XFreeGC(display, gc);
  XFreeGC(display, quiet);
  XFreePixmap(display, source);
  XFreePixmap(display, bitmap);
  XDestroyWindow(display, window);
}

int main(void) {
  XSetErrorHandler(observe_error);
  Display *wm = XOpenDisplay(NULL), *app = XOpenDisplay(NULL);
  assert(wm && app);
  Window root = DefaultRootWindow(wm);
  /* Fluxbox builds menu and toolbar windows before framing the first client. */
  Window menus[144];
  for (int i = 0; i < 144; ++i)
    menus[i] = XCreateSimpleWindow(wm, root, 0, 0, 1, 1, 0, 0, 0);
  XSync(wm, False);
  assert(last_error == 0);
  check_temporary_pixmap(wm);
  check_window_backgrounds(wm);
  check_menu_drawing(wm);
  check_copy_exposures(wm, app);
  for (int i = 0; i < 144; ++i)
    XDestroyWindow(wm, menus[i]);
  XSelectInput(wm, root, SubstructureRedirectMask | SubstructureNotifyMask);
  XSync(wm, False);
  XSelectInput(app, root, SubstructureRedirectMask);
  XSync(app, False);
  assert(last_error == BadAccess);
  last_error = 0;
  Window window = XCreateSimpleWindow(app, root, 1, 1, 7, 7, 0, 0, 0);
  XStoreName(app, window, "managed client");
  XMapWindow(app, window);
  XFlush(app);
  XEvent event;
  XNextEvent(wm, &event);
  assert(event.type == CreateNotify && event.xcreatewindow.window == window);
  XNextEvent(wm, &event);
  assert(event.type == MapRequest && event.xmaprequest.window == window);
  char *name = NULL;
  assert(XFetchName(wm, window, &name) && !strcmp(name, "managed client"));
  XFree(name);
  Window frame = XCreateSimpleWindow(wm, root, 1, 1, 10, 10, 0, 0, 0);
  XAddToSaveSet(wm, window);
  XReparentWindow(wm, window, frame, 1, 1);
  XMapWindow(wm, window);
  XMapWindow(wm, frame);
  XSync(wm, False);
  Window root_reply, parent, *children;
  unsigned int count;
  assert(XQueryTree(app, window, &root_reply, &parent, &children, &count) && parent == frame);
  XFree(children);

  GC gc = XCreateGC(app, window, 0, NULL);
  XFontStruct *font = XLoadQueryFont(app, "fixed");
  assert(font && XTextWidth(font, "A", 1) == 6);
  XSetFont(app, gc, font->fid);
  XSetForeground(app, gc, 0xffffff);
  XDrawString(app, window, gc, 0, 6, "A", 1);
  assert(pixel(app, window, 0, 0) == 0xffffff);
  check_clipping(app, window);
  check_render(app, window);
  check_shm(app, window, gc);
  XFreeFont(app, font);
  XFreeGC(app, gc);

  Atom selection = XInternAtom(app, "CLIPBOARD", False);
  Atom target = XInternAtom(app, "UTF8_STRING", False);
  XSetSelectionOwner(app, selection, window, CurrentTime);
  XSync(app, False);
  XConvertSelection(wm, selection, target, target, frame, CurrentTime);
  XFlush(wm);
  XNextEvent(app, &event);
  assert(event.type == SelectionRequest && event.xselectionrequest.requestor == frame);

  XSelectInput(app, window, ButtonPressMask | KeyPressMask);
  XSync(app, False);
  puts("input");
  fflush(stdout);
  XNextEvent(app, &event);
  assert(event.type == ButtonPress && event.xbutton.button == Button1);
  XNextEvent(app, &event);
  assert(event.type == KeyPress && XLookupKeysym(&event.xkey, 0) == 'a');
  XCloseDisplay(wm);
  for (int retry = 0; retry < 16; ++retry) {
    assert(XQueryTree(app, window, &root_reply, &parent, &children, &count));
    XFree(children);
    if (parent == root)
      break;
  }
  assert(parent == root);
  assert(last_error == 0);
  XCloseDisplay(app);
  return 0;
}
