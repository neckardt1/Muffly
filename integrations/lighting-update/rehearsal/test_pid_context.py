"""Pure exact ps/launchctl race checks; no system or process signals."""
import importlib.util
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch
import unittest
import runpy
import sys
import tempfile
spec=importlib.util.spec_from_file_location("fixture_port",Path(__file__).parent/"ci-inputs/system_integration_port.py")
port=importlib.util.module_from_spec(spec);spec.loader.exec_module(port)

class PidContext(unittest.TestCase):
    def setUp(self):
        self.argv=["/private/var/tmp/test/node","/private/var/tmp/test/worker.mjs","/private/var/tmp/test"]
        self.raw=" ".join(self.argv).encode()
        self.instance=object.__new__(port.SystemPort)
        self.instance.uid=445;self.instance.argv=self.argv;self.instance.processes=set()
        self.instance.diagnostic=Mock()
        self.instance.target="system/local.fake"
        self.instance.job=Path("/private/var/tmp/test/worker.plist")
        self.instance.node=Path(self.argv[0])
    def test_full_command_compatibility_not_partial(self):
        for sep in (b" ",b"   ",b"\t"):
            self.assertTrue(port.process_context(b"  445"+sep+self.raw+b"\n",445,self.argv))
        for raw in (b"446 "+self.raw,b"445 "+self.raw+b" extra",b"445 "+self.raw.replace(b"/test/",b"/other/"),
                    b"445\n"+self.raw,b"445 "+self.raw+b"\nother"):
            self.assertFalse(port.process_context(raw,445,self.argv))
        spaced=["/Library/Application Support/Test/bin/node","/Library/Application Support/Test/app/entry.mjs"]
        self.assertTrue(port.process_context(b"445   "+" ".join(spaced).encode()+b"\n",445,spaced))
    def test_launch_summary_whitelist_only(self):
        raw=(b"system/local.fixture = {\n  state = spawn scheduled\n"
             b"  runs = 3\n  last exit code = 78: EX_CONFIG\n"
             b"  pid = 12345\n  environment = { PRIVATE = ignored }\n"
             b"  last terminating signal = 9: SIGKILL\n}\n")
        self.assertEqual(port.launch_summary(raw,0),{"print_rc":0,"state":"spawn scheduled",
            "runs":"3","last exit code":"78: EX_CONFIG","pid":"12345",
            "last terminating signal":"9: SIGKILL"})
        self.assertEqual(port.launch_summary(b"state = running\nstate = waiting\nlast exit code = arbitrary secret",0),{"print_rc":0})
        self.assertEqual(port.launch_summary(b"",113),{"print_rc":113})
    def test_label_log_does_not_include_unrelated_lines(self):
        key="local.muffly.vm-integration."+"a"*32
        raw=(key+" EACCES on synthetic stderr\nother process secret\n").encode()
        with patch.object(port,"command",return_value=SimpleNamespace(stdout=raw,returncode=0)) as cmd, patch("builtins.print") as output:
            port.label_log(key)
            self.assertIn(key,cmd.call_args.args[-1])
            self.assertNotIn("other process secret",str(output.call_args_list))
            self.assertIn("EACCES on synthetic stderr",str(output.call_args_list))
            with self.assertRaises(RuntimeError):port.label_log("wrong label")
            cmd.assert_called_once()
    def test_direct_preflight_success_and_failed_readiness_cleanup(self):
        fixture=runpy.run_path(str(Path(__file__).parent/"root_driver_ci.py"))
        fn=fixture["direct_worker_preflight"]
        with tempfile.TemporaryDirectory() as scratch, patch.dict(sys.modules,{"system_integration_port":port}):
            root=Path(scratch)
            for fails in (False,True):
                i=self.instance
                i.root=root;i.pid=Mock(return_value=None);i.stopped=Mock(return_value=True)
                i._process=Mock(return_value=SimpleNamespace(returncode=0,stdout=b"445 "+self.raw+b"\n"))
                i.acknowledgment=Mock(return_value={"pid":42,"phase":"open"})
                p=Mock(pid=42,returncode=0);p.poll=Mock(return_value=None)
                def ready(probe,timeout):
                    self.assertEqual(timeout,45)
                    if fails:raise RuntimeError("synthetic failure")
                    self.assertTrue(probe())
                with patch.dict(fn.__globals__,{"wait":ready}), patch.object(port.subprocess,"Popen",return_value=p):
                    if fails:
                        with self.assertRaisesRegex(RuntimeError,"synthetic failure"):fn(i)
                    else:fn(i)
                p.terminate.assert_called_once();p.wait.assert_called_once_with(timeout=15)
                self.assertEqual(i.stopped.call_count,2)
    def test_pid_disappearance_change_and_stable_mismatch(self):
        i=self.instance
        row=SimpleNamespace(returncode=0,stdout=b"445 wrong")
        gone=SimpleNamespace(returncode=1,stdout=b"")
        for proc,again in ((row,43),(row,None),(gone,42)):
            i._loaded=Mock(side_effect=[(None,42),(None,again)])
            i._process=Mock(return_value=proc)
            self.assertEqual(i.pid(),0)
            self.assertEqual(i.processes,set())
        i.diagnostic.assert_not_called()
        i._loaded=Mock(side_effect=[(None,42),(None,42)])
        i._process=Mock(return_value=row)
        with self.assertRaisesRegex(RuntimeError,"stable fixture"):
            i.pid()
        i.diagnostic.assert_called_once()
        i._loaded=Mock(return_value=(None,42))
        i._process=Mock(return_value=SimpleNamespace(returncode=0,stdout=b"445  "+self.raw+b"\n"))
        self.assertEqual(i.pid(),42)
        self.assertEqual(i.processes,{42})
    def test_stop_never_boots_out_stable_unknown_pid(self):
        i=self.instance
        i._loaded=Mock(side_effect=[(None,42),(None,42)])
        i._process=Mock(return_value=SimpleNamespace(returncode=0,stdout=b"445 wrong"))
        with patch.object(port,"command") as command:
            with self.assertRaisesRegex(RuntimeError,"stable fixture"):
                i.unload()
            command.assert_not_called()
        i._loaded=Mock(side_effect=[(None,42),(None,43),(None,None)])
        with patch.object(port,"command") as command,patch.object(port.time,"sleep"):
            i.unload()
            command.assert_not_called()

if __name__=="__main__":unittest.main()
