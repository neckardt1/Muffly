"""Local synthetic traces and locks. No live lab resources."""
import fcntl
import hashlib
from http.client import HTTPConnection
import json
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

import lab_queue as dashboard


class QueueTests(unittest.TestCase):
    now = 100000

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "queue").mkdir()
        registry = patch.object(dashboard, "WORKTREES", self.root / "worktrees")
        registry.start()
        self.addCleanup(registry.stop)

    def trace(self, ticket, *events):
        directory = self.root / f"{ticket:032x}"
        directory.mkdir(exist_ok=True)
        with (directory / "trace.jsonl").open("a") as out:
            for event, age in events:
                print(json.dumps(dict(event=event, at=self.now-age, ticket=ticket,
                                      reason="cpu", result="private")), file=out)
        return directory

    def session(self, number, age, name):
        directory = self.trace(number, ("joined", age+10), ("admitted", age))
        tree = self.root / name / "work/Muffly"
        tree.mkdir(parents=True)
        git = self.root / "worktrees" / name
        git.mkdir(parents=True)
        (tree / ".git").write_text("gitdir: " + str(git))
        (git / "muffly-lab").write_text(json.dumps(directory.name))
        (directory / "session.json").write_text(json.dumps(
            dict(id=directory.name, tree=str(tree), head="private")))
        return self.root / (hashlib.sha256(str(git).encode()).hexdigest() + ".lock")

    def lock(self, path):
        stream = path.open("a")
        self.addCleanup(stream.close)
        fcntl.flock(stream, fcntl.LOCK_EX)
        return stream

    def snapshot(self):
        return dashboard.snapshot(self.root, self.now)

    @unittest.skipUnless(sys.platform == "darwin", "Darwin flock visibility")
    def test_fifo_ignores_dropped_leases_without_reaping(self):
        for i in (12, 3, 4):
            self.trace(i, ("joined", 35), ("probe", 3))
            lease = self.lock(self.root / "queue" / f"{i:020d}.ticket")
        lease.close()
        data = self.snapshot()
        self.assertEqual([r["ticket"] for r in data["waiting"]], [3, 12])
        self.assertEqual(data["waiting"][0]["reason"], "CPU")
        self.assertEqual(data["waiting"][0]["wait"], 35)
        self.assertEqual(data["interrupted"], 1)
        self.assertEqual(len(list((self.root / "queue").iterdir())), 3)
        self.assertEqual(self.snapshot(), data)

    @unittest.skipUnless(sys.platform == "darwin", "Darwin flock visibility")
    def test_ownership_busy_quiet_and_parked(self):
        self.lock(self.session(1, 5000, "running"))
        self.session(2, 5000, "quiet")
        self.session(3, 300, "review")
        self.trace(3, ("parked", 50))
        self.session(4, 20, "replaced")
        (self.root / "worktrees/replaced/muffly-lab").write_text('"other"')
        self.session(5, 10, "recent")
        data = self.snapshot()
        self.assertEqual([(r["label"], r["busy"]) for r in data["active"]],
                         [("running", True), ("recent", False)])
        self.assertEqual(data["active"][0]["elapsed"], 5000)
        self.assertEqual(data["active"][0]["wait"], 10)
        self.assertEqual(data["quiet"][0]["label"], "quiet")
        self.assertEqual(data["parked"][0]["label"], "review")
        self.assertEqual(data["unverified"], 1)
        self.assertNotIn("private", json.dumps(data))
        self.assertNotIn(str(self.root), json.dumps(data))

    @unittest.skipUnless(sys.platform == "darwin", "Darwin flock visibility")
    def test_rejoining_a_parked_worktree(self):
        self.session(3, 300, "review")
        directory = self.trace(3, ("parked", 50))
        lease = self.lock(self.root / "queue" / f"{9:020d}.ticket")
        with (directory / "trace.jsonl").open("a") as out:
            print(json.dumps(dict(event="joined", ticket=9, at=self.now-15)), file=out, flush=True)
            data = self.snapshot()
            self.assertFalse(data["parked"])
            self.assertEqual(data["waiting"][0]["label"], "review")
            lease.close()
            print(json.dumps(dict(event="admitted", ticket=9, at=self.now-5)), file=out)
        row = self.snapshot()["active"][0]
        self.assertEqual((row["ticket"], row["wait"], row["elapsed"]), (9, 10, 5))

    def test_git_registry_can_verify_ownership_without_opening_checkout(self):
        self.session(8, 30, "documents")
        tree = self.root / "documents/work/Muffly"
        (self.root / "worktrees/documents/gitdir").write_text(str(tree / ".git") + "\n")
        (tree / ".git").unlink()
        self.assertEqual(self.snapshot()["active"][0]["ticket"], 8)

    def test_same_cohort_weighted_by_wall_time(self):
        self.assertIsNone(self.snapshot()["mean"])
        self.trace(1, ("joined", 90000), ("admitted", 89000), ("finished", 88000))
        self.trace(2, ("joined", 15), ("admitted", 20), ("finished", 5))
        self.trace(3, ("joined", 100), ("admitted", 90), ("parked", 80), ("finished", 5))
        (self.trace(4, ("joined", 25)) / "trace.jsonl").write_text('{"at":')
        self.assertIsNone(self.snapshot()["share"])
        self.trace(5, ("joined", 110), ("admitted", 100), ("finished", 10))
        self.trace(6, ("joined", 35), ("admitted", 20), ("finished", 10))
        data = self.snapshot()
        self.assertEqual(data["count"], 2)
        self.assertEqual(data["mean"], 62.5)
        self.assertEqual(data["wait"], 12.5)
        self.assertEqual(data["share"], .2)

    def test_loopback_routes(self):
        with patch.object(dashboard, "HOME", self.root), dashboard.ThreadingHTTPServer(
                ("127.0.0.1", 0), dashboard.Handler) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                for path, headers, status in [
                    ("/", {}, 200), ("/queue", {}, 200), ("/session.json", {}, 404),
                    ("/queue", {"Host": "foreign.invalid"}, 403),
                    ("/queue", {"Origin": "https://foreign.invalid"}, 403)
                ]:
                    client = HTTPConnection(*server.server_address, timeout=3)
                    client.request("GET", path, headers=headers)
                    response = client.getresponse()
                    self.assertEqual(response.status, status)
                    if status == 200:
                        self.assertEqual(response.getheader("Cache-Control"), "no-store")
                    response.read()
                    client.close()
            finally:
                server.shutdown()


if __name__ == "__main__":
    unittest.main()
