"""container/neomoon_findings.py: the run record, ids and alarm shared by the mechanic and the auditor."""

# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import hashlib
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "container"))
import neomoon_findings as nf  # noqa: E402


class Findings(unittest.TestCase):
    def test_finding_id_masks_digits_and_depends_on_role(self):
        a = nf.finding_id("mechanic", "disk: 91% full")
        self.assertEqual(a, nf.finding_id("mechanic", "disk: 7% full"))
        self.assertNotEqual(a, nf.finding_id("auditor", "disk: 91% full"))
        want = hashlib.sha1(b"mechanic|disk: #% full").hexdigest()[:10]
        self.assertEqual(a, want)

    def test_run_source(self):
        self.assertEqual(nf.run_source([]), "manual")
        self.assertEqual(nf.run_source(["--source", "cron"]), "cron")
        with self.assertRaises(SystemExit):
            nf.run_source(["--source", "bogus"])
        with self.assertRaises(SystemExit):
            nf.run_source(["--source"])

    def test_record_run_row_and_trim(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "sub", "runs.jsonl")
            nf.record_run("auditor", p, ["a: 1"], {"a": 1}, "test")
            row = json.loads(Path(p).read_text())
            self.assertEqual(row["findings"], 1)
            self.assertEqual(row["ids"], [nf.finding_id("auditor", "a: 1")])
            self.assertEqual(row["source"], "test")
            Path(p).write_text(("x" * 500 + "\n") * 4000)
            nf.record_run("auditor", p, [], {}, "cron")
            self.assertEqual(len(Path(p).read_text().splitlines()), 2000)

    def test_notify_writes_event_line(self):
        with tempfile.TemporaryDirectory() as d:
            os.environ["SCHEDULER_DIR"] = d
            try:
                nf.notify("mechanic", 3)
            finally:
                del os.environ["SCHEDULER_DIR"]
            row = json.loads((Path(d) / "events").read_text())
            self.assertEqual(
                row,
                {"alarm": "mechanic", "msg": "mechanic: 3 findings; run bin/claude-mechanic", "bus": True},
            )


class Metrics(unittest.TestCase):
    def test_record_rows_retention_and_failure(self):
        import sqlite3
        from contextlib import redirect_stderr
        from io import StringIO

        with tempfile.TemporaryDirectory() as d:
            db = os.path.join(d, "metrics", "m.sqlite")
            os.environ["NEOMOON_METRICS_DB"] = db
            try:
                nf.record([("a", 1, {"k": "v"})], ts=100)
                nf.record([("a", 2, None), ("b", None, {})], ts=100 + 2 * 86400, keep_days=1)
                rows = sqlite3.connect(db).execute("select ts, name, labels, value from metrics").fetchall()
                self.assertEqual(rows, [(100 + 2 * 86400, "a", "{}", 2.0)])
                os.environ["NEOMOON_METRICS_DB"] = d  # a directory: the write fails, quietly after the first time
                err = StringIO()
                with redirect_stderr(err):
                    nf.record([("a", 1, {})])
                    nf.record([("a", "x", {})])
                self.assertEqual(err.getvalue().count("metrics:"), 1)
            finally:
                del os.environ["NEOMOON_METRICS_DB"]
                nf._metrics_failed = False


if __name__ == "__main__":
    unittest.main()
