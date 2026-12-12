# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

PLUGIN = Path(__file__).resolve().parents[2] / "container" / "channels" / "homun"
HOOK = PLUGIN / "hooks" / "auto-deny-context.sh"


class AutoDenyContext(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.dir = Path(self._tmp.name)

    def context(self, event):
        """The hook's additionalContext for EVENT, checked to be that event's output."""
        r = subprocess.run(
            ["sh", str(HOOK)],
            check=False,
            input=json.dumps({"session_id": "s", "hook_event_name": event}),
            capture_output=True,
            text=True,
            env=dict(os.environ, APPROVE_DIR=str(self.dir)),
        )
        self.assertEqual(r.returncode, 0, r.stderr)
        out = json.loads(r.stdout)["hookSpecificOutput"]
        self.assertEqual(out["hookEventName"], event)
        return out["additionalContext"]

    def test_off_is_one_short_line(self):
        for event in ("SessionStart", "SubagentStart"):
            self.assertEqual(self.context(event), "Auto-deny is off.")
        # An answers directory without the marker is off too
        (self.dir / "answers").mkdir()
        self.assertEqual(self.context("SubagentStart"), "Auto-deny is off.")

    def test_on_says_what_to_do_instead(self):
        (self.dir / "answers").mkdir()
        (self.dir / "answers" / "auto-deny").touch()
        for event in ("SessionStart", "SubagentStart"):
            text = self.context(event)
            self.assertTrue(text.startswith("Auto-deny is ON: every permission prompt is refused."), text)
            for want in ("mcp__plugin_homun_git__*", "mcp__plugin_homun_emacs__*", "mcp__plugin_neomoon_*", "needs permission: "):
                self.assertIn(want, text)
            self.assertNotIn("\n", text)
            self.assertLess(len(text), 400)

    def test_input_that_is_not_json_still_exits_0_silently(self):
        r = subprocess.run(
            ["sh", str(HOOK)],
            check=False,
            input="not json",
            capture_output=True,
            text=True,
            env=dict(os.environ, APPROVE_DIR=str(self.dir)),
        )
        self.assertEqual((r.returncode, r.stdout), (0, ""))

    def test_the_plugin_runs_it_at_session_and_subagent_start(self):
        hooks = json.loads((PLUGIN / "hooks" / "hooks.json").read_text())["hooks"]
        for event in ("SessionStart", "SubagentStart"):
            commands = [h["command"] for group in hooks[event] for h in group["hooks"]]
            self.assertEqual(commands, ['sh "${CLAUDE_PLUGIN_ROOT}/hooks/auto-deny-context.sh"'])
            # No matcher: every source (startup, resume, clear, compact) and every agent type
            self.assertTrue(all("matcher" not in group for group in hooks[event]))


if __name__ == "__main__":
    unittest.main()
