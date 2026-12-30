"""Manual-v2 publisher model for an isolated, unprivileged runtime and an injected service."""

import fcntl
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
# Imports follow the fixed directory above because deployment uses isolated Python.
# ruff: noqa: E402
from release import ABI, BASE, digest, FIXED_PIN, FIXED, CHANGE, MAX, canonical, decode, need, regular

JOURNAL = "release-state.json"


def sync_dir(directory):
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def seal_link(path, gid):
    """Fixed link only; Darwin readlink requires group readability."""
    before = os.readlink(path)
    os.lchown(path, os.geteuid(), gid)
    if sys.platform == "darwin":
        os.lchmod(path, 0o550)
    st = path.lstat()
    need(stat.S_ISLNK(st.st_mode) and st.st_uid == os.geteuid()
         and st.st_gid == gid and os.readlink(path) == before
         and (sys.platform != "darwin" or stat.S_IMODE(st.st_mode) == 0o550),
         "unsafe dependency link")

def write(directory, name, data, gid, mode):
    fd, tmp = tempfile.mkstemp(dir=directory)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fchown(fd, os.geteuid(), gid)
            os.fchmod(fd, mode)
            os.fsync(fd)
            if sys.platform == "darwin":
                fcntl.fcntl(fd, fcntl.F_FULLFSYNC)
        os.replace(tmp, directory / name)
        sync_dir(directory)
    finally:
        Path(tmp).unlink(missing_ok=True)


def initial():
    return dict(abi=ABI, high=0, sha=BASE, active="runtime", previous=None, pending=None)


def version(v):
    return v == "runtime" or re.fullmatch("versions/[1-9][0-9]{0,15}-[0-9a-f]{40}", v)


