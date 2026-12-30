"""Synthetic-only bootstrap tests: no production path, root, launchd or secrets."""
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import stat
import sys
import tempfile
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("offline_bootstrap", HERE / "bootstrap.py")
bootstrap = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bootstrap)


class BootstrapTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.source = self.root / "manual"
        self.source.mkdir()
        (self.source / "app").mkdir()
        (self.source / "app/node_modules").mkdir()
        (self.source / "app/.local").mkdir()
        (self.source / "app/run.js").write_bytes(b"original run")
        (self.source / "app/serve.js").write_bytes(b"original serve")
        (self.source / "app/transport.js").write_bytes(b"original transport")
        (self.source / "app/authorize.js").write_bytes(b"original authorize")
        (self.source / "app/controlled.mjs").write_bytes(b"original controlled")
        (self.source / "app/README.md").write_bytes(b"old README")
        (self.source / "app/PROTOCOL.md").write_bytes(b"old protocol")
        (self.source / "app/node_modules/library.js").write_bytes(b"dependency")
        (self.source / "app/node_modules/link.js").symlink_to("library.js")
        (self.source / "app/.local/worker").write_bytes(b"worker")
        (self.source / "app/.local/worker").chmod(0o750)
        locked = dict(Label=bootstrap.JOB_LABEL, UserName="_mufflylighting",
                      GroupName="_mufflylighting",
                      ProgramArguments=[str(bootstrap.CODE / "bin/node"), str(bootstrap.CODE / "app/serve.js"), "serve"])
        self.locked = plistlib.dumps(locked)
        (self.source / "com.muffly.lighting.plist").write_bytes(self.locked)
        (self.source / "REVISION").write_bytes((bootstrap.PRIOR_BASE + "\n").encode())
        locked["ProgramArguments"].append("--relay")
        self.remote_locked = plistlib.dumps(locked)
        self.manager = self.root / "operator.py"
        self.manager.write_bytes(b"original operator")
        # This sentinel is never supplied as a bootstrap input.
        self.controller = self.root / "controller-private"
        self.controller.mkdir()
        self.state = self.controller / "paired"
        self.state.write_bytes(b"synthetic pair")
        self.uid, self.gid = os.geteuid(), os.getegid()
        self.original = bootstrap.inventory(self.source, self.uid)
        self.python_source=self.root/"fake-python";self.python_source.mkdir()
        (self.python_source/"bin").mkdir()
        (self.python_source/"bin/python3.9").write_bytes(b"synthetic not executable Python")
        (self.python_source/"bin/python3.9").chmod(0o755)
        (self.python_source/"Python3").write_bytes(b"synthetic library")
        self.python_inventory=bootstrap.inventory(self.python_source,self.uid)
        self.revision = "a" * 40  # synthetic reviewed revision only; never production trust
        self.bundle = {key: key.encode() for key in bootstrap.PACKET}
        self.bundle.update({
            "remote-transport.js": b"remote transport, not executed",
            "remote-authorize.js": b"remote authorize, not executed",
            "remote-known-key.js": b"remote known-key, not executed",
            "remote-serve.js": b"remote serve, not executed",
            "remote-controlled.mjs": b"remote controlled, not executed",
            "remote-locked.plist": self.remote_locked,
            "remote-revision": (self.revision + "\n").encode(),
            "release.py": ('BASE = "' + self.revision + '"\nABI = "' + bootstrap.ABI + '"\nPROVISIONAL = True\nraise RuntimeError("must not execute")').encode(),
        })
        self.pins = {key: bootstrap.digest(data) for key, data in self.bundle.items()}
        self.stage = self.root / "stage"

    def tearDown(self):
        # Restore write permission on sealed disposable directories for normal
        # TemporaryDirectory cleanup; no paths outside this fixture are touched.
        for root, dirs, files in os.walk(self.root):
            os.chmod(root, 0o700)
        self.tmp.cleanup()

    def stage_it(self, **kwargs):
        return bootstrap.stage_code(
            self.stage, self.source, self.manager, self.bundle, self.pins,
            self.uid, self.gid, original_inventory=self.original,
            original_operator_pin=bootstrap.digest(self.manager.read_bytes()),
            off_job=bootstrap.digest(self.locked),
            off_entry=bootstrap.digest(b"original serve"),
            expected_remote_inventory=None,
            python_source=self.python_source, expected_python_inventory=self.python_inventory,
            python_source_owner=self.uid, python_signature=lambda _:None, python_ancestors=False,
            on_entry=bootstrap.digest(b"original controlled"), **kwargs)

    def test_stage_preserves_original_and_controller_and_creates_closed_generation(self):
        info = self.stage_it()
        self.assertEqual(bootstrap.inventory(self.source, self.uid), self.original)
        self.assertEqual(self.state.read_bytes(), b"synthetic pair")
        self.assertEqual(self.manager.read_bytes(), b"original operator")
        code, admin = self.stage / "code", self.stage / "admin"
        for key, path in bootstrap.OVERLAY.items():
            self.assertEqual((code / path).read_bytes(), self.bundle[key])
            if path.startswith("app/"):
                self.assertEqual((admin / "runtime" / path.removeprefix("app/")).read_bytes(), self.bundle[key])
        self.assertEqual((self.source / "app/serve.js").read_bytes(), b"original serve")
        self.assertEqual((self.source / "app/transport.js").read_bytes(), b"original transport")
        self.assertEqual((self.source / "app/authorize.js").read_bytes(), b"original authorize")
        self.assertFalse((self.source / "app/known-key.js").exists())
        self.assertEqual((self.source / "app/controlled.mjs").read_bytes(), b"original controlled")
        self.assertEqual((code / "app/run.js").read_bytes(), self.bundle["entry.mjs"])
        self.assertEqual((admin / "runtime/run.js").read_bytes(), b"original run")
        self.assertEqual(os.readlink(admin / "runtime/node_modules/link.js"), "library.js")
        self.assertEqual(os.readlink(admin / "app"), "runtime")
        self.assertEqual((admin / "manual-operator.py").read_bytes(), b"original operator")
        receipt = json.loads((admin / "release-state.json").read_bytes())
        self.assertEqual(receipt["active"], "runtime")
        self.assertEqual(receipt["sha"], self.revision)
        self.assertEqual(receipt["abi"], bootstrap.ABI)
        self.assertEqual(json.loads((admin / "admission.json").read_bytes()), {"phase": "stop"})
        self.assertFalse((admin / "generation.json").exists())
        self.assertFalse((admin / "verifier.json").exists())
        self.assertEqual(stat.S_IMODE((admin / "update.lock").stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE((admin / "trial.lock").stat().st_mode), 0o640)
        self.assertEqual(stat.S_IMODE((admin / "runtime").stat().st_mode), 0o550)
        self.assertEqual(stat.S_IMODE((admin / "runtime/.local/worker").stat().st_mode), 0o550)
        self.assertEqual(stat.S_IMODE((admin / "verify.py").stat().st_mode), 0o444)
        self.assertEqual(info, json.loads((admin / "inventory.json").read_bytes()))
        self.assertEqual(info["code_inventory"], bootstrap.inventory(code, self.uid))
        self.assertEqual(info["runtime_inventory"], bootstrap.inventory(admin / "runtime", self.uid))
        self.assertEqual(info["python_inventory"], self.python_inventory)
        self.assertEqual(bootstrap.inventory(admin/"python",self.uid),self.python_inventory)
        self.assertEqual(stat.S_IMODE((admin/"python/bin/python3.9").stat().st_mode),0o555)
        self.assertEqual(stat.S_IMODE((admin/"python/Python3").stat().st_mode),0o444)
        pinned = json.loads((admin / "bootstrap.json").read_bytes())
        self.assertEqual(pinned, {k: self.pins[v] for k, v in bootstrap.PIN_FIELDS.items()})
        job = plistlib.loads((self.stage / "supervisor.plist.review").read_bytes())
        self.assertEqual(job["Label"], bootstrap.SUPERVISOR)
        self.assertNotIn("UserName", job)
        self.assertEqual(job["ProgramArguments"][0],str(bootstrap.PYTHON))

    @unittest.skipUnless(sys.platform=="darwin","Darwin link modes")
    def test_complete_stage_permissions_under_umask_077(self):
        # Root-owned links are simulated by our ordinary UID: test mode/target
        # and group traversal without changing another identity.
        old=os.umask(0o077)
        try:
            (self.python_source/"lib-link").symlink_to("Python3")
            os.lchmod(self.python_source/"lib-link",0o555)
            self.python_inventory=bootstrap.inventory(self.python_source,self.uid)
            self.stage_it()
        finally:os.umask(old)
        code,admin=self.stage/"code",self.stage/"admin"
        for path,mode in [(code/"app/node_modules/link.js",0o550),
                          (admin/"runtime/node_modules/link.js",0o550),
                          (admin/"app",0o550),(admin/"python/lib-link",0o555)]:
            self.assertEqual(stat.S_IMODE(path.lstat().st_mode),mode)
        for path,mode in [(code,0o550),(admin,0o755),(admin/"versions",0o550),
                          (admin/"runtime",0o550),(admin/"python",0o555)]:
            self.assertEqual(stat.S_IMODE(path.lstat().st_mode),mode)
        self.assertEqual(os.readlink(admin/"python/lib-link"),"Python3")
        self.assertEqual(stat.S_IMODE((admin/"python/Python3").stat().st_mode),0o444)
        self.assertEqual(os.readlink(admin/"runtime/node_modules/link.js"),"library.js")
        self.assertEqual(stat.S_IMODE((admin/"runtime/node_modules/library.js").stat().st_mode),0o440)
    def test_expected_initial_artifact_exact_source_and_bytes(self):
        raw=b'{"sha":"'+b'a'*40+b'"}'
        pin=bootstrap.digest(raw)
        bootstrap.expected_release(raw,"a"*40,pin)
        for other,sha,digest in ((raw,"b"*40,pin),(raw+b" ","a"*40,pin),(b"","a"*40,pin)):
            with self.assertRaises(ValueError):bootstrap.expected_release(other,sha,digest)

    def test_restricted_release_preflight_failure_cleanup_and_exact_arguments(self):
        from unittest.mock import Mock
        import subprocess
        import types
        raw=b'{"sha":"'+b'a'*40+b'"}'
        bundle={**self.bundle,"gh":b"public verifier","roots.jsonl":b"public roots"}
        for failed in (False,True):
            scratch=self.root/("proof-fail" if failed else "proof-ok");scratch.mkdir()
            with patch.object(bootstrap.os,"geteuid",return_value=0),patch.object(bootstrap.os,"chown"), \
                 patch.object(bootstrap.tempfile,"mkdtemp",return_value=str(scratch)), \
                 patch.object(bootstrap,"put") as put,patch.object(bootstrap,"verifier_quiet") as quiet, \
                 patch.object(bootstrap.subprocess,"run",return_value=types.SimpleNamespace(returncode=int(failed),stdout=raw)) as run:
                if failed:
                    with self.assertRaisesRegex(ValueError,"verification failed"):
                        bootstrap.prove_initial_release(bundle,445,"a"*40,bootstrap.digest(raw))
                else:bootstrap.prove_initial_release(bundle,445,"a"*40,bootstrap.digest(raw))
                self.assertEqual(put.call_count,6)
                self.assertEqual([c.args for c in quiet.call_args_list],[(445,),(445,35)])
                self.assertEqual(run.call_args.kwargs["user"],445)
                self.assertEqual(run.call_args.kwargs["group"],445)
                self.assertEqual(run.call_args.kwargs["extra_groups"],[])
                self.assertTrue(run.call_args.kwargs["start_new_session"])
                self.assertEqual(run.call_args.args[0][0],bootstrap.PYTHON_SOURCE/"bin/python3.9")
                self.assertFalse(scratch.exists())

    def test_release_probe_unknown_process_preserves_scratch(self):
        from types import SimpleNamespace
        raw=b'{"sha":"'+b'a'*40+b'"}';scratch=self.root/"uncertain-proof";scratch.mkdir()
        bundle={**self.bundle,"gh":b"public verifier","roots.jsonl":b"public roots"}
        with patch.object(bootstrap.os,"geteuid",return_value=0),patch.object(bootstrap.os,"chown"), \
             patch.object(bootstrap.tempfile,"mkdtemp",return_value=str(scratch)),patch.object(bootstrap,"put"), \
             patch.object(bootstrap,"verifier_quiet",side_effect=[None,ValueError("unknown process")]), \
             patch.object(bootstrap.subprocess,"run",return_value=SimpleNamespace(returncode=0,stdout=raw)):
            with self.assertRaisesRegex(ValueError,"unknown process"):
                bootstrap.prove_initial_release(bundle,445,"a"*40,bootstrap.digest(raw))
            self.assertTrue(scratch.exists())

    def test_first_release_and_live_readiness_precede_stopping(self):
        from unittest.mock import Mock
        from types import SimpleNamespace
        args=["bootstrap","install-and-enable","/packet","digest","a"*40,"b"*64]
        for fail in ("proof","busy"):
            order=[]
            def proof(*a):
                order.append("proof")
                if fail=="proof":raise ValueError("proof")
            def ready(*a):
                order.append("idle")
                raise ValueError("busy")
            from contextlib import ExitStack
            with ExitStack() as stack:
                patches=[
                    patch.object(bootstrap.sys,"argv",args),patch.object(bootstrap.sys,"platform","darwin"),
                    patch.object(bootstrap.os,"geteuid",return_value=0),patch.object(bootstrap.os,"umask"),
                    patch.object(bootstrap,"approved_bundle",return_value=({},{})),patch.object(bootstrap,"require_final_profile"),
                    patch.object(bootstrap,"admin_directory"),patch.object(bootstrap.pwd,"getpwnam",return_value=SimpleNamespace(pw_uid=446,pw_gid=446,pw_shell="/usr/bin/false")),
                    patch.object(bootstrap,"verify_python_source"),patch.object(bootstrap,"require_green_main_policy"),
                    patch.object(bootstrap.os.path,"lexists",return_value=False),patch.object(bootstrap,"tty_confirm"),
                    patch.object(bootstrap,"inventory",return_value=bootstrap.PRIOR_INVENTORY),patch.object(bootstrap,"sealed_read"),
                    patch.object(bootstrap,"digest",return_value=bootstrap.PRIOR_OPERATOR),
                    patch.object(bootstrap,"provision_verifier",return_value=(445,445)),patch.object(bootstrap,"mini_system_smoke"),
                    patch.object(bootstrap,"prove_initial_release",side_effect=proof),patch.object(bootstrap,"preflight_idle",side_effect=ready),
                ]
                for p in patches:stack.enter_context(p)
                stop=stack.enter_context(patch.object(bootstrap,"original_stop_and_verify"))
                with self.assertRaisesRegex(ValueError,fail):bootstrap.main()
                stop.assert_not_called()
                self.assertEqual(order,["proof"] if fail=="proof" else ["proof","idle"])

    def test_smoke_pid_full_uid_and_arguments(self):
        argv=["/private/var/tmp/fixture/node","/private/var/tmp/fixture/smoke.mjs","/private/var/tmp/fixture","445"]
        raw=" ".join(argv).encode()
        for sep in (b" ",b"   ",b"\t"):
            self.assertTrue(bootstrap.smoke_process_context(b" 445"+sep+raw+b"\n",445,argv))
        for invalid in (b"446 "+raw,b"445 "+raw+b" extra",b"445\n"+raw):
            self.assertFalse(bootstrap.smoke_process_context(invalid,445,argv))

    def test_protected_local_snapshot_only_stopped_and_consistent(self):
        from unittest.mock import Mock
        from types import SimpleNamespace
        import runpy
        manager=self.root/"manage.py";target=self.root/"updater-preinstall-snapshot"
        state=self.root/"controller"
        old={name:Mock() for name in ("vault","private_tree","snapshot","inventory")}
        old["inventory"].return_value="same"
        def snapshot(src,dest,uid):
            self.assertEqual(src,state);self.assertEqual(dest,target);self.assertEqual(uid,445)
            dest.mkdir();(dest/"synthetic").write_bytes(b"fake")
        old["snapshot"].side_effect=snapshot
        with patch.object(bootstrap,"CONTROL_MANAGER",manager),patch.object(bootstrap,"sealed_read"), \
             patch.object(bootstrap,"digest",return_value=bootstrap.PRIOR_OPERATOR),patch.object(bootstrap,"acl_free"), \
             patch.object(runpy,"run_path",return_value=old),patch.object(bootstrap,"sync_dir"), \
             patch.object(bootstrap,"stopped") as stopped:
            bootstrap.protected_snapshot(SimpleNamespace(pw_uid=445))
            self.assertEqual(stopped.call_count,2)
            old["vault"].assert_called_once()
            old["private_tree"].assert_any_call(state,445)
            old["private_tree"].assert_any_call(target,0)
            self.assertEqual((target/"synthetic").read_bytes(),b"fake")
            with self.assertRaisesRegex(ValueError,"prior private snapshot"):
                bootstrap.protected_snapshot(SimpleNamespace(pw_uid=445))
            old["snapshot"].assert_called_once()
    def test_provisional_profile_rejects_admin_before_live_inspection(self):
        self.assertEqual(bootstrap.reviewed_profile(self.bundle), (self.revision, True))
        with self.assertRaisesRegex(ValueError, "no administrator action"):
            bootstrap.require_final_profile(self.bundle)
        self.bundle["release.py"] = self.bundle["release.py"].replace(b"PROVISIONAL = True", b"PROVISIONAL = False")
        bootstrap.require_final_profile(self.bundle)

    def test_new_qr_module_cannot_overwrite_an_existing_file(self):
        (self.source / "app/known-key.js").write_bytes(b"unexpected old code")
        self.original = bootstrap.inventory(self.source, self.uid)
        with self.assertRaisesRegex(ValueError, "new reviewed QR module already exists"):
            self.stage_it()
        self.assertEqual((self.source / "app/known-key.js").read_bytes(), b"unexpected old code")

    def test_remote_revision_and_recipe_must_agree(self):
        self.bundle["remote-revision"] = b"b" * 40 + b"\n"
        self.pins["remote-revision"] = bootstrap.digest(self.bundle["remote-revision"])
        with self.assertRaisesRegex(ValueError, "release baseline differs"):
            self.stage_it()
        self.assertFalse(self.stage.exists())

    def test_remote_plist_cannot_change_service_identity_or_environment(self):
        for field, value in (("UserName", "root"), ("EnvironmentVariables", {"BAD": "1"})):
            with self.subTest(field=field):
                changed = plistlib.loads(self.remote_locked)
                changed[field] = value
                self.bundle["remote-locked.plist"] = plistlib.dumps(changed)
                self.pins["remote-locked.plist"] = bootstrap.digest(self.bundle["remote-locked.plist"])
                with self.assertRaisesRegex(ValueError, "remote locked job"):
                    self.stage_it()
                self.assertFalse(self.stage.exists())

    def test_different_overlay_bytes_fail_prior_to_stage(self):
        self.bundle["remote-transport.js"] = b"not approved"
        with self.assertRaisesRegex(ValueError, "payload changed"):
            self.stage_it()
        self.assertFalse(self.stage.exists())

    def test_python_source_change_refuses_sealed_copy(self):
        (self.python_source/"Python3").write_bytes(b"changed")
        with self.assertRaisesRegex(ValueError,"Python runtime inventory changed"):
            self.stage_it()
        self.assertEqual((self.source/"app/run.js").read_bytes(),b"original run")

    def test_mutated_source_fails_before_stage(self):
        (self.source / "app/run.js").write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "unknown Manual"):
            self.stage_it()
        self.assertFalse(self.stage.exists())

    def test_external_symlink_fails_before_stage(self):
        (self.source / "app/node_modules/link.js").unlink()
        (self.source / "app/node_modules/link.js").symlink_to(self.state)
        with self.assertRaisesRegex(ValueError, "external"):
            self.stage_it()
        self.assertFalse(self.stage.exists())

    def test_manifest_pin_rejects_changed_bytes(self):
        review = self.root / "review"
        review.mkdir()
        for key, data in self.bundle.items():
            (review / key).write_bytes(data)
        raw = bootstrap.canonical(self.pins)
        (review / "review.json").write_bytes(raw)
        pin = bootstrap.digest(raw)
        self.assertEqual(bootstrap.approved_bundle(review, pin), (self.pins, self.bundle))
        (review / "host_manager.py").write_bytes(b"not approved")
        with self.assertRaisesRegex(ValueError, "payload differs"):
            bootstrap.approved_bundle(review, pin)
        with self.assertRaisesRegex(ValueError, "manifest differs"):
            bootstrap.approved_bundle(review, "a" * 64)

    def test_duplicate_manifest_keys_and_extra_paths_fail(self):
        review = self.root / "review"
        review.mkdir()
        raw = bootstrap.canonical(self.pins)
        first = next(iter(self.pins))
        raw = raw[:-1] + b',"' + first.encode() + b'":"' + self.pins[first].encode() + b'"}'
        (review / "review.json").write_bytes(raw)
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            bootstrap.approved_bundle(review, bootstrap.digest(raw))
        raw = bootstrap.canonical({**self.pins, "../escape": "a" * 64})
        (review / "review.json").write_bytes(raw)
        with self.assertRaisesRegex(ValueError, "unexpected bootstrap"):
            bootstrap.approved_bundle(review, bootstrap.digest(raw))

    @staticmethod
    def synthetic_move(source, destination):
        # Darwin needs directory write permission to atomically change its
        # parent (root has it despite 0550). Emulate only that discretionary
        # permission on synthetic files, then immediately restore the seal.
        mode = stat.S_IMODE(source.lstat().st_mode)
        if source.is_dir() and not source.is_symlink() and not mode & 0o200:
            source.chmod(mode | 0o200)
            try:
                bootstrap._test_real_move(source, destination)
            finally:
                (destination if destination.exists() else source).chmod(mode)
        else:
            bootstrap._test_real_move(source, destination)

    def publish_args(self):
        return (self.stage, self.source, self.root / "live-admin", self.manager,
                self.pins, self.uid, self.gid, lambda: None, lambda phrase: None)

    def test_publish_and_preexposure_rollback_preserve_original_and_state(self):
        self.stage_it()
        original_manager = bootstrap.digest(self.manager.read_bytes())
        bootstrap._test_real_move = bootstrap.move
        with patch.multiple(bootstrap, PRIOR_INVENTORY=self.original, PRIOR_OPERATOR=original_manager, PYTHON_INVENTORY=self.python_inventory), patch.object(bootstrap, "move", side_effect=self.synthetic_move):
            bootstrap.publish_stage(*self.publish_args())
            self.assertEqual(self.manager.read_bytes(), self.bundle["host_manager.py"])
            self.assertEqual((self.source / "app/run.js").read_bytes(), self.bundle["entry.mjs"])
            self.assertTrue((self.stage / "before/code").is_dir())
            self.assertEqual((self.stage / "before/manage.py").read_bytes(), b"original operator")
            self.assertEqual(json.loads((self.stage / "transaction.json").read_bytes())["phase"],
                             "committed-stopped")
            self.assertEqual(self.state.read_bytes(), b"synthetic pair")
            bootstrap.rollback_stage(*self.publish_args())
        self.assertEqual(bootstrap.inventory(self.source, self.uid), self.original)
        self.assertEqual(self.manager.read_bytes(), b"original operator")
        self.assertEqual((self.source / "app/transport.js").read_bytes(), b"original transport")
        self.assertEqual((self.source / "app/authorize.js").read_bytes(), b"original authorize")
        self.assertFalse((self.source / "app/known-key.js").exists())
        self.assertEqual((self.source / "com.muffly.lighting.plist").read_bytes(), self.locked)
        self.assertEqual((self.source / "REVISION").read_bytes(), (bootstrap.PRIOR_BASE + "\n").encode())
        self.assertFalse((self.root / "live-admin").exists())
        self.assertEqual(self.state.read_bytes(), b"synthetic pair")

    def test_interrupted_after_each_rename_is_recoverable(self):
        # One fresh copy per phase. Fail after a real rename, before its phase
        # receipt, then prove the rollback inspects the actual path layout.
        for fail_at in range(1, 6):
            with self.subTest(fail_at=fail_at):
                fresh = BootstrapTests()
                fresh.setUp()
                try:
                    fresh.stage_it()
                    original_manager = bootstrap.digest(fresh.manager.read_bytes())
                    bootstrap._test_real_move = bootstrap.move
                    real_move = fresh.synthetic_move
                    count = [0]
                    def interrupt(source, destination):
                        real_move(source, destination)
                        count[0] += 1
                        if count[0] == fail_at:
                            raise RuntimeError("simulated power loss after rename")
                    with patch.multiple(bootstrap, PRIOR_INVENTORY=fresh.original,
                                        PRIOR_OPERATOR=original_manager,PYTHON_INVENTORY=fresh.python_inventory):
                        with patch.object(bootstrap, "move", side_effect=interrupt):
                            with self.assertRaisesRegex(RuntimeError, "power loss"):
                                bootstrap.publish_stage(*fresh.publish_args())
                        with patch.object(bootstrap, "move", side_effect=fresh.synthetic_move):
                            bootstrap.rollback_stage(*fresh.publish_args())
                    self.assertEqual(bootstrap.inventory(fresh.source, fresh.uid), fresh.original)
                    self.assertEqual(fresh.manager.read_bytes(), b"original operator")
                    self.assertFalse((fresh.root / "live-admin").exists())
                    self.assertEqual(fresh.state.read_bytes(), b"synthetic pair")
                finally:
                    fresh.tearDown()

    def test_rollback_refuses_after_any_exposure(self):
        self.stage_it()
        original_manager = bootstrap.digest(self.manager.read_bytes())
        bootstrap._test_real_move = bootstrap.move
        with patch.multiple(bootstrap, PRIOR_INVENTORY=self.original, PRIOR_OPERATOR=original_manager, PYTHON_INVENTORY=self.python_inventory), patch.object(bootstrap, "move", side_effect=self.synthetic_move):
            bootstrap.publish_stage(*self.publish_args())
            admin = self.root / "live-admin"
            (admin / "exposure.json").write_bytes(b"first generation")
            with self.assertRaisesRegex(ValueError, "worker generation"):
                bootstrap.rollback_stage(*self.publish_args())
        self.assertEqual(self.manager.read_bytes(), self.bundle["host_manager.py"])
        self.assertTrue(admin.exists())
        self.assertEqual(self.state.read_bytes(), b"synthetic pair")

    def test_admin_action_cli_reaches_install_publish_rollback(self):
        for action in ("stage", "install", "publish", "rollback"):
            self.assertTrue(bootstrap.admin_action(["bootstrap", action, "/packet", "digest"]))
        self.assertFalse(bootstrap.admin_action(["bootstrap", "unknown", "/packet", "digest"]))
        self.assertFalse(bootstrap.admin_action(["bootstrap", "publish"]))
        self.assertFalse(bootstrap.admin_action(["bootstrap","install-and-enable","/packet","digest"]))
        self.assertTrue(bootstrap.admin_action(["bootstrap","install-and-enable","/packet","digest","a"*40,"b"*64]))
        self.assertFalse(bootstrap.admin_action(["bootstrap","install-and-enable","/packet","digest","a"*39,"b"*64]))

    def test_reject_verifier_without_approved_trust_bundle(self):
        with self.assertRaisesRegex(ValueError, "unexpected verifier"):
            self.stage_it(verifier=(444, 444))
        self.assertFalse(self.stage.exists())


