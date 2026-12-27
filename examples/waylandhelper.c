#define _GNU_SOURCE
#include "waylandhelper.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#if defined(__linux__) && !defined(__GLIBC__)
#include <sys/syscall.h>
#endif

extern char **environ;

#if defined(__FreeBSD__)
#define HAVE_SPAWN_CLOSEFROM 1
#elif defined(__GLIBC__)
#if __GLIBC_PREREQ(2, 34)
#define HAVE_SPAWN_CLOSEFROM 1
#endif
#endif

#if defined(__linux__) && !defined(HAVE_SPAWN_CLOSEFROM)
/* musl has no posix_spawn_file_actions_addclosefrom_np: the same with fork and exec. Only
   async-signal-safe calls in the child; descriptors from 4 up are closed with close_range,
   except a close-on-exec pipe that reports a failed exec's errno, as posix_spawn does. */
#define HAVE_SPAWN_CLOSEFROM 1
static void close_from(int first, int keep) {
  if (keep >= first) {
    if (keep > first && syscall(SYS_close_range, (unsigned)first, (unsigned)keep - 1, 0U) != 0)
      for (int fd = first; fd < keep; ++fd)
        close(fd);
    first = keep + 1;
  }
  if (syscall(SYS_close_range, (unsigned)first, ~0U, 0U) != 0)
    for (int fd = first; fd < 1024; ++fd)
      close(fd);
}

static int spawn_helper(
    char *const argv[], char *const env[], const int pair[2], pid_t *pid) {
  int child = pair[1];
  if (child == 3) {
    child = fcntl(pair[1], F_DUPFD_CLOEXEC, 4);
    if (child < 0)
      return errno;
  }
  int report[2];
  if (pipe2(report, O_CLOEXEC) != 0) {
    int error = errno;
    if (child != pair[1])
      close(child);
    return error;
  }
  if (report[1] == 3) {
    int moved = fcntl(report[1], F_DUPFD_CLOEXEC, 4);
    int error = errno;
    close(report[1]);
    report[1] = moved;
    if (moved < 0) {
      close(report[0]);
      if (child != pair[1])
        close(child);
      return error;
    }
  }
  sigset_t all, old;
  sigfillset(&all);
  sigprocmask(SIG_BLOCK, &all, &old);
  pid_t p = fork();
  if (p == 0) {
    struct sigaction dfl;
    memset(&dfl, 0, sizeof dfl);
    dfl.sa_handler = SIG_DFL;
    sigaction(SIGTERM, &dfl, NULL);
    int error = 0;
    if (dup2(child, 3) < 0) {
      error = errno;
    } else {
      for (int i = 0; i < 2; ++i)
        if (pair[i] < 3)
          close(pair[i]);
      close_from(4, report[1]);
      sigset_t none;
      sigemptyset(&none);
      sigprocmask(SIG_SETMASK, &none, NULL);
      execve(argv[0], argv, env);
      error = errno;
    }
    while (write(report[1], &error, sizeof error) < 0 && errno == EINTR) {
    }
    _exit(127);
  }
  int error = p < 0 ? errno : 0;
  sigprocmask(SIG_SETMASK, &old, NULL);
  close(report[1]);
  if (child != pair[1])
    close(child);
  if (p > 0) {
    int failed = 0;
    ssize_t got;
    do {
      got = read(report[0], &failed, sizeof failed);
    } while (got < 0 && errno == EINTR);
    if (got == (ssize_t)sizeof failed) {
      error = failed != 0 ? failed : ECHILD;
      while (waitpid(p, NULL, 0) < 0 && errno == EINTR) {
      }
    } else {
      *pid = p;
    }
  }
  close(report[0]);
  return error;
}
#elif defined(HAVE_SPAWN_CLOSEFROM)
static int spawn_helper(
    char *const argv[], char *const env[], const int pair[2], pid_t *pid) {
  posix_spawn_file_actions_t actions;
  int error = posix_spawn_file_actions_init(&actions);
  if (error != 0)
    return error;

  /* A different source descriptor makes dup2 clear close-on-exec. */
  int child = pair[1];
  if (child == 3) {
    child = fcntl(pair[1], F_DUPFD_CLOEXEC, 4);
    if (child < 0)
      error = errno;
  }
  if (error == 0)
    error = posix_spawn_file_actions_adddup2(&actions, child, 3);
  for (int i = 0; i < 2 && error == 0; ++i) {
    if (pair[i] < 3)
      error = posix_spawn_file_actions_addclose(&actions, pair[i]);
  }
  /* Device, listener and other helper descriptors stay in the compositor. */
  if (error == 0)
    error = posix_spawn_file_actions_addclosefrom_np(&actions, 4);

  posix_spawnattr_t attributes;
  if (error == 0) {
    error = posix_spawnattr_init(&attributes);
    if (error == 0) {
      sigset_t mask, defaults;
      sigemptyset(&mask);
      sigemptyset(&defaults);
      sigaddset(&defaults, SIGTERM);
      error = posix_spawnattr_setsigmask(&attributes, &mask);
      if (error == 0)
        error = posix_spawnattr_setsigdefault(&attributes, &defaults);
      if (error == 0)
        error = posix_spawnattr_setflags(
            &attributes, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);
      if (error == 0)
        error = posix_spawn(pid, argv[0], &actions, &attributes, argv, env);
      posix_spawnattr_destroy(&attributes);
    }
  }
  if (child >= 0 && child != pair[1])
    close(child);
  posix_spawn_file_actions_destroy(&actions);
  return error;
}
#endif

