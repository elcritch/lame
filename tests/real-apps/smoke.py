#!/usr/bin/env python3
"""Run native Wayland application smoke checks against nested LAME."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import signal
import subprocess
import sys

import clipboard
import popup
from session import CLIENT_ERROR, DOWN, ENTER, ensure_running, private_session, read_trace, require, wait_for


CHECKS = ("gtk-popup", "qt-popup", "fuzzel", "clipboard")
SOURCES = Path(__file__).resolve().parent


def command_output(command):
  return subprocess.check_output(command, stderr=subprocess.STDOUT, text=True, timeout=10).strip()


def build_popups(logs):
  build_log = logs / "fixture-build.log"
  binaries = logs / "fixtures"
  binaries.mkdir()
  fixtures = (
    (os.environ.get("CC", "cc"), [], "gtk-popup.c", "gtk+-3.0"),
    (os.environ.get("CXX", "c++"), ["-std=c++17", "-fPIC"], "qt-popup.cpp", "Qt6Widgets"),
  )
  for compiler, options, source, package in fixtures:
    fixture = SOURCES / source
    flags = shlex.split(command_output(["pkg-config", "--cflags", "--libs", package]))
    command = [*shlex.split(compiler), *options, str(fixture), "-o", str(binaries / fixture.stem), *flags]
    with build_log.open("ab") as log:
      subprocess.run(command, stdout=log, stderr=log, check=True, timeout=60)


def check_fuzzel(session, records):
  log = session.logs / "fuzzel.log"
  launcher = session.start(["fuzzel", "--config=/dev/null", "--dmenu"], name="fuzzel",
               stdin=subprocess.PIPE, capture=True)
  launcher.stdin.write(b"First option\nSecond option\n")
  launcher.stdin.close()
  launcher.stdin = None

  def focused():
    ensure_running(launcher, log)
    trace = read_trace(log)
    return (re.search(r"zwlr_layer_surface_v1[#@]\d+\.ack_configure\(", trace) and
        re.search(r"wl_keyboard[#@]\d+\.enter\(", trace))

  wait_for(focused, "Fuzzel configuring a layer surface and receiving keyboard focus")
  for code in (DOWN, ENTER):
    session.input.tap(code)
  choice, _ = launcher.communicate(timeout=5)
  require(launcher.returncode == 0 and choice == b"Second option\n",
      f"Fuzzel expected to select Second option, exited {launcher.returncode} with {choice!r}")
  require(not re.search(CLIENT_ERROR, read_trace(log)), "Fuzzel recorded a Wayland protocol error")
  (session.logs / "choice.txt").write_bytes(choice)
  records.append({"check": "layer shell keyboard selection", "choice": choice.decode().strip()})


def run(nested, logs, checks):
  logs.mkdir(mode=0o700, parents=True, exist_ok=False)
  report = {"system": platform.platform(), "nested_sha256": hashlib.sha256(nested.read_bytes()).hexdigest(),
       "versions": {}, "checks": {}}
  failed = False
  try:
    commands = ["sway", "swaymsg", "xkbcli"]
    popups = any(check.endswith("-popup") for check in checks)
    if popups:
      commands.append("pkg-config")
    if "fuzzel" in checks:
      commands.append("fuzzel")
    if "clipboard" in checks:
      commands.extend(("foot", "alacritty"))
    missing = [command for command in commands if shutil.which(command) is None]
    require(not missing, f"Missing dependencies: {', '.join(missing)}")
    report["versions"]["sway"] = command_output(["sway", "--version"])
    if popups:
      for package in ("gtk+-3.0", "Qt6Widgets"):
        report["versions"][package] = command_output(["pkg-config", "--modversion", package])
      build_popups(logs)
    if "fuzzel" in checks:
      report["versions"]["fuzzel"] = command_output(["fuzzel", "--version"])

    if "clipboard" in checks:
      for app in ("foot", "alacritty"):
        report["versions"][app] = command_output([app, "--version"])

    for check in checks:
      case_logs = logs / check
      case_logs.mkdir(mode=0o700)
      result = {"checkpoints": []}
      report["checks"][check] = result
      try:
        with private_session(case_logs, nested) as session:
          if check == "fuzzel":
            check_fuzzel(session, result["checkpoints"])
          elif check == "clipboard":
            clipboard.check(session, result["checkpoints"])
          else:
            popup.check(session, logs / "fixtures", check.split("-", 1)[0], result["checkpoints"])
        result["status"] = "passed"
        print(f"PASS {check}", flush=True)
      except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        failed = True
        result.update(status="failed", error=str(error))
        print(f"FAIL {check} ({error})", file=sys.stderr, flush=True)
  except (OSError, RuntimeError, subprocess.SubprocessError) as error:
    failed = True
    report["error"] = str(error)
    print(f"Test setup failed ({error}). See {logs}", file=sys.stderr)
  finally:
    (logs / "checkpoints.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
  return int(failed)


def interrupted(signum, _):
  raise KeyboardInterrupt(signal.Signals(signum).name)


def main():
  parser = argparse.ArgumentParser(description=__doc__)
  parser.add_argument("--nested", required=True, type=Path, help="Nimony-built nested compositor")
  parser.add_argument("--logs", required=True, type=Path, help="new directory for traces and checkpoints")
  parser.add_argument("--check", choices=CHECKS, action="append", help="repeat to select checks (default all)")
  args = parser.parse_args()
  nested = args.nested.resolve()
  if not nested.is_file() or not os.access(nested, os.X_OK):
    parser.error(f"nested compositor must be executable: {nested}")
  logs = args.logs.resolve()
  if logs.exists():
    parser.error(f"logs directory already exists: {logs}")
  for sig in (signal.SIGTERM, signal.SIGHUP):
    signal.signal(sig, interrupted)
  try:
    return run(nested, logs, tuple(dict.fromkeys(args.check or CHECKS)))
  except KeyboardInterrupt:
    print("Real-app smoke interrupted", file=sys.stderr)
    return 1


if __name__ == "__main__":
  sys.exit(main())
