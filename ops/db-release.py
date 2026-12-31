#!/usr/bin/env python3
"""Private operator entry point for NeckardtApps database releases."""
import argparse
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import signal
import subprocess
import sys
import tempfile
from urllib.parse import quote
from uuid import uuid4

MIGRATIONS = "apps/backend/supabase/migrations"
CLI_VERSION = "2.75.0"
SANDBOX_URL = "postgresql://postgres@127.0.0.1:5432/rehearsal"
LIVE_PROJECT = "jjgepkhpvslqwzkquqaf"
BASELINE_END = "20261128214746"
# SHA-256 of git ls-tree -z for the approved historical migration directory.
BASELINE_GIT_SHA256 = "1dac57618dc600dd174ffd296caf319ce3d2afa9426df87e9d5117f9ea10177f"
BASELINE_LEDGER_SHA256 = "bf85e7922e40a597fc70a0bad5af10a66a1f413061e11cf94c3faaadbc517b57"
HISTORY_MARKER = b"do $$ begin raise exception 'Historical migration must never execute'; end $$;\n"

# One already-recorded hosted migration, followed by the still-unapplied export.
FEEDBACK_BASE = "fea9d9893d08520778c2a5941049e2b7c0351d5b"
FEEDBACK = "20261231004743_prototype_feedback.sql"
HEIC = "20261231004800_photo_heic_exports.sql"
ADOPTION = [
    (FEEDBACK, "98b72744f4f4c5075a5920946a5c72b977d948097dd41ebf1f40fab18d4ab4ff"),
    (HEIC, "19f13c294065095b1fed990f521e01dae6d8b8f8bb4e128fda628c5d169f368f"),
]

LEDGER = """select json_build_array(version, name, statements)
from supabase_migrations.schema_migrations order by version"""


class Stop(Exception):
    pass


def require(ok, message):
    if not ok:
        raise Stop(message)


def failure(stage, result):
    # Child output can include SQL, credentials and row data. Emit fixed categories only.
    errors = (result.stderr or b"") + b"\n" + (result.stdout or b"")
    code = re.search(rb"(?m)(?:\(SQLSTATE |(?:ERROR|FATAL): +)([0-9A-Z]{5})[:)]", errors)
    detail = ""
    if code and code[1] in {b"08001", b"08006", b"22000", b"22P02", b"23502", b"23503", b"23505",
                            b"23514", b"28000", b"28P01", b"40001", b"40P01", b"42501", b"42601",
                            b"42703", b"42704", b"42883", b"42P01", b"42P07", b"55000", b"57014",
                            b"P0001", b"XX000"}:
        detail = "; SQLSTATE " + code[1].decode()
    elif re.search(rb"(?im)^(?:pg_restore: error: .*?)?ERROR:.*(?:permission denied|must be owner)", errors):
        detail = "; permission or ownership"
    elif re.search(rb'(?im)^(?:pg_restore: error: .*?)?ERROR:.*(?:extension|role) "[^"\r\n]+" (?:does not exist|is not available)', errors):
        detail = "; missing role or extension"
    return f"{stage} failed (exit {result.returncode}{detail})"


def run(stage, args, *, env=None, stdin=None, output=subprocess.PIPE, cwd=None):
    # Child diagnostics can contain SQL, connection details or restored records.
    result = subprocess.run(args, stdin=stdin or subprocess.DEVNULL, stdout=output,
                            stderr=subprocess.PIPE, env=env, cwd=cwd)
    if result.returncode:
        raise Stop(failure(stage, result))
    return result.stdout or b""


def git(*args):
    return run("Git release lookup", ["git", *args])


def migration_files(sha):
    entries = git("ls-tree", "-z", f"{sha}:{MIGRATIONS}").decode().split("\0")
    files = {}
    for entry in entries[:-1]:
        meta, name = entry.split("\t", 1)
        require(meta.startswith("100644 blob "), "Expected a regular SQL migration")
        require(re.fullmatch(r"[0-9]{14}_[a-z0-9_]+\.sql", name), "Unexpected migration filename")
        require(all(old[:14] != name[:14] for old in files), "Duplicate migration version")
        files[name] = git("cat-file", "blob", f"{sha}:{MIGRATIONS}/{name}")
    return files


