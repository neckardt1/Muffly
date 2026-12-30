"""Status and lock policy only. No command line or installed manager access."""

from datetime import datetime, timezone
import fcntl
import json
import re


def summary(admin, baseline):
    # The high-water SHA may be a rejected candidate. Report the committed
    # directory and any pending trial separately, without inspecting the app.
    state = json.loads((admin / "release-state.json").read_bytes())
    active = state["active"]
    match = re.fullmatch(r"versions/[1-9][0-9]{0,15}-([0-9a-f]{40})", active)
    if active == "runtime" and re.fullmatch("[0-9a-f]{40}", baseline):
        commit = baseline
    elif match:
        commit = match[1]
    else:
        raise SystemExit("Unexpected updater receipt")
    poll = "unavailable"
    try:
        record = json.loads((admin / "last-poll.json").read_bytes())
        result = record["result"]
        if result in (
            "updated",
            "current",
            "failed",
            "stopped",
            "waiting for launchd",
            "rolled back",
            "held for local review",
            "incomplete",
            "deferred",
        ):
            stamp = datetime.fromtimestamp(record["started"], timezone.utc).isoformat()
            poll = f"{stamp} ({result})"
    except (KeyError, ValueError, TypeError, OSError, OverflowError):
        pass
    return (
        f"Committed {commit} • trial pending {bool(state['pending'])} • "
        f"hold {bool(state.get('hold'))} • last poll {poll}"
    )


def operate(admin, args, dispatch, baseline=None):
    with (admin / "update.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if args not in (["stop"], ["status"]):
            state = json.loads((admin / "release-state.json").read_bytes())
            if state["pending"] or (state.get("hold") and args in (["start"], ["enroll"], ["enable"])):
                raise SystemExit("Review the interrupted update on the Mini before continuing")
        dispatch(args)
        if args == ["status"]:
            print(summary(admin, baseline))
