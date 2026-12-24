"""Exercise SQL preflight with temporary Git history and no database."""
from contextlib import chdir
import importlib.util
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("db_release", Path(__file__).with_name("db-release.py").resolve())
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)

MIGRATION = "20260102000000_feature.sql"


def commit():
    runner.git("add", "-A")
    runner.git("-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture")
    return runner.git("rev-parse", "HEAD").decode().strip()


class MixedRelease(unittest.TestCase):
    def setUp(self):
        self.enterContext(chdir(self.enterContext(tempfile.TemporaryDirectory())))
        runner.git("init", "-q", "-b", "main")
        self.migrations = Path(runner.MIGRATIONS)
        self.migrations.mkdir(parents=True)
        self.initial = self.migrations / "20260101000000_initial.sql"
        self.initial.write_text("select 1;")
        self.base = commit()
        runner.git("update-ref", "refs/remotes/origin/main", self.base)
        self.enterContext(patch.object(runner, "verify_git_baseline"))
        self.enterContext(patch.object(runner, "query", side_effect=AssertionError("Unexpected database access")))

    def preflight(self):
        runner.release(SimpleNamespace(command="preflight", base=self.base, release=commit()))

    def test_mixed_changes_plan_only_appended_migrations(self):
        (self.migrations / MIGRATION).write_text("select 2;")
        second = "20260103000000_second.sql"
        (self.migrations / second).write_text("select 3;")
        shared = self.migrations.parent / "functions/_shared"
        shared.mkdir(parents=True)
        (shared / "lib.ts").write_text("export const n = 1;")
        with patch("builtins.print") as output:
            self.preflight()
            output.assert_called_once_with(f"Pending SQL: {MIGRATION}, {second}")

    def test_no_sql(self):
        (self.migrations.parent / "config.toml").write_text("# updated")
        with self.assertRaisesRegex(runner.Stop, "No appended migration"):
            self.preflight()

    def test_history_edits_still_fail(self):
        self.initial.write_text("select 2;")
        with self.assertRaisesRegex(runner.Stop, "Historical migrations changed"):
            self.preflight()

    def test_symlink_is_not_a_migration(self):
        (self.migrations / MIGRATION).symlink_to(self.initial.name)
        with self.assertRaisesRegex(runner.Stop, "regular SQL migration"):
            self.preflight()

    def test_executable_is_not_a_migration(self):
        migration = self.migrations / MIGRATION
        migration.write_text("select 2;")
        migration.chmod(0o755)
        with self.assertRaisesRegex(runner.Stop, "regular SQL migration"):
            self.preflight()


if __name__ == "__main__":
    unittest.main()
