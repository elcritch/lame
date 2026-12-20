"""Verify GPU client pixels through a real render node and an offscreen host."""

import os
import select
import shutil
import subprocess
import sys
import tempfile


def expect_line(process, expected):
    if not select.select([process.stdout], [], [], 15)[0]:
        raise RuntimeError(f"GPU host did not report {expected!r}")
    actual = process.stdout.readline().strip()
    if actual != expected:
        raise RuntimeError(f"Expected {expected!r} from GPU host, got {actual!r}")


def run(host_program, client_program, card, mode):
    with tempfile.TemporaryDirectory(prefix="lame-gpu-") as root:
        number = 20000 + os.getpid() % 12000
        while (
            os.path.lexists(f"/tmp/.X{number}-lock")
            or os.path.lexists(f"/tmp/.X11-unix/X{number}")
        ):
            number += 1
        args = [host_program, card, os.path.join(root, "wayland")]
        if mode in ("x11", "glxgears"):
            args.append(str(number))
        if mode == "glxgears":
            args.append(mode)
        env = dict(os.environ, XDG_RUNTIME_DIR=root, WAYLAND_DISPLAY="wayland",
                   DISPLAY=f":{number}", EGL_PLATFORM=mode)
        host = subprocess.Popen(
            args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env
        )
        client = None
        try:
            expect_line(host, "ready")
            if mode == "glxgears":
                with tempfile.TemporaryFile() as output:
                    client = subprocess.Popen(
                        ["stdbuf", "-oL", "glxgears", "-info", "-geometry", "96x96+0+0"],
                        stdout=output, env=env, stderr=subprocess.STDOUT,
                    )
                    try:
                        expect_line(host, "GPU client frame received")
                        if client.poll() is not None:
                            raise RuntimeError(f"glxgears exited {client.returncode}")
                    finally:
                        output.seek(0)
                        renderer = next(
                            (line for line in output.read().decode(errors="replace").splitlines()
                             if line.startswith("GL_RENDERER")),
                            "",
                        )
                        if renderer:
                            print(renderer)
                    if not renderer or any(soft in renderer for soft in ("llvmpipe", "softpipe")):
                        raise RuntimeError("glxgears did not report a hardware renderer")
                    client.terminate()
                    client.wait(timeout=5)
            else:
                client = subprocess.Popen([client_program, mode], stdin=subprocess.PIPE, env=env)
                expect_line(host, "GPU client frame received")
                client.communicate(b"\n", timeout=5)
                if client.returncode:
                    raise RuntimeError(f"{mode} EGL client exited {client.returncode}")
            host.communicate("\n", timeout=5)
            if host.returncode:
                raise RuntimeError(f"{mode} EGL host exited {host.returncode}")
            print(f"{mode} hardware-rendered frames reached the scene")
        finally:
            for process in (client, host):
                if process is not None and process.poll() is None:
                    process.kill()
                    process.wait()


if __name__ == "__main__":
    for platform in ("wayland", "x11"):
        run(*sys.argv[1:], platform)
    if shutil.which("glxgears") and shutil.which("stdbuf"):
        run(*sys.argv[1:], "glxgears")
