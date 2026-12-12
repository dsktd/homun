"""bin/neomoon-rename-check: a count above the baseline fails, a lower one passes and can be written down."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "bin/neomoon-rename-check"


def run(root, *args):
    return subprocess.run([sys.executable, SCRIPT, root, *args], capture_output=True, text=True)


class RenameCheck(unittest.TestCase):
    def test_ratchet(self):
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run(["git", "init", "-q", tmp], check=True)
            f = Path(tmp) / "a.txt"
            f.write_text("homun cockpit\n")
            subprocess.run(["git", "-C", tmp, "add", "a.txt"], check=True)
            self.assertEqual(run(tmp, "update").returncode, 0)
            base = Path(tmp) / "tests/neomoon-rename-baseline.json"
            self.assertEqual(json.loads(base.read_text())["homun"], 1)
            self.assertEqual(run(tmp).returncode, 0)
            f.write_text("homun homun cockpit\n")
            self.assertEqual(run(tmp).returncode, 1)
            f.write_text("cockpit\n")
            self.assertEqual(run(tmp).returncode, 0)
            self.assertEqual(run(tmp, "update").returncode, 0)
            self.assertEqual(json.loads(base.read_text())["homun"], 0)


if __name__ == "__main__":
    unittest.main()
