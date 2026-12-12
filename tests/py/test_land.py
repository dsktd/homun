# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

BIN = Path(__file__).resolve().parents[2] / "bin/homun-land"
LEASE = Path(__file__).resolve().parents[2] / "bin/homun-lease"


def git(cwd, *a):
    return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *a], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class LandTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.repo = self.tmp / "repo"
        self.repo.mkdir()
        git(self.repo, "init", "-b", "main")
        (self.repo / "container").mkdir()
        for f in ("entrypoint.sh", "start.sh"):
            self.commit(self.repo, f"container/{f}", "#!/bin/sh\n")
        self.commit(self.repo, "a", "1")
        self.wt = self.tmp / "wt"
        git(self.repo, "worktree", "add", self.wt, "-b", "feat")
        self.env = {**os.environ, "REPO": str(self.repo), "LEASE_FILE": str(self.tmp / "lease"), "HOMUN_MERGE_QUEUE": str(self.tmp / "mq"),
                    "NEOMOON_METRICS_DB": str(self.tmp / "metrics.sqlite")}

    def commit(self, where, name, text):
        (Path(where) / name).write_text(text)
        git(where, "add", name)
        git(where, "commit", "-m", name)

    def land(self, *a):
        return subprocess.run([BIN, *a], env=self.env, capture_output=True, text=True)

    def free(self):
        return not (self.tmp / "lease").exists()

    def test_lands_after_main_moved(self):
        self.commit(self.wt, "f", "x")
        self.commit(self.repo, "b", "2")
        r = self.land("feat", "wait", "0")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue((self.repo / "f").exists() and (self.repo / "b").exists())
        self.assertEqual(git(self.repo, "log", "--format=%s", "-1"), "f")
        self.assertTrue(self.free())
        import sqlite3

        db = sqlite3.connect(self.tmp / "metrics.sqlite")
        names = dict(db.execute("select name, labels from metrics where name in ('land_outcome', 'gate_failures', 'elisp_lines')"))
        self.assertEqual(names, {"land_outcome": '{"state": "landed"}', "gate_failures": '{"of": "branch"}', "elisp_lines": "{}"})

    def test_tree_records_rebased_commits(self):
        trees = self.tmp / "trees"
        self.env["HOMUN_TREE_DIR"] = str(trees)
        tool = BIN.parent / "homun-tree"
        for a in (["new", "r", "R"], ["add", "r", "t", "task", "T"], ["claim", "r", "t", "x"]):
            subprocess.run([tool, *a], env=self.env, check=True)
        self.commit(self.wt, "f", "x")
        self.commit(self.repo, "b", "2")
        r = self.land("feat", "tree", "r", "t", "wait", "0")
        self.assertEqual(r.returncode, 0, r.stderr)
        head = git(self.repo, "rev-parse", "main")
        import json

        n = json.loads((trees / "r.json").read_text())["nodes"][1]
        self.assertEqual((n["state"], n["commits"]), ("landed", [head]))

    def test_unparsable_elisp_is_refused(self):
        (self.wt / "container/emacs").mkdir(parents=True)
        self.commit(self.wt, "container/emacs/x.el", "(defun a ()\n  (b)\n")
        r = self.land("feat", "wait", "0")
        self.assertEqual(r.returncode, 1)
        self.assertIn("x.el:", r.stderr)
        self.assertFalse((self.repo / "container/emacs").exists())
        self.assertTrue(self.free())

    def test_conflict_aborts_and_releases(self):
        self.commit(self.wt, "a", "mine")
        self.commit(self.repo, "a", "theirs")
        r = self.land("feat", str(self.wt))
        self.assertEqual(r.returncode, 1)
        self.assertIn("rebase", r.stderr)
        self.assertEqual(git(self.wt, "status", "--porcelain"), "")
        self.assertTrue(self.free())

    def test_held_lease_fails_without_touching_it(self):
        subprocess.run(["python3", LEASE, "take", "mechanic", "x"], env=self.env, check=True)
        r = self.land("feat", "wait", "0")
        self.assertEqual(r.returncode, 1)
        self.assertIn("held by mechanic", r.stderr)
        self.assertFalse(self.free())

    def test_dirty_worktree_stops_before_lease(self):
        self.commit(self.wt, "f", "x")
        (self.wt / "f").write_text("dirty")
        self.assertEqual(self.land("feat").returncode, 1)
        self.assertTrue(self.free())

    def test_usage(self):
        self.assertEqual(self.land().returncode, 2)

    def test_gate_failure_is_named(self):
        (self.wt / "container/emacs").mkdir(parents=True)
        self.commit(self.wt, "container/emacs/x.el", "(defun a ()\n")
        r = self.land("feat", "wait", "0")
        self.assertIn("gate-failed", r.stderr)
        self.assertEqual(self.land("queue").stdout, "")

    def test_conflict_is_named(self):
        self.commit(self.wt, "a", "mine")
        self.commit(self.repo, "a", "theirs")
        self.assertIn("conflict:", self.land("feat", "wait", "0").stderr)

    def branches(self, n):
        for i in range(n):
            wt = self.tmp / f"w{i}"
            git(self.repo, "worktree", "add", wt, "-b", f"b{i}")
            self.commit(wt, f"f{i}", str(i))

    def test_concurrent_submitters_all_land_in_order(self):
        n = 8
        self.branches(n)
        procs = []
        for i in range(n):
            p = subprocess.Popen([BIN, f"b{i}", str(self.tmp / f"w{i}"), "wait", "120"], env=self.env,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            procs.append(p)
            # Submit order is the order of the entries' names, so the next one starts only
            # once this one's entry is in the spool (or it is through already); a fixed
            # sleep let a later submitter in first on a loaded machine
            end = time.monotonic() + 60
            while p.poll() is None and not list((self.tmp / "mq").glob(f"*-{p.pid}.json")):
                self.assertLess(time.monotonic(), end, f"b{i} never reached the queue")
                time.sleep(0.01)
        for p in procs:
            self.assertEqual(p.wait(), 0, p.stderr.read())
        log = git(self.repo, "log", "--format=%s", "--reverse").split()
        self.assertEqual(log[-n:], [f"f{i}" for i in range(n)])
        self.assertEqual(self.land("queue").stdout, "")
        self.assertTrue(self.free())

    def test_dead_lander_entry_is_retried(self):
        self.commit(self.wt, "f", "x")
        mq = self.tmp / "mq"
        mq.mkdir()
        (mq / "1-1.json").write_text(json.dumps({"branch": "feat", "worktree": str(self.wt), "holder": "manager",
                                                 "tree": None, "lease_wait": 0, "submitted": 0, "state": "landing"}))
        self.assertIn("landing", self.land("queue").stdout)
        self.branches(1)
        self.assertEqual(self.land("b0", str(self.tmp / "w0"), "wait", "0").returncode, 0)
        self.assertEqual(json.loads((mq / "1-1.json").read_text())["state"], "landed")
        self.assertTrue((self.repo / "f").exists())

    PLUGIN = "container/channels/homun/.claude-plugin/plugin.json"

    def test_landing_bumps_the_neomoon_plugin_when_it_exists(self):
        new = "container/channels/neomoon/.claude-plugin/plugin.json"
        (self.repo / "container/channels/neomoon/.claude-plugin").mkdir(parents=True)
        self.commit(self.repo, new, '{\n  "version": "0.2.5",\n}\n')
        git(self.repo, "worktree", "remove", "--force", str(self.wt))
        git(self.repo, "worktree", "add", self.wt, "-b", "feat3")
        self.commit(self.wt, "f", "x")
        r = self.land("feat3", "wait", "0")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('"0.2.6"', (self.repo / new).read_text())

    def test_landing_bumps_the_plugin_once_and_tolerates_a_branch_bump(self):
        (self.repo / "container/channels/homun/.claude-plugin").mkdir(parents=True)
        self.commit(self.repo, self.PLUGIN, '{\n  "version": "0.1.5",\n}\n')
        git(self.repo, "worktree", "remove", "--force", str(self.wt))
        git(self.repo, "worktree", "add", self.wt, "-b", "feat2")
        self.commit(self.wt, "f", "x")
        self.commit(self.wt, self.PLUGIN, '{\n  "version": "0.1.6",\n}\n')  # a branch that still bumps
        self.commit(self.repo, self.PLUGIN, '{\n  "version": "0.1.9",\n}\n')  # main moved its version
        r = self.land("feat2", "wait", "0")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn('"0.1.10"', (self.repo / self.PLUGIN).read_text())
        self.assertEqual(git(self.repo, "log", "--format=%s", "-1"), "plugin 0.1.10")

    def test_the_gate_runs_no_tests(self):
        (self.wt / "tests/py").mkdir(parents=True)
        self.commit(self.wt, "tests/py/test_bad.py", "raise SystemExit(1)\n")
        self.assertEqual(self.land("feat", "wait", "0").returncode, 0)

    def test_tracker_ids_from_trailers_and_branch(self):
        from loadbin import load

        mod = load("neom_land", BIN.resolve())
        commits = [("a1", "one", "why\n\nFixes: #12\nTask: 7, #8"), ("b2", "two", "no ids, mentions #99 inline")]
        self.assertEqual(mod.tracker_ids("feature/x", commits), {"12": ("a1", "one"), "7": ("a1", "one"), "8": ("a1", "one")})
        self.assertEqual(mod.tracker_ids("fix/45-thing", commits)["45"], ("b2", "two"))
        self.assertEqual(mod.tracker_ids("feature/x", [("c3", "s", "")]), {})

    def test_landing_notes_and_closes_tracker_issues_and_survives_a_dead_tracker(self):
        log = self.tmp / "tracker.log"
        fake = self.tmp / "tracker"
        fake.write_text(f'#!/bin/sh\necho "$@" >> {log}\n')
        fake.chmod(0o755)
        self.env["NEOMOON_TRACKER"] = str(fake)
        (self.wt / "f").write_text("x")
        git(self.wt, "add", "f")
        git(self.wt, "commit", "-m", "fix thing", "-m", "Fixes: #31")
        self.assertEqual(self.land("feat", "wait", "0").returncode, 0)
        lines = log.read_text().splitlines()
        self.assertRegex(lines[0], r"^note 31 [0-9a-f]+: fix thing$")
        self.assertEqual(lines[1], "state 31 done")
        self.env["NEOMOON_TRACKER"] = str(self.tmp / "missing")
        git(self.repo, "worktree", "add", self.tmp / "w9", "-b", "fix/9-x")
        self.commit(self.tmp / "w9", "g", "y")
        r = self.land("fix/9-x", str(self.tmp / "w9"), "wait", "0")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("tracker close skipped", r.stderr)

    def test_throughput(self):
        n = int(os.environ.get("MQ_N", "20"))
        self.branches(n)
        t = time.monotonic()
        procs = [subprocess.Popen([BIN, f"b{i}", str(self.tmp / f"w{i}"), "wait", "600"], env=self.env,
                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) for i in range(n)]
        self.assertEqual([p.wait() for p in procs], [0] * n)
        print(f"\nmerge queue: {n} branches in {time.monotonic() - t:.1f} s", file=sys.stderr)


if __name__ == "__main__":
    unittest.main()
