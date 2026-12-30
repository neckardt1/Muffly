#!/usr/bin/env python3
"""Offline only. Exercise the author command with isolated journals and a fake transport."""
from concurrent.futures import ThreadPoolExecutor
import contextlib
from datetime import timezone
import hashlib
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
import io
import json
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
from unittest.mock import patch

loader = SourceFileLoader("release", str(Path(__file__).with_name("release")))
cli = module_from_spec(spec_from_loader(loader.name, loader))
loader.exec_module(cli)
SHA = "a" * 40
HEAD = "b" * 40
GROUP = "only-internal"


def snapshot(path, **query):
    if path == "apps/" + cli.APP:
        return dict(id=cli.APP, attributes=dict(bundleId=cli.beta.BUNDLE))
    if path == "apps/" + cli.APP + "/ciProduct":
        return dict(id="product")
    rows = {
        "ciProducts/product/buildRuns": dict(number=52, executionProgress="COMPLETE"),
        "apps/" + cli.APP + "/buildUploads": dict(cfBundleVersion="49", state=dict(state="COMPLETE")),
        "builds": dict(version="49", processingState="VALID"),
        "betaGroups": dict(isInternalGroup=True, hasAccessToAllBuilds=True),
    }
    return [dict(id=GROUP, attributes=rows[path])]


class FakeUpload:
    def __init__(self, folder):
        self.calls = 0
        self.folder = folder
        self.uid = "12345678-1234-1234-1234-123456789abc"
        self.status = "COMPLETE"
        self.link = self.uid
        self.checksum = hashlib.md5(b"fixture").hexdigest()
        self.response = "ok"
        self.audience = "INTERNAL_ONLY"
        self.visible = True
        self.active = True

    def run(self, args, **kwargs):
        assert args[:3] == ["xcrun", "altool", "--upload-package"]
        assert kwargs["capture_output"] and kwargs["timeout"] == 900
        assert Path(args[3]).read_bytes() == b"fixture"
        self.calls += 1
        self.state = json.loads((self.folder / "submission.json").read_text())
        assert self.state["phase"] == "attempted" and self.state["attempt"]
        if self.response == "timeout":
            raise subprocess.TimeoutExpired("altool", 900)
        if self.response == "lost":
            return subprocess.CompletedProcess(args, 1, b"untrusted raw output")
        return subprocess.CompletedProcess(args, 0, json.dumps({"delivery-id": self.uid}).encode())

    def read(self, path, **query):
        if not self.calls or path in ("apps/" + cli.APP, "betaGroups"):
            return snapshot(path, **query)
        state = self.state
        if path == "apps/" + cli.APP + "/buildUploads":
            when = cli.datetime.fromtimestamp(state["started"], timezone.utc).isoformat()
            attrs = dict(platform="IOS", createdDate=when, cfBundleVersion=state["build"],
                         cfBundleShortVersionString="1.0", state=dict(state=self.status))
            return [dict(id=self.uid, attributes=attrs)] if self.visible else []
        if path == "buildUploads/" + self.uid + "/buildUploadFiles":
            return [dict(attributes=dict(assetType="ASSET", fileName="Muffly.ipa", fileSize=7,
                    assetDeliveryState=dict(state="COMPLETE"), sourceFileChecksums=dict(
                    file=dict(algorithm="MD5", hash=self.checksum))))]
        if path == "buildUploads/" + self.uid:
            return dict(id=self.uid, relationships=dict(build=dict(data=dict(type="builds", id="bid"))))
        assert path == "builds/bid" and query["document"] is True
        links = dict(buildUpload=dict(data=dict(id=self.link, type="buildUploads")))
        included = []
        for name, kind, id_, attrs in [
            ("app", "apps", cli.APP, dict(bundleId=cli.beta.BUNDLE)),
            ("preReleaseVersion", "preReleaseVersions", "release", dict(version="1.0", platform="IOS")),
            ("buildBetaDetail", "buildBetaDetails", "detail", dict(internalBuildState="IN_BETA_TESTING")),
            ("betaGroups", "betaGroups", GROUP, dict(isInternalGroup=True)),
        ]:
            ref = dict(type=kind, id=id_)
            links[name] = dict(data=[ref] if name == "betaGroups" else ref)
            included.append(dict(**ref, attributes=attrs))
        if not self.active:
            links["betaGroups"]["data"] = []
        attrs = dict(version=state["build"], buildAudienceType=self.audience,
                     processingState="VALID", expired=False)
        data = dict(type="builds", id="bid", attributes=attrs, relationships=links)
        return dict(data=data, included=included)


