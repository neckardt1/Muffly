"""Exercise the pinned release path inside test-db-release.sh's disposable Git and TLS fixture."""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
from unittest.mock import patch


def shell(*args, data=None):
    return subprocess.check_output(args, input=data, text=True).strip()


def rejected(action, message):
    try:
        action()
    except runner.Stop as error:
        assert message in str(error), error
    else:
        raise AssertionError(f"Expected rejection: {message}")


sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("db_release", Path(__file__).with_name("db-release.py"))
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)

# Neither a real PostgreSQL message nor a forged code may disclose fixture tokens.
for stderr, expected in (
    (b"ERROR:  42501: fake-secret with row details", "; SQLSTATE 42501"),
    (b"ERROR:  TOKEN: fake-secret", ""),
    (b'pg_restore: error: ERROR: role "fake-secret" does not exist', "; missing role or extension"),
):
    result = subprocess.CompletedProcess([], 1, b"fake-secret", stderr)
    assert runner.failure("Fixture stage", result) == f"Fixture stage failed (exit 1{expected})"

box, base = sys.argv[1:3]
db = [*runner.docker_command(), "exec", "-i", "-u", "postgres", box, "psql", "-XqAtv", "ON_ERROR_STOP=1"]
state = Path(os.environ["NECKARDT_APPS_RUNNER_DIR"])
cfg = json.loads((state / "config.json").read_text())
assert cfg["host"] == "127.0.0.1" and cfg["user"] == "postgres"
assert not runner.uses_live_baseline(cfg)
direct = dict(cfg, host=f"db.{runner.LIVE_PROJECT}.supabase.co", port=5432)
assert runner.uses_live_baseline(direct)
pooler = dict(direct, host="example.pooler.supabase.com", user="operator." + runner.LIVE_PROJECT)
assert runner.uses_live_baseline(pooler)
assert not runner.uses_live_baseline(dict(pooler, user="operator.other"))
rejected(lambda: runner.uses_live_baseline(dict(pooler, port=6543)), "session endpoint")

history = "supabase_migrations.schema_migrations"
rows = [("20260101000001", "initial", ["select 1", "select 2"]),
        ("20260102000001", "fixture_hosted_only", ["select 3"])]
shell(*db, data=f"""truncate {history};
    insert into {history} values ('20260101000001','initial',array['select 1','select 2']),
    ('20260102000001','fixture_hosted_only',array['select 3']);""")
digest = hashlib.sha256()
for version, name, statements in rows:
    statement_hash = hashlib.sha256(json.dumps(statements).encode()).hexdigest()
    digest.update(f"{version}\t{name}\t{statement_hash}\n".encode())
tree = runner.git("ls-tree", "-z", f"{base}:{runner.MIGRATIONS}")
migrations = Path(runner.MIGRATIONS)
candidate = "20261129120000_fixture_note.sql"
(migrations / candidate).write_text("alter table public.fixture add column note text;\n")
source = Path("apps/backend/supabase/functions/drill/index.ts")
source.write_text("export const value = 1;\n")
shell("git", "add", str(migrations / candidate), str(source))
shell("git", "commit", "-qm", "append fixture migration")
head = shell("git", "rev-parse", "HEAD")
shell("git", "update-ref", "refs/remotes/origin/main", head)
# A mixed release needs neither an Edge receipt nor custom probes.
assert not (state / "checks" / f"{base}.restore.sql").exists()
assert not (state / "checks" / f"{head}.smoke.sql").exists()
args = argparse.Namespace(command="deploy", base=base, release=head, apply=False)

