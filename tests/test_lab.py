"""Exercise the real filesystem locks without creating devices or accounts."""
import concurrent.futures
import contextlib
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import io
import json
import os
from pathlib import Path
import pty
import subprocess
import tempfile
import threading
import unittest
from unittest.mock import Mock, patch

loader = SourceFileLoader("lab", str(Path(__file__).with_name("lab")))
lab = module_from_spec(spec_from_loader(loader.name, loader))
loader.exec_module(lab)
OK = dict(pressure=1, idle=85, compressor_mb=5000, ram_mb=16384,
          compression_mbps=0, swap_mbps=0)


class LabTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)

    def test_pressure(self):
        self.assertFalse(lab.busy(OK))
        for reason, overrides in [
            ("cpu", dict(idle=10)), ("memory", dict(pressure=4)),
            ("memory", dict(compressor_mb=7500)), ("swap", dict(swap_mbps=2)),
            ("compression", dict(compression_mbps=10))]:
            self.assertEqual(lab.busy(dict(OK, **overrides)), reason)

    def test_fifo_and_crash(self):
        first, second = self.root / "first", self.root / "second"
        first.mkdir()
        second.mkdir()
        queue = self.root / "queue"
        queue.mkdir()
        (queue / "000.ticket").touch()  # leftover from a crashed process
        started = threading.Event()
        joined = threading.Event()
        order = []

        def busy_probe():
            started.set()
            self.assertTrue(joined.wait(5))
            return dict(OK, idle=0)

        def record(directory, kind, **kwargs):
            if directory == second and kind == "queued":
                joined.set()
            if kind == "admitted":
                order.append(directory)

        with patch.object(lab, "trace", record), concurrent.futures.ThreadPoolExecutor(2) as pool:
            probes = iter([busy_probe, lambda: OK])
            a = pool.submit(lab.admit, self.root, first, lambda: next(probes)(), 0, .01)
            self.assertTrue(started.wait(5))
            b = pool.submit(lab.admit, self.root, second, lambda: OK, 0, .01)
            a.result(timeout=10)
            b.result(timeout=10)
        self.assertEqual(order, [first, second])
        self.assertEqual(list(queue.iterdir()), [])

    def test_interrupted_probe(self):
        with self.assertRaises(KeyboardInterrupt):
            lab.admit(self.root, self.root, Mock(side_effect=KeyboardInterrupt))
        self.assertFalse(list((self.root / "queue").iterdir()))

    def test_independent_resource_leases(self):
        entered = threading.Event()
        release = threading.Event()
        actions = []

        def foreground(args, **kwargs):
            actions.append(args[0])
            if args == ["first"]:
                entered.set()
                self.assertTrue(release.wait(5))
            return 0

        with patch.object(lab, "HOME", self.root), patch.object(subprocess, "call", foreground), \
                concurrent.futures.ThreadPoolExecutor(3) as pool:
            first = pool.submit(lab.run, self.root, {}, "phone", ["first"])
            self.assertTrue(entered.wait(5))
            second = pool.submit(lab.run, self.root, {}, "phone", ["second"])
            gui = pool.submit(lab.run, self.root, {}, "gui", ["screen"])
            self.assertEqual(gui.result(timeout=5), 0)
            self.assertFalse(second.done())
            release.set()
            first.result(timeout=5)
            second.result(timeout=5)
        self.assertEqual(actions, ["first", "screen", "second"])

    def test_no_canary_without_key(self):
        with patch.dict(lab.os.environ, {}, clear=True), patch.object(subprocess, "call") as call:
            with self.assertRaisesRegex(SystemExit, "unverified"):
                lab.run(self.root, {}, "canary", [])
            call.assert_not_called()

    def test_cleanup(self):
        state = dict(id="one", udid="sim1")
        build = self.root / "DerivedData"
        build.mkdir()
        other = self.root / "other"
        other.mkdir()
        devices = [dict(name="audit", udid="sim1"), dict(name="other", udid="sim2")]
        with patch.object(lab, "output", lambda *args: json.dumps({"devices": {"ios": devices}})), \
                patch.object(subprocess, "run") as run:
            with self.assertRaises(SystemExit):
                lab.cleanup(self.root, state, True)
            run.assert_not_called()
            self.assertTrue(build.exists())
            devices[0]["name"] = "MufflyLab-one"
            lab.cleanup(self.root, state, True)
            run.assert_called_once_with(["xcrun", "simctl", "delete", "sim1"], check=True)
            self.assertFalse(build.exists())
            self.assertTrue(other.exists())


