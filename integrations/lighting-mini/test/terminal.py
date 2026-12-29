"""Check the private terminal fixture without logging the display."""
import os
import pty
import re
import select
import subprocess
import time


def expect(fd, pattern):
    end = time.monotonic() + 15
    data = bytearray()
    try:
        while time.monotonic() < end:
            if not select.select([fd], [], [], max(0, end - time.monotonic()))[0]:
                break
            data.extend(os.read(fd, 4096))
            if re.search(pattern, data):
                return
        raise RuntimeError("Missing fixture terminal transition")
    finally:
        data[:] = bytes(len(data))


master, slave = pty.openpty()
child = subprocess.Popen(
    ["./pair-fixture"], stdin=slave, stdout=slave,
    env={**os.environ, "TERM": "xterm-256color"},
)
os.close(slave)
try:
    for i in range(2):
        if i:
            os.write(master, b"open\n")
        expect(master, rb"\x1b\[\?1049h[\s\S]*?[A-HJ-NP-Z]{5}-[A-HJ-NP-Z]{5}[\s\S]*?Type cancel")
        os.write(master, b"cancel\n")
        expect(master, rb"\x1b\[\?1049l")
    os.write(master, b"quit\n")
    assert child.wait(timeout=8) == 0
    print("Terminal fixture displayed and cleared two isolated pairing windows")
finally:
    if child.poll() is None:
        child.terminate()
        child.wait(timeout=8)
    os.close(master)
