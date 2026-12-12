"""Tests of container/permission-hook.sh, the PermissionRequest hook (the shim over `homund
approve`): the request it files, the decision it prints for each kind of answer, and what it does
without a homund."""

# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import json
import os
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SHIM = ["sh", str(ROOT / "container/permission-hook.sh")]
HOMUND = os.environ.get("HOMUND") or str(ROOT / "core/homund/target/debug/homund")
HOOK = json.dumps(
    {"tool_name": "Bash", "tool_input": {"command": "ls /"}, "agent_id": "a1", "agent_type": "X"}
)


@unittest.skipUnless(Path(HOMUND).exists(), "homund is not built")
class PermissionHookTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name) / "approve"
        role = Path(tmp.name) / "is-role.sh"
        role.write_text("exit 0\n")
        self.env = {
            **os.environ,
            "HOMUND": HOMUND,
            "APPROVE_DIR": str(self.dir),
            "APPROVE_TIMEOUT": "5",
            "HOMUN_IS_ROLE": str(role),
        }
        self.env.pop("HOMUN_HEADLESS", None)

    def hook(self, answer):
        """Run the hook, answering its request with ANSWER; return (decision, request)."""
        proc = subprocess.Popen(
            SHIM, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=self.env
        )
        seen = {}

        def answerer():
            for _ in range(100):
                files = list((self.dir / "requests").glob("*.json"))
                if files:
                    seen.update(json.loads(files[0].read_text()))
                    (self.dir / "answers" / seen["id"]).write_text(answer)
                    return
                time.sleep(0.05)

        t = threading.Thread(target=answerer)
        t.start()
        out, _ = proc.communicate(HOOK, timeout=20)
        t.join()
        self.assertEqual([], list((self.dir / "requests").glob("*")))
        return json.loads(out)["hookSpecificOutput"]["decision"], seen

    def test_allow(self):
        decision, request = self.hook("allow")
        self.assertEqual("allow", decision["behavior"])
        self.assertEqual("Bash", request["tool"])
        self.assertIn("ls /", request["summary"])

    def test_deny(self):
        self.assertEqual("deny", self.hook("deny")[0]["behavior"])

    def test_deny_with_reason(self):
        decision, _ = self.hook('{"behavior":"deny","message":"too risky"}')
        self.assertEqual("deny", decision["behavior"])
        self.assertIn("too risky", decision["message"])

    def test_headless_steps_aside(self):
        self.env["HOMUN_HEADLESS"] = "1"
        r = subprocess.run(SHIM, input=HOOK, capture_output=True, text=True, env=self.env)
        self.assertEqual((0, ""), (r.returncode, r.stdout))

    def test_without_homund_decides_nothing(self):
        self.env["HOMUND"] = str(self.dir / "no-homund")
        r = subprocess.run(SHIM, input=HOOK, capture_output=True, text=True, env=self.env)
        self.assertEqual((127, ""), (r.returncode, r.stdout))
        self.assertIn("homund", r.stderr)
        self.assertFalse((self.dir / "requests").exists())


if __name__ == "__main__":
    unittest.main()
