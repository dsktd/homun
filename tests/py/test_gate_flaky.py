"""bin/neom-gate flaky: the gate_excused series of the metrics store summed up by test, with counts and the last time seen."""

import isolate  # noqa: F401, I001
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BIN = ROOT / "bin/neom-gate"
sys.path.insert(0, str(ROOT / "container"))
import neomoon_findings  # noqa: E402


class FlakyTests(unittest.TestCase):
    def setUp(self):
        os.environ["NEOMOON_METRICS_DB"] = str(Path(tempfile.mkdtemp()) / "metrics.sqlite")
        self.addCleanup(os.environ.pop, "NEOMOON_METRICS_DB")

    def test_summary_counts_by_test_with_last_seen(self):
        for t, ts in [("tests/py/test_a.py", 1), ("tests/py/test_b.py", 86400), ("tests/py/test_a.py", 3600)]:
            neomoon_findings.record([("gate_excused", 1, {"kind": "excused", "test": t, "rev": "c"})], ts=ts, keep_days=1e6)
        p = subprocess.run([BIN, "flaky"], capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.splitlines(), ["   2  1970-01-01 01:00:00  tests/py/test_a.py",
                                                 "   1  1970-01-02 00:00:00  tests/py/test_b.py"])


if __name__ == "__main__":
    unittest.main()
