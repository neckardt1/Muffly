"""Transitions for a fixed, separately approved Manual operator. No CLI or privileged backend."""

from contextlib import contextmanager
from dataclasses import dataclass
import re
import secrets
import time
from typing import Protocol

from release import ABI, digest, need
from update import version

OPERATOR = "d860c94061abe0bb23fa24b8d0f091547415d8ba0b1e48945045345d143dee49"
PINS = {
    "locked": (
        "56c575388244e2e008968de37baa985c7d1708bd2ae10b6ab5403bc52ecb93ab",
        "0deae63fda95ff085bb1dc2d9ca8528901be042cce4bc7785096819d089cc2f7",
    ),
    "enabled": (
        "832dc36e81d0264d920cc3615bc06aba85660cf71c06f7824c8b6d901b357ccf",
        "2c34c195cdf57fb896400dcc3277250f9c1b9ae0e42438b3eb941cd399c43f43",
    ),
}


@dataclass(frozen=True)
class Approval:
    # Evidence from the independent operator. Neither a worker nor a release
    # may provide an approval, code pin, writable file path or process ID.
    mode: str
    epoch: str
    operator: str
    job: str
    entry: str

    @classmethod
    def measured(cls, mode, epoch, original_manager, job, entry):
        return cls(mode, epoch, digest(original_manager), digest(job), digest(entry))

    def valid(self):
        return (
            self.operator == OPERATOR
            and PINS.get(self.mode) == (self.job, self.entry)
            and isinstance(self.epoch, str)
            and bool(re.fullmatch("[0-9a-f]{32}", self.epoch))
        )


class Operator(Protocol):
    """Outer bootstrap owns OS actions and supplies only bounded operations on one fixed job."""

    def approval(self) -> Approval: ...
    def preflight(self) -> bool: ...
    def journal(self) -> dict: ...
    def verified_pin(self, target: str) -> str: ...
    def pid(self): ...  # None absent, zero in backoff, positive verified running process.
    def publish(self, record: dict): ...  # atomic compare against the current epoch
    def acknowledgment(self) -> dict: ...
    def probe(self) -> str: ...  # pinned identity from the independent local probe
    def retire_current(self): ...  # request rotation of a loaded job, never bootstrap one
    def invalidate(self): ...  # durable veto, highest priority even during an upgrade
    def unload(self): ...  # disable relaunch before terminating a known worker
    def stopped(self) -> bool: ...  # require job absent AND exact process gone


class UnsafeStop(RuntimeError):
    pass