class Release(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.root.chmod(0o700)
        cli.save(self.root / "release.json", dict(group=GROUP, key_id="fixture", team="FAKETEAM01",
                 delivery=dict(app=cli.APP, group=GROUP, audience="INTERNAL_ONLY")))
        self.folder = self.root / cli.beta.BUNDLE / SHA
        self.transport = FakeUpload(self.folder)
        self.source_gate = cli.LIVE_DELIVERY
        stack.enter_context(patch.object(cli, "LIVE_DELIVERY", False))
        stack.enter_context(patch.object(cli, "POLL_COUNT", 1))
        stack.enter_context(patch.object(cli, "auth", return_value=["fixture"]))
        stack.enter_context(patch.object(cli.subprocess, "run", side_effect=self.transport.run))
        self.tip = stack.enter_context(patch.object(cli.beta, "check_main"))
        self.output = stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        self.author = stack.enter_context(patch.object(cli, "check_author", return_value=HEAD))
        self.read = stack.enter_context(patch.object(cli, "reader", return_value=self.transport.read))
        self.lab = stack.enter_context(patch.object(cli, "lease", side_effect=contextlib.nullcontext))
        self.build = stack.enter_context(patch.object(cli, "prepare", side_effect=self.prepare))

    def prepare(self, sha, number, config, folder, lab):
        cli.save(folder / "export.json", dict(testFlightInternalTestingOnly=True, destination="export",
                 method="app-store-connect", teamID=config["team"], manageAppVersionAndBuildNumber=False))
        (folder / "candidate.tmp").write_bytes(b"fixture")
        (folder / "candidate.tmp").replace(folder / "Muffly.ipa")
        (folder / "Muffly.ipa").chmod(0o400)
        return hashlib.sha256(b"fixture").hexdigest(), "1.0"

    def submit(self):
        with patch.object(cli, "LIVE_DELIVERY", True):
            return cli.submit(SHA, self.root)

    def test_concurrent_authors_same_sha_send_once(self):
        started, resume = threading.Event(), threading.Event()

        def pause(*args):
            started.set()
            self.assertTrue(resume.wait(5))
            return self.prepare(*args)

        self.build.side_effect = pause
        with patch.object(cli, "LIVE_DELIVERY", True), ThreadPoolExecutor(max_workers=2) as pool:
            first = pool.submit(cli.submit, SHA, self.root)
            self.assertTrue(started.wait(5))
            second = pool.submit(cli.submit, SHA, self.root)
            resume.set()
            self.assertEqual([first.result(5), second.result(5)], [0, 0])
        self.assertEqual(self.transport.calls, 1)
        self.assertEqual(self.build.call_count, 1)
        self.assertEqual((self.root / "last-build").read_text().strip(), "52.0.1")

    def test_source_permission_alone_never_sends(self):
        self.assertTrue(self.source_gate)
        path = self.root / "release.json"
        config = cli.private_json(path)
        del config["delivery"]
        with patch.object(cli, "LIVE_DELIVERY", self.source_gate):
            path.unlink()
            with self.assertRaisesRegex(ValueError, "private file"):
                cli.submit(SHA, self.root)
            self.build.assert_not_called()
            cli.save(path, config)
            self.assertEqual(cli.submit(SHA, self.root), 5)
        self.assertEqual(self.transport.calls, 0)
        self.assertEqual(cli.private_json(self.folder / "submission.json")["phase"], "staged")

    def test_entry_point_source_gate_off(self):
        with patch.object(cli.beta, "STATE", self.root), patch.object(cli.sys, "argv",
                ["release", "submit", SHA]), patch.object(cli.os, "umask"):
            self.assertEqual(cli.main(), 5)
        self.assertIn("Delivery disabled", self.output.getvalue())
        self.assertEqual(json.loads((self.folder / "submission.json").read_text())["phase"], "staged")

    def test_confirmed_receipt_is_verified_again(self):
        self.assertEqual(self.submit(), 0)
        path = self.folder / "receipt.json"
        doc = json.loads(path.read_text())
        doc["data"]["attributes"]["expired"] = True
        cli.save(path, doc)
        with self.assertRaises(ValueError):
            self.submit()
        self.assertEqual(self.transport.calls, 1)

    def test_staged_repeat_and_tamper(self):
        for _ in range(2):
            self.assertEqual(cli.submit(SHA, self.root), 5)
        self.assertEqual(self.build.call_count, 1)
        (self.folder / "Muffly.ipa").chmod(0o600)
        (self.folder / "Muffly.ipa").write_bytes(b"replacement")
        (self.folder / "Muffly.ipa").chmod(0o400)
        with self.assertRaisesRegex(cli.Pending, "IPA changed"):
            self.submit()
        self.assertFalse(self.transport.calls)

    def test_stale_before_and_after_build(self):
        for side_effect in [[cli.beta.Superseded()], [HEAD, cli.beta.Superseded()]]:
            self.author.side_effect = side_effect
            with self.assertRaises(cli.beta.Superseded):
                self.submit()
        self.assertEqual(self.build.call_count, 1)
        self.assertEqual(self.transport.calls, 0)

    def test_ambiguous_upload_never_retries(self):
        self.transport.visible = False
        self.transport.response = "timeout"
        with self.assertRaises(cli.Pending):
            self.submit()
        with self.assertRaises(cli.Pending):
            cli.submit("c" * 40, self.root)
        self.transport.visible = True
        self.transport.link = "wrong"
        with self.assertRaisesRegex(cli.Pending, "different upload"):
            self.submit()
        self.transport.link = self.transport.uid
        self.transport.audience = "APP_STORE_ELIGIBLE"
        with self.assertRaisesRegex(cli.Pending, "audience"):
            self.submit()
        self.transport.audience = "INTERNAL_ONLY"
        self.assertEqual(cli.submit(SHA, self.root), 0)  # recovery works with rollout off
        self.assertEqual(self.transport.calls, 1)

    def test_recovery_checks_asset_and_suppresses_output(self):
        self.transport.response = "lost"
        good = self.transport.checksum
        self.transport.checksum = "0" * 32
        with self.assertRaisesRegex(cli.Pending, "asset mismatch"):
            self.submit()
        self.transport.checksum = good
        self.assertEqual(self.submit(), 0)
        self.assertEqual(self.transport.calls, 1)
        self.assertNotIn("untrusted raw output", self.output.getvalue())
        self.assertNotIn("untrusted raw output", (self.folder / "submission.json").read_text())

    def test_delivery_id_must_correspond(self):
        self.transport.visible = False
        with self.assertRaises(cli.Pending):
            self.submit()
        self.transport.visible = True
        self.transport.uid = "another"
        with self.assertRaisesRegex(cli.Pending, "identity mismatch"):
            self.submit()
        self.assertEqual(self.transport.calls, 1)

    def test_accepted_processing_and_group_are_distinct(self):
        self.transport.active = False
        for status, phase in [("AWAITING_UPLOAD", "accepted"), ("PROCESSING", "processing"),
                              ("COMPLETE", "awaiting-group")]:
            self.transport.status = status
            with self.assertRaises(cli.Pending):
                self.submit()
            record = json.loads((self.folder / "submission.json").read_text())
            self.assertEqual(record["phase"], phase)
        self.transport.active = True
        self.assertEqual(self.submit(), 0)
        self.assertEqual(self.transport.calls, 1)
        self.assertEqual(self.author.call_count, 2)

    def test_host_gate_and_last_moment_race(self):
        path = self.root / "release.json"
        config = json.loads(path.read_text())
        config["delivery"]["audience"] = "APP_STORE_ELIGIBLE"
        cli.save(path, config)
        self.assertEqual(self.submit(), 5)
        config["delivery"]["audience"] = "INTERNAL_ONLY"
        cli.save(path, config)
        self.tip.side_effect = cli.beta.Superseded("newer")
        with self.assertRaises(cli.beta.Superseded):
            self.submit()
        self.assertFalse(self.transport.calls)

    def test_export_evidence_must_stay_internal(self):
        self.assertEqual(cli.submit(SHA, self.root), 5)
        path = self.folder / "export.json"
        opts = json.loads(path.read_text())
        opts["testFlightInternalTestingOnly"] = False
        cli.save(path, opts)
        with self.assertRaisesRegex(cli.Pending, "Export evidence"):
            self.submit()
        self.assertFalse(self.transport.calls)

    def test_multiple_uploads_never_infer_delivery(self):
        read = self.transport.read

        def duplicate(path, **query):
            rows = read(path, **query)
            if self.transport.calls and path.endswith("/buildUploads"):
                return rows + rows
            return rows
        self.read.return_value = duplicate
        with self.assertRaisesRegex(cli.Pending, "Multiple Apple"):
            self.submit()
        self.assertEqual(self.transport.calls, 1)

    def test_host_approval_removed_at_send(self):
        self.tip.side_effect = lambda _: cli.save(self.root / "release.json", {})
        with self.assertRaisesRegex(cli.Pending, "approval changed"):
            self.submit()
        self.assertFalse(self.transport.calls)

    def test_group_changes_during_build(self):
        def changed(name, **query):
            rows = snapshot(name, **query)
            if name == "betaGroups":
                rows[0]["id"] = "new-group"
            return rows
        self.read.side_effect = [snapshot, snapshot, changed]
        with self.assertRaisesRegex(cli.Pending, "group"):
            self.submit()
        self.assertFalse(self.transport.calls)

    def test_scope_and_active_cloud(self):
        for path, field, value in [
            ("betaGroups", "isInternalGroup", False), ("betaGroups", "hasAccessToAllBuilds", False),
            ("ciProducts/product/buildRuns", "executionProgress", "RUNNING"),
            ("apps/" + cli.APP + "/buildUploads", "state", dict(state="PROCESSING")),
        ]:
            def changed(name, **query):
                rows = snapshot(name, **query)
                if name == path:
                    rows[0]["attributes"][field] = value
                return rows

            self.read.return_value = changed
            with self.assertRaises(cli.Pending):
                self.submit()
        self.build.assert_not_called()
        with self.assertRaises(cli.Pending):
            cli.floor(snapshot, "another-group")

    def test_no_lab_no_build(self):
        self.lab.side_effect = ValueError("enter lab")
        with self.assertRaisesRegex(ValueError, "enter lab"):
            self.submit()
        self.read.assert_not_called()
        self.build.assert_not_called()

    def test_resumes_failed_build_with_same_number(self):
        self.build.side_effect = OSError("local build failed")
        with self.assertRaises(OSError):
            self.submit()
        self.build.side_effect = self.prepare
        self.assertEqual(self.submit(), 0)
        self.assertEqual([c.args[1] for c in self.build.call_args_list], ["52.0.1", "52.0.1"])


    def test_floor_advance_preserves_and_rebuilds_unattempted_stage(self):
        self.assertEqual(cli.submit(SHA, self.root), 5)
        with patch.object(cli, "floor", return_value="53"):
            self.assertEqual(cli.submit(SHA, self.root), 5)
        retired = self.folder / "retired/52.0.1"
        self.assertEqual((retired / "Muffly.ipa").read_bytes(), b"fixture")
        self.assertEqual(cli.private_json(retired / "submission.json")["phase"], "staged")
        self.assertEqual(self.build.call_args.args[1], "53.0.1")
        with self.assertRaisesRegex(cli.Pending, "regressed"):
            self.submit()
        self.assertFalse(self.transport.calls)

    def test_failed_reservation_ledger_advance_and_exhaustion(self):
        self.build.side_effect = OSError()
        with self.assertRaises(OSError):
            self.submit()
        self.build.side_effect = self.prepare
        cli.beta.allocate(self.root, "52")
        self.assertEqual(cli.submit(SHA, self.root), 5)
        self.assertEqual(self.build.call_args.args[1], "52.0.3")
        (self.root / "last-build").write_text("52.0.99")
        with self.assertRaises(ValueError):
            self.submit()
        with patch.object(cli, "floor", return_value="53"):
            self.assertEqual(cli.submit(SHA, self.root), 5)
        self.assertEqual(self.build.call_args.args[1], "53.0.1")

    def test_terminal_failed_upload_requires_exact_operator_confirmation(self):
        self.transport.status = "FAILED"
        with self.assertRaises(cli.Pending):
            self.submit()
        attempt = self.transport.state["attempt"]
        read = self.transport.read
        self.read.return_value = lambda path, **q: snapshot(path) if path == "builds" else read(path, **q)
        for uid in ("wrong", None):
            with self.assertRaises(cli.Pending):
                cli.submit(SHA, self.root, attempt=attempt, failed_upload=uid)
        self.assertEqual(cli.submit(SHA, self.root, attempt=attempt, failed_upload=self.transport.uid), 6)
        self.assertEqual(cli.private_json(self.folder / "submission.json")["phase"], "burned")
        with self.assertRaises(cli.Pending):
            self.submit()
        self.read.return_value = snapshot
        self.assertEqual(cli.submit("c" * 40, self.root), 5)
        self.assertEqual(self.build.call_args.args[1], "52.0.2")
        self.assertEqual(self.transport.calls, 1)

    def test_no_upload_requires_private_operator_evidence_and_absence(self):
        self.transport.response = "timeout"
        self.transport.visible = False
        with self.assertRaises(cli.Pending):
            self.submit()
        attempt = self.transport.state["attempt"]
        read = self.transport.read
        self.read.return_value = lambda path, **q: snapshot(path) if path == "builds" else read(path, **q)
        with self.assertRaises(ValueError):
            cli.submit(SHA, self.root, attempt=attempt)
        path = self.root / ("no-upload-" + attempt + ".json")
        proof = dict(attempt=attempt, sha=SHA, build="wrong", confirmed_no_upload=True, evidence_ref="case-1")
        cli.save(path, proof)
        with self.assertRaises(cli.Pending):
            cli.submit(SHA, self.root, attempt=attempt)
        cli.save(path, dict(proof, build="52.0.1"))
        self.transport.visible = True
        with self.assertRaises(cli.Pending):
            cli.submit(SHA, self.root, attempt=attempt)
        self.transport.visible = False
        self.assertEqual(cli.submit(SHA, self.root, attempt=attempt), 6)
        self.assertEqual(cli.private_json(self.folder / "submission.json")["evidence_ref"], "case-1")
        self.assertEqual(self.transport.calls, 1)

    def test_floor_changes_during_stage_cannot_send_stale_artifact(self):
        with patch.object(cli, "floor", side_effect=["52", "53", "53", "53"]):
            with self.assertRaisesRegex(cli.Pending, "restage"):
                self.submit()
            self.assertEqual(self.transport.calls, 0)
            self.assertEqual(self.submit(), 0)
        self.assertEqual(self.transport.state["build"], "53.0.1")
        self.assertEqual(self.transport.calls, 1)

    def test_completed_upload_with_invalid_build_is_burned_once(self):
        self.check_terminal_build("INVALID")

    def test_completed_upload_with_failed_build_is_burned_once(self):
        self.check_terminal_build("FAILED")

    def check_terminal_build(self, terminal):
        self.transport.response = "timeout"
        self.transport.visible = False
        with self.assertRaises(cli.Pending):
            self.submit()
        self.transport.visible = True
        attempt = self.transport.state["attempt"]
        uid = self.transport.uid
        status, listed, bid = "PROCESSING", "PROCESSING", "bid"

        def read(path, **q):
            if path == "builds":
                return [dict(id=bid, attributes=dict(version="52.0.1", processingState=listed))]
            doc = self.transport.read(path, **q)
            if path == "builds/bid":
                doc["data"]["attributes"]["processingState"] = status
            return doc

        def burn():
            return cli.submit(SHA, self.root, attempt=attempt, failed_upload=uid)

        self.read.return_value = read
        for status, listed, bid in [("PROCESSING", "PROCESSING", "bid"), ("VALID", "VALID", "bid"),
                                    ("FAILED", "INVALID", "bid"), ("INVALID", "INVALID", "wrong")]:
            with self.assertRaises(cli.Pending):
                burn()
        bid = "bid"
        status = listed = terminal
        self.transport.link = "mismatch"
        with self.assertRaisesRegex(cli.Pending, "different upload"):
            burn()
        self.transport.link = uid
        checksum = self.transport.checksum
        self.transport.checksum = "x"
        with self.assertRaisesRegex(cli.Pending, "asset mismatch"):
            burn()
        self.transport.checksum = checksum
        self.assertEqual(burn(), 6)
        state = cli.private_json(self.folder / "submission.json")
        self.assertEqual((state["phase"], state["resolution"], state["build_id"], state["upload_id"]),
                         ("burned", "build-" + terminal.lower(), bid, uid))
        with self.assertRaises(cli.Pending):
            self.submit()
        self.read.return_value = snapshot
        self.assertEqual(cli.submit("c" * 40, self.root), 5)
        self.assertEqual(self.build.call_args.args[1], "52.0.2")
        self.assertEqual(self.transport.calls, 1)

    def test_manual_hold_excludes_another_author_and_never_starts_cloud(self):
        waiting, finish = threading.Event(), threading.Event()

        def pause(prompt):
            waiting.set()
            self.assertTrue(finish.wait(5))
            return "DONE"

        with patch("builtins.input", side_effect=pause), ThreadPoolExecutor(2) as pool:
            first = pool.submit(cli.submit, SHA, self.root, hold=True)
            self.assertTrue(waiting.wait(5))
            second = pool.submit(cli.submit, SHA, self.root)
            self.assertFalse(second.done())
            self.build.assert_not_called()
            finish.set()
            self.assertEqual(first.result(5), 7)
            self.assertEqual(second.result(5), 5)
        self.assertEqual(self.transport.calls, 0)
        self.assertFalse((self.root / "cloud.json").exists())

    def test_interrupted_hold_does_not_create_an_attempt_and_unresolved_upload_blocks_hold(self):
        with patch("builtins.input", side_effect=EOFError):
            with self.assertRaisesRegex(cli.Pending, "Interrupted"):
                cli.submit(SHA, self.root, hold=True)
        self.assertFalse((self.root / "cloud.json").exists())
        self.assertFalse((self.folder / "submission.json").exists())
        self.transport.visible = False
        with self.assertRaises(cli.Pending):
            self.submit()
        with self.assertRaisesRegex(cli.Pending, "preceding upload"):
            cli.submit("c" * 40, self.root, hold=True)
        self.assertEqual(self.transport.calls, 1)


class Provenance(unittest.TestCase):
    def test_clean_tree_and_correct_pr_head_required(self):
        for status, tree, head, check, valid in [
            (b"dirty", b"tree", HEAD, "success", False),
            (b"", b"different", HEAD, "success", False),
            (b"", b"tree", SHA, "success", False),
            (b"", b"tree", HEAD, "failure", False),
            (b"", b"tree", HEAD, None, False),
            (b"", b"tree", HEAD, "success", True),
        ]:
            pulls = [dict(merged_at="today", merge_commit_sha=SHA,
                          base=dict(ref="main"), head=dict(sha=head))]
            checks = dict(total_count=2, check_runs=[dict(id=i, status="completed", head_sha=HEAD,
                                           app=dict(slug="github-actions"),
                                           name="Typecheck, test, and build", conclusion=check if i==2 else "success")
                                           for i in (2, 1)])
            with patch.object(cli.beta, "capture", side_effect=[b"", HEAD.encode(), status, tree, b"tree"]), \
                    patch.object(cli.beta, "check_main"), patch.object(cli, "get", side_effect=[pulls, checks]):
                if valid:
                    self.assertEqual(cli.check_author(SHA), HEAD)
                else:
                    with self.assertRaises(ValueError):
                        cli.check_author(SHA)

    def test_bad_sha_exits_before_state_or_network(self):
        result = subprocess.run([str(Path(__file__).with_name("release")), "submit", "main"],
                                capture_output=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn(b"full lowercase", result.stderr)


if __name__ == "__main__":
    unittest.main()
