#!/usr/bin/env python3
"""Exercise trial SQL on a throwaway PostgreSQL with pg_cron. No DSN or external server."""
import json
import subprocess as sp
import sys
import tempfile
import time
import uuid
from pathlib import Path

BACKEND = Path(__file__).resolve().parents[1]
TRIAL = BACKEND / "photos/trial"


def wait_for(condition, timeout=8):
    deadline = time.monotonic() + timeout
    while not condition():
        if time.monotonic() > deadline:
            raise TimeoutError("Test database did not reach the expected state")
        time.sleep(0.1)


def exercise(bin_dir, temp):
    # No inherited libpq variables, home directory, credentials or TCP listeners.
    env = {"PATH": "/usr/bin:/bin", "HOME": str(temp), "LC_ALL": "C"}
    data = temp / "db"
    sp.run([bin_dir / "initdb", "-D", data, "--auth-host=reject", "--auth-local=trust",
            "--no-locale", "-E", "UTF8", "-U", "fixture", "--no-sync"],
           env=env, check=True, stdout=sp.DEVNULL)
    server = sp.Popen([bin_dir / "postgres", "-D", data, "-h", "", "-k", temp,
                       "-c", "unix_socket_permissions=0700", "-c", "shared_preload_libraries=pg_cron",
                       "-c", "cron.database_name=postgres", "-c", "cron.use_background_workers=on"],
                      env=env)
    psql = [bin_dir / "psql", "-XqAt", "-v", "ON_ERROR_STOP=1",
            "-h", temp, "-U", "fixture", "-d", "postgres"]

    def sql(query):
        out = sp.run(psql, input=query, text=True, capture_output=True, timeout=30, env=env)
        if out.returncode:
            raise RuntimeError(out.stderr)
        return out.stdout.strip()

    def ready():
        if server.poll() is not None:
            raise RuntimeError("PostgreSQL could not start with pg_cron")
        return sp.run([*psql, "-c", "select 1"], env=env, stdout=sp.DEVNULL,
                      stderr=sp.DEVNULL, timeout=3).returncode == 0

    try:
        wait_for(ready)
        assert not sql("show listen_addresses")
        sql("create extension pg_cron")
        print(sql("select version(),extversion from pg_extension where extname='pg_cron'"))
        sql((BACKEND / "tests/photo-evidence-fixture.sql").read_text())
        for migration in sorted((BACKEND / "supabase/migrations").glob("*.sql")):
            sql(migration.read_text())
        sql((TRIAL / "evidence.sql").read_text())
        owner, other, batch, job = [str(uuid.uuid4()) for _ in range(4)]
        for user in (owner, other):
            sql(f"insert into auth.users(id) values ('{user}'); "
                f"insert into auth.sessions(id,user_id) values ('{user}','{user}')")

        def session(user=owner):
            claims = json.dumps(dict(sub=user, session_id=user, role="authenticated",
                                     aud="authenticated", is_anonymous=False))
            return f"""begin; set local role authenticated; set local "request.jwt.claims" = '{claims}'; """

        def consent(action, offer=None):
            token = f"'{offer}'" if offer else "null"
            return f"select public.photo_evidence_consent_v1('{owner}','{batch}','{action}',{token});"

        def request(action, offer=None):
            return json.loads(sql(session() + consent(action, offer) + "commit;"))

        def race(first, second, conflict=False):
            # Hold the first transaction open. Confirm the second client is
            # actually blocked on the row lock before releasing the first.
            with sp.Popen(psql, env=env, stdin=sp.PIPE, stdout=sp.PIPE, text=True) as a:
                a.stdin.write(session() + first + "\n")
                a.stdin.flush()
                result = json.loads(a.stdout.readline())
                with sp.Popen([*psql, "-c", session() + second + "commit;"], stdout=sp.PIPE,
                              stderr=sp.PIPE, text=True, env=dict(env, PGAPPNAME="waiting")) as b:
                    try:
                        wait_for(lambda: sql("select count(*) from pg_stat_activity where "
                                             "application_name='waiting' and wait_event_type='Lock'") == "1")
                    finally:
                        a.stdin.write("commit;\n")
                        a.stdin.close()
                    out, error = b.communicate(timeout=10)
                    if conflict:
                        assert b.returncode and "Stale or invalid consent" in error, error
                    else:
                        assert b.returncode == 0 and json.loads(out) == {"revoked": True}, error
                assert a.wait(timeout=5) == 0
            return result

        sql(session() + f"select public.photo_begin_directed('{job}',array['arw'],'{batch}',0,1); commit;")
        offer = request("prepare")["nonce"]
        try:
            sql(session(other) + consent("approve", offer) + "commit;")
        except RuntimeError as error:
            assert "Invalid owner" in str(error)
        else:
            raise AssertionError("Foreign owner approved")
        granted = race(consent("approve", offer), consent("revoke", offer))
        assert granted["ttl"] == 600 and sql("select count(*) from photos.evidence_scope") == "0"
        older = request("prepare")["nonce"]
        race(consent("revoke", older), consent("approve", older), conflict=True)
        assert sql("select count(*) from photos.evidence_scope") == "0"
        fresh = request("prepare")["nonce"]
        lease = race(consent("approve", fresh), consent("approve", fresh), conflict=True)
        request("revoke", older)
        assert sql("select epoch from photos.evidence_scope") == lease["epoch"]
        print("PASS foreign owner, approve vs revoke in both orders, duplicate approval and delayed stop")

        # Seed a synthetic expired scope and dependent page. The worker is
        # absent. Only the scheduled command can remove either row.
        sql("""update photos.evidence_scope set catalog=gen_random_uuid(), expires=now()-interval '1 minute';
            insert into photos.evidence_page(owner_id,batch_id,catalog,epoch,page,answer,expires)
            select owner_id,batch_id,catalog,epoch,'{}','[]',now()+interval '10 minutes' from photos.evidence_scope;""")
        poll = f"select public.photo_evidence_v1('{owner}','{batch}',null,'{lease['epoch']}');"
        assert json.loads(sql(session() + poll + "commit;")) == {"inactive": True}
        assert sql("select count(*) from photos.evidence_page") == "1"
        started = time.monotonic()
        sql((TRIAL / "purge.sql").read_text())
        wait_for(lambda: sql("select count(*) from cron.job_run_details where status='succeeded' "
                             "and command='select photos.expire_evidence()'") != "0", 85)
        assert sql("select count(*) from photos.evidence_page") == "0"
        assert sql("select count(*) from photos.evidence_scope") == "0"
        print(f"PASS independent pg_cron purge after {time.monotonic() - started:.1f}s, no worker")
    finally:
        if server.poll() is None:
            server.terminate()
        server.wait(timeout=15)


if __name__ == "__main__":
    if len(sys.argv) != 2 or not __debug__:
        raise SystemExit("Run python3 photo-evidence-postgres.py PATH_TO_PG_BIN with assertions enabled")
    with tempfile.TemporaryDirectory(prefix="muffly-pg-", dir="/tmp") as directory:
        exercise(Path(sys.argv[1]).resolve(strict=True), Path(directory))
