# The ask service (issue 282): Neomoon's quick question runs here, in the container with the
# Claude sign-in. The fixed command, its directory and marker, and what it refuses.
import importlib.util
import json
import os
import tempfile

import tmpsafe  # noqa: F401, I001
import unittest
from pathlib import Path

SERVE = Path(__file__).resolve().parents[2] / "container/services/ask/serve.py"
spec = importlib.util.spec_from_file_location("ask_serve", SERVE)
serve = importlib.util.module_from_spec(spec)
spec.loader.exec_module(serve)


class AskTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.fake = self.dir / "claude"
        serve.ROOT, serve.CLAUDE, serve.TIMEOUT = self.dir, str(self.fake), 5

    def tearDown(self):
        self.tmp.cleanup()

    def claude(self, script):
        self.fake.write_text("#!/bin/sh\n" + script + "\n")
        os.chmod(self.fake, 0o755)

    def test_runs_the_fixed_command_in_root_with_the_marker(self):
        self.claude('printf "%s|" "$PWD" "$NEOMOON_ASK" "$@"; cat')
        out = serve.ask("the question", "sonnet").split("|")
        self.assertEqual(out[0], str(self.dir))
        self.assertEqual(out[1], "1")
        args = out[2:-1]
        self.assertEqual(args[:4], ["-p", "--model", "sonnet", "--tools"])
        self.assertIn("Bash(sh /opt/homun/neomoon-ask-search *)", args)
        self.assertIn("--no-session-persistence", args)
        self.assertNotIn("the question", args)  # on stdin only
        self.assertEqual(out[-1], "the question")

    def test_failure_and_timeout_are_rejects(self):
        self.claude("echo boom >&2; exit 3")
        with self.assertRaises(serve.Reject) as no:
            serve.ask("q", "sonnet")
        self.assertEqual((no.exception.status, no.exception.reason), (502, "claude exited 3: boom"))
        self.claude("sleep 5")
        serve.TIMEOUT = 0.5
        with self.assertRaises(serve.Reject) as no:
            serve.ask("q", "sonnet")
        self.assertEqual(no.exception.status, 504)

    def test_validate_refuses_odd_requests(self):
        self.assertEqual(serve.validate(json.dumps({"question": " hi "})), ("hi", "sonnet"))
        for bad in ("nope", "[]", '{"question": ""}', '{"question": "q", "model": "--x"}',
                    '{"question": "q", "extra": 1}'):
            with self.assertRaises(serve.Reject):
                serve.validate(bad)


if __name__ == "__main__":
    unittest.main()
