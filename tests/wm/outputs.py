"""Tile four real terminals on two headless outputs and unplug the scaled output."""

import json
import subprocess
import sys
import time
from contextlib import ExitStack

from restart import display, observer, terminal, tiler_snapshots, wait_for


def run(headless, tiler):
    with display(headless, stdin=subprocess.PIPE) as (host, manager, env), ExitStack() as peers:
        ids, reports, ptys = {}, {}, {}
        apps = {}
        with observer(manager) as (snapshot, place):
            for label in ("one", "two", "three", "four"):
                name = f"lame.test.{label}"
                apps[label], report = peers.enter_context(terminal(manager, env, label))
                reports[label] = report
                wait_for(report.exists, f"the {label} PTY")
                ptys[label] = json.loads(report.read_text())[:2]
                wait_for(lambda: name in snapshot()[1], f"{label} to map")
                revision, windows = snapshot()
                ids[name] = windows[name]["id"]
                if label in ("two", "four"):
                    place(revision, windows[name], 700, 60, 240, 200)
                    wait_for(lambda: snapshot()[1][name]["bounds"]["x"] == 700,
                             f"{label} to commit its move to the second output")

        with tiler_snapshots(tiler, manager) as (snapshot, wait_until_idle):
            def wait_for_tiles(expected, output_bounds):
                def applied():
                    outputs, windows = snapshot()
                    if [(entry[1], entry[2]) for entry in outputs] != [(r, r) for r in output_bounds]:
                        return False
                    if set(windows) != {f"lame.test.{label}" for label in expected}:
                        return False
                    for label, rect in expected.items():
                        name = f"lame.test.{label}"
                        assert windows[name]["id"] == ids[name]
                        if windows[name]["bounds"] != dict(zip(("x", "y", "width", "height"), rect)):
                            return False
                    return True

                wait_for(applied, f"committed window bounds {expected}")

            primary = [0, 0, 640, 480]
            secondary = [640, 40, 600, 400]
            expected = {"one": [0, 0, 320, 480], "three": [320, 0, 320, 480],
                        "two": [640, 40, 300, 400], "four": [940, 40, 300, 400]}
            wait_for_tiles(expected, [primary, secondary])
            wait_until_idle()
            apps["three"].terminate()
            apps["three"].wait(timeout=3)
            del expected["three"]
            expected["one"] = primary
            wait_for_tiles(expected, [primary, secondary])
            wait_until_idle()
            host.stdin.write(b"u")
            host.stdin.flush()
            wait_for_tiles({"one": [0, 0, 213, 480], "two": [213, 0, 213, 480],
                            "four": [426, 0, 214, 480]}, [primary])
            merged = time.monotonic()
            for label in expected:
                report = reports[label]
                wait_for(lambda: json.loads(report.read_text())[-1] > merged,
                         f"{label} PTY to report after unplug")
                assert json.loads(report.read_text())[:2] == ptys[label]
        peers.close()
        host.stdin.close()
        assert host.wait(timeout=3) == 0
    print("Four terminals tiled independently across two outputs. The surviving PTYs retiled after unplug.")


if __name__ == "__main__":
    run(*sys.argv[1:])
