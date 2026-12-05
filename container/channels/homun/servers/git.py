#!/usr/bin/env python3
"""Git MCP server (stdio): the git steps of the treebundel workflow as typed tools.

Each tool runs git (or bin/homun-land) with a fixed argv, never a shell, so a commit or a
landing shows up in the transcript as one card with its hash, subject and diffstat. Every
path is refused under ~/claude/.bare (the bare clones are never worked in), every value that
git could read as an option (a leading "-") is refused, and so is a commit message carrying an
attribution trailer ("Co-Authored-By", "Generated with").

Tools: git_status, git_log, git_diff (read-only), git_worktree (add|remove), git_commit,
homun_land. HOME/claude is the workspace root; CLAUDE_ROOT overrides it (tests).
"""

import json
import os
import re
import subprocess
import sys

ROOT = os.path.realpath(os.environ.get("CLAUDE_ROOT") or os.path.expanduser("~/claude"))
BARE = os.path.join(ROOT, ".bare")
LAND = os.path.join(ROOT, "_tools", "homun", "bin", "homun-land")
NAME = r"^[A-Za-z0-9][A-Za-z0-9._-]*$"
TRAILERS = ("co-authored-by", "generated with")
TIMEOUT = 120
LAND_TIMEOUT = 7500
INSTRUCTIONS = (
    "Git for the treebundel workflow as typed tools (status, log, diff, worktree, commit, "
    "homun_land). Prefer these over git in Bash: a commit or landing shows as a card."
)


class Refused(Exception):
    pass


def worktree(path):
    """PATH resolved, refused unless it is a directory outside the bare clones."""
    if not isinstance(path, str) or not path:
        raise Refused("path: required")
    real = os.path.realpath(os.path.expanduser(path))
    if real == BARE or real.startswith(BARE + os.sep):
        raise Refused(f"path: {path} is under {BARE}; work in a worktree")
    if not os.path.isdir(real):
        raise Refused(f"path: {path} is no directory")
    return real


def word(key, value):
    """VALUE as one argv word git cannot read as an option."""
    if not isinstance(value, str) or not value:
        raise Refused(f"{key}: required")
    if value.startswith("-") or "\n" in value or "\0" in value:
        raise Refused(f"{key}: {value!r} is not allowed")
    return value


def name(key, value):
    if not isinstance(value, str) or not re.match(NAME, value):
        raise Refused(f"{key}: {value!r} is no plain name")
    return value


def message(text):
    if not isinstance(text, str) or not text.strip():
        raise Refused("message: required")
    low = text.lower()
    for trailer in TRAILERS:
        if trailer in low:
            raise Refused(f"message: no attribution lines ({trailer!r})")
    return text


def files_of(files):
    if not isinstance(files, list) or not files:
        raise Refused("files: a non-empty list")
    return [word("files", f) for f in files]


# argv builders: pure, so the tests check them without git


def status_argv(path):
    return ["git", "-C", worktree(path), "status", "--short", "--branch"]


def log_argv(path, n=10, range=None):
    if isinstance(n, bool) or not isinstance(n, int) or not 1 <= n <= 200:
        raise Refused("n: 1 to 200")
    argv = ["git", "-C", worktree(path), "log", "--oneline", f"-n{n}"]
    if range is not None:
        argv.append(word("range", range))
    return argv


def diff_argv(path, staged=False, files=None):
    argv = ["git", "-C", worktree(path), "diff"]
    if staged:
        argv.append("--cached")
    argv.append("--stat")
    argv.append("--patch")
    if files is not None:
        argv += ["--"] + files_of(files)
    return argv


