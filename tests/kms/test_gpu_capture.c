/* Exercise the exact scanout readback code with a surfaceless software EGL target. */
#include "kms/renderer.c"

#include <assert.h>

int main(void) {
  struct lame_renderer renderer = {
    .display = eglGetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL),
  };
  if (renderer.display == EGL_NO_DISPLAY || !eglInitialize(renderer.display, NULL, NULL)) {
    puts("Surfaceless EGL unavailable");
    return 77;
  }
  assert(eglBindAPI(EGL_OPENGL_ES_API));
  const EGLint attrs[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
  renderer.context = eglCreateContext(renderer.display, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, attrs);
  assert(renderer.context != EGL_NO_CONTEXT && make_current(&renderer));
  renderer.program = create_program();
  assert(renderer.program);
  glUseProgram(renderer.program);
  glUniform1i(glGetUniformLocation(renderer.program, "image"), 0);
  renderer.channels = glGetUniformLocation(renderer.program, "channels");
  renderer.opacity = glGetUniformLocation(renderer.program, "opacity");
  glEnableVertexAttribArray(0);
  glEnableVertexAttribArray(1);
  glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);

  const uint32_t pixels[] = {
    0xff112233, 0xff445566, 0xff778899,
    0xffaabbcc, 0xff123456, 0xff654321,
  };
  struct lame_image *scene = allocate_image(pixels, 3, 2);
  assert(scene);
  host_channels(scene);
  uint32_t cursor[LAME_NATIVE_CURSOR_WIDTH * LAME_NATIVE_CURSOR_HEIGHT];
  for (int y = 0; y < LAME_NATIVE_CURSOR_HEIGHT; y++)
    for (int x = 0; x < LAME_NATIVE_CURSOR_WIDTH; x++)
      cursor[y * LAME_NATIVE_CURSOR_WIDTH + x] = lame_cursor_pixel(x, y);
  renderer.cursor = allocate_image(cursor, LAME_NATIVE_CURSOR_WIDTH, LAME_NATIVE_CURSOR_HEIGHT);
  assert(renderer.cursor);
  host_channels(renderer.cursor);

  struct lame_gpu_target target = {.renderer = &renderer, .width = 3, .height = 2};
  target.image = allocate_image(NULL, 3, 2);
  assert(target.image);
  glGenFramebuffers(1, &target.fbo);
  assert(attach_image(target.fbo, target.image));
  assert(lame_gpu_target_begin(&target) == 0);
  lame_renderer_draw(&renderer, scene, 0, 0, 3, 2, 1, 0);

  uint32_t snapshot[6];
  assert(lame_gpu_target_read(&target, snapshot) == 0);
  assert(memcmp(snapshot, pixels, sizeof(pixels)) == 0);
  assert(lame_gpu_target_end(&target, 1, 1) == 0);
  glBindFramebuffer(GL_FRAMEBUFFER, 0);
  assert(lame_gpu_target_read(&target, snapshot) == 0);
  for (int i = 0; i < 6; i++)
    assert(snapshot[i] == (i == 4 ? UINT32_C(0xff202020) : pixels[i]));
  GLint binding;
  glGetIntegerv(GL_FRAMEBUFFER_BINDING, &binding);
  assert(binding == 0);

  glDeleteFramebuffers(1, &target.fbo);
  lame_renderer_delete(&renderer, scene);
  lame_renderer_delete(&renderer, target.image);
  lame_renderer_delete(&renderer, renderer.cursor);
  glDeleteProgram(renderer.program);
  assert(eglMakeCurrent(renderer.display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT));
  assert(eglDestroyContext(renderer.display, renderer.context));
  assert(eglTerminate(renderer.display));
  puts("GLES readback verified exact rows and channels before and after the cursor");
}
