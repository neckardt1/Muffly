"""Synthetic test helper: run one local operator approval through a private PTY."""
import os
import pty
import select
import subprocess
import sys
import time

node, serve, controller, peer_id, answer = sys.argv[1:]
master, slave = pty.openpty()
child = subprocess.Popen(
    [node, serve, "approve", peer_id],
    stdin=slave, stdout=slave, stderr=slave,
    env={**os.environ, "MINI_CONTROLLER": controller},
)
os.close(slave)
data = bytearray()
sent = False
try:
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        if select.select([master], [], [], 0.1)[0]:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            data.extend(chunk)
            if b"Type APPROVE" in data and not sent:
                os.write(master, answer.encode("ascii") + b"\n")
                sent = True
        elif child.poll() is not None:
            break
    child.wait(timeout=2)
    print(data.decode("utf-8", "replace"))
    sys.exit(child.returncode)
finally:
    if child.poll() is None:
        child.terminate()
        child.wait(timeout=2)
    os.close(master)
