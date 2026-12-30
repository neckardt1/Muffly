"""Pure group-policy regression; no account, process or launchd operations."""
import importlib.util
import builtins
import contextlib
import os
import stat
import tempfile
import json
import symtable
from types import SimpleNamespace
from unittest.mock import patch, Mock
from pathlib import Path
import unittest
spec=importlib.util.spec_from_file_location("fixture_port",Path(__file__).parent/"ci-inputs/system_integration_port.py")
port=importlib.util.module_from_spec(spec);spec.loader.exec_module(port)

class IntrinsicGroups(unittest.TestCase):
    def test_only_known_inherited_groups(self):
        names={445:"_mufflyrehearsal",12:"everyone",61:"localaccounts",100:"_lpoperator",
               701:"com.apple.sharepoint.group.1",80:"admin",20:"staff",0:"wheel",650:"custom",444:"_mufflylighting"}
        common={12,61,100,701};good={445,*common}
        self.assertTrue(port.restricted_group_set(445,good,common,names,set(),444))
        for bad in ({80},{20},{0},{650},{444}):
            self.assertFalse(port.restricted_group_set(445,good|bad,common|bad,names,set(),444))
        self.assertFalse(port.restricted_group_set(445,good,common,names,{100},444))
        self.assertFalse(port.restricted_group_set(445,good,common-{701},names,set(),444))
        self.assertFalse(port.restricted_group_set(445,good-{445},common,names,set(),444))

class CredentialFixture(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        path=Path(__file__).parent/"root_driver_ci.py"
        spec=importlib.util.spec_from_file_location("fixture_driver",path)
        cls.driver=importlib.util.module_from_spec(spec);spec.loader.exec_module(cls.driver)

    def test_static_no_unresolved_global_references(self):
        path=Path(__file__).parent/"root_driver_ci.py"
        tree=symtable.symtable(path.read_text(),str(path),"exec")
        known={x.get_name() for x in tree.get_symbols() if x.is_assigned() or x.is_imported()}
        known |= set(dir(builtins))|{"__name__","__file__","__package__"}
        missing=set()
        def visit(t):
            missing.update(x.get_name() for x in t.get_symbols() if x.is_global() and x.is_referenced() and x.get_name() not in known)
            for child in t.get_children():visit(child)
        visit(tree)
        self.assertEqual(missing,set())

    def test_actual_guard_call_path_with_fake_child_and_files(self):
        driver=self.driver; root=Path("/private/var/tmp/mock-credential-fixture"); python=root/"python/bin/python3.9"
        for result,accepted in [
            ([445,445,445,445,[445],True,True,True,True,True],True),
            ([445,445,445,445,[445,0],True,True,True,True,True],False),
            ([445,445,445,445,[445],True,False,True,True,True],False),
            ([445,445,445,445,[445],False,True,True,True,True],False),
            ([445,445,445,445,[445],True,True,False,True,True],False),
            ([445,445,445,445,[445],True,True,True,False,True],False),
            ([445,445,445,445,[445],True,True,True,True,False],False),
        ]:
            fake=(0,json.dumps(result).encode())
            with patch.object(driver,"credential_dir",return_value=root/"credentials"), \
                 patch.object(driver,"install") as install,patch.object(Path,"symlink_to") as link, \
                 patch.object(driver,"seal_link") as seal,patch.object(driver,"run_restricted_child",return_value=fake) as run:
                if accepted:driver.verify_actual_child(445,root,python)
                else:
                    with self.assertRaises(RuntimeError):driver.verify_actual_child(445,root,python)
                self.assertEqual(install.call_count,4)
                self.assertEqual(link.call_count,2)
                seal.assert_any_call(root/"credentials"/"own-link",445)
                seal.assert_any_call(root/"credentials"/"root-only-link",445,0o700)
                install.assert_any_call(root/"credentials"/"own-group",b"fixture",445,0o440)
                install.assert_any_call(root/"credentials"/"wheel-only",b"fixture",0,0o440)
                install.assert_any_call(root/"credentials"/"stderr-readable",b"",445,0o660)
                install.assert_any_call(root/"credentials"/"stderr-write-only",b"",445,0o620)
                self.assertEqual(run.call_args.args[0][0],str(python))
                self.assertEqual(run.call_args.args[1],445)

    def test_actual_fixture_mode_despite_restrictive_umask(self):
        driver=self.driver
        # Ordinary user real mkdir/chmod, no account or ownership change.
        with tempfile.TemporaryDirectory() as d:
            prev=os.umask(0o077)
            try:
                with patch.object(driver.os,"chown"):
                    root=driver.credential_dir(Path(d),os.getegid())
                self.assertEqual(stat.S_IMODE(root.stat().st_mode),0o750)
            finally:os.umask(prev)

    @unittest.skipUnless(hasattr(os,"lchmod"),"Darwin symlink mode support required")
    def test_real_link_mode_with_umask_and_nondereferencing(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d);target=root/"target";target.write_bytes(b"fake")
            target.chmod(0o640);link=root/"link"
            prev=os.umask(0o077)
            try:link.symlink_to("target")
            finally:os.umask(prev)
            self.assertEqual(stat.S_IMODE(link.lstat().st_mode),0o700)
            os.lchmod(link,0)
            with self.assertRaises(PermissionError):os.readlink(link)
            os.lchmod(link,0o550)
            self.assertEqual(os.readlink(link),"target")
            self.assertEqual(stat.S_IMODE(link.lstat().st_mode),0o550)
            self.assertEqual(stat.S_IMODE(target.stat().st_mode),0o640)
            self.assertEqual(target.read_bytes(),b"fake")
    def test_actual_read_write_descriptor_permission(self):
        with tempfile.TemporaryDirectory() as d:
            f=Path(d)/"stderr";f.touch()
            f.chmod(0o200)
            try:
                with self.assertRaises(PermissionError):os.open(f,os.O_RDWR|os.O_NOFOLLOW)
                f.chmod(0o600)
                fd=os.open(f,os.O_RDWR|os.O_NOFOLLOW);os.close(fd)
            finally:f.chmod(0o600)
    def test_tracked_child_timeout_and_stale_identity(self):
        driver=self.driver
        for running in (True,False):
            child=Mock();child.pid=123;child.stdout=Mock()
            child.communicate.side_effect=driver.subprocess.TimeoutExpired(["fake"],1)
            child.poll.return_value=None if running else 0
            with patch.object(driver.subprocess,"Popen",return_value=child) as popen, \
                 patch.object(driver,"cmd",return_value=SimpleNamespace(returncode=0,stdout=b"445")), \
                 patch.object(driver.os,"getpgid",return_value=123),patch.object(driver.os,"getsid",return_value=123), \
                 patch.object(driver.os,"killpg") as kill:
                with self.assertRaises(RuntimeError):
                    driver.run_restricted_child(["fake"],445,1)
                self.assertTrue(popen.call_args.kwargs["start_new_session"])
                self.assertEqual(popen.call_args.kwargs["extra_groups"],[])
                if running:kill.assert_called_once_with(123,driver.signal.SIGKILL)
                else:kill.assert_not_called()
                child.stdout.close.assert_called_once()

if __name__=="__main__":unittest.main()
