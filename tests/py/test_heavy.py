"""container/services/heavy/heavy.py: the command classifier, the stat parser and the job grouping."""

import isolate  # noqa: F401, I001
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "container/services/heavy"))
import heavy  # noqa: E402


def proc(pid, ppid, *argv, ticks=0, cwd=""):
    return {"pid": pid, "ppid": ppid, "argv": list(argv), "ticks": ticks, "start": pid * 10, "cwd": cwd}


class Classify(unittest.TestCase):
    def test_commands(self):
        c = heavy.classify
        self.assertEqual(c(["/x/cargo", "build", "--release"]), ("cargo", "build"))
        self.assertEqual(c(["cargo", "+nightly", "nextest", "run"]), ("cargo", "nextest run"))
        self.assertIsNone(c(["cargo", "fmt"]))
        self.assertEqual(c(["rustc", "--crate-name", "serde", "x.rs"]), ("rustc", "serde"))
        self.assertEqual(c(["nix", "build", "-L", ".#pkg"]), ("nix", "nix build .#pkg"))
        self.assertIsNone(c(["nix", "eval", "x"]))
        self.assertEqual(c(["emacs", "--batch", "-l", "/a/foo-test.el"]), ("ert", "foo-test.el"))
        self.assertIsNone(c(["emacs", "--batch", "-l", "init.el"]))
        self.assertEqual(c(["flock", "/h/.services/locks/gpu.lock", "bench.sh"]), ("gpu", "GPU: bench.sh"))
        self.assertEqual(c(["sh", "/r/bin/neom-compile", "x"]), ("build", "neom-compile"))
        self.assertIsNone(c(["ls"]))
        self.assertIsNone(c([]))


class Stat(unittest.TestCase):
    def test_name_with_spaces_and_parens(self):
        fields = ["S", "42"] + ["0"] * 9 + ["7", "5"] + ["0"] * 6 + ["999"]
        text = "123 (a b) c) " + " ".join(fields)
        self.assertEqual(heavy.parse_stat(text), (42, 12, 999))


class Jobs(unittest.TestCase):
    def test_tree_is_one_job_with_summed_ticks(self):
        procs = {
            1: proc(1, 0, "init"),
            2: proc(2, 1, "bash"),
            3: proc(3, 2, "cargo", "build", ticks=10, cwd="/h/claude/ws/repo"),
            4: proc(4, 3, "rustc", "--crate-name", "a", ticks=30),
            5: proc(5, 1, "emacs", "--batch", "-l", "x-test.el", ticks=5),
        }
        found = {j["kind"]: j for j in heavy.jobs(procs)}
        self.assertEqual(set(found), {"cargo", "ert"})
        self.assertEqual(found["cargo"]["pids"], {3, 4})
        self.assertEqual(found["cargo"]["ticks"], 40)

    def test_who(self):
        self.assertEqual(heavy.who("/h/claude/ws/repo/src", Path("/h/claude")), "ws/repo")
        self.assertEqual(heavy.who("/elsewhere/dir", Path("/h/claude")), "dir")

    def test_build_progress(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "a.json").write_text(json.dumps({"state": "running", "pgid": 3, "total": 10, "done": 4, "current": "serde"}))
            (Path(d) / "b.json").write_text(json.dumps({"state": "done", "pgid": 3, "total": 10, "done": 10}))
            self.assertEqual(heavy.build_progress({"pids": {3, 4}}, d), {"done": 4, "total": 10, "current": "serde"})
            self.assertIsNone(heavy.build_progress({"pids": {9}}, d))


class Attribute(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.proc = Path(self.tmp.name) / "proc"
        self.agents = []

    def env(self, pid, text):
        d = self.proc / str(pid)
        d.mkdir(parents=True, exist_ok=True)
        (d / "environ").write_bytes(text.encode())

    def agent(self, aid, *lines):
        f = Path(self.tmp.name) / f"agent-{aid}.jsonl"
        f.write_text("\n".join(lines) + "\n")
        self.agents.append((aid, str(f), 0))

    def test_ancestor_environment(self):
        procs = {1: proc(1, 0, "claude"), 2: proc(2, 1, "bash"), 3: proc(3, 2, "cargo", "build")}
        self.env(1, "CLAUDE_AGENT_ID=abc\0")
        self.assertEqual(heavy.attribute({"pid": 3, "cwd": ""}, procs, self.proc, []), "abc")

    def test_background_command_in_transcript(self):
        call = {"message": {"content": [{"type": "tool_use", "input": {"command": "cargo build -p foo --release", "run_in_background": True}}]}}
        self.agent("zed", json.dumps(call))
        procs = {1: proc(1, 0, "init"), 2: proc(2, 1, "bash", "-c", "eval 'cargo build -p foo --release' < /dev/null"),
                 3: proc(3, 2, "cargo", "build", "-p", "foo")}
        self.assertEqual(heavy.attribute({"pid": 3, "cwd": ""}, procs, self.proc, self.agents), "zed")

    def test_workspace_of_the_brief(self):
        self.agent("wsagent", json.dumps({"message": {"content": "work in ~/claude/my-task/repo"}}))
        procs = {3: proc(3, 1, "cargo", "build")}
        job = {"pid": 3, "cwd": str(heavy.HOME / "claude/my-task/repo")}
        self.assertEqual(heavy.attribute(job, procs, self.proc, self.agents), "wsagent")
        job["cwd"] = str(heavy.HOME / "claude/other/repo")
        self.assertEqual(heavy.attribute(job, procs, self.proc, self.agents), "")


if __name__ == "__main__":
    unittest.main()
