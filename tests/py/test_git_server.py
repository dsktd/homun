"""The git MCP server: fixed argv, refusals of the bare clones, options and attribution lines."""

# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import importlib.util
import io
import json
import os
import subprocess
import tempfile
import unittest
import unittest.mock

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER = os.path.join(HERE, "..", "..", "container", "channels", "homun", "servers", "git.py")


def load(root):
    os.environ["CLAUDE_ROOT"] = root
    spec = importlib.util.spec_from_file_location("git_server", SERVER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Fake:
    def __init__(self, code=0, out=""):
        self.calls, self.code, self.out = [], code, out

    def run(self, argv, timeout=None):
        self.calls.append(argv)
        return self.code, self.out


class GitServer(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = os.path.realpath(self.tmp.name)
        self.wt = os.path.join(self.root, "ws", "repo")
        os.makedirs(self.wt)
        os.makedirs(os.path.join(self.root, ".bare", "repo.git"))
        self.g = load(self.root)

    def tearDown(self):
        self.tmp.cleanup()
        os.environ.pop("CLAUDE_ROOT", None)

    def test_read_only_argv(self):
        self.assertEqual(self.g.status_argv(self.wt), ["git", "-C", self.wt, "status", "--short", "--branch"])
        self.assertEqual(self.g.log_argv(self.wt, 5, "main..HEAD")[-2:], ["-n5", "main..HEAD"])
        argv = self.g.diff_argv(self.wt, True, ["a.py"])
        self.assertIn("--cached", argv)
        self.assertEqual(argv[-2:], ["--", "a.py"])

    def test_refuses_bare(self):
        for bad in (os.path.join(self.root, ".bare"), os.path.join(self.root, ".bare", "repo.git")):
            with self.assertRaises(self.g.Refused):
                self.g.status_argv(bad)
        with self.assertRaises(self.g.Refused):
            self.g.land_argv("b", os.path.join(self.root, ".bare", "repo.git"))

    def test_refuses_options(self):
        with self.assertRaises(self.g.Refused):
            self.g.log_argv(self.wt, 5, "--output=/tmp/x")
        with self.assertRaises(self.g.Refused):
            self.g.diff_argv(self.wt, files=["-p"])
        with self.assertRaises(self.g.Refused):
            self.g.worktree_plan("add", "repo", "ws", branch="--force")
        with self.assertRaises(self.g.Refused):
            self.g.worktree_plan("add", "../x", "ws")

    def test_refuses_trailers(self):
        for text in ("fix\n\nCo-Authored-By: x <y>", "fix\n\ngenerated with tool"):
            with self.assertRaises(self.g.Refused):
                self.g.commit_plan(self.wt, text, ["a"])

    def test_commit_plan(self):
        steps = self.g.commit_plan(self.wt, "Fix it", ["a", "b"])
        self.assertEqual(steps[0], ["git", "-C", self.wt, "add", "--", "a", "b"])
        self.assertEqual(steps[1], ["git", "-C", self.wt, "commit", "-m", "Fix it", "--only", "--", "a", "b"])
        self.assertEqual(self.g.commit_plan(self.wt, "x", all=True)[0][-1], "-A")
        with self.assertRaises(self.g.Refused):
            self.g.commit_plan(self.wt, "x")

    def test_worktree_plan(self):
        steps, ws = self.g.worktree_plan("add", "repo", "fix-it", None, "origin/main")
        bare = os.path.join(self.root, ".bare", "repo.git")
        self.assertEqual(steps[0], ["git", "-C", bare, "fetch"])
        self.assertEqual(
            steps[1],
            ["git", "-C", bare, "worktree", "add", os.path.join(self.root, "fix-it", "repo"),
             "-b", "feature/fix-it", "origin/main"],
        )
        steps, _ = self.g.worktree_plan("remove", "repo", "fix-it")
        self.assertEqual(steps[0][3:5], ["worktree", "remove"])
        with self.assertRaises(self.g.Refused):
            self.g.worktree_plan("remove", "homun", "_tools")

    def test_land_argv(self):
        argv = self.g.land_argv("feature/x", self.wt, 60, tree=["neomoon", "t1"])
        self.assertEqual(argv[1:], ["feature/x", self.wt, "wait", "60", "as", "manager", "tree", "neomoon", "t1"])

    def test_commit_card(self):
        fake = Fake(out="abc123\0Fix it")
        ok, text = self.g.Tools(fake).git_commit(self.wt, "Fix it", ["a"])
        self.assertTrue(ok)
        self.assertEqual(json.loads(text), {"hash": "abc123", "subject": "Fix it", "stat": "abc123\0Fix it"})
        self.assertEqual([argv[3] for argv in fake.calls], ["add", "commit", "log", "show"])

    def test_server_refusal_is_error(self):
        fake = Fake()
        server = self.g.Server(self.g.Tools(fake))
        r = server.result("tools/call", {"name": "git_commit", "arguments": {
            "path": self.wt, "message": "x\nCo-Authored-By: y", "all": True}})
        self.assertTrue(r["isError"])
        self.assertTrue(r["content"][0]["text"].startswith("refused: message"))
        self.assertEqual(fake.calls, [])  # refused before anything ran
        self.assertEqual(len(server.listed()), 6)

    def test_refuses_a_link_into_the_bare_clones_and_what_is_no_directory(self):
        link = os.path.join(self.root, "ws", "sneaky")
        os.symlink(os.path.join(self.root, ".bare", "repo.git"), link)
        for bad in (link, os.path.join(self.root, "nowhere"), "", None, 3):
            with self.assertRaises(self.g.Refused, msg=repr(bad)):
                self.g.status_argv(bad)
        # a directory merely named like them is fine
        os.makedirs(os.path.join(self.root, ".bare-notes"))
        self.g.status_argv(os.path.join(self.root, ".bare-notes"))

    def test_refuses_values_out_of_range_or_shape(self):
        g, refused = self.g, self.assertRaises(self.g.Refused)
        for n in (0, 201, True, "5", None):
            with refused:
                g.log_argv(self.wt, n)
        self.assertEqual(g.log_argv(self.wt, 200)[-1], "-n200")
        for files in ([], "a.py", ["a\nb"], [""], [3]):
            with refused:
                g.diff_argv(self.wt, files=files)
        for text in ("", "  \n", None, "x\n\nCO-AUTHORED-BY: y", "x\n\n🤖 Generated with [Tool]"):
            with refused:
                g.commit_plan(self.wt, text, ["a"])
        with refused:
            g.commit_plan(self.wt, "x", ["a"], all=True)
        for wait in (0, -1, True, "60"):
            with refused:
                g.land_argv("b", self.wt, wait)
        for tree in (["run"], ["run", "node", "x"], "run node", ["../run", "n"], ["run", "-n"]):
            with refused:
                g.land_argv("b", self.wt, tree=tree)
        with refused:
            g.land_argv("b", self.wt, holder="manager; rm")
        with refused:
            g.land_argv("-b", self.wt)
        for workspace in ("_tools", "dispatch", "design", ".bare", "a/b", ""):
            with refused:
                g.worktree_plan("add", "repo", workspace)
        with refused:
            g.worktree_plan("prune", "repo", "ws")
        with refused:
            g.worktree_plan("add", "repo", "ws", base="--detach")
        # the least a landing needs: no worktree, no wait, no tree
        self.assertEqual(g.land_argv("b")[1:], ["b", "as", "manager"])

    def test_worktree_tool_picks_the_base_and_stops_at_the_step_that_failed(self):
        class Scripted(Fake):
            def __init__(self, fail):
                super().__init__()
                self.fail = fail

            def run(self, argv, timeout=None):
                self.calls.append(argv)
                return (1, "nope") if self.fail in argv else (0, "")

        def base_of(fake):
            ok, text = self.g.Tools(fake).git_worktree("add", "repo", "fix-it")
            self.assertTrue(ok)
            self.assertEqual(fake.calls[-1][-1], json.loads(text)["base"])
            return json.loads(text)

        added = base_of(Scripted("nothing"))
        self.assertEqual(added, {"added": os.path.join(self.root, "fix-it", "repo"),
                                 "branch": "feature/fix-it", "base": "origin/main"})
        self.assertEqual(base_of(Scripted("rev-parse"))["base"], "main")  # no origin/main there
        fake = Scripted("fetch")
        self.assertEqual(self.g.Tools(fake).git_worktree("add", "repo", "fix-it"), (False, "fetch: nope"))
        self.assertNotIn("worktree", [argv[3] for argv in fake.calls])
        # remove: the workspace goes with its last worktree, and stays while it holds another
        ws = os.path.join(self.root, "ws")
        os.rmdir(self.wt)
        ok, text = self.g.Tools(Scripted("nothing")).git_worktree("remove", "repo", "ws")
        self.assertEqual(json.loads(text), {"removed": self.wt, "workspace_removed": True})
        self.assertFalse(os.path.exists(ws))
        os.makedirs(os.path.join(ws, "other"))
        ok, text = self.g.Tools(Scripted("nothing")).git_worktree("remove", "repo", "ws")
        self.assertEqual((ok, json.loads(text)["workspace_removed"]), (True, False))
        self.assertTrue(os.path.isdir(os.path.join(ws, "other")))

    def test_land_tool_reports_the_landed_commit_or_the_failure(self):
        fake = Fake(out="queued\nlanded abc")
        ok, text = self.g.Tools(fake).homun_land("feature/x", self.wt, tree=["night", "t1"])
        self.assertTrue(ok)
        landed = json.loads(text)
        self.assertEqual((landed["landed"], landed["output"]), ("feature/x", "landed abc"))
        self.assertEqual(fake.calls[0][0], self.g.LAND)
        self.assertEqual(fake.calls[1][-1], "main")  # the card is of main, where it landed
        fake = Fake(code=1, out="gate-failed: tests")
        self.assertEqual(self.g.Tools(fake).homun_land("feature/x"), (False, "gate-failed: tests"))
        self.assertEqual(len(fake.calls), 1)

    def test_serve_answers_requests_only(self):
        fake = Fake(out="## main")
        out = io.StringIO()
        lines = [
            "not json",
            json.dumps([1]),
            json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
            json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "v9"}}),
            json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list"}),
            json.dumps({"jsonrpc": "2.0", "id": 3, "method": "tools/call",
                        "params": {"name": "git_status", "arguments": {"path": self.wt}}}),
            json.dumps({"jsonrpc": "2.0", "id": 4, "method": "tools/call",
                        "params": {"name": "git_push", "arguments": {}}}),
            json.dumps({"jsonrpc": "2.0", "id": 5, "method": "tools/call",
                        "params": {"name": "git_status", "arguments": {"path": self.wt, "force": True}}}),
            json.dumps({"jsonrpc": "2.0", "id": 6, "method": "resources/list"}),
            json.dumps({"jsonrpc": "2.0", "id": 7, "method": "ping"}),
        ]
        self.g.Server(self.g.Tools(fake)).serve(lines, out)
        answers = [json.loads(line) for line in out.getvalue().splitlines()]
        self.assertEqual([a["id"] for a in answers], [1, 2, 3, 4, 5, 6, 7])
        by = {a["id"]: a for a in answers}
        self.assertEqual(by[1]["result"]["protocolVersion"], "v9")
        self.assertEqual(
            sorted(t["name"] for t in by[2]["result"]["tools"]),
            ["git_commit", "git_diff", "git_log", "git_status", "git_worktree", "homun_land"],
        )
        self.assertEqual(by[3]["result"], {"content": [{"type": "text", "text": "## main"}], "isError": False})
        self.assertEqual((by[4]["result"]["isError"], by[4]["result"]["content"][0]["text"]), (True, "no tool git_push"))
        self.assertTrue(by[5]["result"]["isError"])
        self.assertTrue(by[5]["result"]["content"][0]["text"].startswith("invalid: "))
        self.assertEqual(by[6]["error"]["code"], -32601)
        self.assertEqual(by[7]["result"], {})
        self.assertEqual(len(fake.calls), 1)  # only the one valid call reached git


