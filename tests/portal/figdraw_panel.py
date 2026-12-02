"""Check the consent panel helper's headless argv and RGBA8 protocol."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


WIDTH, HEIGHT = 296, 119
BACKGROUND = bytes.fromhex("1a2130ff")
ACCENT = bytes.fromhex("478ff0ff")
SECONDARY = bytes.fromhex("303d52ff")


def main(helper):
    env = os.environ.copy()
    env.pop("DISPLAY", None)
    env.pop("WAYLAND_DISPLAY", None)

    def run(requester, *, width=WIDTH, height=HEIGHT, labels=("Region", "Window")):
        return subprocess.run(
            [helper, str(width), str(height), "Share a screenshot?",
             "Choose what the application may capture.", requester, *labels],
            env=env, capture_output=True, timeout=15,
        )

    def render(requester, **kwargs):
        result = run(requester, **kwargs)
        assert result.returncode == 0, result.stderr
        assert not result.stderr, result.stderr
        assert len(result.stdout) == kwargs.get("width", WIDTH) * kwargs.get("height", HEIGHT) * 4
        assert set(result.stdout[3::4]) == {255}
        return result.stdout

    def pixel(frame, x, y):
        offset = 4 * (y * WIDTH + x)
        return frame[offset:offset + 4]

    def text_in(frame, x, y, width, height, background):
        return any(pixel(frame, px, py) != background
                   for py in range(y, y + height) for px in range(x, x + width))

    frame = render("org.example.Café")
    assert frame[:3 * WIDTH * 4] == ACCENT * (3 * WIDTH)
    assert pixel(frame, 0, 3) == BACKGROUND
    assert text_in(frame, 12, 7, WIDTH - 24, 23, BACKGROUND)
    assert text_in(frame, 12, 33, WIDTH - 24, 18, BACKGROUND)
    assert text_in(frame, 12, 52, WIDTH - 24, 18, BACKGROUND)
    for x, fill in [(12, ACCENT), (96, SECONDARY), (WIDTH - 88, SECONDARY)]:
        assert pixel(frame, x, 78) == fill
        assert text_in(frame, x, 78, 76, 29, fill)

    assert render("org.example.Cafe\u0301") == frame
    assert render("org.example.Cafe") != frame
    assert render("a\u202eb\u2069c\nd") == render("a?b?c?d")
    assert render(b"a\xffb") == render("a\ufffdb")
    stacked_marks = render("a" + "\u0301" * 64)
    assert stacked_marks[:52 * WIDTH * 4] == frame[:52 * WIDTH * 4]
    assert stacked_marks[78 * WIDTH * 4:] == frame[78 * WIDTH * 4:]
    generic = render("")
    assert render(" \u00a0 ") == generic
    assert generic != frame
    assert text_in(generic, 12, 52, WIDTH - 24, 18, BACKGROUND)

    long_name = render("org.example." + "W" * 512, labels=("", ""))
    assert render("org.example." + "W" * 513, labels=("", "")) == long_name
    assert all(pixel(long_name, WIDTH - 12, y) == BACKGROUND for y in range(3, HEIGHT))
    assert pixel(long_name, 12, 78) == BACKGROUND
    assert pixel(long_name, 96, 78) == BACKGROUND
    assert pixel(long_name, WIDTH - 88, 78) == SECONDARY
    render("org.example.Café", width=260, height=107, labels=("Capture", ""))
    for width, height in [(259, 119), (296, 106), (260, 0), (999999999, 119)]:
        result = run("", width=width, height=height)
        assert result.returncode != 0 and not result.stdout and result.stderr
    print("Verified headless consent panel pixels, controls, requester text, and bounds")


if __name__ == "__main__":
    # Exercise the installed bundle from an unrelated working directory without
    # the producer checkout or a loader search path pointing at the build tree.
    source = Path(sys.argv[1]).resolve()
    suffix = "dylib" if sys.platform == "darwin" else "so"
    with tempfile.TemporaryDirectory() as directory:
        bundle = Path(directory) / "panel bundle"
        bundle.mkdir()
        libraries = (f"libfigdraw_native.{suffix}", f"liblame_figdraw_panel.{suffix}")
        for name in (source.name, *libraries):
            shutil.copy2(source.with_name(name), bundle / name)
        os.environ.pop("LD_LIBRARY_PATH", None)
        os.environ.pop("DYLD_LIBRARY_PATH", None)
        os.chdir(directory)
        helper = bundle / source.name
        main(str(helper))
        for name in libraries:
            (bundle / name).write_bytes(b"invalid shared library")
            result = subprocess.run([helper, str(WIDTH), str(HEIGHT), "Title", "Instructions",
                                     "Requester", "Region", "Window"], capture_output=True, timeout=15)
            assert result.returncode != 0 and not result.stdout and result.stderr, name
            shutil.copy2(source.with_name(name), bundle / name)
