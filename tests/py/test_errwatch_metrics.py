"""Tests of the cockpit sampler in container/services/errwatch/watch.py."""

from loadbin import load
import json
import os
import sqlite3
import tempfile

import tmpsafe  # noqa: F401, I001
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "container/services/errwatch/watch.py"
watch = load("errwatch_watch", SCRIPT)


class Metrics(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        watch.SERVICES = self.tmp
        for d in ("emacs", "claude-neomacs"):
            (self.tmp / d).mkdir()
        self.db = self.tmp / "metrics.sqlite"
        os.environ["NEOMOON_METRICS_DB"] = str(self.db)
        self.state = {}

    def tearDown(self):
        del os.environ["NEOMOON_METRICS_DB"]

    def counters(self, daemon, at, cpu, gcs, gc):
        (self.tmp / daemon / "metrics.json").write_text(json.dumps({"at": at, "cpu": cpu, "gcs": gcs, "gc": gc}))

    def series(self, name, label):
        """{ts: value} of a series for one label value (daemon or state)."""
        q = ("select ts, value from metrics where name = ?"
             " and ? in (json_extract(labels, '$.daemon'), json_extract(labels, '$.state')) order by rowid")
        return dict(sqlite3.connect(self.db).execute(q, (name, label)).fetchall())

    def test_rates_gaps_and_error_states(self):
        log = self.tmp / "emacs/freeze-gaps.log"
        log.write_text("(:at \"x\" :gap 9.0)\n")  # before the first sample: not counted
        self.counters("emacs", 1000, 10.0, 5, 0.5)
        watch.metrics(self.state, 1000, {})
        log.write_text(log.read_text() + '(:at "t" :gap 0.7 :gc 0.0)\n(:at "t" :external "beat" :took 3)\n(:at "t" :gap 1.5)\n')
        self.counters("emacs", 1060, 40.0, 8, 0.8)
        seen = {"a": {"sent": True}, "b": {"warning": True}, "c": {"sent": False}}
        watch.metrics(self.state, 1060, seen)
        self.assertEqual(self.series("emacs_cpu_pct", "gnu"), {1060: 50.0})  # no rate at the first sample
        self.assertEqual(self.series("emacs_gcs", "gnu"), {1060: 3.0})
        self.assertEqual(round(self.series("emacs_gc_s", "gnu")[1060], 2), 0.3)
        self.assertEqual(self.series("emacs_freezes", "gnu"), {1000: 0.0, 1060: 2.0})
        self.assertEqual(self.series("emacs_max_freeze_s", "gnu"), {1000: 0.0, 1060: 1.5})
        self.assertEqual([self.series("errwatch_errors", k)[1060] for k in ("alarmed", "warning", "held")], [1.0, 1.0, 1.0])

    def test_once_a_minute_and_restart_resets(self):
        self.counters("claude-neomacs", 1000, 50.0, 9, 1.0)
        watch.metrics(self.state, 1000, {})
        watch.metrics(self.state, 1030, {})
        self.assertEqual(list(self.series("emacs_freezes", "neomacs")), [1000])  # the second call came too soon
        self.counters("claude-neomacs", 1060, 1.0, 1, 0.1)  # counters went down: a restart
        watch.metrics(self.state, 1060, {})
        self.assertEqual(self.series("emacs_cpu_pct", "neomacs"), {})


if __name__ == "__main__":
    unittest.main()
