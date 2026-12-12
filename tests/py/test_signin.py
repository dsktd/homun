# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

BROKER = Path(__file__).resolve().parents[2] / "container/services/signin/broker.py"
FAKE = r"""#!/bin/sh
if [ "$2" = status ]; then echo '{"loginExpiresAt":"2030-01-01T00:00:00.000Z"}'; exit 0; fi
printf 'If the browser did not open, visit:\n\033]8;;https://claude.ai/oauth/authorize?x=1\007https://claude.ai/oauth/authorize?x=1\033]8;;\007\nPaste code here if prompted > '
read code
printf '%s\n' "$code"
if [ "$code" = good-code-123 ]; then echo 'Login successful.'; exit 0; fi
echo "Couldn't log in: That code wasn't accepted."; exit 1
"""


class Signin(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        fake = self.dir / "claude"
        fake.write_text(FAKE)
        fake.chmod(0o755)
        env = dict(os.environ, SIGNIN_DIR=str(self.dir), SIGNIN_CLAUDE=str(fake))
        self.proc = subprocess.Popen([sys.executable, "-I", str(BROKER)], env=env)
        self.addCleanup(self.proc.kill)
        for _ in range(100):
            if (self.dir / "sock").exists() and (self.dir / "status.json").exists():
                break
            time.sleep(0.05)

    def ask(self, **req):
        with socket.socket(socket.AF_UNIX) as s:
            s.connect(str(self.dir / "sock"))
            s.sendall((json.dumps(req) + "\n").encode())
            return json.loads(s.makefile().readline())

    def wait(self, state):
        for _ in range(100):
            r = self.ask(op="get")
            if r["state"] == state:
                return r
            time.sleep(0.05)
        self.fail(r)

    def test_url_then_success_and_expiry(self):
        nonce = self.ask(op="start")["nonce"]
        r = self.wait("open")
        self.assertNotIn("nonce", r)
        self.assertEqual(r["url"], "https://claude.ai/oauth/authorize?x=1")
        self.assertEqual(r["expires"], 1893456000)
        self.ask(op="code", code="good-code-123", nonce=nonce)
        self.assertEqual(self.wait("ok")["message"], "Login successful")

    def test_failure_line_never_carries_the_code(self):
        nonce = self.ask(op="start")["nonce"]
        self.wait("open")
        self.ask(op="code", code="bogus-code-456", nonce=nonce)
        r = self.wait("failed")
        self.assertTrue(r["message"].startswith("Couldn't log in"))
        self.assertNotIn("bogus", json.dumps(r))

    def test_only_the_starter_types_or_cancels(self):
        nonce = self.ask(op="start")["nonce"]
        self.wait("open")
        self.assertNotIn("nonce", self.ask(op="start"))
        self.assertIn(
            "error", self.ask(op="code", code="good-code-123", nonce="x" * 32)
        )
        self.assertIn("error", self.ask(op="code", code="good-code-123"))
        self.assertIn("error", self.ask(op="cancel"))
        self.assertEqual(self.ask(op="get")["state"], "open")
        fresh = self.ask(op="start", restart=True)["nonce"]
        self.assertNotEqual(fresh, nonce)
        self.wait("open")
        self.assertIn("error", self.ask(op="code", code="good-code-123", nonce=nonce))
        self.ask(op="code", code="good-code-123", nonce=fresh)
        self.wait("ok")

    def test_code_without_login_is_refused(self):
        self.assertIn("error", self.ask(op="code", code="good-code-123"))


if __name__ == "__main__":
    unittest.main()
