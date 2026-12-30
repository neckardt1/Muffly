"""Pure exact ps/launchctl race checks; no system or process signals."""
import importlib.util
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch
import unittest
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
