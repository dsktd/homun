"""container/neomoon-task: the lost alarm, the agent hook's parsing and resume, against a fake daemon
that logs its argv and answers `task sweep` and `task get` from files."""

import isolate  # noqa: F401, I001
import loadbin
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "container" / "neomoon-task"
FAKE = """#!/bin/sh
printf '%s\\n' "$*" >>"$FAKE_LOG"
case "$1 $2" in
"task sweep") cat "$FAKE_DIR/sweep" 2>/dev/null ;;
"task get") cat "$FAKE_DIR/get" ;;
esac
exit 0
"""


def load():
    module = loadbin.load("neomoon_task", SCRIPT)
    return module


def rec(id, kind="agent", **extra):
    return {"id": id, "kind": kind, "title": f"title {id}", "state": "lost", "lost": "restart", **extra}


class NeomoonTask(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        fake = self.dir / "fake"
        fake.write_text(FAKE)
        fake.chmod(0o755)
        self.env = dict(os.environ, NEOMOON_DAEMON=str(fake), FAKE_DIR=str(self.dir),
                        FAKE_LOG=str(self.dir / "log"), NEOMOON_TASKS_DIR=str(self.dir / "records"))

    def run_task(self, *args):
        return subprocess.run([str(SCRIPT), *args], env=self.env, capture_output=True, text=True, check=False)

    def calls(self):
        log = self.dir / "log"
        return log.read_text().splitlines() if log.exists() else []

    def test_lost_alarm_sends_one_message_without_services(self):
        lines = [rec("agent-a1", resume={"worktree": "~/claude/fix/repo"}, note="half done"),
                 rec("svc-proxy", kind="service"), rec("build-x-1", kind="build")]
        (self.dir / "sweep").write_text("".join(json.dumps(r) + "\n" for r in lines))
        out = self.run_task("lost-alarm")
        self.assertEqual(out.returncode, 0)
        sends = [c for c in self.calls() if c.startswith("msg send manager tasks-lost ")]
        self.assertEqual(len(sends), 1)
        msg = sends[0].split("tasks-lost ", 1)[1]
        self.assertIn("2 tasks lost", msg)
        self.assertIn("agent-a1 title agent-a1 [~/claude/fix/repo]: half done", msg)
        self.assertIn("build-x-1", msg)
        self.assertNotIn("svc-proxy", msg)

    def test_lost_alarm_silent_when_nothing_lost(self):
        (self.dir / "sweep").write_text(json.dumps(rec("svc-proxy", kind="service")) + "\n")
        self.run_task("lost-alarm")
        self.assertEqual(self.calls(), ["task archive", "task sweep"])

    def test_lost_message_fits(self):
        mod = load()
        msg = mod.lost_message([rec(f"agent-{n}", note="x" * 80) for n in range(20)])
        self.assertLessEqual(len(msg), mod.MSG_MAX)
        self.assertIn("more (neomoon-task list lost)", msg)

    def test_worktree_and_branch_from_brief(self):
        mod = load()
        brief = ("Read ~/claude/design/x/DESIGN.md. `git -C ~/claude/.bare/repo.git worktree add -q "
                 "~/claude/tasks-step2/repo -b feature/tasks-step2 main`.")
        self.assertEqual(mod.worktree_of(brief), ("~/claude/tasks-step2/repo", "feature/tasks-step2"))
        self.assertEqual(mod.worktree_of("no paths"), (None, None))

    def test_resume_prints_brief_and_queues(self):
        brief = self.dir / "brief.md"
        brief.write_text("do the thing")
        resume = {"kind": "agent", "agent": "a1", "worktree": "~/claude/w/r", "branch": "feature/w", "brief": str(brief)}
        (self.dir / "get").write_text(json.dumps(rec("agent-a1", resume=resume, note="step 2 of 3")))
        out = self.run_task("resume", "agent-a1", "queue")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("worktree: ~/claude/w/r (branch feature/w)", out.stdout)
        self.assertIn("Read the branch first", out.stdout)
        self.assertIn("do the thing", out.stdout)
        self.assertIn("task update agent-a1 state queued", self.calls())

    def test_passthrough(self):
        self.run_task("list", "lost")
        self.assertEqual(self.calls(), ["task list lost"])

    def test_agent_start_records_brief_worktree_and_branch(self):
        sub = self.dir / "proj" / "s1" / "subagents"
        sub.mkdir(parents=True)
        line = {"type": "user", "message": {"content": "Work in ~/claude/fix-it/repo -b feature/fix-it, then land."}}
        (sub / "agent-a9.jsonl").write_text(json.dumps(line) + "\n")
        (sub / "agent-a9.meta.json").write_text(json.dumps({"description": "Fix it"}))
        event = {"agent_id": "a9", "agent_type": "implementer", "session_id": "s1",
                 "transcript_path": str(self.dir / "proj" / "s1.jsonl")}
        code = ("import importlib.machinery as m, json, sys; mod = m.SourceFileLoader('t', sys.argv[1]).load_module(); "
                "mod.agent_start(json.loads(sys.argv[2]), wait=5)")
        subprocess.run([sys.executable, "-c", code, str(SCRIPT), json.dumps(event)], env=self.env, check=True)
        for _ in range(100):
            updates = [c for c in self.calls() if c.startswith("task update agent-a9 ")]
            if updates:
                break
            time.sleep(0.05)
        self.assertTrue(self.calls()[0].startswith("task start agent-a9 agent implementer owner "))
        resume = json.loads(updates[0].split(" resume ", 1)[1])
        self.assertEqual((resume["worktree"], resume["branch"]), ("~/claude/fix-it/repo", "feature/fix-it"))
        self.assertIn("title Fix it", updates[0])
        self.assertIn("land.", Path(resume["brief"]).read_text())

    def test_item_from_description_or_task_line(self):
        mod = load()
        self.assertEqual(mod.item_of("#369 add item", "x"), "369")
        self.assertEqual(mod.item_of("add item", "Do it.\ntask: 42\nmore"), "42")
        self.assertEqual(mod.item_of("fix #5", "see task: 7 inline"), None)
        self.assertEqual(mod.item_of("", ""), None)

    def test_agent_start_files_the_item(self):
        sub = self.dir / "proj" / "s1" / "subagents"
        sub.mkdir(parents=True)
        line = {"type": "user", "message": {"content": "Go.\ntask: 369\n"}}
        (sub / "agent-b1.jsonl").write_text(json.dumps(line) + "\n")
        event = {"agent_id": "b1", "agent_type": "implementer", "session_id": "s1",
                 "transcript_path": str(self.dir / "proj" / "s1.jsonl")}
        code = ("import importlib.machinery as m, json, sys; mod = m.SourceFileLoader('t', sys.argv[1]).load_module(); "
                "mod.agent_start(json.loads(sys.argv[2]), wait=5)")
        subprocess.run([sys.executable, "-c", code, str(SCRIPT), json.dumps(event)], env=self.env, check=True)
        for _ in range(100):
            updates = [c for c in self.calls() if c.startswith("task update agent-b1 ")]
            if updates:
                break
            time.sleep(0.05)
        self.assertIn(" item 369 ", updates[0])

    def test_agent_hook_ignores_other_sessions(self):
        event = {"hook_event_name": "SubagentStart", "agent_id": "a1"}
        env = dict(self.env, CLAUDE_ROLE_PID="")
        r = subprocess.run([str(SCRIPT), "agent"], input=json.dumps(event), env=env, text=True, check=False)
        self.assertEqual(r.returncode, 0)
        self.assertEqual(self.calls(), [])


class Audit(NeomoonTask):
    def test_audit_lists_missing_and_orphans(self):
        now = int(time.time())
        records = self.dir / "records"
        records.mkdir()
        for r in ({"id": "agent-a1", "kind": "agent", "started": now - 60},
                  {"id": "agent-zz", "kind": "agent", "started": now - 60},
                  {"id": "agent-old", "kind": "agent", "started": now - 99 * 3600},
                  {"id": "build-b1-1", "kind": "build", "started": now - 60}):
            (records / f"{r['id']}.json").write_text(json.dumps(r))
        links = [{"agent": "A1", "desc": "x", "start": now - 30}, {"agent": "A2", "desc": "#9 lost", "start": now - 30},
                 {"agent": "ancient", "start": now - 99 * 3600}]
        (self.dir / "links.jsonl").write_text("".join(json.dumps(r) + "\n" for r in links) + "bad\n")
        progress = self.dir / "svc" / "buildlog" / "progress"
        progress.mkdir(parents=True)
        (progress / "b2.json").write_text(json.dumps({"id": "B2-2", "cmd": "cargo build", "started": now - 5}))
        self.env.update(CLAUDE_SERVICES_DIR=str(self.dir / "svc"))
        out = self.run_task("audit", "--json", "--since", "2")
        self.assertEqual(out.returncode, 1)
        got = json.loads(out.stdout)
        self.assertEqual([r["id"] for r in got["agents"]["missing"]], ["agent-a2"])
        self.assertEqual([r["id"] for r in got["agents"]["orphans"]], ["agent-zz"])
        self.assertEqual([r["id"] for r in got["builds"]["missing"]], ["build-b2-2"])
        self.assertEqual([r["id"] for r in got["builds"]["orphans"]], ["build-b1-1"])
        text = self.run_task("audit", "--since", "2").stdout
        self.assertIn("no record: agent-a2 #9 lost", text)
        self.assertIn("no source: agent-zz", text)

    def test_audit_clean_exits_zero(self):
        self.env.update(CLAUDE_SERVICES_DIR=str(self.dir / "svc"))
        out = self.run_task("audit")
        self.assertEqual(out.returncode, 0)
        self.assertIn("agents: 0", out.stdout)


if __name__ == "__main__":
    unittest.main()
