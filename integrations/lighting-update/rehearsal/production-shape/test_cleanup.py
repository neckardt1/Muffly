"""Ordinary-user pure cleanup tests: command results mocked; no process is started."""
import json, hashlib, pathlib, unittest, types
from production_shape import cleanup_verified, SOURCE_PINS, worker_kernel_groups_valid, WORKER_CREDENTIAL_HELPER
ROOT=pathlib.Path('/private/var/tmp/muffly-system-integration-'+'a'*32)
class Cleanup(unittest.TestCase):
    def mock(self,bad=None,rc=None):
        calls=[]
        def run(*args):
            calls.append(args)
            code=113 if args[0]=='/bin/launchctl' else 1
            if len(calls)==bad:code=rc
            return types.SimpleNamespace(returncode=code)
        return run,calls
    def test_confirmed_absent(self):
        cmd,calls=self.mock()
        self.assertTrue(cleanup_verified(ROOT,499,cmd))
        self.assertEqual(len(calls),5)
        self.assertIn(('/usr/bin/pgrep','-U','499','.*'),calls)
        self.assertIn(('/usr/bin/pgrep','-u','499','.*'),calls)
    def test_all_unconfirmed_results_refused(self):
        for bad in range(1,6):
            for rc in (0,2):
                with self.subTest(check=bad,rc=rc):
                    cmd,calls=self.mock(bad,rc)
                    with self.assertRaises(RuntimeError):cleanup_verified(ROOT,499,cmd)
                    self.assertEqual(len(calls),5)
    def test_kernel_group_subsets(self):
        uid=499;allowed={uid,12,61,100,701}
        for actual in ({uid},{uid,12,61},{uid,701},allowed):
            self.assertTrue(worker_kernel_groups_valid(uid,actual,allowed))
        for actual in (set(),{12},{uid,0},{uid,20},{uid,80},{uid,498},{uid,700},{uid,999}):
            self.assertFalse(worker_kernel_groups_valid(uid,actual,allowed))
        for unexpected in (0,20,80,498):
            self.assertFalse(worker_kernel_groups_valid(uid,{uid},allowed|{unexpected}))
        compile(WORKER_CREDENTIAL_HELPER%(uid,sorted(allowed),"/synthetic/own","/synthetic/other"),"<fixture-helper>","exec")
    def test_input_pins(self):
        base=pathlib.Path(__file__).resolve().parent
        self.assertEqual(SOURCE_PINS,json.loads((base/'source-pins.json').read_bytes()))
        for name,pin in SOURCE_PINS.items():
            self.assertEqual(hashlib.sha256((base/'source'/name).read_bytes()).hexdigest(),pin)

if __name__=='__main__':unittest.main()
