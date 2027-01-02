#!/usr/bin/env python3
"""Real PostgreSQL, two sessions and the worker. Synthetic bytes, no DSN or TCP."""
import json
import subprocess as sp
import sys
import time
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from uuid import uuid4

BACKEND = Path(__file__).resolve().parents[1]
PHOTOS = BACKEND / "photos"
sys.path.insert(0, str(PHOTOS))
import worker


def exercise(bin_dir, temp):
    env = {"PATH": "/usr/bin:/bin", "HOME": str(temp), "LC_ALL": "C"}
    data = temp / "db"
    sp.run([bin_dir / "initdb", "-D", data, "--auth-host=reject", "--auth-local=trust",
            "--no-locale", "-E", "UTF8", "-U", "fixture"], env=env, check=True, stdout=sp.DEVNULL)
    ctl = [bin_dir / "pg_ctl", "-D", data, "-s", "-w"]
    psql = [bin_dir / "psql", "-XqAt", "-v", "ON_ERROR_STOP=1",
            "-h", temp, "-U", "fixture", "-d", "postgres"]

    def start():
        sp.run([*ctl, "-l", temp / "postgres.log", "-o",
                f"-h '' -k {temp} -c unix_socket_permissions=0700", "start"], check=True, env=env)

    def stop(mode="fast"):
        sp.run([*ctl, "-m", mode, "stop"], check=True, env=env)

    def sql(query):
        out = sp.run(psql, input=query, text=True, capture_output=True, timeout=40, env=env)
        if out.returncode:
            raise RuntimeError(out.stderr)
        return out.stdout.strip()

    owner, batch, parent = [str(uuid4()) for _ in range(3)]
    claims = json.dumps(dict(sub=owner, session_id=owner, role="authenticated",
                             aud="authenticated", is_anonymous=False, exp=int(time.time()) + 600))
    session = f"""begin; set local role authenticated; set local "request.jwt.claims" = '{claims}'; """

    def race(first, second, conflict=None):
        # Prove contention before issuing COMMIT. A successful second call
        # must observe the first commit and can never redeliver the export.
        with sp.Popen(psql, env=env, stdin=sp.PIPE, stdout=sp.PIPE, text=True) as a:
            a.stdin.write(session + first + "\n")
            a.stdin.flush()
            result = a.stdout.readline().strip()
            assert result
            with sp.Popen(psql, env=dict(env, PGAPPNAME="waiting"), stdin=sp.PIPE, stdout=sp.PIPE,
                          stderr=sp.PIPE, text=True) as b:
                b.stdin.write(session + second + "commit;\n")
                b.stdin.flush()
                try:
                    until = time.monotonic() + 8
                    while sql("select count(*) from pg_stat_activity where application_name='waiting' "
                              "and wait_event_type='Lock'") != "1":
                        assert b.poll() is None and time.monotonic() < until, "No row lock contention"
                        time.sleep(0.05)
                finally:
                    a.stdin.write("commit;\n")
                    a.stdin.close()
                out, error = b.communicate(timeout=10)
                if conflict:
                    assert b.returncode and conflict in error, error
                else:
                    assert b.returncode == 0, error
            assert a.wait(timeout=5) == 0
        return result, out.strip()

    def snapshot():
        return json.loads(sql(session + f"select public.photo_retained_v1('{owner}','{batch}'); commit;"))

    start()
    try:
        assert not sql("show listen_addresses")
        print(sql("show server_version"))
        sql((BACKEND / "tests/photo-evidence-fixture.sql").read_text())
        sql("grant usage on schema storage to anon; grant select,insert,delete on storage.objects to anon")
        for migration in sorted((BACKEND / "supabase/migrations").glob("*.sql")):
            sql(migration.read_text())
        sql((PHOTOS / "trial/evidence.sql").read_text())
        sql((PHOTOS / "custody/contract.sql").read_text())
        sql(f"insert into auth.users(id) values ('{owner}'); "
            f"insert into auth.sessions(id,user_id) values ('{owner}','{owner}')")
        raw = b"fixture1"
        frame = dict(format="arw", bytes=len(raw), sha256=sha256(raw).hexdigest())
        manifest = json.dumps([dict(job=parent, frames=[frame])])
        begin = f"select public.photo_begin_retained_v1('{owner}','{batch}','{manifest}');"
        assert race(begin, begin) == (batch, batch)

        def put(path, size, auth=session):
            sql(auth + "insert into storage.objects(bucket_id,name,metadata) "
                f"values ('photos','{path}',jsonb_build_object('size',{size})); commit;")

        def direct(action, picks):
            catalog = json.loads(sql(worker.BATCH))["ticket"]
            assert sql(f"select photos.catalog_ready('{catalog}')") == "t"
            sql(f"select photos.direct('{owner}','{batch}','{catalog}','{action}','{json.dumps(picks)}')")
            return catalog

        put(f"{owner}/{parent}/preview/0.jpg", 8)
        direct("select", [dict(frame=1)])
        edit = snapshot()["frames"][0]["edit"]
        put(f"{owner}/{edit}/raw/0.arw", len(raw))
        # Database, worker claim, ticket checks and worker control flow are
        # real. Synthetic byte transport and decoder never leave this process.
        media = {f"{owner}/{edit}/raw/0.arw": b"fixture2"}

        def storage(job, path, method="GET", data=None):
            headers = json.dumps({"x-photo-ticket": job["ticket"]})
            ticket = f"""begin; set local role anon; set local "request.headers" = '{headers}'; """
            if method == "GET":
                assert sql(ticket + f"select name from storage.objects where name='{path}'; commit;") == path
                return media[path]
            assert method == "POST"
            put(path, len(data), ticket)
            media[path] = data
            if path == job['result']:
                raise TimeoutError('Synthetic lost upload response')

        def render(folder, *args, **kwargs):
            result = folder / "result.jpg"
            result.write_bytes(b"synthetic-edit")
            return result

        worker.storage, worker.db, worker.develop = storage, sql, render
        worker.sandbox = lambda folder: [folder]
        worker.subprocess = SimpleNamespace(run=lambda args, **kw: (args[0] / "review.jpg").write_bytes(b"review"))
        job = json.loads(sql(worker.CLAIM))
        with TemporaryDirectory(dir=temp) as d:
            assert worker.process(job, Path(d)) == "RawIntegrityError"
        assert snapshot()["frames"][0]["stage"] == "failed" and len(media) == 1
        # Restore transport of the correct immutable fixture, as on retry
        # after corruption in transit. No replacement of an uploaded object.
        media[job["raw"]] = raw
        sql(session + f"select public.photo_action('{edit}','retry'); commit;")
        job = json.loads(sql(worker.CLAIM))
        with TemporaryDirectory(dir=temp) as d:
            assert worker.process(job, Path(d)) == "TimeoutError"
        result = media[job["result"]]
        assert snapshot()["frames"][0]["result_sha256"] == sha256(result).hexdigest()
        media[job["result"]] = b"X" + result[1:]
        sql(session + f"select public.photo_action('{edit}','retry'); commit;")
        job = json.loads(sql(worker.CLAIM))
        with TemporaryDirectory(dir=temp) as d:
            assert worker.process(job, Path(d)) == "ResultIntegrityError"
        media[job["result"]] = result
        sql(session + f"select public.photo_action('{edit}','retry'); commit;")
        job = json.loads(sql(worker.CLAIM))
        with TemporaryDirectory(dir=temp) as d:
            assert worker.process(job, Path(d)) is None
        assert len(media) == 3
        revision = direct("final", [dict(frame=1, decision="review", score_tenths=88)])
        f = snapshot()["frames"][0]
        assert f["result_sha256"] == sha256(media[job["result"]]).hexdigest()
        assert not sql(worker.CLAIM)
        print("PASS real claim, corrupt RAW blocked, lost POST, corrupt result blocked, verified retry")

        proof = {k: f[k] for k in ("parent", "slot", "bytes", "sha256", "edit", "edition", "result_sha256")}

        def lock(decision):
            plan = json.dumps([dict(proof, decision=decision)])
            return f"select public.photo_lock_v1('{owner}','{batch}','{revision}','{plan}');"

        sql(session + lock("reject"))  # End of connection rolls back the uncommitted lock.
        assert snapshot()["lock"] is None
        token, _ = race(lock("save"), lock("reject"), "Selection already locked")
        stop("immediate")
        start()
        assert snapshot()["lock"] == sql(session + lock("save") + "commit;") == token
        print("PASS uncommitted lock rollback, competing decisions, crash recovery and replay")

        attempt = str(uuid4())

        def event(action, receipt=None):
            value = f"'{receipt}'" if receipt else "null"
            return (f"select public.photo_export_v1('{owner}','{batch}','{token}',1,"
                    f"'{json.dumps(proof)}','{attempt}','{action}',{value});")

        a, b = race(event("start"), event("start"))
        assert json.loads(a)["dispatch"] and not json.loads(b)["dispatch"]
        receipt = str(uuid4())
        sql(session + event("saved", receipt))  # Callback occurred but the ACK did not commit.
        stop("immediate")
        start()
        assert snapshot()["frames"][0]["write"] == "writing"
        assert not json.loads(sql(session + event("start") + "commit;"))["dispatch"]
        a, b = race(event("saved", receipt), event("saved", receipt))
        assert a == b and json.loads(a)["receipt"] == receipt
        stop("immediate")
        start()
        assert sql(session + event("saved", receipt) + "commit;") == a
        assert snapshot()["frames"][0]["registered_complete"]
        assert sql("select count(*) from photos.write_attempts") == "1"
        assert not sql(worker.CLAIM)
        print("PASS concurrent dispatch, lost callback ACK, crash after commit, replay and retained originals")
    finally:
        if (data / "postmaster.pid").exists():
            stop()


if __name__ == "__main__":
    if len(sys.argv) != 2 or not __debug__:
        raise SystemExit("Run python3 -B photo-custody-postgres.py PATH_TO_PG_BIN with assertions enabled")
    with TemporaryDirectory(prefix="muffly-custody-", dir="/tmp") as folder:
        exercise(Path(sys.argv[1]).resolve(strict=True), Path(folder))
