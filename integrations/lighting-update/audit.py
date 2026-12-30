"""Compare an offline Manual migration review packet without installing, importing or executing it.

This checks consistency, not authorization. All four inputs must already be code-only
review materials. Never run it on the controller or on an installed directory.
"""

import ast
import io
import os
from pathlib import Path
import plistlib
import sys
import tarfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
# ruff: noqa: E402
from release import CHANGE, MAX, regular, canonical, need, digest
# This auditor concerns the old reviewed offline Manual package, not the
# provisional remote candidate's profile. Do not let a reseal change its trust.
BASE = "e62a719a463a3b49bda1bd11028a8c70e936c841"
FIXED = (
    "actions.js authorize.js botan.js checkpoints.js code.js files.js inspect.js "
    "local-route.js matter.js operator.js package.json pairing.js pnpm-lock.yaml "
    "run.js schedule.js serve.js transport.js"
).split()
FIXED_PIN = "9964b18119c4671c1e9016c2c78c22f30d76b9b46cfec19372f028b2bad715f8"


def inspect_packet(root, expected):
    need(os.geteuid() != 0, "offline review only")
    op = root / "operator"
    raw = regular(op / "Upgrade.py", MAX)
    need(digest(raw) == expected, "unexpected external operator")
    # No runpy or import of external manager code.
    wanted = {"REV", "SHA", "AFTER", "CONTROLLED", "OFF_JOB", "ON_JOB"}
    fields = {}
    for stmt in ast.parse(raw).body:
        if isinstance(stmt, ast.Assign) and len(stmt.targets) == 1 and isinstance(stmt.targets[0], ast.Name):
            key = stmt.targets[0].id
            if key in wanted:
                need(
                    key not in fields
                    and isinstance(stmt.value, ast.Constant)
                    and type(stmt.value.value) is str,
                    "ambiguous review constants",
                )
                fields[key] = stmt.value.value
    need(set(fields) == wanted and fields["REV"] == BASE, "wrong Manual base")
    entry = regular(op / "controlled.mjs.review", MAX)
    consent = regular(op / "consent.plist.review", 16384)
    need(
        fields["CONTROLLED"].encode() == entry and fields["ON_JOB"] == digest(consent),
        "consent artifacts changed",
    )
    archive = regular(root / "review" / ("MufflyLighting-" + BASE[:7] + "-arm64.tar.gz"), 96 * 1024 * 1024)
    need(fields["SHA"] == digest(archive), "archive mismatch")
    records = {}
    total = 0
    with tarfile.open(fileobj=io.BytesIO(archive), mode="r|gz") as tar:
        for item in tar:
            name = item.name
            need(
                not name.startswith("/")
                and all(s not in ("", ".", "..") for s in name.split("/"))
                and name not in records
                and len(records) < 40000,
                "unexpected member",
            )
            total += item.size
            need(total <= 512 * 1024 * 1024 and 0 <= item.size <= 160 * 1024 * 1024, "archive bounds")
            if item.isfile():
                content = tar.extractfile(item).read()
                value = digest(content)
                if name == "REVISION":
                    need(content == (BASE + "\n").encode(), "revision mismatch")
                if name == "com.muffly.lighting.plist":
                    need(value == fields["OFF_JOB"], "locked job mismatch")
                    job = plistlib.loads(content)
                    code = "/Library/Application Support/MufflyLighting"
                    need(
                        job["UserName"] == job["GroupName"] == "_mufflylighting"
                        and job["ProgramArguments"] == [code + "/bin/node", code + "/app/serve.js", "serve"],
                        "unrecognized service identity or entry point",
                    )
                    job["ProgramArguments"] = [code + "/bin/node", code + "/app/controlled.mjs"]
                    need(plistlib.dumps(job) == consent, "consent changed more than the entry point")
            elif item.isdir():
                value = "/"
            else:
                need(
                    item.issym()
                    and name.startswith("app/node_modules/")
                    and not item.linkname.startswith("/"),
                    "unexpected link",
                )
                value = "->" + item.linkname
            records[name] = value
    need(
        "app/controlled.mjs" not in records
        and "REVISION" in records
        and "com.muffly.lighting.plist" in records,
        "missing or extra launcher",
    )
    records["app/controlled.mjs"] = digest(entry)
    need(digest(canonical(records)) == fields["AFTER"], "candidate inventory mismatch")
    need(digest(canonical({k: records["app/" + k] for k in FIXED})) == FIXED_PIN, "wrong v2 profile")
    need(
        all(records["app/" + k] == digest(regular(HERE.parent / "lighting-mini" / k, MAX)) for k in CHANGE),
        "run the offline audit against the baseline, not a future service layer",
    )
    return len(records), fields["AFTER"]


if __name__ == "__main__":
    count, inventory = inspect_packet(Path(sys.argv[1]), sys.argv[2])
    print("Offline consistency only. Entries", count, "inventory", inventory)
