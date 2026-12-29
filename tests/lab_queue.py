#!/usr/bin/python3
"""Read-only Mini dashboard. Run tests/lab_queue.py and open http://127.0.0.1:8765/.

No lab session required. A fresh admission has no worktree label until
tests/lab writes session.json, so show its ticket while it waits.
"""
import fcntl
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import os
from pathlib import Path
import re
import struct
import sys
import time

HOME = Path.home() / "Library/Application Support/MufflyLab"
WORKTREES = Path.home() / "Developer/Muffly/.git/worktrees"
PAGE = Path(__file__).with_suffix(".html")
HOUR = 3600
REASONS = {"cpu": "CPU", "memory": "Memory", "compression": "Compression",
           "swap": "Swap", "settling": "Spacing", "fifo": "FIFO"}


def held(path):
    # Darwin F_GETLK reports conflicting flock leases without taking a lock
    # ourselves. Even a momentary lease could affect admission or cleanup.
    flock = struct.Struct("qqihh")  # struct flock in Darwin sys/fcntl.h
    query = flock.pack(0, 0, 0, fcntl.F_RDLCK, os.SEEK_SET)
    try:
        with path.open("rb") as stream:
            result = fcntl.fcntl(stream, fcntl.F_GETLK, query)
            return flock.unpack(result)[3] == fcntl.F_WRLCK
    except FileNotFoundError:
        return False


def registered_trees():
    # A login-session process may not read checkouts under Documents. Git
    # records the reverse pointer beside each lab marker in the Mini clone.
    trees = {}
    for marker in WORKTREES.glob("*/muffly-lab"):
        try:
            tree = Path((marker.parent / "gitdir").read_text().strip()).parent
            trees[tree] = marker.parent
        except OSError:
            continue
    return trees


def worktree(directory, trees):
    state = json.loads((directory / "session.json").read_text())
    tree = Path(state["tree"])
    if not tree.is_absolute() or state["id"] != directory.name:
        raise ValueError
    gitdir = trees.get(tree)
    if gitdir is None:  # Linked checkout of another clone.
        pointer = (tree / ".git").read_text().strip()
        if not pointer.startswith("gitdir: /"):
            raise ValueError
        gitdir = Path(pointer[8:])
    if json.loads((gitdir / "muffly-lab").read_text()) != directory.name:
        raise ValueError
    owner = hashlib.sha256(str(gitdir).encode()).hexdigest()
    # Codex often calls every checkout work/Muffly. Use the task folder there.
    name = tree.parent.parent.name if tree.parent.name == "work" else tree.name
    label = name if re.fullmatch(r"[\w.-]{1,80}", name) else "Worktree"
    return label, held(directory.parent / (owner + ".lock")), bool(state.get("parked"))


def events(path):
    with path.open() as stream:
        for line in stream:
            record = json.loads(line)
            at = record["at"]
            if not isinstance(record["event"], str) or not math.isfinite(at) or at < 0:
                raise ValueError
            if record["event"] in ("joined", "admitted") and type(record["ticket"]) is not int:
                raise ValueError
            yield record


def snapshot(home, now):
    # Tickets, not historical 'queued' events, determine the actual FIFO.
    queue = {}
    if not home.is_dir():
        raise FileNotFoundError
    for path in sorted((home / "queue").glob("*.ticket")):
        if re.fullmatch(r"[0-9]{20}", path.stem) and held(path):
            ticket = int(path.stem)
            queue[ticket] = dict(ticket=ticket, wait=None, reason=None, age=None)

    trees = registered_trees()
    active, quiet, parked = [], [], []
    missing = interrupted = count = 0
    wall = wait = 0
    for directory in home.iterdir():
        if not re.fullmatch("[a-f0-9]{32}", directory.name) or directory.is_symlink():
            continue
        try:
            trace = list(events(directory / "trace.jsonl"))
            steps = [e for e in trace if e["event"] in ("joined", "admitted", "parked", "finished")]
            kinds = [e["event"] for e in steps]
            if not steps:
                raise ValueError
            # Admission can win the race between listing tickets and reading a trace.
            for step in steps:
                if step["event"] == "admitted":
                    queue.pop(step["ticket"], None)
            if kinds[-1] == "finished":
                # Ignore multi-admission sessions. Parked time isn't work.
                if kinds != ["joined", "admitted", "finished"]:
                    continue
                start, admitted, end = (e["at"] for e in steps)
                if steps[0]["ticket"] != steps[1]["ticket"] or not start <= admitted <= end <= now:
                    raise ValueError
                if end > now - 24 * HOUR:
                    count += 1
                    wall += end - start
                    wait += admitted - start
                continue

            if kinds[-1] == "joined":
                ticket = steps[-1]["ticket"]
                if ticket not in queue:
                    interrupted += 1
                    continue
                row = queue[ticket]
                row["wait"] = max(0, now - steps[-1]["at"])
                last = trace[-1]
                if last["event"] in ("probe", "queued"):
                    row.update(reason=REASONS.get(last.get("reason")), age=max(0, now - last["at"]))
                if len(steps) > 1:
                    row["label"] = worktree(directory, trees)[0]
                continue

            label, busy, retained = worktree(directory, trees)
            age = max(0, now - trace[-1]["at"])
            if retained or kinds[-1] == "parked":
                parked.append(dict(label=label, age=age))
                continue
            joined, admitted = steps[-2:]
            if (kinds[-2:] != ["joined", "admitted"] or joined["ticket"] != admitted["ticket"]
                    or not joined["at"] <= admitted["at"] <= now):
                raise ValueError
            group = quiet if age >= HOUR and not busy else active
            group.append(dict(label=label, ticket=admitted["ticket"], busy=busy, age=age,
                              elapsed=now - admitted["at"], wait=admitted["at"] - joined["at"]))
        except (OSError, ValueError, KeyError, TypeError, OverflowError):
            # Includes removed worktrees and partial writes.
            missing += 1

    return dict(waiting=list(queue.values()), active=sorted(active, key=lambda r: -r["elapsed"]),
                quiet=quiet, parked=parked, interrupted=interrupted, unverified=missing, count=count,
                mean=wall / count if count else None, wait=wait / count if count else None,
                share=wait / wall if wall else None)


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        host = "127.0.0.1:" + str(self.server.server_port)
        if (self.headers.get("Host") != host
                or self.headers.get("Origin") not in (None, "http://" + host)
                or self.headers.get("Sec-Fetch-Site") == "cross-site" and self.path == "/queue"):
            return self.send_error(403)
        if self.path == "/":
            content, mime = PAGE.read_bytes(), "text/html"
        elif self.path == "/queue":
            try:
                content = json.dumps(snapshot(HOME, time.time()), allow_nan=False).encode()
            except OSError:
                return self.send_error(503)
            mime = "application/json"
        else:
            return self.send_error(404)
        self.send_response(200)
        self.send_header("Content-Type", mime + "; charset=utf-8")
        self.send_header("Content-Length", str(len(content)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "default-src 'none'; script-src 'unsafe-inline'; "
                         "style-src 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'")
        self.end_headers()
        self.wfile.write(content)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    if sys.platform != "darwin":
        sys.exit("Run on the Mac mini (requires Darwin file locks).")
    with ThreadingHTTPServer(("127.0.0.1", 8765), Handler) as server:
        print("Muffly Lab · http://127.0.0.1:8765/ · Ctrl-C to stop", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
