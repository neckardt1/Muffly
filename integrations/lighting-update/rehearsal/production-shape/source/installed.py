"""Fixed-path half of the operator contract. No executable entry point or installer."""

from dataclasses import dataclass
import json
import os
from pathlib import Path
import pwd
import re
import stat
import sys

from release import ABI, BASE, CHANGE, FIXED, FIXED_PIN, MAX, canonical, digest, need, regular
from update import JOURNAL, version, write
from supervisor import Approval, OPERATOR, PINS

CODE = Path("/Library/Application Support/MufflyLighting")
ADMIN = CODE.parent / "MufflyLightingUpdater"
JOB = Path("/Library/LaunchDaemons/com.muffly.lighting.plist")
CONTROL = Path("/private/var/db/muffly-lighting")
BASELINE = "77c3f64809664b72fe7c84bea955a5da67e9bd613b1c2d5f97371834184fb9e6"


@dataclass(frozen=True)
class Bootstrap:
    # Digests from an independently approved offline install. No defaults.
    manager: str
    entry: str
    authority: str
    guarded: str
    checkpoint: str
    selector: str


def sealed(path, limit, mode=None):
    info = path.lstat()
    need(
        path.resolve(strict=True) == path
        and info.st_uid == 0
        and stat.S_ISREG(info.st_mode)
        and not info.st_mode & 0o022
        and (mode is None or stat.S_IMODE(info.st_mode) == mode),
        "untrusted system file",
    )
    return regular(path, limit)


def inventory(target, expected):
    # Dependency links, executable, native code and ACLs are separately
    # measured by the approved host when it admits an immutable version.
    need(version(target) and re.fullmatch("[0-9a-f]{64}", expected), "unknown release")
    root = ADMIN / target
    components = {key: digest(sealed(root / key, MAX)) for key in FIXED + CHANGE}
    need(digest(canonical({key: components[key] for key in FIXED})) == FIXED_PIN, "fixed module changed")
    actual = digest(canonical(components))
    need(actual == expected and (target != "runtime" or actual == BASELINE), "wrong release fingerprint")
    return actual


class InstalledPort:
    """Requires an externally installed administrator operator. No fallback to a checkout."""

    def __init__(self, bootstrap: Bootstrap, host):
        need(
            sys.platform == "darwin"
            and os.geteuid() == 0
            and sys.flags.isolated
            and sys.flags.no_site
            and Path(__file__).resolve() == ADMIN / "installed.py",
            "independent bootstrap required",
        )
        account = pwd.getpwnam("_mufflylighting")
        need(
            400 <= account.pw_uid < 500
            and account.pw_uid == account.pw_gid
            and account.pw_shell == "/usr/bin/false",
            "unexpected service identity",
        )
        self.gid = account.pw_gid
        self.host = host
        self.bootstrap = bootstrap
        self.check_installation()

    def check_installation(self):
        # The host also verifies the offline inventory, ownership and ACLs of
        # all parents, helpers, runtime dependencies and the actual loaded job.
        need(self.host.installation_verified(), "incomplete administrator verification")
        for path, pin in [
            (ADMIN / "manual-operator.py", OPERATOR),
            (CONTROL / "manage.py", self.bootstrap.manager),
            (CODE / "app/run.js", self.bootstrap.entry),
            (CODE / "app/authority.mjs", self.bootstrap.authority),
            (CODE / "app/guarded.mjs", self.bootstrap.guarded),
            (CODE / "checkpoint.mjs", self.bootstrap.checkpoint),
            (ADMIN / "selector.py", self.bootstrap.selector),
        ]:
            need(digest(sealed(path, MAX)) == pin, "bootstrap drift")
        need(sealed(CODE / "REVISION", 128) == (BASE + "\n").encode(), "wrong installed revision")

    def approval(self):
        # The original approval generation is assigned only by the operator's
        # local start or enable ceremony. It cannot be inferred from a job file.
        self.check_installation()
        mode, epoch = self.host.authorized_generation()
        need(mode in PINS, "no authorized launch")
        entry = "controlled.mjs" if mode == "enabled" else "serve.js"
        result = Approval.measured(
            mode,
            epoch,
            sealed(ADMIN / "manual-operator.py", MAX),
            sealed(JOB, 16384, 0o644),
            sealed(CODE / "app" / entry, MAX),
        )
        need(result.valid(), "changed authorization")
        return result

    def journal(self):
        state = json.loads(sealed(ADMIN / JOURNAL, 4096, 0o640))
        need(state["abi"] == ABI, "wrong service profile")
        return state

    def verified_pin(self, target):
        need(version(target), "invalid target")
        return inventory(target, self.host.approved_artifact_pin(target))

    def publish(self, record):
        # The host generation lock is short and independent of the update
        # lock. Stop/revoke takes priority over any poll or restart.
        with self.host.generation_lock():
            approval = self.approval()
            need(
                record["epoch"] == approval.epoch
                and record["mode"] == approval.mode
                and record["job"] == approval.job
                and record["manager"] == approval.operator
                and record["pin"] == self.verified_pin(record["target"]),
                "stale grant",
            )
            write(ADMIN, "admission.json", canonical(record), self.gid, 0o640)

    def pid(self):
        return self.host.managed_pid()

    def preflight(self):
        return self.host.worker_idle() is True

    def acknowledgment(self):
        # Service-owned paths must be read by a bounded service-UID helper.
        return self.host.worker_ack()

    def probe(self):
        return self.host.verified_identity()

    def retire_current(self):
        self.host.retire_managed_worker()

    def invalidate(self):
        # Even if the durable veto fails, deny local admission immediately.
        with self.host.generation_lock():
            try:
                self.host.revoke_generation()
            finally:
                write(ADMIN, "admission.json", b'{"phase":"stop"}', self.gid, 0o640)

    def unload(self):
        self.host.unload_and_terminate_managed_worker()

    def stopped(self):
        return self.host.job_absent_and_worker_gone() is True
