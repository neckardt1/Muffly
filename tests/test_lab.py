"""Exercise the real filesystem locks without creating devices or accounts."""
import concurrent.futures
import contextlib
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import io
import json
import os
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
        self.root = Path(folder.name).resolve()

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
        devices = [dict(name="audit", udid="sim1", state="Shutdown"), dict(name="other", udid="sim2")]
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

    def test_park_replay_and_nonblocking_release(self):
        state = dict(id="one", udid="sim1")
        app = self.root / "DerivedData/Build/Products/Debug-iphonesimulator/Muffly.app"
        app.mkdir(parents=True)
        (app / "binary").write_text("original")
        calls = []

        def run(args, **kw):
            calls.append(args)
            if args[0] == "/bin/cp":
                lab.shutil.copytree(args[2], args[3])
            return subprocess.CompletedProcess(args, 0, "/installed/Muffly.app")

        def signature(path):
            return "original" if str(path).startswith("/installed/") else (path / "binary").read_text()

        with patch.object(lab, "device_state", return_value="Booted"), \
                patch.object(lab, "output", return_value="") as output, \
                patch.object(lab, "signature", signature), patch.object(subprocess, "run", run), \
                contextlib.redirect_stdout(io.StringIO()):
            lab.park(self.root, state, "review")
            self.assertIn(["xcrun", "simctl", "shutdown", "sim1"], calls)
            self.assertTrue(app.exists())
            lab.stage(self.root, state, "review")
            self.assertEqual(sum(c[0] == "/bin/cp" for c in calls), 1)
            (app / "binary").write_text("next iteration")
            lab.replay(self.root, state, None)
            self.assertFalse(any("install" in c or "bootstatus" in c for c in calls))
            self.assertEqual(output.call_args.args[-2:], ("-SamplePreview", "-SampleReview"))
            (self.root / "Replay.app/binary").write_text("changed")
            with self.assertRaises(SystemExit):
                lab.replay(self.root, state, None)
        with lab.lock(self.root / "owner.lock"):
            with lab.lock(self.root / "owner.lock", wait=False) as lease:
                self.assertIsNone(lease)

    def test_cold_replay_checks_install(self):
        state = dict(id="one", udid="sim1", replay=dict(cdhash="app", recipe="home"))
        missing = subprocess.CompletedProcess([], 1, "")
        found = subprocess.CompletedProcess([], 0, "/installed/Muffly.app")
        with patch.object(lab, "device_state", return_value="Shutdown"), \
                patch.object(lab, "signature", side_effect=["app", "different"]), \
                patch.object(lab, "output") as launch, \
                patch.object(subprocess, "run", side_effect=[None, missing, None, found]) as run:
            with self.assertRaises(SystemExit):
                lab.replay(self.root, state, None)
            self.assertEqual([call.args[0][2] for call in run.call_args_list],
                             ["bootstatus", "get_app_container", "install", "get_app_container"])
            launch.assert_not_called()

    def test_old_or_ambiguous_is_never_enough(self):
        sid = "a" * 32
        directory = self.root / sid
        directory.mkdir()
        record = dict(id=sid, tree="owner", udid="sim1", parked=dict(at=1, head="head", clean=True))
        lab.save(directory / "session.json", record)
        with contextlib.redirect_stdout(io.StringIO()) as captured:
            lab.sweep(self.root)
        self.assertTrue(json.loads(captured.getvalue())["review"])
        self.assertTrue((directory / "session.json").exists())
        devices = [dict(udid="sim1", name="MufflyLab-" + sid, state="Booted")]
        with patch.object(lab, "output", side_effect=lambda *args:
                          "head" if args[0:2] == ("git", "rev-parse") else
                          "" if args[0] == "git" else json.dumps({"devices": {"ios": devices}})), \
                patch.object(subprocess, "run") as run:
            for args in ([sid, "abandon"], ["another", "abandon"], [sid, "short"]):
                with self.assertRaises(SystemExit):
                    lab.prune(directory, record, args)
            devices[0]["state"] = "Shutdown"
            devices.append(dict(devices[0], udid="sim2"))
            with self.assertRaises(SystemExit):
                lab.prune(directory, record, [sid, "abandon"])
            run.assert_not_called()
            devices.pop()
            lab.prune(directory, record, [sid, "abandon"])
            run.assert_called_once_with(["xcrun", "simctl", "delete", "sim1"], check=True)
            self.assertNotIn("parked", json.loads((directory / "session.json").read_text()))

    def test_parked_worktree_needs_explicit_proof(self):
        # Real linked worktree and CLI with disposable state. No simulator or live lab.
        home = self.root.resolve()
        tree = home / "tree"
        env = dict(PATH=os.environ["PATH"], HOME=str(home), GIT_CONFIG_NOSYSTEM="1")
        exe = Path(__file__).resolve().with_name("lab")

        def git(*args):
            return subprocess.check_output(["git", "-c", "user.name=Test", "-c",
                                            "user.email=lab@example.invalid", *args],
                                           cwd=home, env=env, text=True).strip()

        def cli(*args, ok=True):
            proc = subprocess.run([exe, *args], env=env, cwd=tree, text=True, capture_output=True, timeout=5)
            self.assertEqual(proc.returncode == 0, ok, proc.stderr)
            return proc.stdout

        git("init", "-q")
        git("commit", "-qm", "base", "--allow-empty")
        base = git("rev-parse", "HEAD")
        git("update-ref", "refs/remotes/origin/main", base)
        git("worktree", "add", "--detach", "-q", str(tree))
        (tree / "apps/ios/Muffly.xcodeproj").mkdir(parents=True)
        (tree / "feature").write_text("tested")
        git("-C", str(tree), "add", "feature")
        git("-C", str(tree), "commit", "-qm", "tested")
        gitdir = Path(git("-C", str(tree), "rev-parse", "--absolute-git-dir"))
        head = git("-C", str(tree), "rev-parse", "HEAD")
        sid = "b" * 32
        directory = home / "Library/Application Support/MufflyLab" / sid
        build = directory / "DerivedData"
        build.mkdir(parents=True)
        (build / "incremental").touch()
        (directory / "evidence").touch()
        lab.save(directory / "session.json", dict(id=sid, tree=str(tree), build=str(build), head=head))
        lab.save(gitdir / "muffly-lab", sid)
        cli("prune", sid, "abandon", ok=False)
        self.assertIn("parked", json.loads(cli("finish", "--discard-build")))
        cli("prune", sid, head, ok=False)  # unmerged
        cli("prune", sid, base, ok=False)  # different tree
        cli("sim", ok=False)
        dirty = tree / "draft"
        dirty.touch()
        cli("prune", sid, "abandon", ok=False)
        dirty.unlink()
        (directory / "Replay.app").symlink_to(tree, target_is_directory=True)
        cli("prune", sid, "abandon", ok=False)
        (directory / "Replay.app").unlink()
        with lab.lock(directory.parent / (lab.hashlib.sha256(str(gitdir).encode()).hexdigest() + ".lock")):
            cli("prune", sid, "abandon", ok=False)
        self.assertTrue((build / "incremental").exists())
        unrelated = git("commit-tree", head + "^{tree}", "-m", "same files, different base")
        git("update-ref", "refs/remotes/origin/main", unrelated)
        cli("prune", sid, unrelated, ok=False)
        merged = git("commit-tree", head + "^{tree}", "-p", base, "-m", "rebase-merged")
        git("update-ref", "refs/remotes/origin/main", merged)
        cli("prune", sid, merged)
        self.assertFalse(build.exists())
        self.assertTrue((directory / "evidence").exists())
        self.assertTrue((tree / "feature").exists())
        self.assertFalse((gitdir / "muffly-lab").exists())
        self.assertEqual(cli("sweep"), "")


if __name__ == "__main__":
    unittest.main()
