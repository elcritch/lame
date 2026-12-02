#!/usr/bin/env python3
"""Capture a normal Wayland client with grim over a mock KMS page flip."""

import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


def wait_for(description, ready):
  end = time.monotonic() + 6
  while time.monotonic() < end:
    if ready():
      return
    time.sleep(0.01)
  raise AssertionError(f"Timed out waiting for {description}")


@contextmanager
def start(command, env, log):
  with log.open("wb") as stream:
    child = subprocess.Popen(command, env=env, stdout=stream, stderr=stream)
  try:
    yield child
  finally:
    if child.poll() is None:
      child.terminate()
      try:
        child.wait(timeout=4)
      except subprocess.TimeoutExpired:
        child.kill()
        child.wait(timeout=4)


def verify(args, cursor):
  with tempfile.TemporaryDirectory(prefix="lame-kms-capture-") as runtime:
    directory = Path(runtime)
    socket = directory / "wayland-lame"
    still = directory / "capture.ppm"
    gate = directory / "capture"
    log = directory / "host.log"
    env = dict(os.environ, XDG_RUNTIME_DIR=runtime, WAYLAND_DISPLAY=str(socket))
    env.pop("WAYLAND_SOCKET", None)
    env.pop("WAYLAND_DEBUG", None)
    command = [args.mock_standalone, "--drm", "/dev/null", "--connector", "DP-3",
               "--socket", socket, "--capture-helper", sys.executable]
    helper = [str(Path(__file__).resolve()), "--helper", gate, args.grim, "-t", "ppm", still]
    if cursor:
      helper.insert(-1, "-c")
    for arg in helper:
      command += ["--capture-arg", arg]
    try:
      with start(command, dict(env, WAYLAND_DEBUG="client", LAME_MOCK_TRACE_FLIPS="1"), log) as host:
        wait_for("mock output", lambda: socket.is_socket() and "mock CRTC set" in log.read_text())
        public = directory / "public.ppm"
        rejected = subprocess.run([args.grim, "-t", "ppm", public], env=env,
                                  capture_output=True, timeout=4)
        assert rejected.returncode and not public.exists(), rejected.stderr
        with start([args.simple_shm], env, directory / "client.log"):
          wait_for("the first client flip", lambda: "mock flip 2 " in log.read_text())
          gate.touch()
          wait_for("grim exit", lambda: "Capture helper exited" in log.read_text())
          assert host.poll() is None
          content = still.read_bytes()
          header = b"P6\n640 480\n255\n"
          assert content.startswith(header), content[:32]
          pixels = content[len(header):]
          assert len(pixels) == 640 * 480 * 3 and any(pixels)
          trace = log.read_text()
          capture = re.search(r"ext_image_copy_capture_frame_v1[#@]\d+\.capture\(\)", trace)
          ready = re.search(r"ext_image_copy_capture_frame_v1[#@]\d+\.presentation_time"
                            r"\((\d+), (\d+), (\d+)\)", trace)
          assert capture and ready and capture.start() < ready.start()
          hi, lo, nanoseconds = map(int, ready.groups())
          expected = f"{hi << 32 | lo} {nanoseconds}"
          flips = re.findall(r"mock flip \d+ (\d+ \d+)\n", trace[capture.end():ready.start()])
          assert expected in flips, (expected, flips)
    except (AssertionError, OSError):
      print(log.read_text(), file=sys.stderr)
      raise


def main():
  if len(sys.argv) > 1 and sys.argv[1] == "--helper":
    gate, grim, *options = sys.argv[2:]
    wait_for("capture gate", Path(gate).exists)
    os.execv(grim, [grim, *options])

  parser = argparse.ArgumentParser(description=__doc__)
  for option in ("mock-standalone", "simple-shm", "grim"):
    parser.add_argument(f"--{option}", required=True, type=lambda s: str(Path(s).resolve()))
  args = parser.parse_args()
  verify(args, cursor=False)
  verify(args, cursor=True)
  print("Private grim captured a rendered KMS window with both cursor modes and exact flip times")


if __name__ == "__main__":
  main()
