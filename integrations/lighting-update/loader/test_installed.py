"""Use offline evidence and test doubles only. Never instantiate the privileged adapter."""

import json
from pathlib import Path
import subprocess
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent)]
# ruff: noqa: E402
import installed
from supervisor import Approval, OPERATOR, PINS
from release import ABI, CHANGE, FIXED, digest, canonical


class InstallationTests(unittest.TestCase):
    def test_uninstalled_role_refuses_entry(self):
        with self.assertRaises(ValueError):
            installed.InstalledPort(None, None)
        check = subprocess.run([sys.executable, "-ISB", HERE / "selector.py"], capture_output=True)
        self.assertNotEqual(check.returncode, 0)
        self.assertFalse(check.stdout)

    def test_node_and_python_pins_agree_with_reviewed_runtime(self):
        code = """import {MODES,MANAGER,ABI,BASELINE} from "./authority.mjs";
console.log(JSON.stringify({MODES,MANAGER,ABI,BASELINE}))"""
        result = json.loads(subprocess.check_output(["node", "--input-type=module", "-e", code], cwd=HERE))
        self.assertEqual(result["MANAGER"], OPERATOR)
        self.assertEqual(result["BASELINE"], installed.BASELINE)
        self.assertEqual(result["ABI"], ABI)
        for name, (job, entry) in PINS.items():
            self.assertEqual(result["MODES"][name]["job"], job)
            self.assertEqual(result["MODES"][name]["pin"], entry)
        runtime = HERE.parents[1] / "lighting-mini"
        self.assertEqual(digest((runtime / "serve.js").read_bytes()), PINS["locked"][1])
        self.assertEqual(
            digest(canonical({key: digest((runtime / key).read_bytes()) for key in FIXED + CHANGE})),
            installed.BASELINE,
        )

    def test_host_activation_manifest_is_not_a_trust_source(self):
        data = {
            name: ("synthetic " + name).encode()
            for name in ("manager", "entry", "authority", "guarded", "checkpoint", "selector")
        }
        pins = installed.Bootstrap(**{k: digest(v) for k, v in data.items()})
        host = Mock()
        host.installation_verified.return_value = False
        model = SimpleNamespace(host=host, bootstrap=pins)
        with self.assertRaises(ValueError), patch("installed.sealed", side_effect=AssertionError):
            installed.InstalledPort.check_installation(model)

    def test_consume_the_current_epoch_only_under_short_operator_lock(self):
        from contextlib import nullcontext

        approval = Approval("locked", "e" * 32, OPERATOR, *PINS["locked"])
        host = Mock()
        host.generation_lock.return_value = nullcontext()
        model = SimpleNamespace(
            host=host, approval=lambda: approval, gid=123, verified_pin=lambda target: installed.BASELINE
        )
        record = dict(
            mode="locked",
            epoch=approval.epoch,
            manager=OPERATOR,
            target="runtime",
            pin=installed.BASELINE,
            job=approval.job,
            abi=ABI,
            phase="open",
            nonce="b" * 32,
        )
        with patch("installed.write") as store:
            for k in ["mode", "epoch", "manager", "pin", "job"]:
                with self.assertRaises(ValueError):
                    installed.InstalledPort.publish(model, dict(record, **{k: "changed"}))
            store.assert_not_called()
            installed.InstalledPort.publish(model, record)
            store.assert_called_once_with(installed.ADMIN, "admission.json", canonical(record), 123, 0o640)

    def test_untrusted_module_hash_cannot_be_derived_from_new_bytes(self):
        source = HERE.parents[1] / "lighting-mini"

        def file(path, limit):
            return (source / path.name).read_bytes()

        with patch("installed.sealed", side_effect=file):
            self.assertEqual(installed.inventory("runtime", installed.BASELINE), installed.BASELINE)
            with self.assertRaises(ValueError):
                installed.inventory("runtime", "b" * 64)
            with self.assertRaises(ValueError):
                installed.inventory("../runtime", installed.BASELINE)


if __name__ == "__main__":
    unittest.main(verbosity=2)
