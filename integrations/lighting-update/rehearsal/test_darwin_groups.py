"""Pure group-policy regression; no account, process or launchd operations."""
import importlib.util
import builtins
import contextlib
import json
import symtable
from types import SimpleNamespace
from unittest.mock import patch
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
        driver=self.driver; root=Path("/private/var/tmp/mock-credential-fixture")
        for result,accepted in [
            ([445,445,445,445,[445],True,True],True),
            ([445,445,445,445,[445,0],True,True],False),
            ([445,445,445,445,[445],True,False],False),
            ([445,445,445,445,[445],False,True],False),
        ]:
            fake=SimpleNamespace(returncode=0,stdout=json.dumps(result).encode())
            with patch.object(driver.tempfile,"TemporaryDirectory",return_value=contextlib.nullcontext(str(root))), \
                 patch.object(driver.os,"chown"),patch.object(driver.P,"chmod"), \
                 patch.object(driver,"install") as install,patch.object(driver.subprocess,"run",return_value=fake) as run:
                if accepted:driver.verify_actual_child(445)
                else:
                    with self.assertRaises(RuntimeError):driver.verify_actual_child(445)
                self.assertEqual(install.call_count,2)
                install.assert_any_call(root/"own-group",b"fixture",445,0o440)
                install.assert_any_call(root/"wheel-only",b"fixture",0,0o440)
                self.assertEqual(run.call_args.kwargs["user"],445)
                self.assertEqual(run.call_args.kwargs["group"],445)
                self.assertEqual(run.call_args.kwargs["extra_groups"],[])

if __name__=="__main__":unittest.main()
