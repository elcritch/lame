#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <X11/Xlib.h>
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <wayland-client.h>
#include <wayland-egl.h>
#include "xdg-shell-client.h"

static struct wl_compositor *compositor;
static struct xdg_wm_base *shell;
static bool configured;

static void ping(void *data, struct xdg_wm_base *base, uint32_t serial) {
  (void)data;
  xdg_wm_base_pong(base, serial);
}

static const struct xdg_wm_base_listener shell_listener = {ping};

static void global(void *data, struct wl_registry *registry, uint32_t name,
                   const char *interface, uint32_t version) {
  (void)data;
  (void)version;
  if (!strcmp(interface, wl_compositor_interface.name))
    compositor = wl_registry_bind(registry, name, &wl_compositor_interface, 1);
  if (!strcmp(interface, xdg_wm_base_interface.name)) {
    shell = wl_registry_bind(registry, name, &xdg_wm_base_interface, 1);
    xdg_wm_base_add_listener(shell, &shell_listener, NULL);
  }
}

static void removed(void *data, struct wl_registry *registry, uint32_t name) {
  (void)data;
  (void)registry;
  (void)name;
}

static const struct wl_registry_listener registry_listener = {global, removed};

static void configure(void *data, struct xdg_surface *surface, uint32_t serial) {
  (void)data;
  xdg_surface_ack_configure(surface, serial);
  configured = true;
}

static const struct xdg_surface_listener surface_listener = {configure};

int main(int argc, char **argv) {
  bool x11 = argc > 1 && !strcmp(argv[1], "x11");
  Display *x = NULL;
  Window window = 0;
  struct wl_display *wl = NULL;
  struct wl_registry *registry = NULL;
  struct wl_surface *surface = NULL;
  struct xdg_surface *xdg = NULL;
  struct xdg_toplevel *toplevel = NULL;
  struct wl_egl_window *egl_window = NULL;
  EGLNativeWindowType native;
  EGLDisplay egl;
  if (x11) {
    x = XOpenDisplay(NULL);
    assert(x);
    egl = eglGetDisplay((EGLNativeDisplayType)x);
    window = XCreateSimpleWindow(x, DefaultRootWindow(x), 0, 0, 96, 96, 0, 0, 0);
    XMapWindow(x, window);
    XSync(x, False);
    native = (EGLNativeWindowType)window;
  } else {
    wl = wl_display_connect(NULL);
    assert(wl);
    registry = wl_display_get_registry(wl);
    wl_registry_add_listener(registry, &registry_listener, NULL);
    assert(wl_display_roundtrip(wl) >= 0);
    assert(compositor && shell);
    surface = wl_compositor_create_surface(compositor);
    xdg = xdg_wm_base_get_xdg_surface(shell, surface);
    xdg_surface_add_listener(xdg, &surface_listener, NULL);
    toplevel = xdg_surface_get_toplevel(xdg);
    wl_surface_commit(surface);
    while (!configured)
      assert(wl_display_dispatch(wl) >= 0);
    egl_window = wl_egl_window_create(surface, 96, 96);
    assert(egl_window);
    native = (EGLNativeWindowType)egl_window;
    egl = eglGetDisplay((EGLNativeDisplayType)wl);
  }

  assert(eglInitialize(egl, NULL, NULL));
  assert(eglBindAPI(EGL_OPENGL_ES_API));
  const EGLint attrs[] = {EGL_SURFACE_TYPE, EGL_WINDOW_BIT, EGL_RENDERABLE_TYPE,
                        EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8,
                        EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 0, EGL_NONE};
  EGLConfig configs[128];
  EGLint count;
  assert(eglChooseConfig(egl, attrs, configs, 128, &count));
  EGLConfig config = NULL;
  for (int i = 0; i < count; i++) {
    EGLint visual;
    assert(eglGetConfigAttrib(egl, configs[i], EGL_NATIVE_VISUAL_ID, &visual));
    if (!x11 || visual == (EGLint)XVisualIDFromVisual(DefaultVisual(x, DefaultScreen(x)))) {
      config = configs[i];
      break;
    }
  }
  assert(config);
  const EGLint context_attrs[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
  EGLContext context = eglCreateContext(egl, config, EGL_NO_CONTEXT, context_attrs);
  EGLSurface target = eglCreateWindowSurface(egl, config, native, NULL);
  assert(context != EGL_NO_CONTEXT && target != EGL_NO_SURFACE);
  assert(eglMakeCurrent(egl, target, target, context));
  const char *renderer = (const char *)glGetString(GL_RENDERER);
  assert(renderer && !strstr(renderer, "llvmpipe") && !strstr(renderer, "softpipe"));
  printf("%s GLES client renderer %s\n", x11 ? "X11" : "Wayland", renderer);
  fflush(stdout);
  for (int i = 0; i < 4; i++) {
    glDisable(GL_SCISSOR_TEST);
    glClearColor(0, i == 3, i != 3, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    if (i == 3) {
      glEnable(GL_SCISSOR_TEST);
      glScissor(0, 0, 96, 32);
      glClearColor(1, 0, 0, 1);
      glClear(GL_COLOR_BUFFER_BIT);
    }
    assert(eglSwapBuffers(egl, target));
  }
  if (x11)
    XSync(x, False);
  else
    wl_display_flush(wl);
  // Keep the final buffer and window alive until the host samples the scene.
  assert(getchar() == '\n');
  eglMakeCurrent(egl, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
  eglDestroySurface(egl, target);
  eglDestroyContext(egl, context);
  eglTerminate(egl);
  if (x11) {
    XCloseDisplay(x);
  } else {
    wl_egl_window_destroy(egl_window);
    xdg_toplevel_destroy(toplevel);
    xdg_surface_destroy(xdg);
    wl_surface_destroy(surface);
    wl_registry_destroy(registry);
    xdg_wm_base_destroy(shell);
    wl_compositor_destroy(compositor);
    wl_display_disconnect(wl);
  }
}
