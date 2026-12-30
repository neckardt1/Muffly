"""Temporary code, state and launch adapter only. No production paths or privileges."""

import json
import os
from pathlib import Path
from contextlib import nullcontext
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
# Imports follow the fixed directory above because deployment uses isolated Python.
# ruff: noqa: E402
from release import BASE, FIXED, CHANGE, NATIVE, MAX, REPO_ID, build, decode, canonical, digest
from update import JOURNAL, Publisher, initial
from gate import choose
from manager import operate, summary
from host import Service as LaunchService
from unittest.mock import Mock
import fcntl
from verify import certificate, evidence, FLOW, URL, REF, REVIEW_NAME, fetch
from unittest.mock import patch

SRC = HERE.parent / "lighting-mini"
SHA = "a" * 40
HEAD = "b" * 40
MERGE = "c" * 40
PIN = "0" * 64


class Crash(BaseException):
    pass


class Service:
    def __init__(self, root):
        self.root = root
        self.events = []
        self.running = 17
        self.mode = "locked"
        self.fail = self.crash = False
        self.state = root / "private"
        self.state.mkdir()
        (self.state / "grants").write_text("synthetic pair")

    def consent(self):
        return self.mode

    def maintenance(self, pid, active):
        return nullcontext(True)

    def pid(self):
        return self.running

    def health(self, pid, target):
        if pid != self.pid():
            raise RuntimeError("unexpected process")
        return PIN

    def restart(self, health, target):
        assert self.running and health == PIN
        self.events.append(os.readlink(self.root / "app"))
        self.running += 1
        if self.fail or self.crash:
            # A client saved a newer draft during the probation period.
            (self.state / "accepted").write_text("latest")
            if self.crash:
                raise Crash()
            self.fail = False
            raise RuntimeError("probe failed")