def worktree_plan(op, repo, workspace, branch=None, base=None):
    """(steps, workspace dir): the argvs of a worktree add or remove."""
    repo, workspace = name("repo", repo), name("workspace", workspace)
    bare = os.path.join(BARE, f"{repo}.git")
    ws = os.path.join(ROOT, workspace)
    tree = os.path.join(ws, repo)
    if workspace in ("_tools", "dispatch", "design"):
        raise Refused(f"workspace: {workspace} is not a task workspace")
    if op == "add":
        branch = word("branch", branch or f"feature/{workspace}")
        steps = [["git", "-C", bare, "fetch"]]
        tail = [] if base is None else [word("base", base)]
        steps.append(["git", "-C", bare, "worktree", "add", tree, "-b", branch] + tail)
        return steps, ws
    if op == "remove":
        return [["git", "-C", bare, "worktree", "remove", tree]], ws
    raise Refused("op: add or remove")


def commit_plan(path, text, files=None, all=False):
    """The argvs that stage exactly FILES (or ALL changes) and commit them with TEXT."""
    path, text = worktree(path), message(text)
    if all and files:
        raise Refused("files or all, not both")
    if all:
        return [["git", "-C", path, "add", "-A"], ["git", "-C", path, "commit", "-m", text]]
    files = files_of(files)
    return [
        ["git", "-C", path, "add", "--"] + files,
        ["git", "-C", path, "commit", "-m", text, "--only", "--"] + files,
    ]


def land_argv(branch, worktree_=None, wait=None, holder="manager", tree=None):
    argv = [LAND, word("branch", branch)]
    if worktree_ is not None:
        argv.append(worktree(worktree_))
    if wait is not None:
        if isinstance(wait, bool) or not isinstance(wait, int) or wait < 1:
            raise Refused("wait: seconds, at least 1")
        argv += ["wait", str(wait)]
    argv += ["as", name("as", holder)]
    if tree is not None:
        if not isinstance(tree, list) or len(tree) != 2:
            raise Refused("tree: [run, node]")
        argv += ["tree", name("tree run", tree[0]), word("tree node", tree[1])]
    return argv


class Git:
    """Runs one argv; (code, output)."""

    def run(self, argv, timeout=TIMEOUT):
        try:
            p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=False)
        except (OSError, subprocess.TimeoutExpired) as e:
            return 1, str(e)
        return p.returncode, (p.stdout + p.stderr).strip()


def card(git, path, ref="HEAD"):
    """hash, subject and diffstat of REF in PATH."""
    _, head = git.run(["git", "-C", path, "log", "-1", "--format=%h%x00%s", ref])
    _, stat = git.run(["git", "-C", path, "show", "--shortstat", "--format=", ref])
    short, _, subject = head.partition("\0")
    return {"hash": short, "subject": subject, "stat": stat.strip()}


class Tools:
    def __init__(self, git):
        self.git = git

    def plain(self, argv):
        code, out = self.git.run(argv)
        return code == 0, out or "(empty)"

    def git_status(self, path):
        return self.plain(status_argv(path))

    def git_log(self, path, n=10, range=None):
        return self.plain(log_argv(path, n, range))

    def git_diff(self, path, staged=False, files=None):
        return self.plain(diff_argv(path, staged, files))

    def git_worktree(self, op, repo, workspace, branch=None, base=None):
        if op == "add" and base is None:
            bare = os.path.join(BARE, f"{name('repo', repo)}.git")
            code, _ = self.git.run(["git", "-C", bare, "rev-parse", "--verify", "-q", "origin/main"])
            base = "origin/main" if code == 0 else "main"
        steps, ws = worktree_plan(op, repo, workspace, branch, base)
        for argv in steps:
            code, out = self.git.run(argv)
            if code:
                return False, f"{' '.join(argv[3:5])}: {out}"
        tree = os.path.join(ws, repo)
        if op == "remove":
            try:
                os.rmdir(ws)
                gone = True
            except OSError:
                gone = False
            return True, json.dumps({"removed": tree, "workspace_removed": gone})
        return True, json.dumps({"added": tree, "branch": steps[-1][-2], "base": base})

    def git_commit(self, path, message, files=None, all=False):
        steps = commit_plan(path, message, files, all)
        for argv in steps:
            code, out = self.git.run(argv)
            if code:
                return False, out
        return True, json.dumps(card(self.git, steps[0][2]))

    def homun_land(self, branch, worktree=None, wait=None, holder="manager", tree=None):
        argv = land_argv(branch, worktree, wait, holder, tree)
        code, out = self.git.run(argv, timeout=LAND_TIMEOUT)
        if code:
            return False, out
        result = card(self.git, os.path.dirname(os.path.dirname(LAND)), "main")
        result["landed"] = branch
        result["output"] = out.splitlines()[-1] if out else ""
        return True, json.dumps(result)


