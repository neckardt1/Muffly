"""Unprivileged assembly for a separate security review. No privileged bootstrap is included."""

import json
import os
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
# Imports follow the fixed directory above because deployment uses isolated Python.
# ruff: noqa: E402
from release import regular, digest, need, MAX
from verify import GH_HASH


def assemble(target, gh):
    need(os.geteuid() != 0, "assemble outside root")
    target.mkdir(mode=0o700)
    binary = regular(gh, 48 * 1024 * 1024)
    need(digest(binary) == GH_HASH, "unexpected GitHub CLI build")
    (target / "gh").write_bytes(binary)
    (target / "gh").chmod(0o500)
    trust = subprocess.check_output(
        [target / "gh", "attestation", "trusted-root"],
        timeout=60,
        env={"PATH": "/usr/bin:/bin", "HOME": str(target.resolve())},
    )
    need(0 < len(trust) < MAX, "unexpected trust bundle")
    data = {
        key: regular(HERE / key, MAX)
        for key in (
            "update.py",
            "host.py",
            "release.py",
            "verify.py",
            "release.yml",
            "health.mjs",
            "checkpoint.mjs",
            "audit.py",
            "gate.py",
            "manager.py",
        )
    }
    data["ci.yml"] = regular(HERE.parent.parent / ".github/workflows/ci.yml", MAX)
    data["roots.jsonl"] = trust
    for name, raw in data.items():
        (target / name).write_bytes(raw)
    pins = {name: digest(raw) for name, raw in data.items()}
    pins["gh"] = GH_HASH
    manifest = json.dumps(pins, indent=2, sort_keys=True) + "\n"
    (target / "review.json").write_text(manifest)
    print("For independent review only. Input manifest SHA-256", digest(manifest.encode()))


if __name__ == "__main__":
    assemble(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
