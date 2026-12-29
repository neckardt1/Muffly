"""Exercise the merged publisher with real isolated Node workers, no host actions."""

from dataclasses import replace
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time
import threading
import unittest
from unittest.mock import Mock

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent)]
# ruff: noqa: E402
import test_update as base
from release import canonical, digest, CHANGE, FIXED, need
from supervisor import Approval, OPERATOR, PINS, Supervisor, UnsafeStop
from update import write


APPROVED = Approval("enabled", "f" * 32, OPERATOR, *PINS["enabled"])
CANDIDATE = "versions/3-" + base.SHA


class DisposablePort:
    def __init__(self, case):
        self.case = case
        self.root = case.root
        self.lease = APPROVED
        self.child = None
        self.disabled = False
        self.phases = []
        self.current = None
        self.revoke_trial = self.fail_trial = False
        self.journal = case.state
        self.pin = digest(canonical({k: digest((base.SRC / k).read_bytes()) for k in FIXED + CHANGE}))
        write(self.root, "entry", b"fixture entry", os.getgid(), 0o440)
        write(self.root, "job", b"fixture job", os.getgid(), 0o644)
        (self.root / "data").mkdir(mode=0o700)

    def approval(self):
        return self.lease

    def pid(self):
        if self.disabled:
            return None
        return self.child.pid if self.child and self.child.poll() is None else 0

    def verified_pin(self, target):
        need(target in ("runtime", CANDIDATE), "unknown fixture version")
        return self.pin

    def publish(self, record):
        need(
            self.lease == APPROVED and not self.disabled and record["epoch"] == self.lease.epoch,
            "operator veto",
        )
        need(record["job"] == APPROVED.job, "wrong consent pin")
        # Replace only this external digest for the inert test job.
        data = canonical(dict(record, job=digest(b"fixture job")))
        write(self.case.admin, "admission.json", data, os.getgid(), 0o640)
        self.phases.append(record["phase"])
        self.current = record
        if record["phase"] != "drain" and not self.pid():
            self.retire_current()  # Simulated KeepAlive while between workers

    def preflight(self):
        return True

    def acknowledgment(self):
        try:
            return json.loads((self.root / "data/loader-status.json").read_bytes())
        except FileNotFoundError:
            return {}

    def probe(self):
        if self.current["phase"] == "trial" and self.fail_trial:
            return "e" * 64
        return base.PIN

    def close(self):
        if self.child:
            if self.child.poll() is None:
                self.child.terminate()
            try:
                self.child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.child.kill()
                self.child.wait(timeout=2)
            self.child = None

    def retire_current(self):
        need(not self.disabled and self.lease == APPROVED, "disabled")
        self.close()
        self.child = subprocess.Popen(
            ["node", HERE / "fixture.mjs", self.root],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=dict(PATH=os.environ["PATH"], TOKIO_WORKER_THREADS="2"),
        )
        deadline = time.monotonic() + 6
        while self.acknowledgment().get("pid") != self.pid():
            need(self.pid() and time.monotonic() < deadline, "worker startup failure")
            time.sleep(0.025)
        if self.current["phase"] == "trial" and self.revoke_trial:
            self.lease = None
            (self.root / "job").unlink()

    def invalidate(self):
        self.disabled = True
        self.lease = None
        (self.case.admin / "admission.json").unlink(missing_ok=True)

    def unload(self):
        self.close()

    def stopped(self):
        return self.disabled and self.child is None


