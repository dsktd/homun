"""bin/neom-gate flaky: the excused-failure log summed up by test, with counts and the last time seen."""

import isolate  # noqa: F401, I001
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

BIN = Path(__file__).resolve().parents[2] / "bin/neom-gate"


class FlakyTests(unittest.TestCase):
    def test_summary_counts_by_test_with_last_seen(self):
        log = Path(tempfile.mkdtemp()) / "flaky.jsonl"
        rows = [("tests/py/test_a.py", 0), ("tests/py/test_b.py", 86400), ("tests/py/test_a.py", 3600)]
        log.write_text("".join(json.dumps({"ts": ts, "test": t, "kind": "excused", "rev": "c"}) + "\n" for t, ts in rows))
        p = subprocess.run([BIN, "flaky"], env={**os.environ, "NEOMOON_GATE_LOG": str(log)}, capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.splitlines(), ["   2  1970-01-01 01:00:00  tests/py/test_a.py",
                                                 "   1  1970-01-02 00:00:00  tests/py/test_b.py"])

    def test_no_log_prints_nothing(self):
        env = {**os.environ, "NEOMOON_GATE_LOG": str(Path(tempfile.mkdtemp()) / "none.jsonl")}
        p = subprocess.run([BIN, "flaky"], env=env, capture_output=True, text=True)
        self.assertEqual((p.returncode, p.stdout.strip()), (0, ""))


if __name__ == "__main__":
    unittest.main()