def live_project_endpoint(cfg):
    host = cfg["host"].lower().rstrip(".")
    direct = host == f"db.{LIVE_PROJECT}.supabase.co"
    pooler = host.endswith(".pooler.supabase.com") and cfg["user"].endswith("." + LIVE_PROJECT)
    return direct or pooler


def uses_live_baseline(cfg):
    if live_project_endpoint(cfg):
        require(cfg["database"] == "postgres" and int(cfg["port"]) == 5432,
                "Use the verified project session endpoint")
        return True
    return False


def verify_git_baseline(sha):
    # Compare the historical filenames, modes and blob identities to the reviewed Git tree.
    entries = git("ls-tree", "-z", f"{sha}:{MIGRATIONS}").split(b"\0")
    prefix = [e for e in entries if e and e.split(b"\t", 1)[1][:14] <= BASELINE_END.encode()]
    require(hashlib.sha256(b"\0".join(prefix) + b"\0").hexdigest() == BASELINE_GIT_SHA256,
            "Git migration history differs from the pinned baseline")


def matches_sql(sql, statements):
    if not isinstance(statements, list) or not statements:
        return False
    rest = sql.strip()
    for i, statement in enumerate(statements):
        if not isinstance(statement, str) or not statement.strip():
            return False
        token = statement.strip()
        if not rest.startswith(token):
            return False
        rest = rest[len(token):].lstrip()
        if not token.endswith(";"):
            if rest.startswith(";"):
                rest = rest[1:].lstrip()
            elif i < len(statements) - 1:
                return False
    return not rest


def query(label, prefix, url, sql, env=None):
    return run(label, [*prefix, "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose",
                       "-d", url, "-c", sql], env=env).decode().strip()


def ledger(label, prefix, url, files, env=None, *, pinned=False):
    sql = LEDGER
    if pinned:
        # Keep historical statement arrays private. PostgreSQL's JSONB serialization preserves
        # their boundaries. Read both the prefix and suffix in the same database snapshot.
        sql = f'''select json_build_array(version, name, case when version collate "C" <= '{BASELINE_END}'
          then to_jsonb(encode(sha256(convert_to(to_jsonb(statements)::text, 'UTF8')), 'hex'))
          else to_jsonb(statements) end)
          from supabase_migrations.schema_migrations order by version collate "C"'''
    rows = [json.loads(row) for row in query(label + " ledger read", prefix, url, sql, env).splitlines()]
    filenames = []
    if pinned:
        digest = hashlib.sha256()
        for version, name, statement_hash in rows:
            if version > BASELINE_END:
                break
            require(re.fullmatch(r"[0-9]{14}", version) and re.fullmatch(r"[a-z0-9_]+", name)
                    and isinstance(statement_hash, str) and re.fullmatch(r"[0-9a-f]{64}", statement_hash),
                    label + " invalid historical migration")
            digest.update(f"{version}\t{name}\t{statement_hash}\n".encode())
            filenames.append(f"{version}_{name}.sql")
        require(digest.hexdigest() == BASELINE_LEDGER_SHA256,
                label + " migration ledger differs from the pinned baseline")
        rows = rows[len(filenames):]
        files = {name: blob for name, blob in files.items() if name[:14] > BASELINE_END}
    require(len(rows) == len(files), label + " migration ledger count differs from Git")
    for (version, name, statements), (filename, blob) in zip(rows, files.items()):
        require(filename == f"{version}_{name}.sql" and matches_sql(blob.decode(), statements),
                label + " migration ledger differs from Git at " + filename)
        if pinned and filename == FEEDBACK:
            # Preserve the hosted statement boundary and every byte, including the final LF.
            require(statements == [blob.decode()], label + " prototype feedback is not byte-identical")
        filenames.append(filename)
    return filenames


