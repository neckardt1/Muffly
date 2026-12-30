"""Pure wrapper regressions. No privileged commands, actual system or accounts."""
import importlib.util
import contextlib
import json
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch, Mock
import unittest
spec=importlib.util.spec_from_file_location("driver",Path(__file__).parent/"root_driver_ci.py")
driver=importlib.util.module_from_spec(spec);spec.loader.exec_module(driver)

class ShapeWrapper(unittest.TestCase):
    def test_fresh_process_and_failure(self):
        root=Path("/private/var/tmp/muffly-system-integration-"+"a"*32)
        stage=Path("/private/var/tmp/sealed-fixture")
        src=stage/"production-shape-source"
        python=root/"python/bin/python3.9";py_source=python.parent.parent;py_pin="b"*64
        with patch.object(driver,"shape_source",return_value=src),patch.object(driver,"read_fixture_python",return_value=(python,py_source,py_pin)),patch.object(driver.subprocess,"run",return_value=SimpleNamespace(returncode=0)) as run:
            driver.exercise_production_shape(root,stage,445)
            args=run.call_args.args[0]; kw=run.call_args.kwargs
            self.assertEqual(args[:3],[str(python),"-ISB","-c"])
            self.assertEqual(args[-6:],[str(root),str(stage),str(src),"445",str(py_source),py_pin])
            self.assertEqual(kw["env"]["HOME"],"/var/empty")
            self.assertNotIn("GH_TOKEN",kw["env"])
            run.return_value=SimpleNamespace(returncode=1)
            with self.assertRaises(RuntimeError):driver.exercise_production_shape(root,stage,445)

    def test_cleanup_delegates_to_exact_reviewed_destroy(self):
        root=Path("/private/var/tmp/muffly-system-integration-"+"a"*32)
        stage=Path("/private/var/tmp/sealed-fixture")
        destroy=Mock()
        with patch("runpy.run_path",return_value={"destroy_fixture":destroy}) as run:
            driver.destroy_all_fixtures(root,stage,445)
            run.assert_called_once_with(str(stage/"production_shape.py"))
            destroy.assert_called_once_with(root,445,driver.cmd,driver.remove_account)

    def test_main_cleanup_even_if_production_shape_fails(self):
        stage=Path("/private/var/tmp/sealed-fixture")
        root=Path("/private/var/tmp/muffly-system-integration-"+"a"*32)
        for failed in (False,True):
            with patch.object(driver,"gate"),patch.object(driver.os,"umask"),patch.object(driver.tempfile,"TemporaryDirectory",return_value=contextlib.nullcontext(str(stage))),patch.object(driver,"unpack_packet"),patch.object(driver,"account",return_value=445),patch.object(driver,"prepare_direct_python",return_value=root/"python/bin/python3.9"),patch.object(driver,"verify_actual_child") as credential,patch.object(driver.secrets,"token_hex",return_value="a"*32),patch.object(driver.P,"mkdir"),patch.object(driver,"seal"),patch.object(driver,"exercise") as core,patch.object(driver,"exercise_production_shape",side_effect=RuntimeError("mock shape failure") if failed else None) as shape,patch.object(driver,"destroy_all_fixtures") as destroy,patch.object(driver.sys,"argv",["driver.py","packet","a"*64]):
                if failed:
                    with self.assertRaises(RuntimeError):driver.main()
                else:driver.main()
                credential.assert_called_once_with(445,root,root/"python/bin/python3.9")
                core.assert_called_once_with(root,stage,445)
                shape.assert_called_once_with(root,stage,445)
                destroy.assert_called_once_with(root,stage,445)

    def test_exact_extension_pin_allowlist_and_wrapper_source(self):
        p=Path(__file__).parent/"production-shape"
        manifest=json.loads((p/"source-pins.json").read_bytes())
        self.assertEqual(len(manifest),16)
        self.assertEqual(driver.SOURCE_PINS["production_shape.py"],driver.digest((p/"production_shape.py").read_bytes()))
        for n,pin in manifest.items():
            self.assertEqual(driver.SOURCE_PINS["prodshape_"+n],pin)
            self.assertEqual(driver.digest((p/"source"/n).read_bytes()),pin)

if __name__=="__main__":unittest.main()
