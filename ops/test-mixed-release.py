"""Test mixed-release preflight with temporary Git history and no database."""
from contextlib import chdir
from copy import deepcopy
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("db_release", Path(__file__).with_name("db-release.py").resolve())
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)

MIGRATION = "20260102000000_feature.sql"
SOURCES = {"recall-grade": "grade.ts", "neckardt-apps-mcp": "apps/cards.ts"}


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value)


def commit():
    runner.git("add", "-A")
    runner.git("-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture")
    return runner.git("rev-parse", "HEAD").decode().strip()


class MixedRelease(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        repo = root / "repo"
        repo.mkdir()
        self.enterContext(chdir(repo))
        self.state = root / "state"
        self.state.mkdir(mode=0o700)
        self.enterContext(patch.dict("os.environ", NECKARDT_APPS_RUNNER_DIR=str(self.state)))
        self.enterContext(patch.object(runner, "LIVE_PROJECT", "fixture"))
        self.enterContext(patch.object(runner, "query", side_effect=AssertionError("Unexpected database access")))
        self.enterContext(patch.object(runner, "verify_git_baseline", side_effect=runner.Stop("scope accepted")))
        self.cfg = dict(host="db.fixture.supabase.co", user="postgres", port=5432, database="postgres",
                        passfile="/unused", supabase_rehearsal=True)
        self.migrations = Path(runner.MIGRATIONS)
        self.functions = Path(runner.FUNCTIONS)
        for slug, source in SOURCES.items():
            write(self.functions / slug / "index.ts", "export {};")
            write(self.functions / slug / source, "export const n = 0;")
        write(self.functions.parent / "config.toml", "\n".join(
            f"[functions.{slug}]\nverify_jwt = false" for slug in SOURCES))
        write(self.functions / "_shared/lib.ts", "export {};")
        write(self.functions / "recall-grade/deno.json", "{}")
        write(self.migrations / "20260101000000_initial.sql", "select 1;")
        runner.git("init", "-q", "-b", "main")
        self.base = commit()
        write(self.migrations / MIGRATION, "select 2;")
        self.sql = commit()
        for slug, source in SOURCES.items():
            write(self.functions / slug / source, "export const n = 1;")
        self.head = commit()
        runner.git("update-ref", "refs/remotes/origin/main", self.head)
        self.path = self.state / (self.head + ".edge.json")
        self.record = dict(project="fixture", base=self.base, release=self.head, migration=MIGRATION,
                           apply_before=int(time.time()) + 3600, functions={})
        for slug in SOURCES:
            tree = runner.git("rev-parse", f"{self.head}:{runner.FUNCTIONS}/{slug}").decode().strip()
            self.record["functions"][slug] = dict(tree=tree, version=7, ezbr_sha256="a" * 64,
                                                  verify_jwt=slug == "recall-grade", passed_smoke="fixture run 42")
        self.save(self.record)

    def save(self, record):
        self.path.write_text(json.dumps(record))
        self.path.chmod(0o600)

    def gate(self, reason, *, base=None, head=None, command="deploy"):
        (self.state / "config.json").write_text(json.dumps(self.cfg))
        args = SimpleNamespace(base=base or self.base, release=head or self.head, command=command, apply=True)
        with self.assertRaisesRegex(runner.Stop, reason):
            runner.release(args)

    def test_two_deployed_functions_and_sql_only(self):
        self.gate("scope accepted")
        self.path.unlink()
        runner.git("update-ref", "refs/remotes/origin/main", self.sql)
        self.gate("scope accepted", head=self.sql)

    def test_git_only_preflight(self):
        runner.git("update-ref", "refs/remotes/origin/main", self.base)
        with patch.dict("os.environ", NECKARDT_APPS_RUNNER_DIR="/unused"), \
             patch.object(runner, "verify_git_baseline"), patch("builtins.print") as output:
            for head in (self.sql, self.head):
                runner.release(SimpleNamespace(command="preflight", base=self.base, release=head))
            output.assert_any_call("Pending SQL: " + MIGRATION)
            output.assert_called_with("Requires deployed Edge evidence: neckardt-apps-mcp, recall-grade")
            write(self.functions / "_shared/lib.ts", "export const shared = 1;")
            self.gate("unsupported Supabase", head=commit(), command="preflight")

    def test_exact_evidence(self):
        for key, bad in {"project": "other", "base": self.head, "release": self.sql, "migration": "other.sql",
                         "apply_before": 0, "functions": {}}.items():
            with self.subTest(key=key):
                self.save({**self.record, key: bad})
                self.gate("Edge receipt")
        for key, bad in {"tree": "0" * 40, "version": True, "ezbr_sha256": "bad",
                         "passed_smoke": " "}.items():
            with self.subTest(key=key):
                record = deepcopy(self.record)
                record["functions"]["recall-grade"][key] = bad
                self.save(record)
                self.gate("verified deployment evidence")

    def test_verified_live_jwt_settings(self):
        for slug, bad in (("recall-grade", False), ("neckardt-apps-mcp", True), ("neckardt-apps-mcp", 0)):
            with self.subTest(slug=slug, setting=bad):
                record = deepcopy(self.record)
                record["functions"][slug]["verify_jwt"] = bad
                self.save(record)
                self.gate("reviewed Live Beta JWT setting")

    def test_operator_custody_and_withdrawal(self):
        self.path.chmod(0o644)
        self.gate("private exact-release")
        sibling = self.path.with_suffix(".other")
        self.path.rename(sibling)
        self.gate("private exact-release")
        sibling.chmod(0o600)
        self.path.symlink_to(sibling)
        self.gate("private exact-release")

    def test_offline_rehearsal_needs_sql_approval_but_no_edge_deployment(self):
        self.path.unlink()
        with patch.object(runner, "verify_git_baseline"):
            self.gate("Missing private exact-head rehearsal approval", command="rehearse-candidate")

    def test_main_live_project_and_one_migration(self):
        self.gate("Mixed releases require", base=self.sql)
        self.cfg["host"] = "localhost"
        self.gate("Mixed releases require")
        self.cfg["host"] = "db.fixture.supabase.co"
        write(self.migrations / "20260103000000_unrelated.sql", "select 3;")
        extra = commit()
        runner.git("update-ref", "refs/remotes/origin/main", extra)
        self.gate("Mixed releases require", head=extra)
        self.gate("Mixed releases require", command="rehearse")

    def test_config_history_and_source_topology_stay_blocked(self):
        source = self.functions / "recall-grade/grade.ts"
        for name, change in [
            ("config", lambda: write(self.functions.parent / "config.toml", "# config")),
            ("history", lambda: write(self.migrations / "20260101000000_initial.sql", "select 0;")),
            ("dependency", lambda: write(source.with_name("deno.json"), '{"imports":{}}')),
            ("shared", lambda: write(self.functions / "_shared/lib.ts", "export const shared = 1;")),
            ("addition", lambda: write(source.with_name("new.ts"), "export {};")),
            ("deletion", source.unlink),
            ("rename", lambda: source.rename(source.with_name("renamed.ts"))),
            ("mode", lambda: source.chmod(0o755)),
            ("symlink", lambda: (source.unlink(), source.symlink_to("index.ts"))),
        ]:
            with self.subTest(name=name):
                runner.git("checkout", "-q", "--detach", self.head)
                change()
                bad = commit()
                runner.git("update-ref", "refs/remotes/origin/main", bad)
                self.gate("Historical migrations changed" if name == "history" else "unsupported Supabase", head=bad)


if __name__ == "__main__":
    unittest.main()