def push(label, cmd, url, pending, env=None, *, apply=False):
    args = [*cmd, "db", "push", "--db-url", url, "--yes"]
    if apply:
        run(label + " migration apply", args, env=env)
        return
    result = subprocess.run([*args, "--dry-run"], stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env)
    if result.returncode:
        raise Stop(failure(label + " CLI dry run", result))
    lines = result.stdout.decode().splitlines()
    planned = [s.strip()[2:] for s in lines if s.strip().startswith("• ")]
    require(planned == pending and (planned or "Remote database is up to date." in lines),
            label + " CLI dry run differs from exact release")


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def backup(state, base, url, env):
    # Publish only after pg_dump finishes and the archive can be read.
    with tempfile.TemporaryDirectory(dir=state) as stage:
        dump = Path(stage) / "database.dump"
        run("Source pg_dump", ["pg_dump", "--no-password", "--format=custom",
                              "--file", dump, "--dbname", url], env=env)
        run("Archive read", ["pg_restore", "--file=/dev/null", dump])
        digest = sha256(dump)
        dest = state / f"{base}-{uuid4().hex}.dump"
        dump.rename(dest)
        print(f"Backup {dest.name} sha256 {digest}", flush=True)
        return dest, digest


def docker_command():
    system = "unix:///var/run/docker.sock"
    rootless = f"unix:///run/user/{os.getuid()}/docker.sock"
    endpoint = os.environ.get("DOCKER_HOST", system)
    require(endpoint in (system, rootless), "Use the local system or operator rootless Docker socket")
    return ["docker", "--host=" + endpoint]


@contextmanager
def sandbox(docker, image, *, supabase=False):
    require(re.fullmatch(r"(?:[\w./:-]+@)?sha256:[0-9a-f]{64}", image),
            "Rehearsal needs a locally available, digest-pinned PostgreSQL image")
    name = "neckardt-rehearsal-" + uuid4().hex
    command = []
    server = '[ "$(cat /proc/1/comm)" = postgres ]'
    locale = []
    if supabase:
        command = ["postgres", "-D", "/etc/postgresql", "-c", "cron.database_name=rehearsal",
                   "-c", "cron.launch_active_jobs=off"]
        server = server + ' || [ "$(basename "$(readlink /proc/1/exe)")" = .postgres-wrapped ]'
        locale = ["--locale-provider=icu", "--icu-locale=en_US.UTF-8", "--locale=en_US.UTF-8"]
    run("Create isolated Rehearsal", [*docker, "create", "--pull=never", "--name", name,
        "--network=none", "--log-driver=none", "--tmpfs", "/var/lib/postgresql/data",
        "-e", "PGDATA=/var/lib/postgresql/data", "-e", "POSTGRES_HOST_AUTH_METHOD=trust", image, *command])
    prefix = [*docker, "exec", "-i", "--user", "postgres", name]
    try:
        run("Start Rehearsal", [*docker, "start", name])
        # The official entrypoint starts a temporary server during initialization.
        run("Wait for Rehearsal", [*prefix, "sh", "-ec",
            f'i=0; until {{ {server}; }} && pg_isready -q; '
            'do i=$((i+1)); [ "$i" -lt 90 ]; sleep 1; done'])
        run("Create empty Rehearsal database", [*prefix, "createdb", "-T", "template0", *locale, "rehearsal"])
        yield name, prefix
    finally:
        run("Remove isolated Rehearsal", [*docker, "rm", "-fv", name])


