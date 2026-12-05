"""container/emit-hook.sh and homun-emit.sh: the hook events reach `homund events emit`, in the
background, and a failing emit changes nothing for the hook."""

# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import json
import os
import subprocess
import time
import unittest
from pathlib import Path

from fakehomund import FakeHomund

HOOK = Path(__file__).resolve().parents[2] / "container" / "emit-hook.sh"


class EmitHook(FakeHomund):
    def run_hook(self, payload, **extra):
        env = dict(os.environ, **self.emit_env, **extra)
        return subprocess.run(
            ["sh", str(HOOK)],
            input=json.dumps(payload),
            text=True,
            env=env,
            capture_output=True,
            check=False,
        )

    def test_session_of_events(self):
        base = {"session_id": "s1"}
        for payload in (
            {"hook_event_name": "SubagentStart", "agent_id": "a1", "agent_type": "Explore"},
            {"hook_event_name": "PreToolUse", "agent_id": "a1", "tool_name": "Edit",
             "tool_input": {"file_path": "/w/x.el", "new_string": "SECRET"}},
            {"hook_event_name": "PostToolUse", "agent_id": "a1", "tool_name": "Edit",
             "tool_input": {"file_path": "/w/x.el"}},
            {"hook_event_name": "SubagentStop", "agent_id": "a1", "agent_type": "Explore"},
            {"hook_event_name": "Stop"},
        ):  # fmt: skip
            r = self.run_hook({**base, **payload})
            self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))
        got = sorted(self.calls(5), key=lambda e: e["kind"])
        self.assertEqual(
            [(e["src"], e["kind"], e["key"]) for e in got],
            [
                ("hook", "agent.end", "a1"),
                ("hook", "agent.start", "a1"),
                ("hook", "tool.end", "a1"),
                ("hook", "tool.start", "a1"),
                ("hook", "turn.stop", "s1"),
            ],
        )
        by = {e["kind"]: e["data"] for e in got}
        self.assertEqual(by["agent.end"]["status"], "done")
        self.assertEqual(by["tool.start"], {"agent": "a1", "tool": "Edit", "file": "/w/x.el", "line": 0, "main": False},
        )
        self.assertEqual(by["turn.stop"], {"session": "s1"})
        self.assertNotIn("SECRET", self.log.read_text())

    def test_main_agent_tool_is_keyed_by_session(self):
        self.run_hook({"session_id": "s1", "hook_event_name": "PreToolUse", "tool_name": "Bash"})
        (e,) = self.calls(1)
        self.assertEqual((e["key"], e["data"]["agent"], e["data"]["file"]), ("s1", "s1", ""))

    def test_session_exit_carries_the_exit_code(self):
        self.run_hook({"session_id": "s1", "hook_event_name": "SessionExit", "role": "mechanic", "primary": False, "code": 143})
        (e,) = self.calls(1)
        self.assertEqual((e["kind"], e["key"]), ("session.end", "s1"))
        self.assertEqual(e["data"], {"role": "mechanic", "primary": False, "code": 143})

    def test_other_events_emit_nothing(self):
        self.run_hook({"session_id": "s1", "hook_event_name": "Notification"})
        self.settle()
        self.assertFalse(self.log.exists())

    def test_ask_leaves_no_trace(self):
        self.run_hook({"session_id": "s1", "hook_event_name": "Stop"}, HOMUN_ASK="1")
        self.settle()
        self.assertFalse(self.log.exists())

    def test_failure_is_logged_once_and_harmless(self):
        for _ in range(2):
            r = self.run_hook(
                {"session_id": "s1", "hook_event_name": "Stop"}, FAKE_HOMUND_FAIL="1"
            )
            self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))
            time.sleep(0.5)
        self.wait_for(self.fail_log)
        self.assertEqual(len(self.fail_log.read_text().splitlines()), 1)

    def test_no_homund_at_all_is_harmless(self):
        env = dict(os.environ, HOMUN_EMIT_LOG=str(self.fail_log), PATH="/nonexistent:/usr/bin:/bin")
        r = subprocess.run(
            ["sh", str(HOOK)],
            input=json.dumps({"session_id": "s1", "hook_event_name": "Stop"}),
            text=True, env=env, capture_output=True, check=False,
        )  # fmt: skip
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))

    def test_hook_does_not_wait_for_homund(self):
        slow = self.fake / "homund"
        slow.write_text("#!/bin/sh\nsleep 12\n")
        t = time.time()
        self.run_hook({"session_id": "s1", "hook_event_name": "Stop"})
        # Far under the child's 12 s, however loaded the gate is
        self.assertLess(time.time() - t, 8)


if __name__ == "__main__":
    unittest.main()