PATH = {"type": "string", "description": "a worktree, never under ~/claude/.bare"}
FILES = {"type": "array", "items": {"type": "string"}}
SCHEMAS = {
    "git_status": ("git status --short --branch of a worktree.", {"path": PATH}, ["path"]),
    "git_log": (
        "git log --oneline of a worktree.",
        {"path": PATH, "n": {"type": "integer", "default": 10, "maximum": 200},
         "range": {"type": "string", "description": "e.g. main..HEAD"}},
        ["path"],
    ),
    "git_diff": (
        "git diff --stat --patch of a worktree (staged: the index).",
        {"path": PATH, "staged": {"type": "boolean"}, "files": FILES},
        ["path"],
    ),
    "git_worktree": (
        "add: fetch the bare clone and add ~/claude/<workspace>/<repo> on branch (default "
        "feature/<workspace>) from base (default origin/main, else main). remove: remove that "
        "worktree and the workspace when empty.",
        {"op": {"type": "string", "enum": ["add", "remove"]}, "repo": {"type": "string"},
         "workspace": {"type": "string"}, "branch": {"type": "string"},
         "base": {"type": "string"}},
        ["op", "repo", "workspace"],
    ),
    "git_commit": (
        "Stage exactly files (or all changes) and commit them; returns hash, subject, diffstat. "
        "Refuses attribution lines in the message.",
        {"path": PATH, "message": {"type": "string"}, "files": FILES, "all": {"type": "boolean"}},
        ["path", "message"],
    ),
    "homun_land": (
        "Land branch on the launcher's main through bin/homun-land (merge queue, gate); "
        "returns the landed commit or the failure text.",
        {"branch": {"type": "string"}, "worktree": PATH,
         "wait": {"type": "integer", "description": "seconds"},
         "holder": {"type": "string", "default": "manager", "description": "the as <role>"},
         "tree": {"type": "array", "items": {"type": "string"}, "description": "[run, node]"}},
        ["branch"],
    ),
}


class Server:
    """JSON-RPC over stdio, one message per line."""

    def __init__(self, tools):
        self.tools = tools

    @staticmethod
    def listed():
        return [
            {"name": n, "description": d,
             "inputSchema": {"type": "object", "properties": p, "required": r,
                             "additionalProperties": False}}
            for n, (d, p, r) in SCHEMAS.items()
        ]

    def call(self, tool, args):
        if tool not in SCHEMAS:
            return False, f"no tool {tool}"
        try:
            return getattr(self.tools, tool)(**args)
        except Refused as e:
            return False, f"refused: {e}"
        except TypeError as e:
            return False, f"invalid: {e}"

    def result(self, method, params):
        if method == "initialize":
            return {
                "protocolVersion": params.get("protocolVersion", "2024-11-05"),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "git", "version": "1"},
                "instructions": INSTRUCTIONS,
            }
        if method == "ping":
            return {}
        if method == "tools/list":
            return {"tools": self.listed()}
        if method == "tools/call":
            ok, text = self.call(params.get("name"), params.get("arguments") or {})
            return {"content": [{"type": "text", "text": text}], "isError": not ok}
        return None

    def serve(self, lines, out):
        for line in lines:
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            if not isinstance(msg, dict) or "id" not in msg:
                continue
            answer = {"jsonrpc": "2.0", "id": msg["id"]}
            result = self.result(msg.get("method"), msg.get("params") or {})
            if result is None:
                answer["error"] = {"code": -32601, "message": f"no method {msg.get('method')}"}
            else:
                answer["result"] = result
            out.write(json.dumps(answer) + "\n")
            out.flush()


if __name__ == "__main__":
    Server(Tools(Git())).serve(sys.stdin, sys.stdout)
