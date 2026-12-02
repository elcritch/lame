"""Local RFB input and framebuffer synchronization for the control tests."""

import socket
import struct


US_KEYMAP = {
    "XKB_DEFAULT_RULES": "evdev",
    "XKB_DEFAULT_MODEL": "pc105",
    "XKB_DEFAULT_LAYOUT": "us",
    "XKB_DEFAULT_VARIANT": "",
    "XKB_DEFAULT_OPTIONS": "",
}


class RfbInput:
    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.settimeout(4)
        try:
            self.socket.connect(str(path))
            if self.read(12) != b"RFB 003.008\n":
                raise RuntimeError("expected an RFB 3.8 test server")
            self.socket.sendall(b"RFB 003.008\n")
            offered = self.read(self.read(1)[0])
            if offered != b"\x01":
                raise RuntimeError("expected the test's private socket security type")
            self.socket.sendall(b"\x01")
            if self.read(4) != b"\0\0\0\0":
                raise RuntimeError("RFB security handshake failed")
            self.socket.sendall(b"\x01")
            header = self.read(24)
            self.width, self.height = struct.unpack_from("!HH", header)
            self.read(struct.unpack_from("!I", header, 20)[0])
            if header[4] != 32:
                raise RuntimeError("expected a 32-bit test framebuffer")
            self.socket.sendall(struct.pack("!BBHi", 2, 0, 1, 0))  # Raw only.
        except BaseException:
            self.close()
            raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        self.socket.close()

    def read(self, length):
        data = bytearray()
        while len(data) < length:
            chunk = self.socket.recv(length - len(data))
            if not chunk:
                raise RuntimeError("RFB server closed the test connection")
            data.extend(chunk)
        return bytes(data)

    def key(self, symbol, pressed):
        if isinstance(symbol, str):
            symbol = ord(symbol)
        self.socket.sendall(struct.pack("!BBHI", 4, pressed, 0, symbol))

    def tap(self, symbol):
        self.key(symbol, True)
        self.key(symbol, False)

    def pointer(self, x, y, buttons=0):
        self.socket.sendall(struct.pack("!BBHH", 5, buttons, x, y))

    def refresh(self, full=False):
        width, height = (self.width, self.height) if full else (1, 1)
        self.socket.sendall(struct.pack("!BBHHHH", 3, 0, 0, 0, width, height))
        opcode, _, rectangles = struct.unpack("!BBH", self.read(4))
        if opcode != 0:
            raise RuntimeError(f"expected a framebuffer update, got {opcode}")
        pixels = bytearray()
        for _ in range(rectangles):
            _, _, width, height, encoding = struct.unpack("!HHHHi", self.read(12))
            if encoding != 0:
                raise RuntimeError(f"expected Raw, got encoding {encoding}")
            pixels.extend(self.read(width * height * 4))
        return bytes(pixels)