class RealGit(unittest.TestCase):
    """The commit tool on a real repository: what lands in the commit, and what stays."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = os.path.realpath(self.tmp.name)
        self.wt = os.path.join(self.root, "ws", "repo")
        os.makedirs(self.wt)
        env = {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull,
               "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.org",
               "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.org"}
        patch = unittest.mock.patch.dict(os.environ, env)
        patch.start()
        self.addCleanup(self.tmp.cleanup)
        self.addCleanup(os.environ.pop, "CLAUDE_ROOT", None)
        self.addCleanup(patch.stop)
        self.g = load(self.root)
        self.tools = self.g.Tools(self.g.Git())
        self.git("init", "-q", "-b", "main")
        for name in ("a", "b", "c"):
            self.write(name, "one\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "first")

    def git(self, *args):
        return subprocess.run(["git", "-C", self.wt, *args], check=True, capture_output=True, text=True).stdout

    def write(self, name, text):
        with open(os.path.join(self.wt, name), "w") as f:
            f.write(text)

    def test_commits_exactly_the_files_named(self):
        for name in ("a", "b", "c"):
            self.write(name, "two\n")
        self.git("add", "c")  # staged by someone else: not part of this commit either
        ok, text = self.tools.git_commit(self.wt, "Change a", ["a"])
        self.assertTrue(ok, text)
        card = json.loads(text)
        self.assertEqual(card["subject"], "Change a")
        self.assertEqual(card["hash"], self.git("log", "-1", "--format=%h").strip())
        self.assertIn("1 file changed", card["stat"])
        self.assertEqual(self.git("show", "--name-only", "--format=", "HEAD").split(), ["a"])
        self.assertEqual(self.git("status", "--short").splitlines(), [" M b", "M  c"])
        self.assertEqual(self.git("log", "-1", "--format=%B").strip(), "Change a")

    def test_all_takes_every_change_and_new_file(self):
        self.write("b", "two\n")
        self.write("new", "x\n")
        ok, text = self.tools.git_commit(self.wt, "Everything", all=True)
        self.assertTrue(ok, text)
        self.assertEqual(sorted(self.git("show", "--name-only", "--format=", "HEAD").split()), ["b", "new"])
        self.assertEqual(self.git("status", "--short"), "")

    def test_a_failed_commit_is_an_error_with_gits_words_and_no_commit(self):
        head = self.git("rev-parse", "HEAD")
        ok, text = self.tools.git_commit(self.wt, "Nothing", ["a"])  # a is unchanged
        self.assertFalse(ok)
        self.assertIn("nothing", text.lower())
        ok, text = self.tools.git_commit(self.wt, "Missing", ["no-such-file"])
        self.assertFalse(ok)
        self.assertIn("no-such-file", text)
        self.assertEqual(self.git("rev-parse", "HEAD"), head)

    def test_status_log_and_diff_read_the_worktree(self):
        self.write("a", "two\n")
        self.assertEqual(self.tools.git_status(self.wt), (True, "## main\n M a"))
        self.assertEqual(self.tools.git_diff(self.wt, staged=True), (True, "(empty)"))
        ok, diff = self.tools.git_diff(self.wt, files=["a"])
        self.assertIn("+two", diff)
        ok, log = self.tools.git_log(self.wt, 1)
        self.assertTrue(ok)
        self.assertTrue(log.endswith(" first"))
        ok, text = self.tools.git_log(self.wt, 1, "no-such..range")
        self.assertFalse(ok)


if __name__ == "__main__":
    unittest.main()
