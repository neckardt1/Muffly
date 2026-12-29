"""Exercise the real filesystem locks without creating devices or accounts."""
import concurrent.futures
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import json
from pathlib import Path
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


if __name__ == "__main__":
    unittest.main()
