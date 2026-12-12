"""Tests of container/services/buildlog/watch.py (one scan) with a stub `homun-msg`."""

import isolate  # noqa: F401, I001
import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

WATCH = Path(__file__).resolve().parents[2] / "container/services/buildlog/watch.py"


class WatchTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.addCleanup(self.tmp.cleanup)
        self.msg = self.root / "msg"
        self.msg.write_text(f'#!/bin/sh\nprintf "%s|%s\\n" "$3" "$4" >>"{self.root}/bus.log"\n')
        self.msg.chmod(0o755)
        (self.root / "nix").mkdir()

    def latest(self, exit=0, warnings=(), log="a.log"):
        (self.root / "nix" / log).write_text("error: boom\n" if exit else "")
        info = {"command": "nix build", "cwd": "/x", "exit": exit, "duration": 1.0,
                "log": str(self.root / "nix" / log), "warnings": list(warnings)}
        (self.root / "nix" / "latest.json").write_text(json.dumps(info))

    def scan(self):
        env = {**os.environ, "BUILDLOG_ROOT": str(self.root), "HOMUN_MSG": str(self.msg),
               "NEOMOON_TASK_RECORDS": str(self.root / "records")}
        subprocess.run(["python3", "-I", str(WATCH)], env=env, check=True)
        bus = self.root / "bus.log"
        return bus.read_text().splitlines() if bus.exists() else []

    def test_failure_alarms_once(self):
        self.latest(exit=1)
        out = self.scan()
        self.assertEqual(len(out), 1)
        self.assertTrue(out[0].startswith("build-failed|nix: nix build failed (exit 1, /x)"))
        self.assertEqual(self.scan(), out)

    def test_success_is_silent(self):
        self.latest()
        self.assertEqual(self.scan(), [])

    def test_new_warnings_alarm_once(self):
        self.latest(warnings=["warning: a", "warning: b"], log="a.log")
        out = self.scan()
        self.assertEqual(len(out), 1)
        self.assertIn("warning: a | warning: b", out[0])
        self.latest(warnings=["warning: a", "warning: b"], log="b.log")
        self.assertEqual(self.scan(), out)
        self.latest(warnings=["warning: a", "warning: c"], log="c.log")
        out = self.scan()
        self.assertEqual(len(out), 2)
        self.assertTrue(out[1].startswith("build-warnings|") and "warning: c" in out[1])
        self.assertNotIn("warning: a", out[1])

    def test_other_projects_ignore_warnings(self):
        (self.root / "nix" / "latest.json").unlink(missing_ok=True)
        (self.root / "app").mkdir()
        info = {"command": "cargo build", "exit": 0, "where": "host", "log": "l", "warnings": ["warning: x"]}
        (self.root / "app" / "latest.json").write_text(json.dumps(info))
        self.assertEqual(self.scan(), [])

    def agent(self, state="running", started=None):
        """A task record of an agent working in ~/claude/nix/nix."""
        (self.root / "records").mkdir(exist_ok=True)
        rec = {"id": "agent-x", "kind": "agent", "state": state,
               "started": int(time.time()) if started is None else started,
               "resume": {"worktree": "~/claude/nix/nix"}}
        (self.root / "records" / "agent-x.json").write_text(json.dumps(rec))

    def test_a_live_agents_failure_waits_until_it_ends(self):
        self.agent()
        self.latest(exit=1)
        self.assertEqual(self.scan(), [])
        self.assertEqual(self.scan(), [])
        self.agent(state="done")
        out = self.scan()
        self.assertEqual(len(out), 1)
        self.assertIn("after the agent that ran it ended", out[0])
        self.assertEqual(self.scan(), out)

    def test_a_held_failure_fixed_by_the_agent_never_alarms(self):
        self.agent()
        self.latest(exit=1, log="a.log")
        self.scan()
        self.latest(log="b.log")
        self.scan()
        self.agent(state="done")
        self.assertEqual(self.scan(), [])

    def test_a_stale_running_record_holds_nothing(self):
        self.agent(started=int(time.time()) - 7 * 3600)
        self.latest(exit=1)
        self.assertEqual(len(self.scan()), 1)


if __name__ == "__main__":
    unittest.main()
