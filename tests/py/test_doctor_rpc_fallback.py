"""The doctor's Emacs RPC fallback row (container/homun-doctor) and its trimming of the file."""

import isolate  # noqa: F401, I001
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

DOCTOR = Path(__file__).resolve().parents[2] / "container/homun-doctor"
NOW = 1800000000


@unittest.skipUnless(shutil.which("nu"), "nu missing")
class DoctorRpcFallbackTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.file = self.root / "bus/editor/rpc/fallback.jsonl"
        self.file.parent.mkdir(parents=True)

    def row(self, rows):
        text = "".join(json.dumps({"ts": NOW - a, "client": c, "why": "w"}) + "\n" for a, c in rows)
        self.file.write_text(text)
        env = dict(
            os.environ,
            CLAUDE_SERVICES_DIR=str(self.root),
            HOMUN_DOCTOR_NOW=str(NOW),
            NEOMOON_DOCTOR_PROBE='{"pid":1,"version":"1","uptime_s":1,"frames":1,"buffers":1}',
            HOME=str(self.root),
        )
        p = subprocess.run(["nu", str(DOCTOR), "json"], env=env, capture_output=True, text=True, check=False)
        return next(c for c in json.loads(p.stdout)["checks"] if c["id"] == "neomoon.rpc-fallback")

    def test_status_by_client(self):
        r = self.row([])
        self.assertEqual((r["status"], r["hint"]), ("ok", ""))
        r = self.row([(7200, "emacs-mcp")])
        self.assertEqual(r["status"], "ok")
        self.assertIn("emacs-mcp 1", r["summary"])
        r = self.row([(60, "emacs-mcp"), (90, "emacs-mcp"), (120, "neomoon-gateway"), (7200, "homun-emacs")])
        self.assertEqual(r["status"], "warn")
        self.assertIn("3 in the last hour", r["summary"])
        self.assertIn("emacs-mcp 2", r["summary"])
        self.assertIn("Next image build", r["hint"])

    def test_big_file_is_cut_to_a_week(self):
        self.row([(900000, "x")] * 8000 + [(60, "emacs-mcp")])
        self.assertLess(self.file.stat().st_size, 1000)
        self.assertEqual(len(self.file.read_text().splitlines()), 1)


if __name__ == "__main__":
    unittest.main()
