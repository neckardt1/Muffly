"""Synthetic process and bounded pipe checks. No system jobs, root or private paths."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch
from contextlib import nullcontext

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE))
import production as p
from host_manager import LocalStopError, withdraw_and_stop, held_revoke

class TestAdapter(unittest.TestCase):
    def test_restricted_child_timeout_signals_only_confirmed_owned_session(self):
        host=object.__new__(p.RootHost);host.uid=445
        host.command=Mock(return_value=SimpleNamespace(returncode=0,stdout=b"445"))
        for running in (True,False):
            child=Mock();child.pid=123;child.stdout=Mock()
            child.poll.return_value=None if running else 0
            with patch.object(p.subprocess,"Popen",return_value=child) as popen, \
                 patch.object(p,"bounded_read",side_effect=RuntimeError("fixture timeout")), \
                 patch.object(p.os,"getpgid",return_value=123),patch.object(p.os,"getsid",return_value=123), \
                 patch.object(p.os,"killpg") as kill:
                with self.assertRaisesRegex(RuntimeError,"fixture timeout"):
                    host.service_child("/fake",uid=445)
                self.assertTrue(popen.call_args.kwargs["start_new_session"])
                self.assertEqual(popen.call_args.kwargs["extra_groups"],[])
                if running:kill.assert_called_once_with(123,p.signal.SIGKILL)
                else:kill.assert_not_called()
                child.stdout.close.assert_called_once()

    def test_held_revocation_requires_stop_and_never_accepts_approval(self):
        abi="test";id="a"*64
        for journal in ({"abi":abi,"hold":True,"pending":None},{"abi":abi,"pending":{"target":"trial"}}):
            self.assertTrue(held_revoke(journal,["revoke",id],abi,lambda:True))
            self.assertFalse(held_revoke(journal,["revoke",id],abi,lambda:False))
            forbidden=Mock()
            self.assertFalse(held_revoke(journal,["approve",id],abi,forbidden))
            self.assertFalse(held_revoke(journal,["revoke","invalid"],abi,forbidden))
            forbidden.assert_not_called()
    def test_uninstalled_entry_refused(self):
        with self.assertRaises(ValueError):
            p.RootHost()
        with self.assertRaises(ValueError):
            p.RootPublisher(None, None)

    def test_launch_status_distinct(self):
        cp = subprocess.CompletedProcess
        self.assertIsNone(p.launchd_pid(False, cp([], 113, b"")))
        self.assertEqual(p.launchd_pid(True, cp([], 0, b"state = waiting")), 0)
        self.assertEqual(p.launchd_pid(True, cp([], 0, b"state = running\n pid = 42\n")), 42)
        for installed, rc, body in [(False, 0, b"state = running"), (True, 113, b""),
                                    (True, 0, b"state = running\npid = 42\npid = 41")]:
            with self.assertRaises(ValueError):
                p.launchd_pid(installed, cp([], rc, body))

    def test_only_fixed_worker_uid_and_entry(self):
        for entry, tail in [("serve.js", " serve --relay"), ("controlled.mjs", "")]:
            valid = f"  421  {p.CODE}/bin/node {p.CODE}/app/{entry}{tail}\n".encode()
            self.assertTrue(p.process_context(valid, 421, entry))
            self.assertFalse(p.process_context(valid, 420, entry))
            self.assertFalse(p.process_context(valid + b"--other", 421, entry))
            self.assertFalse(p.process_context(valid.replace(b"/app/", b"/checkout/"), 421, entry))

    def test_launchd_ps_race_rechecks_without_admitting_changed_pid(self):
        host=object.__new__(p.RootHost);host.uid=445
        host.job_mode=Mock(return_value="enabled")
        stable=SimpleNamespace(returncode=0,stdout=b"state = running\n pid = 42\n")
        changed=SimpleNamespace(returncode=0,stdout=b"state = running\n pid = 43\n")
        absent=SimpleNamespace(returncode=113,stdout=b"")
        wrong=SimpleNamespace(returncode=0,stdout=b"445 wrong process")
        vanished=SimpleNamespace(returncode=1,stdout=b"")
        for ps,again in ((wrong,changed),(wrong,absent),(vanished,stable)):
            host.ps=Mock(return_value=ps);host.command=Mock(side_effect=[stable,again])
            self.assertEqual(host.managed_pid(),0)
            self.assertEqual(host.command.call_count,2)
        host.ps=Mock(return_value=wrong);host.command=Mock(side_effect=[stable,stable])
        with self.assertRaisesRegex(ValueError,"wrong stable managed process"):
            host.managed_pid()
        host.job_mode=Mock(side_effect=["enabled","locked"])
        host.command=Mock(return_value=stable)
        with self.assertRaisesRegex(ValueError,"consent changed"):
            host.managed_pid()

    def test_stop_never_boots_out_stable_unknown_pid(self):
        host=object.__new__(p.RootHost);host.uid=445;host.retired=set()
        loaded=SimpleNamespace(returncode=0,stdout=b"state = running\n pid = 42\n")
        host.command=Mock(side_effect=[loaded,loaded])
        host.ps=Mock(return_value=SimpleNamespace(returncode=0,stdout=b"445 wrong"))
        with self.assertRaisesRegex(ValueError,"unidentified stable loaded service"):
            host.unload_and_terminate_managed_worker()
        self.assertTrue(all(call.args[:2]==("/bin/launchctl","print") for call in host.command.call_args_list))
        self.assertEqual(host.retired,set())

    def test_bounded_child_output(self):
        with subprocess.Popen([sys.executable, "-c", "print('ok')"], stdout=subprocess.PIPE) as child:
            self.assertEqual(p.bounded_read(child, 3, 2), b"ok\n")
        with subprocess.Popen([sys.executable, "-c", "print('x'*1000000)"], stdout=subprocess.PIPE) as child:
            with self.assertRaises(ValueError):
                p.bounded_read(child, 64, 2)
            child.kill()
            child.wait(timeout=2)
        with subprocess.Popen([sys.executable, "-c", "import time;time.sleep(5)"], stdout=subprocess.PIPE) as child:
            with self.assertRaises(ValueError):
                p.bounded_read(child, 64, .05)
            child.kill()
            child.wait(timeout=2)

    def test_stop_after_consent_file_removed_still_boots_out_exact_worker(self):
        host = p.RootHost.__new__(p.RootHost)
        host.uid, host.retired = 421, set()
        cp = subprocess.CompletedProcess
        host.command = Mock(side_effect=[cp([], 0, b"state = running\npid = 42"),
                                         cp([], 0, b"")])
        host.ps = Mock(return_value=cp([], 0,
                f"421 {p.CODE}/bin/node {p.CODE}/app/controlled.mjs".encode()))
        host.job_absent_and_worker_gone = Mock(return_value=True)
        with patch("production.os.path.lexists", return_value=False):
            host.unload_and_terminate_managed_worker()
        host.command.assert_any_call("/bin/launchctl", "bootout", p.TARGET, timeout=35)
        self.assertEqual(host.retired, {42})

    def test_stop_with_known_plist_but_bootstrap_failed_removes_only_that_plist(self):
        host = p.RootHost.__new__(p.RootHost)
        host.command = Mock(return_value=subprocess.CompletedProcess([], 113, b""))
        host.job_mode = Mock(return_value="enabled")
        host.job_absent_and_worker_gone = Mock(return_value=True)
        with tempfile.TemporaryDirectory() as d:
            job = Path(d) / "exact-job.plist"
            job.write_text("synthetic")
            with patch("production.JOB", job):
                host.unload_and_terminate_managed_worker()
            self.assertFalse(job.exists())
        host.job_mode.assert_called_once()
        self.assertEqual(host.command.call_count, 1)

    def test_explicit_stop_faults_never_skip_fence_or_worker_unload(self):
        for fault in ("revoke", "fence", "supervisor", "worker", "verify"):
            with self.subTest(fault=fault):
                events = []
                host = Mock()
                host.generation_lock.return_value = nullcontext()
                def step(name):
                    def execute():
                        events.append(name)
                        if fault == name:
                            raise OSError("injected fault with private details")
                        return True
                    return execute
                host.revoke_generation.side_effect = step("revoke")
                host.unload_and_terminate_managed_worker.side_effect = step("worker")
                host.job_absent_and_worker_gone.side_effect = step("verify")
                with self.assertRaisesRegex(LocalStopError, "Keep Lighting fenced") as error:
                    withdraw_and_stop(host, step("fence"), step("supervisor"))
                self.assertNotIn("private details", str(error.exception))
                self.assertEqual(events, ["revoke", "fence", "supervisor", "worker", "verify"])

    def test_revoke_failure_publishes_actual_synthetic_stop_fence(self):
        from update import write
        import os
        with tempfile.TemporaryDirectory() as d:
            admin = Path(d)
            (admin / "admission.json").write_bytes(b'{"phase":"open"}')
            (admin / "generation.json").write_bytes(b'{"mode":"enabled"}')
            host = Mock()
            host.generation_lock.return_value = nullcontext()
            host.revoke_generation.side_effect = OSError("simulated unlink/fsync failure")
            host.job_absent_and_worker_gone.return_value = True
            supervisor = Mock()
            with self.assertRaises(LocalStopError):
                withdraw_and_stop(host, lambda: write(admin, "admission.json", b'{"phase":"stop"}',
                                                       os.getgid(), 0o640), supervisor)
            self.assertEqual((admin / "admission.json").read_bytes(), b'{"phase":"stop"}')
            self.assertTrue((admin / "generation.json").exists())
            supervisor.assert_called_once()
            host.unload_and_terminate_managed_worker.assert_called_once()

    def test_explicit_stop_reports_success_only_after_verified_absence(self):
        host = Mock()
        host.generation_lock.return_value = nullcontext()
        host.job_absent_and_worker_gone.return_value = True
        fence, supervisor = Mock(), Mock()
        withdraw_and_stop(host, fence, supervisor)
        fence.assert_called_once()
        supervisor.assert_called_once()
        host.revoke_generation.assert_called_once()
        host.unload_and_terminate_managed_worker.assert_called_once()
        host.job_absent_and_worker_gone.return_value = False
        with self.assertRaises(LocalStopError):
            withdraw_and_stop(host, fence, supervisor)

    def test_no_fetch_without_review_authority(self):
        host = p.RootHost.__new__(p.RootHost)
        host.service_child = Mock(side_effect=AssertionError("must not fetch"))
        with patch("production.os.path.lexists", return_value=False):
            self.assertEqual(host.fetch(0, p.BASE), b"")
        host.service_child.assert_not_called()

    def test_no_worker_ack_output_from_wrong_child(self):
        host = p.RootHost.__new__(p.RootHost)
        host.probe = Mock(return_value=b"unparseable")
        self.assertEqual(host.worker_ack(), {})
        host.probe.return_value = b"bad"
        self.assertFalse(host.worker_idle())

if __name__ == "__main__":
    unittest.main(verbosity=2)