int lame_spawn_wayland_helper(char *const argv[], const char *display, int *fd, pid_t *pid) {
#ifndef HAVE_SPAWN_CLOSEFROM
  (void)argv;
  (void)display;
  (void)fd;
  (void)pid;
  return ENOTSUP;
#else
  char socket_env[] = "WAYLAND_SOCKET=3";
  char *display_env = NULL;
  if (asprintf(&display_env, "WAYLAND_DISPLAY=%s", display) < 0)
    return ENOMEM;

  size_t count = 0;
  while (environ[count])
    ++count;
  char **env = calloc(count + 3, sizeof(*env));
  if (!env) {
    free(display_env);
    return ENOMEM;
  }
  size_t j = 0;
  for (size_t i = 0; i < count; ++i) {
    if (strncmp(environ[i], "WAYLAND_SOCKET=", 15) != 0 &&
        strncmp(environ[i], "WAYLAND_DISPLAY=", 16) != 0)
      env[j++] = environ[i];
  }
  env[j++] = socket_env;
  env[j] = display_env;

  int pair[2];
  int error = 0;
  if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, pair) < 0) {
    error = errno;
  } else {
    error = spawn_helper(argv, env, pair, pid);
    close(pair[1]);
    if (error == 0)
      *fd = pair[0];
    else
      close(pair[0]);
  }
  free(env);
  free(display_env);
  return error;
#endif
}

static int wait_helper(pid_t pid, int options, int *success) {
  pid_t result;
  int status;
  if (success)
    *success = 0;
  do {
    result = waitpid(pid, &status, options);
  } while (result < 0 && errno == EINTR);
  if (result < 0)
    return errno == ECHILD ? 1 : -errno;
  if (success && result == pid)
    *success = WIFEXITED(status) && WEXITSTATUS(status) == 0;
  return result == pid;
}

int lame_reap_wayland_helper(pid_t pid, int *success) {
  return wait_helper(pid, WNOHANG, success);
}

int lame_stop_wayland_helper(pid_t pid) {
  int status = lame_reap_wayland_helper(pid, NULL);
  if (status != 0)
    return status < 0 ? -status : 0;
  if (kill(pid, SIGTERM) < 0 && errno != ESRCH)
    return errno;
  for (int i = 0; i < 25; ++i) {
    poll(NULL, 0, 10);
    status = lame_reap_wayland_helper(pid, NULL);
    if (status != 0)
      return status < 0 ? -status : 0;
  }
  if (kill(pid, SIGKILL) < 0 && errno != ESRCH)
    return errno;
  status = wait_helper(pid, 0, NULL);
  return status < 0 ? -status : 0;
}
