"""Pure launch policy. The v2 review package cannot inspect or operate any launchd job."""

import re
import subprocess
import time

from release import need


class Service:
    def pid(self):
        raise NotImplementedError("no production adapter")

    def consent(self):
        raise NotImplementedError("no production adapter")

    def maintenance(self, pid, active):
        raise NotImplementedError("no production adapter")

    def readiness(self, pid):
        # Future host evidence must identify the actual loaded target. A
        # fixed consent entry point or app link alone cannot establish it.
        raise NotImplementedError("no production adapter")

    def health(self, pid, target):
        need(pid and pid == self.pid(), "stale process")
        loaded, identity = self.readiness(pid)
        need(loaded == target and pid == self.pid(), "unverified process version")
        need(re.fullmatch("[0-9a-f]{64}", identity), "missing endpoint pin")
        return identity

    def signal(self):
        raise NotImplementedError("no production adapter")

    @staticmethod
    def classify(installed, p):
        if not installed:
            need(p.returncode == 113, "unconfirmed launch job removal")
            return None
        need(p.returncode == 0, "launchd status unavailable")
        if not re.search(rb"(?m)^[ \t]*state = running$", p.stdout):
            return 0
        match = re.search(rb"(?m)^\s*pid = ([1-9][0-9]*)$", p.stdout)
        return int(match[1]) if match else 0

    def restart(self, expected, target):
        # A loaded job between processes is still live. Never bootstrap or
        # kickstart a missing job. Signal the first running PID even if
        # launchd was backing off when rollback began.
        end = time.monotonic() + 75
        signaled = None
        while time.monotonic() < end:
            pid = self.pid()
            need(pid is not None, "job removed during update")
            if pid and signaled is None:
                self.signal()
                signaled = pid
            elif pid and pid != signaled:
                try:
                    need(self.health(pid, target) == expected, "identity changed")
                    time.sleep(3)
                    need(self.health(pid, target) == expected, "unstable restart")
                    return
                except subprocess.SubprocessError:
                    pass
            time.sleep(1)
        raise RuntimeError("service health timeout")