def restore_archive(prefix, dump, *, supabase=False):
    restore = [*prefix, "pg_restore", "--exit-on-error", "--single-transaction", "--dbname=rehearsal"]
    if supabase:
        normal_role = ("select current_user = 'postgres' and not rolsuper from pg_roles "
                       "where rolname = current_user")
        require(query("Check migration role", prefix, "rehearsal", normal_role) == "t",
                "Expected unprivileged rehearsal postgres")
        admin = [*prefix, "env", "PGUSER=supabase_admin"]
        # These roles are missing from the self-hosted image. They only own restored objects.
        # Supautils requires event-trigger function owners to be superusers during replay.
        query("Prepare local restore roles", admin, "postgres",
              "create role supabase_realtime_admin nologin; "
              "create role supabase_functions_admin nologin; alter role postgres superuser")
        restore += ["--username=supabase_admin"]
    with dump.open("rb") as stream:
        run("Rehearsal restore", restore, stdin=stream)
    if supabase:
        query("Reset local migration role", admin, "postgres", "alter role postgres nosuperuser")
        require(query("Verify migration role", prefix, "rehearsal", normal_role) == "t",
                "Expected unprivileged rehearsal postgres")


def check_sql(label, prefix, url, check, env=None):
    if check is None:
        return
    if prefix:
        prefix = [*prefix, "env", "PGOPTIONS=-c default_transaction_read_only=on"]
    else:
        env = {**env, "PGOPTIONS": "-c default_transaction_read_only=on"}
    require(query(label, prefix, url, check, env) == "t", label + " did not return true")
    print(label + " passed.", flush=True)


def rehearsal_checks(state, base, head):
    def optional(name):
        path = state / "checks" / name
        try:
            path.lstat()
        except FileNotFoundError:
            return None
        return path.read_text()

    return optional(base + ".restore.sql"), optional(head + ".smoke.sql")


def rehearse(docker, cfg, dump, digest, cli, before, after, pending, checks, pinned):
    restore_check, smoke = checks
    supabase = cfg.get("supabase_rehearsal", False)
    require(sha256(dump) == digest, "Backup checksum changed before restore")
    with sandbox(docker, cfg["image"], supabase=supabase) as (name, prefix):
        restore_archive(prefix, dump, supabase=supabase)
        installed = ledger("Restored", prefix, "rehearsal", before, pinned=pinned)
        check_sql("Restored data check", prefix, "rehearsal", restore_check)
        run("Copy CLI", [*docker, "cp", cli, name + ":/tmp/supabase"])
        run("Set CLI execute mode", [*docker, "exec", name, "chmod", "0555", "/tmp/supabase"])
        folder = "/tmp/project/supabase/migrations"
        run("Create Rehearsal migration directory", [*prefix, "mkdir", "-p", folder])
        plan = after if not pinned else {**dict.fromkeys(installed, HISTORY_MARKER),
                                        **{name: after[name] for name in pending}}
        with tempfile.TemporaryFile() as stream:
            for filename, sql in plan.items():
                stream.seek(0)
                stream.truncate()
                stream.write(sql)
                stream.seek(0)
                run("Copy migration", [*prefix, "sh", "-c", 'cat > "$1"', "copy",
                    folder + "/" + filename], stdin=stream)
        cli = [*prefix, "env", "PGSSLMODE=disable", "NO_COLOR=1",
               "/tmp/supabase", "--workdir", "/tmp/project"]
        push("Rehearsal", cli, SANDBOX_URL, pending)
        push("Rehearsal", cli, SANDBOX_URL, pending, apply=True)
        ledger("Rehearsal", prefix, "rehearsal", after, pinned=pinned)
        check_sql("Rehearsal release smoke", prefix, "rehearsal", smoke)
    print("Rehearsal restored and migrated. Ledger verified.", flush=True)


def private_file(path):
    info = path.lstat()
    return stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == 0o600


def verify_main_tip(head):
    require(git("rev-parse", "refs/remotes/origin/main").decode().strip() == head,
            "Deploy requires the exact fetched main tip")


