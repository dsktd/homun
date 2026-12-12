import isolate  # noqa: F401, I001
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

TOOL = Path(__file__).resolve().parents[2] / "bin/homun-tree"


class TreeTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.repo_dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.repo_dir.cleanup)
        self.repo = Path(self.repo_dir.name)
        self.git("init", "-b", "main")
        self.c1, self.c2 = (self.git("commit", "--allow-empty", "-m", m, out="HEAD") for m in "ab")
        self.git("checkout", "-b", "side")
        self.off = self.git("commit", "--allow-empty", "-m", "off", out="HEAD")
        self.git("checkout", "main")
        self.ok("new", "r", "Build it")

    def git(self, *a, out=None):
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", *a]
        subprocess.run(git, cwd=self.repo, check=True, capture_output=True)
        if out:
            return subprocess.run(["git", "rev-parse", out], cwd=self.repo, capture_output=True, text=True).stdout.strip()

    def run_tool(self, *args):
        env = {**os.environ, "HOMUN_TREE_DIR": self.dir.name, "REPO": str(self.repo)}
        return subprocess.run([sys.executable, str(TOOL), *args], capture_output=True, text=True, env=env, check=False)

    def ok(self, *args):
        r = self.run_tool(*args)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout

    def refused(self, *args):
        r = self.run_tool(*args)
        self.assertEqual(r.returncode, 1, r.stdout)
        return r.stderr

    def states(self):
        return {n["id"]: n["state"] for n in json.loads(self.ok("show", "r", "json"))["nodes"]}

    def stored(self):
        return json.loads((Path(self.dir.name) / "r.json").read_text())

    def test_ready_derives_from_deps(self):
        self.ok("add", "r", "s", "stream", "Core")
        self.ok("add", "r", "a", "task", "First", "under", "s")
        self.ok("add", "r", "b", "task", "Second", "under", "s", "after", "a", "budget", "5000")
        self.assertEqual(self.ok("ready", "r").split(), ["a"])
        self.assertEqual(self.states()["b"], "blocked")
        self.ok("claim", "r", "a", "agent-1")
        self.ok("land", "r", "a", self.c1)
        self.assertEqual(self.ok("ready", "r").split(), ["b"])
        # nothing derived is stored
        self.assertEqual({n.get("state") for n in self.stored()["nodes"]}, {None, "open", "landed"})

    def test_stream_state_from_children(self):
        self.ok("add", "r", "s", "stream", "Core")
        self.ok("add", "r", "a", "task", "A", "under", "s")
        self.ok("add", "r", "b", "task", "B", "under", "s")
        self.ok("add", "r", "c", "task", "After core", "after", "s")
        self.ok("claim", "r", "a", "x")
        self.assertEqual(self.states()["s"], "running")
        self.ok("land", "r", "a", self.c1)
        self.ok("drop", "r", "b")
        s = self.states()
        self.assertEqual((s["s"], s["c"], s["root"]), ("landed", "ready", "ready"))

    def test_invariants(self):
        self.ok("add", "r", "a", "task", "A")
        self.ok("add", "r", "b", "task", "B", "after", "a")
        self.assertIn("blocked", self.refused("claim", "r", "b", "x"))
        self.assertIn("ready", self.refused("land", "r", "a", self.c1))
        self.ok("claim", "r", "a", "x")
        self.assertEqual(self.stored()["nodes"][1]["owner"], "x")
        self.assertIn("commit", self.refused("land", "r", "a"))
        self.assertIn("taken", self.refused("add", "r", "a", "task", "Again"))
        self.assertIn("no node", self.refused("add", "r", "z", "task", "Z", "after", "nope"))
        self.assertIn("task", self.refused("add", "r", "z", "task", "Z", "under", "a"))
        self.assertIn("only tasks", self.refused("claim", "r", "root", "x"))

    def test_fail_then_reclaim(self):
        self.ok("add", "r", "a", "task", "A")
        self.ok("claim", "r", "a", "x")
        self.ok("fail", "r", "a", "tests red")
        self.assertEqual(self.states()["a"], "failed")
        self.ok("claim", "r", "a", "y")
        self.ok("land", "r", "a", self.c1, self.c2)
        n = self.stored()["nodes"][1]
        self.assertEqual((n["owner"], n["commits"]), ("y", [self.c1, self.c2]))

    def test_land_refuses_commit_not_on_main_and_fix_replaces(self):
        self.ok("add", "r", "a", "task", "A")
        self.ok("claim", "r", "a", "x")
        self.assertIn("not on main", self.refused("land", "r", "a", self.off))
        self.assertIn("not on main", self.refused("land", "r", "a", "deadbeef"))
        self.ok("land", "r", "a", self.c1[:8])
        self.assertEqual(self.stored()["nodes"][1]["commits"], [self.c1])
        self.ok("fix", "r", "a", self.c2)
        self.assertEqual(self.stored()["nodes"][1]["commits"], [self.c2])
        self.assertIn("not on main", self.refused("fix", "r", "a", self.off))

    def other_repo(self):
        """A second repository: `on_main` on its main, `on_feat` only on its branch feat."""
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        home, self.repo = self.repo, Path(d.name)
        self.git("init", "-b", "main")
        self.on_main = self.git("commit", "--allow-empty", "-m", "m", out="HEAD")
        self.git("checkout", "-b", "feat")
        self.on_feat = self.git("commit", "--allow-empty", "-m", "f", out="HEAD")
        self.git("checkout", "main")
        other, self.repo = self.repo, home
        return str(other)

    def test_land_checks_the_branch_of_the_nodes_repo(self):
        other = self.other_repo()
        self.ok("add", "r", "a", "task", "A", "repo", other, "branch", "feat")
        self.ok("claim", "r", "a", "x")
        # a commit of the launcher's main is not in the node's repository at all
        self.assertIn("not on feat", self.refused("land", "r", "a", self.c1))
        self.ok("land", "r", "a", self.on_feat[:8])
        self.assertEqual(self.stored()["nodes"][1]["commits"], [self.on_feat])
        self.assertIn(f"{other} feat", self.ok("show", "r"))

    def test_commit_not_on_the_nodes_branch_is_refused(self):
        other = self.other_repo()
        self.ok("add", "r", "a", "task", "A", "repo", other)
        self.ok("claim", "r", "a", "x")
        # no branch set: main of the node's repository
        self.assertIn("not on main", self.refused("land", "r", "a", self.on_feat))
        self.ok("land", "r", "a", self.on_main)
        self.assertIn("not on main", self.refused("fix", "r", "a", self.on_feat))

    def test_run_repo_is_the_default_and_set_changes_a_node(self):
        other = self.other_repo()
        self.ok("new", "q", "Elsewhere", "repo", other)
        self.ok("add", "q", "s", "stream", "S")
        self.ok("add", "q", "a", "task", "A", "under", "s")
        self.ok("add", "q", "b", "task", "B", "under", "s")
        self.ok("add", "q", "c", "task", "C", "repo", str(self.repo))
        for t in "abc":
            self.ok("claim", "q", t, "x")
        self.assertIn("not on main", self.refused("land", "q", "a", self.c1))
        self.ok("land", "q", "a", self.on_main)
        self.assertIn("not on main", self.refused("land", "q", "b", self.on_feat))
        self.ok("set", "q", "b", "branch", "feat")
        self.ok("land", "q", "b", self.on_feat)
        self.ok("land", "q", "c", self.c1)
        self.ok("set", "q", "c", "repo", other, "branch", "feat")
        self.assertIn("not on feat", self.refused("fix", "q", "c", self.c1))
        self.assertIn("not a git repository", self.refused("set", "q", "c", "repo", self.dir.name))
        self.assertIn("unknown keyword", self.refused("set", "q", "c", "after", "a"))
        self.assertIn("usage", self.refused("set", "q", "c"))

    def test_run_without_repo_is_unchanged(self):
        # a run file as the tool wrote it before nodes had a repo or a branch
        self.ok("add", "r", "a", "task", "A")
        self.assertFalse({"repo", "branch"} & {k for n in self.stored()["nodes"] for k in n})
        self.ok("claim", "r", "a", "x")
        self.assertIn("not on main", self.refused("land", "r", "a", self.off))
        self.ok("land", "r", "a", self.c1)
        self.assertEqual(self.ok("show", "r").splitlines()[1], f"  a  landed  A [x] {self.c1[:8]}")

    def test_show_lists_runs_and_writes_atomically(self):
        self.ok("new", "q", "Other")
        self.assertEqual(json.loads(self.ok("show", "json")), ["q", "r"])
        self.assertIn("exists", self.refused("new", "r", "Again"))
        self.assertEqual(sorted(p.name for p in Path(self.dir.name).iterdir()), [".lock", "q.json", "r.json"])


if __name__ == "__main__":
    unittest.main()
