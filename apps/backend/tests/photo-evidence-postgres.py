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

        def session(user=owner, *, expiry=None):
            claims = json.dumps(dict(sub=user, session_id=user, role="authenticated",
                                     aud="authenticated", is_anonymous=False, exp=expiry or int(time.time()) + 600))
            return f"""begin; set local role authenticated; set local "request.jwt.claims" = '{claims}'; """

        def consent(action, offer=None):
            token = f"'{offer}'" if offer else "null"
            return f"select public.photo_evidence_consent_v1('{owner}','{batch}','{action}',{token});"

        def request(action, offer=None):
            return json.loads(sql(session() + consent(action, offer) + "commit;"))

        def race(first, second, *, error=None, expected=None, first_private=False, second_private=False,
                 expire=False, sign_out=False):
            # Hold the first transaction open. Confirm the second client is
            # actually blocked on the row lock before releasing the first.
            with sp.Popen(psql, env=env, stdin=sp.PIPE, stdout=sp.PIPE, text=True) as a:
                a.stdin.write(("begin; " if first_private else session()) + first + "\n")
                a.stdin.flush()
                result = json.loads(a.stdout.readline())
                deadline = time.time() + 1 if expire else None
                start = "begin; " if second_private else session(expiry=deadline)
                with sp.Popen([*psql, "-c", start + second + "commit;"], stdout=sp.PIPE,
                              stderr=sp.PIPE, text=True, env=dict(env, PGAPPNAME="waiting")) as b:
                    try:
                        wait_for(lambda: sql("select count(*) from pg_stat_activity where "
                                             "application_name='waiting' and wait_event_type='Lock'") == "1")
                        if sign_out:
                            sql(f"delete from auth.sessions where id='{owner}'")
                        if deadline:
                            time.sleep(max(0, deadline - time.time() + 0.2))
                    finally:
                        a.stdin.write("commit;\n")
                        a.stdin.close()
                    out, failure = b.communicate(timeout=10)
                    if error:
                        assert b.returncode and error in failure, failure
                    else:
                        result_b = {"revoked": True} if expected is None else expected
                        assert b.returncode == 0 and json.loads(out) == result_b, (failure, out)
                assert a.wait(timeout=5) == 0
            return result

        sql(session() + f"select public.photo_begin_directed('{job}',array['arw'],'{batch}',0,1); commit;")
        # A token valid when the request starts can expire behind the batch lock.
        lock = f"select 'true' from photos.batches where owner_id='{owner}' and id='{batch}' for update;"
        race(lock, consent("prepare"), first_private=True, expire=True, error="Expired evidence session")
        assert sql("select count(*) from photos.evidence_scope") == "0"
        print("PASS JWT expired behind batch lock, no offer created")
        offer = request("prepare")["nonce"]
        try:
            sql(session(other) + consent("approve", offer) + "commit;")
        except RuntimeError as error:
            assert "Invalid owner" in str(error)
        else:
            raise AssertionError("Foreign owner approved")
        sql(f"update auth.sessions set not_after=now()-interval '1 minute' where user_id='{owner}'")
        for statement in [consent("approve", offer), consent("revoke", offer),
                          f"select public.photo_evidence_v1('{owner}','{batch}')"]:
            try:
                sql(session() + statement + "; commit;")
            except RuntimeError as failure:
                assert "Sign in" in str(failure)
            else:
                raise AssertionError("Expired session accepted")
        sql(f"update auth.sessions set not_after=null where user_id='{owner}'")
        print("PASS expired auth session denied for approval, stop and poll")
        granted = race(consent("approve", offer), consent("revoke", offer))
        assert granted["ttl"] == 600 and sql("select count(*) from photos.evidence_scope") == "0"
        # Ignore a genuinely committed approval reply, as on a dropped
        # connection. Recovery only knows the original withdrawal identity.
        lost = request("prepare")["nonce"]
        sql(session() + consent("approve", lost) + "commit;")
        assert sql("select count(*) from photos.evidence_scope where approved") == "1"
        sql(session() + consent("revoke", lost) + "commit;")
        assert request("revoke", lost) == {"revoked": True}
        assert sql("select count(*) from photos.evidence_scope") == "0"
        print("PASS ignored approval and withdrawal acknowledgements after real commits")
        older = request("prepare")["nonce"]
        race(consent("revoke", older), consent("approve", older), error="Stale or invalid consent")
        assert sql("select count(*) from photos.evidence_scope") == "0"
        fresh = request("prepare")["nonce"]
        lease = race(consent("approve", fresh), consent("approve", fresh), error="Stale or invalid consent")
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

        def access_races(action, revoke_first):
            nonlocal batch
            batch, parent = str(uuid.uuid4()), str(uuid.uuid4())
            sql(session() + f"select public.photo_begin_directed('{parent}',array['arw'],'{batch}',0,1);"
                f"insert into storage.objects values ('photos','{owner}/{parent}/preview/0.jpg'); commit;")
            token = request("prepare")["nonce"]
            epoch = request("approve", token)["epoch"]
            revoke = consent("revoke", token)
            lease = json.loads(sql((BACKEND / "photos/batch.sql").read_text()))
            assert lease["batch"] == batch
            ticket = lease["ticket"]
            capture = (BACKEND / "tests/photo-evidence-worker.py").read_text()
            lookup, record = json.loads(sp.check_output([sys.executable, "-B", "-c", capture],
                input=json.dumps([lease, epoch]), text=True, cwd=BACKEND / "photos", env=env))
            assert sql(lookup) == epoch
            assert sql(f"select photos.catalog_ready('{ticket}')") == "t"
            write = f"with changed as ({record} returning 1) select count(*) from changed;"
            statement, accepted, denied, error = write, 1, 0, None
            if action != "proof":
                assert sql(write) == "1"
                page = json.loads(sql(f"select photos.ask_evidence('{owner}','{batch}','{ticket}',"
                                      """'overview','[{"frame":1}]',false)"""))
                items = [dict(frame=1, bytes=24000000, source="preview", orientation=1)]
                payload = json.dumps(dict(page=page, items=items))
                reply = f"select public.photo_evidence_v1('{owner}','{batch}','{payload}','{epoch}');"
                if action == "reply" and not revoke_first:
                    poll = f"select public.photo_evidence_v1('{owner}','{batch}',null,'{epoch}');"
                    for table, call in (("evidence_scope", poll), ("evidence_page", reply)):
                        hold = (f"select 'true' from photos.{table} where owner_id='{owner}' "
                                f"and batch_id='{batch}' for update;")
                        for logout in (False, True):
                            race(hold, call, first_private=True, expire=not logout, sign_out=logout,
                                 error="Expired evidence session")
                            assert sql("select count(answer) from photos.evidence_page") == "0"
                            if logout:
                                # Restore the synthetic fixture only after the blocked RPC fails.
                                sql(f"insert into auth.sessions(id,user_id) values ('{owner}','{owner}')")
                        assert json.loads(sql(session() + poll + "commit;")) == {"page": page}
                        print("PASS expiration and session removal behind", table, "lock, page unanswered")
                if action == "reply":
                    statement, accepted, error = reply, {"accepted": True}, "Stale or invalid evidence"
                else:
                    assert json.loads(sql(session() + reply + "commit;")) == {"accepted": True}
                    statement = (f"select coalesce((select answer from photos.current_evidence('{owner}','{batch}') "
                                 f"where catalog='{ticket}' and page->>'request'='{page['request']}'),'[]'::jsonb);")
                    accepted, denied = items, []
            private = action != "reply"
            if revoke_first:
                race(revoke, statement, error=error, expected=denied, second_private=private)
            else:
                assert race(statement, revoke, first_private=private) == accepted
            assert sql("select count(*) from photos.evidence_scope") == "0"
            assert sql("select count(*) from photos.evidence_page") == "0"
            assert sql(write) == "0" and not sql(lookup)
            assert sql(f"select count(answer) from photos.current_evidence('{owner}','{batch}')") == "0"
            if action != "proof":
                try:
                    sql(session() + reply + "commit;")
                except RuntimeError as failure:
                    assert "Stale or invalid evidence" in str(failure)
                else:
                    raise AssertionError("Post-revoke reply accepted")
            print("PASS revoke vs", action, "revoke first" if revoke_first else "revoke second")

        for action in ("proof", "reply", "read"):
            for revoke_first in (True, False):
                access_races(action, revoke_first)
        batch = str(uuid.uuid4())
        assert request("revoke", str(uuid.uuid4())) == {"revoked": True}
    finally:
        if server.poll() is None:
            server.terminate()
        server.wait(timeout=15)


if __name__ == "__main__":
    if len(sys.argv) != 2 or not __debug__:
        raise SystemExit("Run python3 photo-evidence-postgres.py PATH_TO_PG_BIN with assertions enabled")
    with tempfile.TemporaryDirectory(prefix="muffly-pg-", dir="/tmp") as directory:
        exercise(Path(sys.argv[1]).resolve(strict=True), Path(directory))