class TransitionTests(unittest.TestCase):
    def setUp(self):
        self.case = base.Upgrade()
        self.case.setUp()
        self.addCleanup(self.case.tearDown)
        (self.case.runtime / "node_modules").rmdir()
        (self.case.runtime / "node_modules").symlink_to(base.SRC / "node_modules")
        for name in CHANGE:
            shutil.copyfile(base.SRC / name, self.case.runtime / name)
        self.port = DisposablePort(self.case)
        self.addCleanup(self.port.close)
        self.service = Supervisor(self.port, APPROVED)
        self.case.pub.service = self.service
        self.service.issue("open", "runtime")

    def test_busy_preflight_defers_without_interrupting_the_worker(self):
        self.port.preflight = lambda: False
        before = self.port.pid()
        self.assertEqual(self.service.poll(self.case.pub), "deferred")
        self.assertEqual(self.port.pid(), before)
        self.assertEqual(self.port.phases, ["open"])

    def test_interrupted_journal_recovery_reopens_only_committed_version(self):
        self.case.pub.persist(
            dict(self.case.state(), pending=dict(target=CANDIDATE, mode="enabled", health=base.PIN))
        )
        self.assertEqual(self.service.poll(self.case.pub), "rolled back")
        self.assertEqual(self.port.phases, ["open", "recovery", "open"])
        self.assertEqual(self.port.acknowledgment()["target"], "runtime")

    def test_watchdog_runs_without_an_update_poll(self):
        done = threading.Event()
        monitor = threading.Thread(target=self.service.monitor, args=(done,))
        monitor.start()
        try:
            self.port.lease = None
            monitor.join(timeout=5)
            self.assertFalse(monitor.is_alive())
            self.assertTrue(self.port.stopped())
        finally:
            done.set()
            monitor.join(timeout=5)

    def test_commit_and_fresh_open_worker(self):
        before = self.port.pid()
        self.assertEqual(self.service.poll(self.case.pub), "updated")
        self.assertEqual(self.port.phases, ["open", "drain", "trial", "open"])
        self.assertNotEqual(before, self.port.pid())
        self.assertEqual(self.port.acknowledgment()["target"], CANDIDATE)
        self.assertIsNone(self.case.state()["pending"])

    def test_bad_identity_closed_recovery_before_reopening(self):
        self.port.fail_trial = True
        with self.assertRaisesRegex(ValueError, "identity changed"):
            self.service.poll(self.case.pub)
        self.assertEqual(self.port.phases, ["open", "drain", "trial", "recovery", "open"])
        self.assertEqual(self.port.acknowledgment()["target"], "runtime")
        self.assertEqual(self.case.state()["high"], 3)

    def test_withdrawn_during_trial_stops_and_never_rearms(self):
        self.port.revoke_trial = True
        with self.assertRaises(ValueError):
            self.service.poll(self.case.pub)
        self.assertTrue(self.port.stopped())
        self.assertEqual(self.port.phases, ["open", "drain", "trial"])
        self.assertEqual(self.service.poll(self.case.pub), "stopped")
        self.assertFalse((self.case.admin / "admission.json").exists())
        self.assertEqual(self.case.state()["active"], "runtime")

    def test_approval_generation_changed_during_normal_operation(self):
        self.port.lease = replace(APPROVED, epoch="1" * 32)
        self.assertFalse(self.service.watchdog())
        self.assertTrue(self.port.stopped())


class GuardTests(unittest.TestCase):
    def test_reject_replaced_manager_job_or_entry(self):
        for k in ("operator", "job", "entry", "mode", "epoch"):
            with self.assertRaises(ValueError):
                Supervisor(Mock(), replace(APPROVED, **{k: "other"}))
        self.assertTrue(Approval("locked", "1" * 32, OPERATOR, *PINS["locked"]).valid())

    def test_failed_veto_cannot_skip_unload_or_report_success(self):
        port = Mock()
        port.invalidate.side_effect = OSError("storage")
        with self.assertRaises(UnsafeStop):
            Supervisor(port, APPROVED).stop()
        port.unload.assert_called_once()
        port = Mock()
        port.stopped.return_value = False
        with self.assertRaises(UnsafeStop):
            Supervisor(port, APPROVED).stop()

    def test_replayed_acknowledgment_or_pid_is_not_ready(self):
        port = Mock()
        port.approval.return_value = APPROVED
        port.pid.side_effect = [45, None]
        port.acknowledgment.return_value = {"pid": 45, "nonce": "old"}
        with self.assertRaisesRegex(ValueError, "job removed"):
            Supervisor(port, APPROVED).wait({"nonce": "fresh"}, 44)


if __name__ == "__main__":
    unittest.main(verbosity=2)