class Supervisor:
    def __init__(self, operator: Operator, approved: Approval):
        need(approved.valid(), "unverified Manual baseline")
        self.io = operator
        self.approved = approved
        self.withdrawn = False
        self.identity = None
        self.transition = False

    def stop(self):
        self.withdrawn = True
        try:
            try:
                self.io.invalidate()
            finally:
                self.io.unload()
            need(self.io.stopped(), "worker still running")
        except Exception as error:
            raise UnsafeStop("Stop unconfirmed. Keep fenced and alert the local operator.") from error

    def watchdog(self):
        # The bootstrap must also call this independently of the publisher
        # lock, including while probes or health checks are waiting.
        if self.withdrawn:
            if not self.io.stopped():
                self.stop()
            return False
        try:
            same = self.io.approval() == self.approved
        except Exception:
            same = False
        if not same:
            self.stop()
        return same

    def monitor(self, shutdown):
        # Run on the operator's independent supervision thread for the entire
        # job lifetime, including while the publisher blocks in a verifier.
        while not shutdown.wait(0.25):
            if not self.watchdog():
                return

    def poll(self, publisher):
        # Caller holds the separate operator lock. A pending receipt from
        # process death takes the rollback path without entering maintenance.
        need(publisher.service is self, "wrong publisher")
        try:
            return publisher.run()
        finally:
            self.reconcile()

    def consent(self):
        return self.approved.mode if self.watchdog() else None

    def pid(self):
        return self.io.pid()

    def health(self, pid, target):
        need(self.watchdog() and pid and pid == self.pid(), "worker changed")
        record = self.io.acknowledgment()
        need(
            type(record) is dict
            and record.get("abi") == ABI
            and record.get("target") == target
            and record.get("pin") == self.io.verified_pin(target)
            and record.get("epoch") == self.approved.epoch
            and record.get("mode") == self.approved.mode
            and record.get("pid") == pid
            and record.get("phase") in ("open", "trial", "recovery"),
            "unknown loaded version",
        )
        identity = self.io.probe()
        need(
            self.watchdog() and pid == self.pid() and re.fullmatch("[0-9a-f]{64}", identity),
            "unverified or stale health",
        )
        return identity

    def issue(self, phase, target):
        need(phase in ("open", "drain", "trial", "recovery") and version(target), "unknown transition")
        need(self.watchdog() and self.pid() is not None, "job absent")
        state = self.io.journal()
        need(state["abi"] == ABI and not state.get("hold"), "unresolved recovery")
        marker = state["pending"]
        if phase in ("open", "drain"):
            need(marker is None and target == state["active"], "cannot admit pending build")
        else:
            need(marker and marker["mode"] == self.approved.mode, "trial lost consent")
            need(
                target == (marker["target"] if phase == "trial" else state["active"]), "wrong recovery target"
            )
        pin = self.io.verified_pin(target)
        need(re.fullmatch("[0-9a-f]{64}", pin), "unknown module pin")
        record = dict(
            abi=ABI,
            manager=OPERATOR,
            mode=self.approved.mode,
            job=self.approved.job,
            epoch=self.approved.epoch,
            nonce=secrets.token_hex(16),
            phase=phase,
            target=target,
            pin=pin,
        )
        if marker:
            record["until"] = int(time.time() * 1000) + 110000
        # Operator compare-and-publish must check the epoch again atomically.
        self.io.publish(record.copy())
        need(self.watchdog(), "withdrawn while publishing")
        return record

    def wait(self, record, old_pid, draining=False):
        end = time.monotonic() + (20 if draining else 75)
        expected = {k: v for k, v in record.items() if k not in ("job", "manager", "until")}
        while time.monotonic() < end:
            need(self.watchdog(), "approval withdrawn")
            pid = self.pid()
            need(pid is not None, "job removed")
            if draining:
                need(pid == old_pid, "drain process changed")
            if pid and (draining or pid != old_pid):
                ack = self.io.acknowledgment()
                if (
                    type(ack) is dict
                    and type(ack.get("pid")) is int
                    and ack["pid"] == pid
                    and all(ack.get(k) == v for k, v in expected.items())
                    and self.pid() == pid
                ):
                    need(self.watchdog(), "approval changed at acknowledgment")
                    return pid, ack.get("quiet") is True
            time.sleep(0.1)
        raise TimeoutError("no matching loader acknowledgment")

    def rotate(self, phase, target, identity):
        old = self.pid()
        record = self.issue(phase, target)
        if old and old == self.pid():
            self.io.retire_current()
        pid, _ = self.wait(record, old)
        need(self.health(pid, target) == identity, "identity changed")
        time.sleep(3)
        need(self.health(pid, target) == identity, "unstable identity")

    def restart(self, expected, target):
        state = self.io.journal()
        phase = "recovery" if target == state["active"] else "trial"
        self.identity = expected
        self.transition = True
        self.rotate(phase, target, expected)

    def reconcile(self):
        # Called under the same operator lock after recovery or commit. Never
        # reopen a trial process, even if its bytes just became committed.
        if not self.transition or not self.watchdog():
            return
        try:
            state = self.io.journal()
            if state.get("hold") or state["pending"] or self.pid() is None:
                self.stop()
                return
            self.rotate("open", state["active"], self.identity)
            self.transition = False
        except Exception:
            if not self.withdrawn:
                self.stop()
            raise

    @contextmanager
    def maintenance(self, pid, active):
        if self.io.preflight() is not True:
            yield False
            return
        self.identity = self.health(pid, active)
        self.transition = True
        try:
            _, quiet = self.wait(self.issue("drain", active), pid, True)
        except Exception:
            if not self.withdrawn:
                self.stop()
            raise
        try:
            yield quiet
        finally:
            self.reconcile()