class Publisher:
    def __init__(self, code, admin, service, verifier, gid):
        need(os.geteuid() != 0, "no privileged v2 publisher")
        self.code, self.admin, self.service = code, admin, service
        self.fetch, self.gid = verifier, gid

    def persist(self, state):
        write(self.admin, JOURNAL, canonical(state), self.gid, 0o640)

    def select(self, target):
        need(version(target), "unexpected version")
        path = self.code / target
        need(
            stat.S_ISDIR(path.lstat().st_mode)
            and path.stat().st_uid == os.geteuid()
            and not path.stat().st_mode & 0o022,
            "unsafe version",
        )
        pointer = self.code / ".select"
        pointer.unlink(missing_ok=True)
        pointer.symlink_to(target)
        seal_link(pointer, self.gid)
        os.replace(pointer, self.code / "app")
        sync_dir(self.code)

    def stage(self, layer):
        # A fixed set of ordinary files. No paths, ownership, modes or links from the network.
        base = self.code / "runtime"
        parent = self.code / "versions"
        name = str(layer["serial"]) + "-" + layer["sha"]
        with tempfile.TemporaryDirectory(dir=parent) as tmp:
            staging = Path(tmp) / "app"
            staging.mkdir()
            fixed = {key: regular(base / key, MAX) for key in FIXED}
            need(
                digest(canonical({key: digest(raw) for key, raw in fixed.items()})) == FIXED_PIN,
                "host profile drift",
            )
            for key, raw in fixed.items():
                write(staging, key, raw, self.gid, 0o440)
            for key in CHANGE:
                write(staging, key, layer["files"][key].encode(), self.gid, 0o440)
            for key in ("node_modules", ".local"):
                (staging / key).symlink_to(base / key)
                seal_link(staging / key, self.gid)
            os.chown(staging, os.geteuid(), self.gid)
            os.chmod(staging, 0o750)
            sync_dir(staging)
            # A previous crash before journaling can leave a never-selected build.
            prior = parent / name
            if os.path.lexists(prior):
                need(os.readlink(self.code / "app") != "versions/" + name, "untracked active version")
                need(
                    stat.S_ISDIR(prior.lstat().st_mode)
                    and prior.stat().st_uid == os.geteuid()
                    and stat.S_IMODE(prior.stat().st_mode) == 0o550,
                    "unrecognized orphan",
                )
                need(
                    set(p.name for p in prior.iterdir()) == set(p.name for p in staging.iterdir()),
                    "orphan contents",
                )
                for key in FIXED + CHANGE:
                    info = (prior / key).lstat()
                    need(
                        info.st_uid == os.geteuid()
                        and stat.S_IMODE(info.st_mode) == 0o440
                        and regular(prior / key, MAX) == regular(staging / key, MAX),
                        "orphan bytes",
                    )
                for key in ("node_modules", ".local"):
                    link = prior / key
                    st = link.lstat()
                    need(stat.S_ISLNK(st.st_mode) and st.st_uid == os.geteuid()
                         and st.st_gid == self.gid and os.readlink(link) == str(base / key)
                         and (sys.platform != "darwin" or stat.S_IMODE(st.st_mode) == 0o550),
                         "orphan links")
                return "versions/" + name
            staging.rename(parent / name)
            os.chmod(parent / name, 0o550)
            sync_dir(parent / name)
            sync_dir(parent)
        return "versions/" + name

    def rollback(self, state):
        # Never start a stopped job. Even when the link already points back,
        # a crash before a prior restart can leave a candidate process running.
        old = state["active"]
        self.select(old)
        try:
            # None is confirmed absent. Zero means launchd is loaded but
            # starting or backing off. Wait for the old build and prove it.
            if self.service.pid() is not None:
                marker = state["pending"]
                need(self.service.consent() == marker["mode"], "consent changed during recovery")
                self.service.restart(marker["health"], old)
                need(self.service.consent() == marker["mode"], "consent changed during rollback")
        except Exception:
            self.persist({**state, "pending": None, "hold": True})
            raise
        self.persist({**state, "pending": None})
        return "rolled back"

    def step(self):
        state = json.loads(regular(self.admin / JOURNAL, 4096))
        need(
            state.get("abi") == ABI
            and type(state["high"]) is int
            and state["high"] >= 0
            and re.fullmatch("[0-9a-f]{40}", state["sha"])
            and version(state["active"]),
            "invalid journal",
        )
        if state.get("hold"):
            return "held for local review"
        if state["pending"]:
            return self.rollback(state)
        need(os.readlink(self.code / "app") == state["active"], "untracked version switch")
        pid = self.service.pid()
        if pid is None:
            return "stopped"
        if not pid:
            return "waiting for launchd"
        raw = self.fetch(state["high"], state["sha"])
        if not raw:
            return "current"
        layer = decode(raw)
        need(layer["serial"] > state["high"] and layer["sha"] != state["sha"], "release replay")
        mode = self.service.consent()
        need(mode in ("locked", "enabled"), "missing or unknown consent")
        health = self.service.health(pid, state["active"])
        target = self.stage(layer)
        need(self.service.pid() == pid, "service changed during verification")
        # The adapter must fence new work and inspect the final checkpoint again
        # under that fence. A snapshot alone cannot authorize a restart.
        with self.service.maintenance(pid, state["active"]) as ready:
            if not ready:
                return "deferred"
            need(self.service.pid() == pid and self.service.consent() == mode, "service or consent changed")
            return self.activate(state, layer, target, mode, health)

    def activate(self, state, layer, target, mode, health):
        pending = dict(
            state,
            high=layer["serial"],
            sha=layer["sha"],
            pending=dict(target=target, health=health, mode=mode),
        )
        # Burn the serial before making the code visible. Failed builds need a new serial.
        self.persist(pending)
        verified = False
        try:
            with (self.admin / "trial.lock").open("r+b") as trial:
                fcntl.lockf(trial, fcntl.LOCK_EX | fcntl.LOCK_NB)
                need(self.service.consent() == mode, "consent changed before switch")
                self.select(target)
                self.service.restart(health, target)
                need(self.service.consent() == mode, "consent changed during activation")
                # Keep the trial lease until the receipt is committed. If
                # publication itself becomes uncertain, let recovery inspect
                # the journal on disk instead of overwriting it.
                verified = True
                self.persist(dict(pending, active=target, previous=state["active"], pending=None))
        except Exception:
            if not verified:
                self.rollback(pending)
            raise
        return "updated"

    def record(self, started, result):
        # Separate, best-effort diagnostics. Never let an observation failure
        # prevent rollback. Do not persist exceptions or child output.
        try:
            data = canonical(dict(started=started, result=result))
            write(self.admin, "last-poll.json", data, os.getegid(), 0o600)
        except OSError:
            pass

    def run(self):
        with open(self.admin / "update.lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            started = int(time.time())
            self.record(started, "incomplete")
            try:
                result = self.step()
            except Exception:
                self.record(started, "failed")
                raise
            self.record(started, result)
            return result