class Upgrade(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.admin = self.root / "only-updater"
        self.admin.mkdir()
        (self.admin / "trial.lock").touch()
        self.runtime = self.root / "runtime"
        self.runtime.mkdir()
        for name in FIXED:
            shutil.copyfile(SRC / name, self.runtime / name)
        for name in ("node_modules", ".local"):
            (self.runtime / name).mkdir()
        (self.root / "versions").mkdir()
        (self.root / "app").symlink_to("runtime")
        self.service = Service(self.root)
        self.raw = build(SRC, SHA, 3, 21)
        self.pub = Publisher(self.root, self.admin, self.service, lambda floor, last: self.raw, os.getgid())
        self.pub.persist(initial())

    def tearDown(self):
        for path, dirs, files in os.walk(self.root):
            os.chmod(path, 0o700)
        self.tmp.cleanup()

    def state(self):
        return json.loads((self.admin / JOURNAL).read_bytes())

    def test_process_death_drops_trial_and_reboot_ignores_pending_link(self):
        target = "versions/3-" + SHA
        self.pub.persist(dict(initial(), pending=dict(target=target, health=PIN, mode="locked")))
        (self.root / "app").unlink()
        (self.root / "app").symlink_to(target)
        self.assertEqual(choose(self.admin), "runtime")
        code = "import sys,fcntl;f=open(sys.argv[1],'r+b');fcntl.lockf(f,fcntl.LOCK_EX);print('ready',flush=True);sys.stdin.read()"
        with subprocess.Popen(
            [sys.executable, "-IS", "-c", code, self.admin / "trial.lock"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
        ) as publisher:
            try:
                self.assertEqual(publisher.stdout.readline(), b"ready\n")
                self.assertEqual(choose(self.admin), target)
            finally:
                publisher.kill()
                publisher.wait(timeout=5)
        self.assertEqual(choose(self.admin), "runtime")
        self.assertEqual(self.pub.run(), "rolled back")
        self.assertEqual(self.service.events, ["runtime"])

    def test_publisher_dies_while_launcher_reads_pending(self):
        target = "versions/3-" + SHA
        previous = "versions/2-" + HEAD
        code = "import sys,fcntl;f=open(sys.argv[1],'r+b');fcntl.lockf(f,fcntl.LOCK_EX);print('ready',flush=True);sys.stdin.read()"
        real_read = Path.read_bytes
        for receipt in ("runtime", previous):
            with (
                self.subTest(receipt=receipt),
                subprocess.Popen(
                    [sys.executable, "-IS", "-c", code, self.admin / "trial.lock"],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                ) as publisher,
            ):
                self.pub.persist(
                    dict(initial(), active=previous, pending=dict(target=target, health=PIN, mode="locked"))
                )
                reads = []

                def interrupted_read(path, reads=reads, receipt=receipt, publisher=publisher):
                    raw = real_read(path)
                    if path == self.admin / JOURNAL:
                        reads.append(raw)
                        if len(reads) == 1:
                            if receipt != previous:
                                self.pub.persist(initial())
                            publisher.kill()
                            publisher.wait(timeout=5)
                    return raw

                try:
                    self.assertEqual(publisher.stdout.readline(), b"ready\n")
                    with patch.object(Path, "read_bytes", interrupted_read):
                        self.assertEqual(choose(self.admin), receipt)
                    self.assertEqual(len(reads), 2)
                finally:
                    if publisher.poll() is None:
                        publisher.kill()
                        publisher.wait(timeout=5)

    def test_operator_status_never_reports_candidate_as_committed_or_private_errors(self):
        self.assertIn("unavailable", summary(self.admin, BASE))
        self.service.fail = True
        with self.assertRaises(RuntimeError):
            self.pub.run()
        record = self.admin / "last-poll.json"
        self.assertEqual(record.stat().st_mode & 0o777, 0o600)
        self.assertEqual(set(json.loads(record.read_bytes())), {"started", "result"})
        with patch("builtins.print") as display:
            operate(self.admin, ["status"], lambda _: None, BASE)
        message = display.call_args.args[0]
        self.assertIn(BASE, message)
        self.assertIn("failed", message)
        self.assertNotIn(SHA, message)
        self.assertNotIn("probe failed", message)
        self.assertNotIn(PIN, message)
        self.pub.persist(dict(self.state(), hold=True))
        self.pub.run()
        self.assertIn("hold True", summary(self.admin, BASE))
        record.write_bytes(canonical(dict(started=0, result="sensitive text")))
        self.assertIn("unavailable", summary(self.admin, BASE))

    def test_interrupted_poll_then_recovery_despite_status_write_failure(self):
        self.service.crash = True
        with self.assertRaises(Crash):
            self.pub.run()
        message = summary(self.admin, BASE)
        self.assertIn("trial pending True", message)
        self.assertIn("incomplete", message)
        self.service.crash = False
        from update import write

        def fault(directory, name, *args):
            if name == "last-poll.json":
                raise OSError("disk full")
            return write(directory, name, *args)

        with patch("update.write", side_effect=fault):
            self.assertEqual(self.pub.run(), "rolled back")
        self.assertIsNone(self.state()["pending"])

    def test_operator_serializes_stop_and_rejects_uncommitted_enrollment(self):
        with (self.admin / "update.lock").open("a") as locked:
            fcntl.flock(locked, fcntl.LOCK_EX)
            with self.assertRaises(BlockingIOError):
                self.pub.run()

        def stop(args):
            with self.assertRaises(BlockingIOError):
                self.pub.run()
            self.service.running = None

        self.pub.persist(dict(initial(), pending=dict(target="versions/3-" + SHA, health=PIN, mode="locked")))
        with self.assertRaises(SystemExit):
            operate(self.admin, ["enroll"], lambda _: self.fail())
        operate(self.admin, ["stop"], stop)
        self.assertEqual(self.pub.run(), "rolled back")
        self.assertEqual(self.service.events, [])

    def test_launch_job_requires_both_absences(self):
        classify = LaunchService.classify
        missing = subprocess.CompletedProcess([], 113)
        self.assertIsNone(classify(False, missing))
        for installed, rc in [(True, 113), (False, 0), (False, 1), (True, 1)]:
            with self.assertRaises(ValueError):
                classify(installed, subprocess.CompletedProcess([], rc, b""))
        for output, expected in [
            (b"state = spawn scheduled\npid = 57", 0),
            (b"state = running", 0),
            (b"state = running\n\tpid = 46\n", 46),
        ]:
            self.assertEqual(classify(True, subprocess.CompletedProcess([], 0, output)), expected)

    def test_legacy_receipt_cannot_select_or_publish_into_manual_channel(self):
        legacy = initial()
        del legacy["abi"]
        self.pub.persist(legacy)
        with self.assertRaises(ValueError):
            self.pub.run()
        with self.assertRaises(ValueError):
            choose(self.admin)
        self.assertEqual(self.service.events, [])

    def test_identical_launcher_cannot_mask_wrong_service_or_stale_process(self):
        service = LaunchService()
        service.pid = Mock(return_value=38)
        service.readiness = Mock(return_value=("versions/8-" + SHA, PIN))
        with self.assertRaises(ValueError):
            service.health(38, "runtime")
        service.readiness = Mock(return_value=("runtime", PIN))
        service.pid = Mock(side_effect=[38, 39])
        with self.assertRaises(ValueError):
            service.health(38, "runtime")

    def test_missing_or_changed_consent_and_active_jobs(self):
        self.service.mode = "unknown"
        with self.assertRaises(ValueError):
            self.pub.run()
        self.service.mode = "enabled"
        with patch.object(self.service, "maintenance", return_value=nullcontext(False)):
            self.assertEqual(self.pub.run(), "deferred")
        self.assertEqual(self.state(), initial())
        self.assertEqual(self.service.events, [])
        with patch.object(self.service, "consent", side_effect=["enabled", "locked"]):
            with self.assertRaises(ValueError):
                self.pub.run()
        self.assertIsNone(self.state()["pending"])
        self.assertEqual(self.service.events, [])

    def test_mode_change_during_activation_cannot_rearm(self):
        def revoke(*args):
            self.service.mode = "locked"

        self.service.mode = "enabled"
        with patch.object(self.service, "restart", side_effect=revoke) as start:
            with self.assertRaises(ValueError):
                self.pub.run()
            self.assertEqual(start.call_count, 1)
        self.assertEqual(self.service.mode, "locked")
        self.assertTrue(self.state()["hold"])
        self.assertEqual(self.state()["active"], "runtime")

    def test_launch_backoff_then_boot_verifies_old_version(self):
        service = LaunchService.__new__(LaunchService)
        service.pid = Mock(side_effect=[0, 0, 40, 0, 41])
        service.signal = Mock()
        service.health = Mock(return_value=PIN)
        with patch("host.time.sleep"):
            service.restart(PIN, "runtime")
        service.signal.assert_called_once()
        self.assertEqual(service.health.call_count, 2)
        service.health.assert_called_with(41, "runtime")
        service.pid = Mock(return_value=None)
        with self.assertRaises(ValueError):
            service.restart(PIN, "runtime")
        service.signal.assert_called_once()

    def test_interrupted_boot_in_backoff_cannot_clear_receipt_without_verification(self):
        self.service.running = 0
        self.assertEqual(self.pub.run(), "waiting for launchd")
        self.pub.persist(dict(initial(), pending=dict(target="versions/3-" + SHA, health=PIN, mode="locked")))
        with patch.object(self.service, "restart", side_effect=RuntimeError("backoff")) as start:
            with self.assertRaises(RuntimeError):
                self.pub.run()
            start.assert_called_once_with(PIN, "runtime")
        self.assertTrue(self.state()["hold"])
        self.assertEqual(choose(self.admin), "runtime")

    def test_switch_and_disallow_replay(self):
        self.assertEqual(self.pub.run(), "updated")
        self.assertEqual(self.state()["high"], 3)
        self.assertEqual(self.state()["previous"], "runtime")
        self.assertIn(SHA, summary(self.admin, BASE))
        for key in FIXED + CHANGE:
            self.assertEqual((self.root / "app" / key).read_bytes(), (SRC / key).read_bytes())
            self.assertEqual((self.root / "app" / key).stat().st_mode & 0o777, 0o440)
        self.assertEqual((self.service.state / "grants").read_text(), "synthetic pair")
        for serial in [2, 3]:
            self.raw = build(SRC, HEAD, serial, 22)
            with self.assertRaises(ValueError):
                self.pub.run()
        self.assertEqual(len(self.service.events), 1)

    def test_no_restart_when_stopped_or_busy(self):
        self.service.running = None
        self.pub.fetch = lambda *_: self.fail("stopped service fetched a release")
        self.assertEqual(self.pub.run(), "stopped")
        self.service.running = 18

        def stop(*args):
            self.service.running = None
            return self.raw

        self.pub.fetch = stop
        with self.assertRaises(RuntimeError):
            self.pub.run()
        self.assertEqual(self.service.events, [])

    def test_rollback_preserves_accepted_writes(self):
        self.service.fail = True
        with self.assertRaises(RuntimeError):
            self.pub.run()
        self.assertEqual(self.service.events, ["versions/3-" + SHA, "runtime"])
        self.assertIsNone(self.state()["pending"])
        self.assertEqual((self.service.state / "accepted").read_text(), "latest")
        self.assertEqual((self.service.state / "grants").read_text(), "synthetic pair")
        with self.assertRaises(ValueError):
            self.pub.run()

    def test_failed_rollback_is_held_without_more_restarts(self):
        with patch.object(self.service, "restart", side_effect=RuntimeError("service unhealthy")) as restart:
            with self.assertRaises(RuntimeError):
                self.pub.run()
            self.assertEqual(self.pub.run(), "held for local review")
            self.assertEqual(restart.call_count, 2)
            self.assertEqual(os.readlink(self.root / "app"), "runtime")

    def test_exit_during_health_then_operator_stop(self):
        self.service.crash = True
        with self.assertRaises(Crash):
            self.pub.run()
        self.assertIsNotNone(self.state()["pending"])
        self.service.running = None
        self.assertEqual(self.pub.run(), "rolled back")
        self.assertEqual(len(self.service.events), 1)
        self.assertEqual(os.readlink(self.root / "app"), "runtime")
        self.assertEqual((self.service.state / "accepted").read_text(), "latest")

    def test_interrupt_before_switch_or_before_commit(self):
        for i in range(2):
            self.raw = build(SRC, [HEAD, SHA][i], i + 4, 22 + i)
            if not i:
                fault = patch.object(self.pub, "select", side_effect=Crash)
            else:
                persist = self.pub.persist

                def save(record, persist=persist):
                    if record["pending"] is None:
                        raise Crash()
                    persist(record)

                fault = patch.object(self.pub, "persist", side_effect=save)
            with fault, self.assertRaises(Crash):
                self.pub.run()
            self.assertEqual(self.pub.run(), "rolled back")
            self.assertEqual(os.readlink(self.root / "app"), "runtime")
            self.assertEqual(self.state()["high"], i + 4)

    def test_bad_layer_never_reaches_publisher(self):
        o = decode(self.raw)
        variants = [self.raw + b" ", b"x" * (MAX + 1), b'{"run":2,' + self.raw[1:]]
        for name in ("../x", "/tmp/x", "node_modules", "serve.js", "A.js"):
            variants.append(canonical({**o, "files": {**o["files"], name: "no"}}))
        for key, v in (("abi", "arm64"), ("serial", True), ("run", -1), ("sha", "../" * 12), ("repo", 9)):
            variants.append(canonical({**o, key: v}))
        for value in ("\0", "x" * 99000, {"symlink": "../../"}, None):
            variants.append(canonical({**o, "files": {**o["files"], CHANGE[0]: value}}))
        for raw in variants:
            self.raw = raw
            with self.assertRaises(ValueError):
                self.pub.run()
        self.assertEqual(self.state(), initial())
        self.assertEqual(self.service.events, [])

    def test_build_rejects_lock_schema_native_changes_and_links(self):
        src = self.root / "src"
        (src / "native").mkdir(parents=True)
        for name in FIXED + CHANGE + NATIVE:
            shutil.copyfile(SRC / name, src / name)
        for name in FIXED + NATIVE:
            (src / name).write_text("other")
            with self.assertRaises(ValueError):
                build(src, SHA, 3, 21)
            shutil.copyfile(SRC / name, src / name)
        for extra in ("controlled.mjs", "manage.py", "consent.plist", "helper.node", "native/unreviewed.sh"):
            (src / extra).write_text("untrusted")
            with self.assertRaises(ValueError):
                build(src, SHA, 3, 21)
            (src / extra).unlink()
        (src / CHANGE[0]).unlink()
        (src / CHANGE[0]).symlink_to(SRC / CHANGE[0])
        with self.assertRaises(ValueError):
            build(src, SHA, 3, 21)

    def test_selected_manual_build_retains_accepted_receipt_grant_and_consent_after_rollback(self):
        # Two real staged module sets, sharing only synthetic private state.
        # The simulated launch mechanism has no access to launchd or Matter.
        (self.runtime / "node_modules").rmdir()
        (self.runtime / "node_modules").symlink_to(SRC / "node_modules")
        for key in CHANGE:
            shutil.copyfile(SRC / key, self.runtime / key)
        mode = self.admin / "synthetic-consent"
        mode.write_bytes(b"approved fixture")
        self.service.consent = lambda: "enabled" if mode.read_bytes() == b"approved fixture" else "locked"

        def layer(sha, serial, name):
            src = self.root / name
            (src / "native").mkdir(parents=True)
            for key in FIXED + CHANGE + NATIVE:
                shutil.copyfile(SRC / key, src / key)
            with (src / "observations.js").open("a") as script:
                script.write("\nexport const auditBuild = " + json.dumps(name) + ";\n")
            return build(src, sha, serial, 21)

        phases = iter([("first", "stable"), ("trial", "candidate"), ("rollback", "stable")])
        saved = {}

        def restart(health, target):
            self.assertEqual(os.readlink(self.root / "app"), target)
            phase, tag = next(phases)
            self.assertEqual(self.service.consent(), "enabled")
            subprocess.run(["node", HERE / "test_manual.mjs", self.root, phase, tag], check=True, timeout=20)
            self.service.running += 1
            directory = self.service.state / "lighting"
            grants = (directory / "peers.json").read_bytes()
            if phase == "first":
                saved["peers"] = grants
                return
            self.assertEqual(grants, saved["peers"])
            receipt = (directory / "schedule.json").read_bytes()
            if phase == "trial":
                saved["checkpoint"] = receipt
                raise RuntimeError("simulated failed health after acknowledged edit")
            self.assertEqual(saved["checkpoint"], receipt)

        self.service.restart = restart
        self.raw = layer(SHA, 3, "stable")
        self.assertEqual(self.pub.run(), "updated")
        self.raw = layer(HEAD, 4, "candidate")
        with self.assertRaisesRegex(RuntimeError, "simulated failed health"):
            self.pub.run()
        self.assertEqual(self.state()["active"], "versions/3-" + SHA)
        self.assertFalse(self.state().get("hold"))
        self.assertEqual(self.state()["high"], 4)
        self.assertEqual(mode.read_bytes(), b"approved fixture")

    @unittest.skipUnless(sys.platform=="darwin","Darwin link modes")
    def test_staged_links_readable_under_umask_077(self):
        old=os.umask(0o077)
        try:
            target=self.pub.stage(decode(self.raw))
            self.pub.select(target)
        finally:os.umask(old)
        import stat
        for path in (self.root/"app",self.root/target/"node_modules",self.root/target/".local"):
            self.assertEqual(stat.S_IMODE(path.lstat().st_mode),0o550)
            self.assertEqual(path.lstat().st_gid,os.getegid())
        self.assertEqual(os.readlink(self.root/"app"),target)
        self.assertEqual(os.readlink(self.root/target/"node_modules"),str(self.root/"runtime/node_modules"))
    def test_staging_rejects_host_schema_drift_and_unsafe_orphans(self):
        (self.runtime / "actions.js").write_text("changed schema")
        with self.assertRaises(ValueError):
            self.pub.run()
        shutil.copyfile(SRC / "actions.js", self.runtime / "actions.js")
        target = self.pub.stage(decode(self.raw))
        self.assertEqual(self.pub.stage(decode(self.raw)), target)
        path = self.root / target / "observations.js"
        os.chmod(path, 0o640)
        path.write_text("altered orphan")
        os.chmod(path, 0o440)
        with self.assertRaises(ValueError):
            self.pub.run()
        self.assertEqual(self.state(), initial())

    def test_real_pack_entrypoint(self):
        env = dict(os.environ, GITHUB_RUN_ID="21", GITHUB_RUN_NUMBER="3", GITHUB_SHA=SHA)
        subprocess.run([sys.executable, "-IS", HERE / "release.py"], cwd=self.root, check=True, env=env)
        self.assertEqual((self.root / "lighting.json").read_bytes(), self.raw)


def facts():
    repo = {"id": REPO_ID}
    tree = {"tree": {"sha": HEAD}, "parents": [{"sha": BASE}]}
    return {
        "actions/runs/21": dict(
            repository=repo,
            head_repository=repo,
            path=FLOW,
            event="push",
            head_branch="main",
            head_sha=SHA,
            run_number=3,
            run_attempt=1,
            status="completed",
            conclusion="success",
        ),
        f"compare/{BASE}...{SHA}?per_page=1": dict(status="ahead", merge_base_commit={"sha": BASE}),
        f"compare/{SHA}...main?per_page=1": dict(status="identical", merge_base_commit={"sha": SHA}),
        f"commits/{SHA}/pulls": [
            dict(
                merged_at="ok",
                merge_commit_sha=SHA,
                number=8,
                user=dict(id=111),
                head=dict(sha=HEAD, repo=repo),
                base=dict(ref="main", repo=repo),
            )
        ],
        "pulls/8/reviews?per_page=100": [dict(user=dict(id=222), state="APPROVED", commit_id=HEAD)],
        "git/commits/" + SHA: tree,
        "git/commits/" + HEAD: tree,
        "git/commits/" + MERGE: {**tree, "parents": [{"sha": BASE}, {"sha": HEAD}]},
        f"actions/workflows/ci.yml/runs?event=pull_request&head_sha={HEAD}&per_page=1": dict(
            workflow_runs=[
                dict(
                    id=7,
                    path=".github/workflows/ci.yml",
                    head_repository=repo,
                    event="pull_request",
                    head_sha=HEAD,
                    status="completed",
                    conclusion="success",
                )
            ]
        ),
        "actions/runs/7/jobs": dict(
            jobs=[
                dict(
                    name="Typecheck, test, and build",
                    conclusion="success",
                    steps=[dict(name="Test merge " + MERGE, conclusion="success")],
                )
            ]
        ),
    }


class Provenance(unittest.TestCase):
    def test_pinned_recipe_and_dormant_workflow(self):
        workflow = (HERE / "release.yml").read_text()
        for name in ("release.py", "verify.py"):
            self.assertIn(digest((HERE / name).read_bytes()), workflow)
        self.assertIn("node ../lighting-update/test_health.mjs", (HERE / "release.yml").read_text())

    def test_workflow_identity(self):
        layer = decode(build(SRC, SHA, 3, 21))
        c = dict(
            issuer="https://token.actions.githubusercontent.com",
            runnerEnvironment="github-hosted",
            buildSignerURI=URL + "/" + FLOW + "@" + REF,
            buildSignerDigest=SHA,
            sourceRepositoryURI=URL,
            sourceRepositoryIdentifier=str(REPO_ID),
            sourceRepositoryRef=REF,
            sourceRepositoryDigest=SHA,
            buildTrigger="push",
            runInvocationURI=URL + "/actions/runs/21/attempts/1",
        )
        self.assertEqual(certificate(c, layer), 1)
        for k in c:
            with self.assertRaises(ValueError):
                certificate({**c, k: "wrong"}, layer)

    @patch("verify.REVIEW_POLICY", "independent-review")
    def test_no_trust_by_default_or_self_approval(self):
        layer = decode(build(SRC, SHA, 3, 21))
        with (
            patch("verify.REVIEW_USERS", frozenset()),
            patch("verify.REVIEW_APP", None),
            self.assertRaises(ValueError),
        ):
            evidence(layer, 1, BASE, facts().__getitem__)
        data = facts()
        data["pulls/8/reviews?per_page=100"][0]["user"]["id"] = 111
        with (
            patch("verify.REVIEW_USERS", {111}),
            patch("verify.REVIEW_APP", None),
            self.assertRaises(ValueError),
        ):
            evidence(layer, 1, BASE, data.__getitem__)

    @patch("verify.REVIEW_POLICY", "independent-review")
    @patch("verify.REVIEW_APP", 333)
    @patch("verify.REVIEW_USERS", frozenset())
    def test_exact_app_check_without_personal_review(self):
        layer = decode(build(SRC, SHA, 3, 21))
        data = facts()
        data.pop("pulls/8/reviews?per_page=100")
        url = f"commits/{HEAD}/check-runs?app_id=333&filter=all&per_page=100"
        good = dict(
            id=10, head_sha=HEAD, app=dict(id=333), name=REVIEW_NAME, status="completed", conclusion="success"
        )
        data[url] = dict(total_count=1, check_runs=[good])
        evidence(layer, 1, BASE, data.__getitem__)
        for bad in [
            dict(head_sha=SHA),
            dict(app=dict(id=15368)),
            dict(name="build"),
            dict(status="in_progress"),
            dict(conclusion="skipped"),
        ]:
            data[url]["check_runs"] = [{**good, **bad}]
            with self.assertRaises(ValueError):
                evidence(layer, 1, BASE, data.__getitem__)
        data[url] = dict(total_count=2, check_runs=[good, dict(good, id=11, conclusion="failure")])
        with self.assertRaises(ValueError):
            evidence(layer, 1, BASE, data.__getitem__)

    @patch("verify.REVIEW_POLICY", "independent-review")
    @patch("verify.REVIEW_USERS", {222})
    @patch("verify.REVIEW_APP", None)
    def test_no_approval_rejected_ci_or_changed_merge(self):
        layer = decode(build(SRC, SHA, 3, 21))
        evidence(layer, 1, BASE, facts().__getitem__)
        for mutate in [
            lambda x: x["actions/runs/21"].update(conclusion="failure"),
            lambda x: x["actions/runs/21"].update(run_attempt=2),
            lambda x: x["pulls/8/reviews?per_page=100"].clear(),
            lambda x: x["pulls/8/reviews?per_page=100"][0].update(commit_id=MERGE),
            lambda x: x["pulls/8/reviews?per_page=100"][0].update(state="DISMISSED"),
            lambda x: x["actions/runs/7/jobs"]["jobs"][0].update(conclusion="skipped"),
            lambda x: x["git/commits/" + MERGE].update(tree=dict(sha=BASE)),
            lambda x: x[f"compare/{SHA}...main?per_page=1"].update(status="behind"),
        ]:
            f = facts()
            mutate(f)
            with self.assertRaises(ValueError):
                evidence(layer, 1, BASE, f.__getitem__)

    @patch("verify.REVIEW_POLICY", "green-tested-main")
    def test_green_main_uses_no_fabricated_or_manual_review(self):
        layer = decode(build(SRC, SHA, 3, 21))
        data = facts()
        data.pop("pulls/8/reviews?per_page=100")
        evidence(layer, 1, BASE, data.__getitem__)
        for mutate in [
            lambda x: x["actions/runs/21"].update(conclusion="failure"),
            lambda x: x["actions/runs/21"].update(head_sha=HEAD),
            lambda x: x["git/commits/" + HEAD].update(tree=dict(sha=SHA)),
            lambda x: x["git/commits/" + MERGE].update(parents=[{"sha": HEAD}, {"sha": BASE}]),
            lambda x: x["actions/runs/7/jobs"]["jobs"][0].update(conclusion="skipped"),
            lambda x: x[f"compare/{SHA}...main?per_page=1"].update(status="behind"),
        ]:
            f = facts()
            mutate(f)
            with self.assertRaises(ValueError):
                evidence(layer, 1, BASE, f.__getitem__)
        with patch("verify.REVIEW_POLICY", "deny"), self.assertRaises(ValueError):
            evidence(layer, 1, BASE, data.__getitem__)

    def test_verifier_fetch_checks_actual_dropped_supplementary_groups(self):
        import verify
        from types import SimpleNamespace
        from contextlib import ExitStack
        account=SimpleNamespace(pw_uid=444,pw_gid=444,pw_shell="/usr/bin/false")
        with ExitStack() as stack:
            stack.enter_context(patch("verify.pwd.getpwnam",return_value=account))
            for n in ("getuid","geteuid","getgid","getegid"):
                stack.enter_context(patch("verify.os."+n,return_value=444))
            with patch("verify.kernel_group_ids",return_value={444}):
                verify.require_restricted_fetch_identity()
            for bad in (set(),{80},{444,12},{445}):
                with patch("verify.kernel_group_ids",return_value=bad), self.assertRaises(ValueError):
                    verify.require_restricted_fetch_identity()

    def test_download_cannot_skip_attestation(self):
        with (
            patch("verify.api", return_value=[dict(draft=False, tag_name="lighting-v3-3")]),
            patch("verify.download", side_effect=[build(SRC, SHA, 3, 21), b"unsigned"]),
            patch("verify.verify_signature", side_effect=ValueError("rejected")) as verifier,
        ):
            self.assertEqual(fetch(3, BASE), b"")
            with self.assertRaises(ValueError):
                fetch(2, BASE)
            verifier.assert_called_once()


if __name__ == "__main__":
    unittest.main(verbosity=2)
