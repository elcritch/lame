"""Exercise the console launcher without acquiring a physical seat."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def shell_command(path, script):
    path.write_text("#!/bin/sh\nset -eu\n" + script)
    path.chmod(0o755)


def run(mock_standalone):
    launcher = Path(__file__).resolve().parents[1] / "tools" / "start-lame.sh"
    with tempfile.TemporaryDirectory(prefix="lame launcher ") as directory:
        root = Path(directory)
        for name in ("tools", "build", "bin"):
            (root / name).mkdir()
        script = shutil.copy2(launcher, root / "tools" / launcher.name)
        (root / "build" / "lame-standalone").symlink_to(mock_standalone.resolve())
        shell_command(root / "bin" / "seatd-launch", """
test "$LIBSEAT_BACKEND" = seatd
test "$1" = --
shift
exec "$@"
""")
        shell_command(root / "bin" / "foot", """
test -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY"
test -z "${WAYLAND_SOCKET+x}"
printf '%s\n' "$XDG_RUNTIME_DIR" > "$LAME_TEST_FOOT_REPORT"
""")
        report = root / "foot-report"
        env = dict(os.environ, PATH=f"{root / 'bin'}:{os.environ['PATH']}",
                   WAYLAND_SOCKET="9", LAME_TEST_FOOT_REPORT=str(report))
        result = subprocess.run([script, "--drm", "/dev/null", "--connector", "DP-3"],
                                env=env, cwd=root / "bin", capture_output=True, text=True, timeout=10)
        assert result.returncode == 0, result.stderr
        runtime = Path(report.read_text().strip())
        assert not runtime.exists(), runtime

        report.unlink()
        missing_card = root / "missing-card"
        result = subprocess.run([script, "--drm", missing_card], env=env,
                                cwd=root / "bin", capture_output=True, text=True, timeout=10)
        assert result.returncode != 0 and str(missing_card) in result.stderr, result.stderr
        assert not report.exists(), "Foot started after the compositor failed"


if __name__ == "__main__":
    run(Path(sys.argv[1]))
    print("The console launcher starts Foot after Wayland is ready and cleans up on exit.")
