"""Fixed root launch job; installed only after independent offline review."""
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
if __name__ != "__main__":
    raise SystemExit("Installed job entry only")
sys.path.insert(0, str(HERE))

from production import RootHost, RootPublisher, installed_context, operator, ADMIN
from supervisor import Supervisor, UnsafeStop
import threading

installed_context()
host = RootHost()
port = operator(host)
# Only a locally established generation and matching exact job may run.
approved = port.approval()
service = Supervisor(port, approved)
event = threading.Event()

def monitor():
    try:
        service.monitor(event)
    finally:
        event.set()

thread = threading.Thread(target=monitor, daemon=True)
thread.start()
try:
    while not event.is_set():
        # Initial manager can install the fixed plist before launchctl bootstrap.
        # Any unavailable job remains unstarted; no implicit bootstrap.
        try:
            pid = host.managed_pid()
            if pid is not None:
                service.poll(RootPublisher(host, service))
        except UnsafeStop:
            raise
        except Exception:
            # Publisher status records a sanitized result. No exception contents
            # or private state printed by the launch daemon.
            pass
        event.wait(1800)
finally:
    event.set()
    thread.join(timeout=5)
