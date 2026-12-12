"""bin/neom-ert-nightly: a fake runner, no Emacs."""

import isolate  # noqa: F401, I001
from loadbin import load
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
nightly = load("ert_nightly", ROOT / "bin/neom-ert-nightly")

A, B = str(ROOT / "tests/el/a-test.el"), str(ROOT / "tests/el/b-test.el")


class ErtNightly(unittest.TestCase):
    def go(self, results, state):
        rows, alarms = [], []
        now = nightly.nightly([A, B], lambda p: results[p], state, lambda *r: rows.append(r), alarms.append)
        return now, rows, alarms

    def test_records_totals_and_failing_files(self):
        _, rows, _ = self.go({A: [], B: ["t1", "t2"]}, {})
        self.assertIn(("ert_nightly_files", 2, {}), rows)
        self.assertIn(("ert_nightly_failed", 1, {}), rows)
        self.assertIn(("ert_nightly_file_failed", 2, {"file": "tests/el/b-test.el"}), rows)

    def test_alarm_only_for_a_file_that_passed_last_night(self):
        state = {"tests/el/a-test.el": [], "tests/el/b-test.el": ["old"]}
        now, _, alarms = self.go({A: ["t1"], B: ["old"]}, state)
        self.assertEqual(len(alarms), 1)
        self.assertIn("tests/el/a-test.el (t1)", alarms[0])
        self.assertNotIn("b-test", alarms[0])
        self.assertEqual(now["tests/el/b-test.el"], ["old"])

    def test_first_night_and_green_run_stay_quiet(self):
        self.assertEqual(self.go({A: ["t"], B: []}, {})[2], [])
        self.assertEqual(self.go({A: [], B: []}, {"tests/el/a-test.el": []})[2], [])


if __name__ == "__main__":
    unittest.main()
