"""Local operator entry. Installed only by the separately approved root bootstrap."""
import fcntl
import json
import os
import plistlib
from pathlib import Path
import re
import runpy
import secrets
import subprocess
import sys
import time

ADMIN = Path("/Library/Application Support/MufflyLightingUpdater")
MANAGER = Path("/private/var/db/muffly-lighting/manage.py")
SUPERVISOR = "com.muffly.lighting.supervisor"
SUP_JOB = Path("/Library/LaunchDaemons") / (SUPERVISOR + ".plist")
SUP_TARGET = "system/" + SUPERVISOR


class LocalStopError(RuntimeError):
    pass


def withdraw_and_stop(host, write_stop_fence, stop_supervisor):
    """Emergency withdrawal. A fault in one cleanup never skips another."""
    failed = False
    try:
        with host.generation_lock():
            try:
                host.revoke_generation()
            finally:
                # Even if revoke/unlink/fsync raises, try to deny the worker's
                # fixed admission immediately. Never permit a stale generation.
                write_stop_fence()
    except BaseException:
        failed = True
    try:
        stop_supervisor()
    except BaseException:
        failed = True
    try:
        host.unload_and_terminate_managed_worker()
    except BaseException:
        failed = True
    try:
        if not host.job_absent_and_worker_gone():
            failed = True
    except BaseException:
        failed = True
    if failed:
        # An exception may leave a durable receipt or a worker uncertain even
        # if another operation succeeded. Do not claim verified withdrawal.
        raise LocalStopError("Stop encountered a failure. Keep Lighting fenced and inspect locally.")


def held_revoke(state,args,abi,confirmed_stopped):
    return (state.get("abi")==abi and ("pending" in state) and
            (bool(state.get("hold")) or state["pending"] is not None) and
            len(args)==2 and args[0]=="revoke" and
            re.fullmatch("[a-f0-9]{64}",args[1]) is not None and confirmed_stopped())