class OfferTests(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.home = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.session = dict(id="one", udid="sim1", thread="owner")
        self.device = dict(name="MufflyLab-one", udid="sim1", state="Booted")
        stack.enter_context(patch.object(lab, "HOME", self.home))
        stack.enter_context(patch.dict(lab.os.environ, CODEX_THREAD_ID="owner"))
        stack.enter_context(patch.object(lab.sys, "stdin", Mock(isatty=lambda: True)))
        self.devices = [self.device]
        self.idle = 600_000_000_000
        self.title = 'Session "5"'
        self.notifications = []
        self.notification_error = None

        def probe(args, **kwargs):
            if args[0] == "/usr/sbin/ioreg":
                return f'  "HIDIdleTime" = {self.idle}\n'
            if args[0] == "/usr/bin/osascript":
                self.assertEqual(args, ["/usr/bin/osascript", "-", self.title])
                self.assertNotIn(self.title, kwargs["input"])
                self.assertIn("display notification", kwargs["input"])
                self.assertNotIn("activate", kwargs["input"])
                self.notifications.append(self.title)
                if self.notification_error:
                    raise self.notification_error
                return ""
            self.assertEqual(args, ["xcrun", "simctl", "list", "devices", "-j"])
            return json.dumps({"devices": {"ios": self.devices}})
        self.probe = stack.enter_context(patch.object(subprocess, "check_output", side_effect=probe))

    def offer(self, reply=None, clock=lambda: 0):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            lab.offer(self.session, self.title, clock=clock, reply=reply or self.fail)
        return [json.loads(line) for line in output.getvalue().splitlines()]

    def test_skip_without_matching_session(self):
        with patch.dict(self.session, thread="other"):
            self.assertEqual(self.offer()[0]["offer"], "skipped")
        with patch.dict(self.session, udid=None):
            self.assertEqual(self.offer()[0]["offer"], "skipped")
        with patch.object(lab.sys, "stdin", io.StringIO()):
            self.assertEqual(self.offer()[0]["offer"], "skipped")
        self.probe.assert_not_called()
        for change in [dict(state="Shutdown"), dict(name="other"), dict(udid="other")]:
            with patch.dict(self.device, **change):
                self.assertEqual(self.offer()[0]["offer"], "skipped")
        self.devices.append(dict(self.device, udid="other"))
        self.assertEqual(self.offer()[0]["offer"], "skipped")

    def test_idle_boundary_and_unavailable_probe(self):
        for self.idle in (600_000_000_001, 900_000_000_000, "unknown"):
            self.assertEqual(self.offer()[0]["offer"], "skipped")
        self.probe.side_effect = subprocess.TimeoutExpired("simctl", 5)
        self.assertEqual(self.offer()[0]["offer"], "skipped")
        self.assertFalse(self.notifications)

    def test_deadline_includes_setup_and_ignores_incidental_input(self):
        for answer in (None, "", "done", "click", "engaged"):
            clock = Mock(side_effect=[10, 15, 25 if answer == "click" else 310])
            self.probe.reset_mock()

            def wait(timeout):
                self.assertEqual(timeout, 295)
                self.idle = 0  # unrelated input cannot renew the lease
                return answer

            start, end = self.offer(wait, clock)
            self.assertEqual(self.probe.call_count, 3)  # device list, idle, notification
            self.assertEqual(start, dict(offer="pending", notification="requested", thread="owner",
                                         device="MufflyLab-one", udid="sim1"))
            self.assertEqual(end["offer"], "released")
            self.assertFalse((self.home / "gui.lock").exists())

    def test_terminal_protocol(self):
        master, slave = pty.openpty()
        with os.fdopen(master, "wb", buffering=0) as terminal, os.fdopen(slave) as reader, \
                patch.object(lab.sys, "stdin", reader):
            self.assertIsNone(lab.offer_reply(0))
            for command in ("engaged", "done"):
                terminal.write((command + "\n").encode())
                self.assertEqual(lab.offer_reply(1), command)

    def test_only_acceptance_acquires_gui(self):
        with lab.lock(self.home / "offer.lock"):
            self.assertEqual(self.offer()[0]["reason"], "another offer active")
        self.probe.assert_not_called()
        now = [0]

        def respond(timeout):
            self.assertEqual(self.offer()[0]["reason"], "another offer active")
            with lab.lock(self.home / "gui.lock", wait=False) as gui:
                self.assertEqual(bool(gui), timeout is not None)
            if timeout is not None:
                now[0] += 299
                return "engaged"
            now[0] += 400
            return "done"

        events = self.offer(respond, lambda: now[0])
        self.assertEqual([e["offer"] for e in events], ["pending", "engaged", "released"])
        self.assertTrue(events[1]["gui"])
        self.assertEqual(self.notifications, [self.title])

    def test_notification_failure_still_allows_chat_acceptance(self):
        self.notification_error = subprocess.TimeoutExpired("osascript", 2)
        events = self.offer(Mock(side_effect=["engaged", "done"]))
        self.assertEqual(events[0]["notification"], "unavailable")
        self.assertEqual(events[1], dict(offer="engaged", gui=True))

    def test_busy_gui_and_changed_device(self):
        with lab.lock(self.home / "gui.lock"):
            events = self.offer(Mock(side_effect=["engaged", "done"]))
            self.assertEqual(events[0]["notification"], "requested")
            self.assertEqual(events[1], dict(offer="engaged", gui=False))

        self.title = ""  # chat only

        def accept(timeout):
            self.device["udid"] = "other"
            return "engaged"

        start, end = self.offer(accept)
        self.assertEqual(start["notification"], "unavailable")
        self.assertEqual(end["offer"], "released")
        self.assertEqual(len(self.notifications), 1)

    def test_interrupted_offer_releases_both_leases(self):
        with self.assertRaises(KeyboardInterrupt):
            self.offer(Mock(side_effect=["engaged", KeyboardInterrupt]))
        for name in ("offer.lock", "gui.lock"):
            with lab.lock(self.home / name, wait=False) as lease:
                self.assertIsNotNone(lease)


if __name__ == "__main__":
    unittest.main()