class CombinedAuthorityTests(unittest.TestCase):
    def test_darwin_inherited_groups_only(self):
        names={445:"_mufflyupdate",12:"everyone",61:"localaccounts",100:"_lpoperator",
               701:"com.apple.sharepoint.group.1",80:"admin",20:"staff",0:"wheel",650:"custom",444:"_mufflylighting"}
        baseline={12,61,100,701}
        good={445,*baseline}
        self.assertTrue(bootstrap.restricted_group_set(445,good,baseline,names,set(),444))
        for bad in ({80},{20},{0},{650},{444}):
            self.assertFalse(bootstrap.restricted_group_set(445,good|bad,baseline|bad,names,set(),444))
        self.assertFalse(bootstrap.restricted_group_set(445,good,baseline,names,{100},444))
        self.assertFalse(bootstrap.restricted_group_set(445,good,baseline-{701},names,set(),444))

    def test_choose_restricted_uid_never_collides(self):
        def missing(n):
            raise KeyError(n)
        def occupied(n):
            if n == 496:
                return object()
            raise KeyError(n)
        self.assertEqual(bootstrap.choose_uid({499}, 498, occupied, missing), 497)
        self.assertEqual(bootstrap.choose_uid({499, 497}, 498, occupied, missing), 495)
        with self.assertRaises(ValueError):
            bootstrap.choose_uid(set(range(400, 500)), 498, missing, missing)

    def test_combined_policy_explicit_trust_not_fabricated_review(self):
        full = {"verify.py": b'REVIEW_POLICY = "green-tested-main"\n', "gh": b"x", "roots.jsonl": b"y"}
        bootstrap.require_green_main_policy(full)
        for bad in (dict(full, **{"verify.py": b'REVIEW_POLICY = "deny"\n'}),
                    dict(full, **{"verify.py": b'REVIEW_POLICY = f"green-tested-main"\n'})):
            with self.assertRaises(ValueError):
                bootstrap.require_green_main_policy(bad)
        with self.assertRaises(ValueError):
            bootstrap.require_green_main_policy({"verify.py": full["verify.py"]})

    def test_local_smoke_is_one_shot_and_confirmed_absent(self):
        from unittest.mock import Mock
        root=Path("/private/var/tmp/fake-smoke")
        job=plistlib.loads(bootstrap.smoke_plist("local.muffly.test",root,445))
        self.assertFalse(job["KeepAlive"])
        self.assertEqual(job["UserName"], "_mufflyupdate")
        self.assertEqual(job["ProgramArguments"], [str(root/"node"),str(root/"smoke.mjs"),str(root),"445"])
        self.assertNotIn("controller",str(job))
        self.assertNotIn("Matter",bootstrap.SMOKE_WORKER)
        self.assertEqual(bootstrap.smoke_pid(Mock(returncode=113,stdout=b"")),None)
        self.assertEqual(bootstrap.smoke_pid(Mock(returncode=0,stdout=b" state = running\n pid = 123\n")),123)
        with self.assertRaises(ValueError):
            bootstrap.smoke_pid(Mock(returncode=5,stdout=b""))
        with self.assertRaises(ValueError):
            bootstrap.smoke_pid(Mock(returncode=0,stdout=b" state = running\n pid = 1\n pid = 2\n"))

    def test_smoke_cleanup_bootout_attempted_even_unknown_status(self):
        from unittest.mock import Mock
        cmd=Mock(return_value=Mock(returncode=1))
        status=Mock(side_effect=ValueError("unknown"))
        with self.assertRaisesRegex(ValueError,"cleanup unconfirmed"):
            bootstrap.smoke_absent(cmd,status,445,"local.muffly.test",True,timeout=0)
        cmd.assert_called_once_with("/bin/launchctl","bootout","system/local.muffly.test")
        status=Mock(return_value=None)
        cmd=Mock(return_value=Mock(returncode=1))
        bootstrap.smoke_absent(cmd,status,445,"local.muffly.test",True,timeout=0)
        self.assertEqual(cmd.call_count,3)

    def test_private_readiness_requires_idle_no_logging_and_restricted_uid(self):
        from unittest.mock import Mock, patch
        p = Mock(returncode=0, stdout=b"[2,4,true,true]")
        with patch.object(bootstrap, "private_readiness_metadata"), patch.object(bootstrap.subprocess, "run", return_value=p) as run:
            bootstrap.preflight_idle({"remote-consent-check.mjs": b"read-only"}, 445)
            self.assertEqual(run.call_args.kwargs["user"], 445)
            self.assertEqual(run.call_args.kwargs["group"], 445)
            self.assertEqual(run.call_args.kwargs["extra_groups"], [])
            for bad in (b"[2,4,true,false]", b"[0,4,true,true]", b"[2,4,true,1]", b"private data"):
                p.stdout = bad
                with self.assertRaises(ValueError):
                    bootstrap.preflight_idle({"remote-consent-check.mjs": b"read-only"}, 445)

if __name__ == "__main__":
    unittest.main()
