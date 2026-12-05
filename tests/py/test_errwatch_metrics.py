"""Tests of the cockpit sampler in container/services/errwatch/watch.py."""

import importlib.util
import json
import sqlite3
import tempfile

import tmpsafe  # noqa: F401, I001
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "container/services/errwatch/watch.py"
spec = importlib.util.spec_from_file_location("errwatch_watch", SCRIPT)
watch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(watch)


class Metrics(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        watch.SERVICES = self.tmp
        for d in ("emacs", "claude-neomacs"):
            (self.tmp / d).mkdir()
        self.db = self.tmp / "c.sqlite"
        self.state = {}

    def counters(self, daemon, at, cpu, gcs, gc):
        (self.tmp / daemon / "metrics.json").write_text(json.dumps({"at": at, "cpu": cpu, "gcs": gcs, "gc": gc}))

    def rows(self, table="samples"):
        return sqlite3.connect(self.db).execute(f"select * from {table} order by rowid").fetchall()

    def test_rates_gaps_and_error_states(self):
        log = self.tmp / "emacs/freeze-gaps.log"
        log.write_text("(:at \"x\" :gap 9.0)\n")  # before the first sample: not counted
        self.counters("emacs", 1000, 10.0, 5, 0.5)
        watch.metrics(self.state, self.db, 1000, {})
        log.write_text(log.read_text() + '(:at "t" :gap 0.7 :gc 0.0)\n(:at "t" :external "beat" :took 3)\n(:at "t" :gap 1.5)\n')
        self.counters("emacs", 1060, 40.0, 8, 0.8)
        seen = {"a": {"sent": True}, "b": {"warning": True}, "c": {"sent": False}}
        watch.metrics(self.state, self.db, 1060, seen)
        first, second = [r for r in self.rows() if r[1] == "gnu"]
        self.assertEqual(first[2:], (None, None, None, 0, 0.0))
        self.assertEqual((second[2], second[3], round(second[4], 2), second[5], second[6]), (50.0, 3, 0.3, 2, 1.5))
        self.assertEqual({r[1]: r[2] for r in self.rows("errors")[-3:]}, {"alarmed": 1, "warning": 1, "held": 1})

    def test_once_a_minute_and_restart_resets(self):
        self.counters("claude-neomacs", 1000, 50.0, 9, 1.0)
        watch.metrics(self.state, self.db, 1000, {})
        watch.metrics(self.state, self.db, 1030, {})
        self.assertEqual(len(self.rows()), 1)  # the second call came too soon
        self.counters("claude-neomacs", 1060, 1.0, 1, 0.1)  # counters went down: a restart
        watch.metrics(self.state, self.db, 1060, {})
        self.assertIsNone([r for r in self.rows() if r[1] == "neomacs"][-1][2])


if __name__ == "__main__":
    unittest.main()