def rehearse_candidate(args, state, cfg, before, after, pending, pinned):
    approval = state / (args.release + ".rehearsal.json")
    require(approval.exists() and private_file(approval), "Missing private exact-head rehearsal approval")
    record = json.loads(approval.read_text())
    require(record["base"] == args.base, "Rehearsal approval base differs")
    require(pending == [record["migration"]], "Rehearsal requires exactly the approved migration")
    name, digest = record["archive"], record["sha256"]
    require(re.fullmatch(args.base + r"-[0-9a-f]{32}\.dump", name) and
            re.fullmatch("[0-9a-f]{64}", digest), "Invalid approved archive identity")
    dump = state / name
    require(private_file(dump), "Use an operator-owned mode-0600 archive")
    cli = shutil.which("supabase")
    require(cli and run("CLI version", [cli, "--version"]).decode().strip() == CLI_VERSION,
            "Install the documented Supabase CLI version")
    checks = rehearsal_checks(state, args.base, args.release)
    rehearse(docker_command(), cfg, dump, digest, cli, before, after, pending, checks, pinned)


def release(args):
    if args.command == "preflight":
        return execute(args, None)  # Git only, before opening any operator state.
    repo = Path(git("rev-parse", "--show-toplevel").decode().strip())
    state = Path(os.environ["NECKARDT_APPS_RUNNER_DIR"]).resolve(strict=True)
    require(state.is_dir() and state.stat().st_uid == os.getuid() and
            state.stat().st_mode & 0o077 == 0 and not state.is_relative_to(repo),
            "Use an operator-owned private directory outside the checkout")
    with (state / "runner.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        execute(args, state)


def execute(args, state):
    base = args.base
    head = getattr(args, "release", base)
    for sha in (base, head):
        require(re.fullmatch("[0-9a-f]{40}", sha), "Supply full lowercase commit SHAs")
    git("merge-base", "--is-ancestor", base, head)
    offline = args.command == "rehearse-candidate"
    main_ref = "refs/remotes/origin/main"
    if offline or args.command == "preflight":
        if offline:
            require(git("rev-parse", "HEAD") == git("rev-parse", main_ref),
                    "Use a trusted checkout of fetched main for candidate rehearsal")
        git("merge-base", "--is-ancestor", base, main_ref)
        git("merge-base", "--is-ancestor", main_ref, head)
    else:
        git("merge-base", "--is-ancestor", head, main_ref)
    if args.command == "deploy":
        verify_main_tip(head)

    before, after = migration_files(base), migration_files(head)
    require(list(after.items())[:len(before)] == list(before.items()), "Historical migrations changed")
    pending = list(after)[len(before):]
    if getattr(args, "adopt_prototype_feedback", False):
        require(base == FEEDBACK_BASE and
                [(name, hashlib.sha256(after[name]).hexdigest()) for name in pending] == ADOPTION,
                "Expected the exact reviewed feedback and HEIC release")
        # Require this additional row at every ledger check. Never write or replay it.
        before[FEEDBACK] = after[FEEDBACK]
        pending = [HEIC]
        print("Required on source: " + FEEDBACK, flush=True)
    if args.command == "preflight":
        require(pending, "No appended migration")
        verify_git_baseline(base)
        verify_git_baseline(head)
        print("Pending SQL: " + ", ".join(pending))
        return

    cfg = json.loads((state / "config.json").read_text())
    pinned = uses_live_baseline(cfg)
    if getattr(args, "adopt_prototype_feedback", False):
        require(pinned, "Feedback adoption requires the pinned project")
    require(not pinned or FEEDBACK not in pending, "Cannot replay hosted prototype feedback")
    supabase = cfg.get("supabase_rehearsal", False)
    require(type(supabase) is bool, "supabase_rehearsal must be a boolean")
    require(args.command == "backup" or not live_project_endpoint(cfg) or supabase,
            "Live Beta requires the Supabase rehearsal profile")
    if offline:
        if pinned:
            verify_git_baseline(base)
            verify_git_baseline(head)
        rehearse_candidate(args, state, cfg, before, after, pending, pinned)
        return
    host = cfg["host"]
    require(re.fullmatch(r"[a-zA-Z0-9.-]+", host), "Expected a single DNS host")
    url = "postgresql://{}@{}:{}/{}".format(quote(cfg["user"], safe=""), host,
                                           int(cfg["port"]), quote(cfg["database"], safe=""))
    env = {k: os.environ[k] for k in ("HOME", "PATH", "LANG") if k in os.environ}
    env.update(PGSSLMODE="verify-full", PGSSLROOTCERT=str(state / "root.crt"),
               PGCONNECT_TIMEOUT="10", PGPASSFILE=cfg["passfile"], NO_COLOR="1")
    print(f"{args.command} base {base} release {head}", flush=True)
    if pinned:
        verify_git_baseline(base)
        verify_git_baseline(head)
    installed = ledger("Source", [], url, before, env, pinned=pinned)
    require(query("Source backup coverage", [], url,
                  "select not pg_is_in_recovery() and not exists (select from pg_foreign_table)", env) == "t",
            "Backup requires a primary database without foreign tables")
    if args.command == "backup":
        backup(state, base, url, env)
        return

    cli = shutil.which("supabase")
    require(cli and run("CLI version", [cli, "--version"], env=env).decode().strip() == CLI_VERSION,
            "Install the documented Supabase CLI version")
    docker = docker_command()
    checks = rehearsal_checks(state, base, head)
    with tempfile.TemporaryDirectory(dir=state) as stage:
        project = Path(stage) / "project"
        migrations = project / "supabase/migrations"
        migrations.mkdir(parents=True)
        cli_files = after
        if pinned:
            cli_files = {name: HISTORY_MARKER for name in installed}
            cli_files.update({name: after[name] for name in pending})
        for name, sql in cli_files.items():
            (migrations / name).write_bytes(sql)
        source_cli = [cli, "--workdir", str(project)]
        push("Source", source_cli, url, pending, env)
        dump, digest = backup(state, base, url, env)
        rehearse(docker, cfg, dump, digest, cli, before, after, pending, checks, pinned)

        if args.command == "deploy" and args.apply:
            ledger("Pre-apply source", [], url, before, env, pinned=pinned)
            push("Pre-apply source", source_cli, url, pending, env)
            verify_main_tip(head)
            print("Applying rehearsed migrations to source: " + ", ".join(pending), flush=True)
            try:
                push("Source", source_cli, url, pending, env, apply=True)
                ledger("Post-apply source", [], url, after, env, pinned=pinned)
                check_sql("Source release smoke", [], url, checks[1], env)
            except Stop as failure:
                # Report only known Git versions. A missing ledger row cannot rule out partial SQL.
                try:
                    applied = query("Post-failure source inspection", [], url,
                                    "select version from supabase_migrations.schema_migrations", env).splitlines()
                except Stop:
                    raise Stop(f"{failure}; source ledger unavailable, apply outcome uncertain") from None
                print("Recorded release files: " + ", ".join(n for n in pending if n[:14] in applied),
                      file=sys.stderr)
                raise
            print("Source release ledger verified.")
        else:
            print("Source dry run passed. Source migrations applied: 0.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for command in ("preflight", "backup", "rehearse", "rehearse-candidate", "deploy"):
        sub = commands.add_parser(command)
        sub.add_argument("base", help="deployed Git commit")
        if command != "backup":
            sub.add_argument("release", help="exact candidate Git commit")
        if command in ("preflight", "rehearse", "deploy"):
            sub.add_argument("--adopt-prototype-feedback", action="store_true",
                             help="require exact hosted feedback and plan only the reviewed HEIC export")
        if command == "deploy":
            sub.add_argument("--apply", action="store_true", help="apply after a fresh successful rehearsal")
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit("Stopped: terminated; inspect current state."))
    try:
        release(parser.parse_args())
    except Stop as error:
        sys.exit(f"Stopped: {error}.")
    except BlockingIOError:
        sys.exit("Stopped: another operator run holds the lock.")
    except (OSError, ValueError, KeyError, TypeError):
        sys.exit("Stopped: check operator files, tool availability and permissions.")


if __name__ == "__main__":
    main()
