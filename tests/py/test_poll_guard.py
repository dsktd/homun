import json
import subprocess
import sys
import unittest
from pathlib import Path

HOOK = Path(__file__).resolve().parents[2] / "container" / "poll-guard"


def run(command, background=False, tool="Bash"):
    event = {"tool_name": tool, "tool_input": {"command": command}}
    if background:
        event["tool_input"]["run_in_background"] = True
    r = subprocess.run(
        [sys.executable, "-I", str(HOOK)],
        check=True,
        input=json.dumps(event),
        capture_output=True,
        text=True,
    )
    if not r.stdout:
        return None
    out = json.loads(r.stdout)["hookSpecificOutput"]
    assert out["permissionDecision"] == "deny"
    return out["permissionDecisionReason"]


class PollGuard(unittest.TestCase):
    def test_denies_foreground_waits(self):
        for cmd in (
            "tail -f build.log",
            "tail -F /tmp/x",
            "cd w && tail -n 50 --follow log",
            "watch -n 5 ls",
            "sleep 60",
            "make; sleep 2m",
            "while ! test -f done; do sleep 5; done",
            "until grep -q ok log; do sleep 1; done",
        ):
            with self.subTest(cmd=cmd):
                self.assertIsNotNone(run(cmd))

    def test_passes_the_rest(self):
        for cmd in (
            "tail -n 20 build.log",
            "sleep 2 && curl -s localhost",
            "for f in *.log; do tail -1 $f; done",
            "git log --oneline -5",
            "grep -n sleep container/poll-guard",
            "while read l; do echo $l; done < f",
        ):
            with self.subTest(cmd=cmd):
                self.assertIsNone(run(cmd))

    def test_background_and_other_tools_pass(self):
        self.assertIsNone(run("tail -f log", background=True))
        self.assertIsNone(run("sleep 600", background=True))
        self.assertIsNone(run("sleep 600", tool="Read"))

    def test_reason_points_to_background(self):
        self.assertIn("run_in_background", run("sleep 30"))

    def test_bad_input_is_quiet(self):
        r = subprocess.run(
            [sys.executable, "-I", str(HOOK)], input="not json", capture_output=True, text=True, check=True
        )
        self.assertEqual(r.stdout, "")


if __name__ == "__main__":
    unittest.main()
