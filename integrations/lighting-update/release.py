"""Deterministic arm64 service layer. No archive extraction or executable installer."""

import hashlib
import json
import os
from pathlib import Path
import re
import stat

REPO = "neckardt1/Muffly"
REPO_ID = 1466945344
BASE = "778b1e309c45023eb844092b802ad3c00bc5926f"
ABI = "macos-arm64/node24.22.3/manual-remote-v3"
# Only the application layer changes. Explicitly pin auth, enrollment, storage,
# schedule and action schema, native inputs, launcher and device authority.
FIXED = (
    "actions.js authorize.js botan.js checkpoints.js code.js files.js inspect.js "
    "known-key.js local-route.js matter.js operator.js package.json pairing.js pnpm-lock.yaml "
    "run.js schedule.js serve.js transport.js"
).split()
CHANGE = ["observations.js", "scheduler.js"]
NATIVE = "native/bonjour.cpp native/build.sh native/link.sh native/vectors.cpp native/worker.cpp".split()
PIN = "56fcb8d04a827ce28f6587b26363a72f3a18422e28c0ffefd5b193a489724dd1"
FIXED_PIN = "f8c8b24a51ab0eb93e0b748eb5d93671d71f82d2112bd5a136782a1937d782ed"
PROVISIONAL = False  # Exact reviewed final profile; owner authorization is required before merge and installation.
MAX = 512 * 1024
HERE = Path(__file__).resolve().parent


def need(ok, reason):
    if not ok:
        raise ValueError(reason)


def digest(b):
    return hashlib.sha256(b).hexdigest()


def canonical(obj):
    return json.dumps(obj, separators=(",", ":"), sort_keys=True, ensure_ascii=False).encode()


def regular(path, limit):
    info = path.lstat()
    need(
        stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size <= limit, "wrong file type or size"
    )
    return path.read_bytes()


def decode(raw):
    need(0 < len(raw) <= MAX, "release size")
    o = json.loads(raw.decode())
    need(canonical(o) == raw, "ambiguous or noncanonical JSON")
    need(set(o) == {"abi", "base", "pin", "repo", "sha", "serial", "run", "files"}, "release shape")
    need((o["abi"], o["base"], o["pin"], o["repo"]) == (ABI, BASE, PIN, REPO_ID), "wrong host profile")
    need(re.fullmatch("[0-9a-f]{40}", o["sha"]), "invalid commit")
    for field in ("serial", "run"):
        need(type(o[field]) is int and 0 < o[field] < 2**53, "invalid sequence")
    files = o["files"]
    need(type(files) is dict and set(files) == set(CHANGE), "unexpected service files")
    for data in files.values():
        need(type(data) is str and 0 < len(data.encode()) <= 98304 and "\0" not in data, "invalid source")
    return o


def build(src, sha, serial, run):
    need(not src.is_symlink() and not (src / "native").is_symlink(), "indirect source directory")
    pins = {name: digest(regular(src / name, MAX)) for name in FIXED + NATIVE}
    need(digest(canonical(pins)) == PIN, "runtime, hardware or state change needs offline review")
    known = set(FIXED + CHANGE + ["fixture.js", "pair-fixture.js", "fake.js"])
    known.update(
        {
            "fixture",
            "pair-fixture",
            "native",
            "test",
            "README.md",
            "PROTOCOL.md",
            ".gitignore",
            ".local",
            "node_modules",
        }
    )
    need(all(p.name in known for p in src.iterdir()), "unreviewed runtime input")
    need(
        {p.name for p in (src / "native").iterdir()} == {Path(n).name for n in NATIVE},
        "unreviewed native input",
    )
    files = {name: regular(src / name, 98304).decode() for name in CHANGE}
    raw = canonical(
        dict(abi=ABI, base=BASE, pin=PIN, repo=REPO_ID, sha=sha, serial=serial, run=run, files=files)
    )
    decode(raw)
    return raw


if __name__ == "__main__":
    raw = build(
        HERE.parent / "lighting-mini",
        os.environ["GITHUB_SHA"],
        int(os.environ["GITHUB_RUN_NUMBER"]),
        int(os.environ["GITHUB_RUN_ID"]),
    )
    Path("lighting.json").write_bytes(raw)