def main():
    if not (os.geteuid() == 0 and sys.platform == "darwin" and sys.flags.isolated
            and sys.flags.no_site and Path(__file__).resolve() == MANAGER):
        raise SystemExit("Use the independently installed local administrator manager")
    sys.path.insert(0, str(ADMIN))
    from production import RootHost, operator, CODE, JOB, GEN, TARGET, ENV
    from release import ABI, BASE, canonical, digest, need
    from installed import sealed
    from supervisor import OPERATOR, PINS
    from update import JOURNAL, write, sync_dir
    from manager import summary

    os.umask(0o077)
    args = sys.argv[1:]
    host = RootHost(verify=args != ["stop"])
    uid = host.uid

    def expose():
        # The offline rollback transaction treats any potential v2 write or
        # changed authorization as exposure, regardless of later stop.
        marker = ADMIN / "exposure.json"
        payload = b'{"exposed":true}'
        if os.path.lexists(marker):
            need(sealed(marker, 128, 0o400) == payload, "unknown exposure record")
        else:
            write(ADMIN, marker.name, payload, 0, 0o400)

    def supervisor_status():
        result = host.command("/bin/launchctl", "print", SUP_TARGET)
        need(result.returncode in (0, 113), "unconfirmed supervisor status")
        return result.returncode == 0

    def check_sup_job():
        need(digest(sealed(SUP_JOB, 16384, 0o644)) ==
             digest(sealed(ADMIN / "supervisor-job.plist", 16384)),
             "unknown supervisor job")

    def stop_supervisor():
        if os.path.lexists(SUP_JOB):
            check_sup_job()
        if supervisor_status():
            result = host.command("/bin/launchctl", "bootout", SUP_TARGET, timeout=35)
            need(result.returncode == 0 or not supervisor_status(), "supervisor stop unconfirmed")
        need(not supervisor_status(), "supervisor still loaded")
        if os.path.lexists(SUP_JOB):
            SUP_JOB.unlink()
            sync_dir(SUP_JOB.parent)

    def stop():
        # Veto before waiting for any updater lock. Even a revoke or directory
        # sync failure cannot skip writing the stop fence or unloading the
        # known worker; a supervisor error cannot skip the worker either.
        withdraw_and_stop(
            host,
            lambda: write(ADMIN, "admission.json", b'{"phase":"stop"}', uid, 0o640),
            stop_supervisor,
        )
        print("Lighting and updater stopped; launch consent withdrawn. Private state retained.")

    if args == ["stop"]:
        stop()
        return

    original = runpy.run_path(str(ADMIN / "manual-operator.py"))
    with (ADMIN / "update.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if args == ["status"]:
            print(summary(ADMIN, BASE))
            print("Lighting worker:", host.managed_pid(), "updater loaded:", supervisor_status())
            print("Release verification configured:", os.path.lexists(ADMIN / "verifier.json"))
            return
        state = json.loads(sealed(ADMIN / JOURNAL, 4096, 0o640))
        # Emergency per-phone revocation may proceed across a valid held/pending
        # receipt only after verified local stop, no supervisor, no generation,
        # and durable stop admission. No journal selection/restart/recovery.
        if held_revoke(state,args,ABI,lambda:
                host.job_absent_and_worker_gone() and not supervisor_status()
                and not os.path.lexists(SUP_JOB) and not os.path.lexists(ADMIN / GEN)
                and sealed(ADMIN/"admission.json",256,0o640)==b'{"phase":"stop"}'):
            expose()
            original["svc"](uid,args,False)
            print("Peer revoked; Lighting remains stopped; update receipt unchanged.")
            return
        need(state["abi"] == ABI and not state.get("hold") and state["pending"] is None,
             "Review interrupted update; for urgent peer revoke, stop Lighting and retry revoke while stopped")
        if args == ["list"]:
            need(sys.stdout.isatty(), "Use a private local terminal")
            original["svc"](uid, args, True)
            return
        if len(args) == 2 and args[0] in ("approve", "revoke") and re.fullmatch("[a-f0-9]{64}", args[1]):
            if args[0] == "approve":
                need(sys.stdin.isatty() and sys.stdout.isatty(), "Use a private local terminal")
                # Existing identity can be approved without stopping the scheduler.
                # The fixed QR command takes the controller lease before creating a key,
                # so a missing identity cannot be silently replaced while a worker runs.
            expose()
            original["svc"](uid, args, args[0] == "approve")
            return
        need(args in (["start"], ["enable"], ["enroll"]), "Use start, enable, enroll, stop, status, list, approve ID or revoke ID")
        need(host.job_absent_and_worker_gone() and not supervisor_status()
             and not os.path.lexists(SUP_JOB) and not os.path.lexists(ADMIN / GEN), "Stop existing worker first")
        original["vault"]()
        original["quiet"]()
        if args == ["enroll"]:
            need(sys.stdin.isatty() and sys.stdout.isatty(), "Private terminal required")
            expose()
            original["svc"](uid, ["enroll", "en6"], True)
            return
        mode = "enabled" if args == ["enable"] else "locked"
        if mode == "enabled":
            before = original["inventory"](original["STATE"], uid)
            original["private_tree"](original["STATE"], uid)
            need(not any(f.name.endswith(("-journal", "-wal", "-shm"))
                         for f in (original["STATE"] / "lighting").iterdir()),
                 "Interrupted database transaction; leave stopped")
            check = sealed(ADMIN / "remote-consent-check.mjs", 16384).decode()
            p = subprocess.run([CODE / "bin/node", "--input-type=module", "-e", check],
                               env=original["APP_ENV"], cwd=CODE / "app", user=uid,
                               group=uid, extra_groups=[], umask=0o077,
                               stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, timeout=20)
            need(p.returncode == 0 and len(p.stdout) <= 128, "Private readiness check failed; leave stopped")
            count, selected, routine_enabled, idle = json.loads(p.stdout)
            need(type(count) is int and count > 0 and type(selected) is int and 0 <= selected <= 4
                 and type(routine_enabled) is bool and idle is True,
                 "Lighting has uncertain or imminent work; leave stopped")
            print(count, "approved phone(s).", selected, "selected room(s). Saved schedule:",
                  "enabled." if routine_enabled else "disabled.")
            print("Enable authenticated remote lamp commands and the unchanged saved daily schedules.")
            print("Public Iroh discovery/relay; local enrollment remains LAN-only. No test lamp command.")
            original["confirm"]("ENABLE REMOTE " + str(count))
            need(before == original["inventory"](original["STATE"], uid), "Controller changed after consent")
        else:
            expose()
            need(b"No unresolved write" in original["svc"](uid, ["review-storage"]),
                 "Review private controller storage first")
        # No existing job, no active process, original local approval only.
        raw = sealed(CODE / JOB.name, 16384)
        need(digest(raw) == PINS["locked"][0], "unknown remote locked job")
        if mode == "enabled":
            job = plistlib.loads(raw)
            job["ProgramArguments"] = [str(CODE / "bin/node"), str(CODE / "app/controlled.mjs")]
            raw = plistlib.dumps(job)
        need(digest(raw) == PINS[mode][0], "wrong approved operational job")
        pin = host.approved_artifact_pin(state["active"])
        from installed import inventory
        need(inventory(state["active"], pin) == pin, "unexpected committed code")
        epoch = secrets.token_hex(16)
        grant = dict(abi=ABI, manager=OPERATOR, mode=mode, job=PINS[mode][0],
                     epoch=epoch, nonce=secrets.token_hex(16), phase="open",
                     target=state["active"], pin=pin)
        expose()
        try:
            with host.generation_lock():
                write(ADMIN, GEN, canonical({"mode": mode, "epoch": epoch}), 0, 0o400)
                write(ADMIN, "admission.json", canonical(grant), uid, 0o640)
                write(JOB.parent, JOB.name, raw, 0, 0o644)
                write(SUP_JOB.parent, SUP_JOB.name, sealed(ADMIN / "supervisor-job.plist", 16384), 0, 0o644)
            # Start the watchdog first, but it sees an installed job before the
            # worker is loaded. Its main loop waits for a confirmed PID.
            need(host.command("/bin/launchctl", "bootstrap", "system", SUP_JOB, timeout=20).returncode == 0,
                 "Supervisor launch failed")
            need(host.command("/bin/launchctl", "bootstrap", "system", JOB, timeout=20).returncode == 0,
                 "Lighting launch failed")
            end = time.monotonic() + 45
            while time.monotonic() < end:
                pid = host.managed_pid()
                ack = host.worker_ack() if pid else {}
                if pid and ack.get("pid") == pid and ack.get("nonce") == grant["nonce"]:
                    operator(host).approval()
                    host.verified_identity()
                    print("Lighting running", mode, "with local consent; updater monitor loaded.")
                    return
                time.sleep(0.25)
            raise RuntimeError("Lighting start not verified")
        except BaseException:
            stop()
            raise


if __name__ == "__main__":
    main()
