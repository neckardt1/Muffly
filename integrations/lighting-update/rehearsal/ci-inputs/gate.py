"""Selection policy for a future fixed loader. This module has no launcher."""

import errno
import fcntl
import json
import re

from release import ABI, need


def trial_active(f):
    try:
        fcntl.lockf(f, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except OSError as error:
        if error.errno not in (errno.EACCES, errno.EAGAIN):
            raise
        return True
    return False


def choose(admin):
    # Root is the only writer. A POSIX write lock requires a writable FD.
    # The lock vanishes on publisher death and never survives reboot. A
    # separate lock serializes management and never authorizes a trial.
    with (admin / "trial.lock").open("rb") as f:
        trial = trial_active(f)
        journal = admin / "release-state.json"
        state = json.loads(journal.read_bytes())
        if trial and state["pending"] and not trial_active(f):
            # The publisher exited or finished during the read. Hold the
            # shared lock while rereading any receipt it committed on exit.
            trial = False
            state = json.loads(journal.read_bytes())
        # A publisher can still exit after this check. Recovery must always
        # replace and verify a possibly running trial before clearing pending.
        need(state.get("abi") == ABI, "wrong release channel")
        target = state["pending"]["target"] if trial and state["pending"] else state["active"]
        if not re.fullmatch("runtime|versions/[1-9][0-9]{0,15}-[0-9a-f]{40}", target):
            raise ValueError("Unknown release")
        return target