# Only this test process substitutes synthetic digests and selects its loopback fixture.
with patch.object(runner, "uses_live_baseline", lambda config: config == cfg), \
     patch.object(runner, "BASELINE_GIT_SHA256", hashlib.sha256(tree).hexdigest()), \
     patch.object(runner, "BASELINE_LEDGER_SHA256", digest.hexdigest()):
    def deploy():
        runner.release(args)

    def drift(change, undo, reason="differs from the pinned baseline"):
        backups = set(state.glob("*.dump"))
        shell(*db, data=change)
        try:
            rejected(deploy, reason)
            assert set(state.glob("*.dump")) == backups
        finally:
            shell(*db, data=undo)

    drift(f"update {history} set statements=array['select 1, select 2'] where name='initial'",
          f"update {history} set statements=array['select 1','select 2'] where name='initial'")
    drift(f"delete from {history} where name='fixture_hosted_only'",
          f"insert into {history} values ('20260102000001','fixture_hosted_only',array['select 3'])")
    drift(f"insert into {history} values ('20261129000000','unexpected',array['select 4'])",
          f"delete from {history} where name='unexpected'", "ledger count differs from Git")

    (migrations / "20260101000000_initial.sql").write_text("select 5;\n")
    shell("git", "commit", "-qam", "drift in synthetic Git prefix")
    bad = shell("git", "rev-parse", "HEAD")
    rejected(lambda: runner.verify_git_baseline(bad), "Git migration history")
    # The deploy commands still resolve their immutable base and head from the fixture main ref.

    # Exercise the runner's real staging and CLI dry run for a candidate supplied by the
    # operator. Stop at the very next step so those bytes can never be applied.
    if len(sys.argv) == 4:
        plan_file = Path(sys.argv[3])
        shell("git", "switch", "-q", "--detach", base)
        (migrations / plan_file.name).write_bytes(plan_file.read_bytes())
        shell("git", "add", str(migrations / plan_file.name))
        shell("git", "commit", "-qm", "candidate for planning only")
        plan_head = shell("git", "rev-parse", "HEAD")
        shell("git", "update-ref", "refs/remotes/origin/main", plan_head)
        args.release = plan_head
        with patch.object(runner, "backup", side_effect=runner.Stop("verified plan")) as checkpoint:
            rejected(deploy, "verified plan")
            checkpoint.assert_called_once()
        print(f"Dry run planned only {plan_file.name}; no candidate apply.", flush=True)
        args.release = head
        shell("git", "update-ref", "refs/remotes/origin/main", head)
        shell("git", "switch", "-q", "--detach", head)

    marker = subprocess.run(db, input=runner.HISTORY_MARKER, capture_output=True)
    assert marker.returncode != 0 and b"Historical migration must never execute" in marker.stderr
    deploy()
    assert shell(*db, data=f"select count(*) from {history}") == "2"
    args.apply = True
    # The main tip must still be current after rehearsal.
    with patch.object(runner, "rehearse", lambda *_: shell("git", "update-ref", "refs/remotes/origin/main", base)):
        rejected(deploy, "exact fetched main tip")
    shell("git", "update-ref", "refs/remotes/origin/main", head)
    assert shell(*db, data=f"select count(*) from {history}") == "2"
    deploy()
    assert shell(*db, data="select count(*) from public.fixture where enabled and note is null") == "3"
    assert shell(*db, data=f"select string_agg(name,',' order by version) from {history}") == \
        "initial,fixture_hosted_only,fixture_note"

    args.base = head
    args.apply = False
    drift(f"update {history} set statements=array['select 1'] where name='fixture_note'",
          f"update {history} set statements=array['alter table public.fixture add column note text'] "
          "where name='fixture_note'", "migration ledger differs from Git at " + candidate)

    # Reproduce the hosted order on this loopback source. Use the actual SQL files
    # and substitute only the fixture's own base commit, like the fixture pins above.
    shell("git", "switch", "-q", "--detach", head)
    repo = Path(__file__).resolve().parents[1]
    for name in (runner.FEEDBACK, runner.HEIC):
        (migrations / name).write_bytes((repo / migrations / name).read_bytes())
    shell("git", "add", str(migrations))
    shell("git", "commit", "-qm", "reconcile recorded feedback and append HEIC")
    args.release = shell("git", "rev-parse", "HEAD")
    shell("git", "update-ref", "refs/remotes/origin/main", args.release)
    rejected(deploy, "Cannot replay")
    args.adopt_prototype_feedback = True
    rejected(deploy, "exact reviewed")
    with patch.object(runner, "FEEDBACK_BASE", head):
        rejected(deploy, "ledger count")
        feedback = (migrations / runner.FEEDBACK).read_text()
        shell(*db, data=f"""create schema photos;
            create table photos.jobs(edition int);
            create table photos.batches(id int);
            create function photos.prefix(photos.jobs) returns text language sql as $$select 'fixture/'::text$$;
            insert into photos.jobs values(0);
            insert into {history} values ('20261231004743','prototype_feedback',array[$sql${feedback}$sql$]);""")
        row = "where name='prototype_feedback'"
        drift(f"update {history} set statements=array[rtrim(statements[1],chr(10))] {row}",
              f"update {history} set statements=array[$sql${feedback}$sql$] {row}", "byte-identical")
        drift(f"update {history} set version='20261231003500' {row}",
              f"update {history} set version='20261231004743' {row}", "ledger differs")
        drift(f"insert into {history} values ('20261231004759','extra',array['select 1'])",
              f"delete from {history} where name='extra'", "ledger count")
        for name in (runner.FEEDBACK, runner.HEIC, "20261231004900_extra.sql"):
            (migrations / name).write_bytes(b"select 1;")
            shell("git", "add", str(migrations))
            shell("git", "commit", "-qm", "unexpected release")
            bad = shell("git", "rev-parse", "HEAD")
            shell("git", "update-ref", "refs/remotes/origin/main", bad)
            with patch.object(args, "release", bad):
                rejected(deploy, "exact reviewed")
            shell("git", "switch", "-q", "--detach", args.release)
        shell("git", "update-ref", "refs/remotes/origin/main", args.release)
        smoke = state / "checks" / (args.release + ".smoke.sql")
        smoke.write_text("select not heic and not accepts_heic and photos.export_path(j,'result')"
                         "='fixture/result.jpg' from photos.jobs j")
        deploy()
        assert shell(*db, data=f"select count(*) from {history}") == "4"
        args.apply = True
        deploy()
        rejected(deploy, "ledger count")
        assert shell(*db, data=f"select count(*) from {history}") == "5"
        args.adopt_prototype_feedback = args.apply = False
        args.base = args.release
        deploy()  # Normal releases resume from the verified commit without adoption.

print("Pinned baseline accepted the fixture and rejected historical and unexpected changes.")
