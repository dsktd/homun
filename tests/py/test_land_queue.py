"""bin/homun-land's queue rules, with a fake gate: priority, one entry per branch, a waiter that runs out."""

import isolate  # noqa: F401, I001
import fcntl
import json
import os
import sqlite3
import subprocess
import tempfile
import unittest
from pathlib import Path

BIN = Path(__file__).resolve().parents[2] / "bin/homun-land"
# Prints the lines of <dir>/fail and fails when there are any; the lines of <dir>/flaky only the first time
# (counted in <dir>/../runs), and logs each run to <dir>/../runs
FAKE_GATE = """import sys
from pathlib import Path
d = Path(sys.argv[1])
with open(d.parent / "runs", "a") as f:
    f.write(d.name + "\\n")
out = []
for name in ("fail", "flaky"):
    if (d / name).exists():
        if name == "flaky" and (d.parent / "runs").read_text().splitlines().count(d.name) > 1:
            continue
        out += (d / name).read_text().splitlines()
print("\\n".join(out))
sys.exit(1 if out else 0)
"""


def git(cwd, *a):
    return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *a], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class QueueTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.repo = self.tmp / "repo"
        self.repo.mkdir()
        git(self.repo, "init", "-b", "main")
        self.commit(self.repo, "a", "1")
        self.mq = self.tmp / "mq"
        self.mq.mkdir()
        (self.tmp / "gate.py").write_text(FAKE_GATE)
        self.env = {**os.environ, "REPO": str(self.repo), "LEASE_FILE": str(self.tmp / "lease"),
                    "HOMUN_MERGE_QUEUE": str(self.mq), "NEOMOON_METRICS_DB": str(self.tmp / "metrics.sqlite"), "HOMUN_GATE": str(self.tmp / "gate.py")}

    def excused(self):
        rows = sqlite3.connect(self.tmp / "metrics.sqlite").execute("select json_extract(labels, '$.test', '$.kind') from metrics where name = 'gate_excused'")
        return [tuple(json.loads(x)) for (x,) in rows]

    def commit(self, where, name, text):
        (Path(where) / name).write_text(text)
        git(where, "add", name)
        git(where, "commit", "-m", name)

    def branch(self, name):
        wt = self.tmp / name.replace("/", "-")
        git(self.repo, "worktree", "add", wt, "-b", name)
        self.commit(wt, name.replace("/", "-"), name)
        return wt

    def hold_lander(self):
        """Hold the spool's flock, as a lander busy with another entry does: submitters only queue."""
        lock = open(self.mq / ".lock", "w")
        fcntl.flock(lock, fcntl.LOCK_EX)
        self.addCleanup(lock.close)
        return lock

    def land(self, *a):
        return subprocess.run([BIN, *a], env=self.env, capture_output=True, text=True)

    def entry(self, file, branch, wt, **extra):
        (self.mq / file).write_text(json.dumps({"branch": branch, "worktree": str(wt), "holder": "manager", "tree": None,
                                                "lease_wait": 5, "submitted": 0, "state": "queued", **extra}))

    def test_priority_entries_land_first(self):
        # Queued earlier, with nobody waiting; the priority ones jump ahead, in their own order
        for i, (name, extra) in enumerate([("b1", {}), ("b2", {"priority": True}), ("fix/gate-x", {})]):
            wt = self.branch(name)
            self.entry(f"{i + 1:019d}-1.json", name, wt, **extra)
        late = self.branch("late")
        r = self.land("late", late, "wait", "60")
        self.assertEqual(r.returncode, 0, r.stderr)
        # fix/gate-x was not flagged in the file: only a submit applies the prefix
        log = git(self.repo, "log", "--format=%s", "--reverse").split()
        self.assertEqual(log[1:], ["b2", "b1", "fix-gate-x", "late"])

    def test_priority_keyword_and_gate_prefix_flag_the_entry(self):
        self.hold_lander()
        for name, args in (("p", ["priority"]), ("fix/gate-y", [])):
            wt = self.branch(name)
            self.assertEqual(self.land(name, wt, "wait", "0", *args).returncode, 1)
            e = json.loads(sorted(self.mq.glob("*.json"))[-1].read_text())
            self.assertTrue(e["priority"], name)
            for f in self.mq.glob("*.json"):
                f.unlink()

    def test_a_waiter_that_runs_out_leaves_its_entry(self):
        lock = self.hold_lander()
        wt = self.branch("b")
        r = self.land("b", wt, "wait", "0")
        self.assertEqual(r.returncode, 1)
        self.assertIn("no waiter", r.stderr)
        # it is still there, flagged
        self.assertRegex(self.land("queue").stdout, r"(?m)^queued +b .*no waiter")
        # the next lander takes it, once the lease is free
        lock.close()
        other = self.branch("c")
        self.assertEqual(self.land("c", other, "wait", "60").returncode, 0)
        self.assertIn("b", git(self.repo, "log", "--format=%s").split())

    def test_a_new_submit_replaces_the_old_entry(self):
        wt = self.branch("b")
        self.entry("1-1.json", "b", wt)
        r = self.land("b", wt, "wait", "60")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse((self.mq / "1-1.json").exists())
        self.assertEqual(git(self.repo, "log", "--format=%s").split().count("b"), 1)

    def runs(self):
        f = self.tmp / "runs"
        return f.read_text().splitlines() if f.exists() else []

    def test_a_failure_main_has_is_pre_existing_and_does_not_block(self):
        (self.repo / "fail").write_text("old.el:1: broken\n")
        wt = self.branch("b")
        (wt / "fail").write_text("old.el:1: broken\n")
        r = self.land("b", wt, "wait", "60")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("pre-existing on main, not blocking: old.el:1: broken", r.stdout)

    def test_a_new_failure_blocks_beside_a_pre_existing_one(self):
        (self.repo / "fail").write_text("old.el:1: broken\n")
        wt = self.branch("b")
        (wt / "fail").write_text("old.el:1: broken\nnew.el:2: mine\n")
        r = self.land("b", wt, "wait", "60")
        self.assertEqual(r.returncode, 1)
        self.assertIn("new.el:2: mine", r.stderr)
        self.assertNotIn("old.el", r.stderr)

    def test_main_is_gated_once_per_sha(self):
        (self.repo / "fail").write_text("old.el:1: broken\n")
        for name in ("b", "c"):
            wt = self.branch(name)
            (wt / "fail").write_text("old.el:1: broken\n")
            self.assertEqual(self.land(name, wt, "wait", "60").returncode, 0)
        # b: branch + main; c: branch only (main moved with b, so main again once); a third gate of main would show here
        self.assertEqual(self.runs().count("repo"), 2)
        self.assertEqual(self.excused(), [("old.el:1", "excused")] * 2)

    def test_a_failure_that_passes_on_one_retry_is_flaky_and_logged(self):
        wt = self.branch("b")
        (wt / "flaky").write_text("t.py: flaked\n")
        r = self.land("b", wt, "wait", "60")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.excused(), [("t.py", "flaky")])
        self.assertEqual(self.land("queue").stdout, "")


if __name__ == "__main__":
    unittest.main()
