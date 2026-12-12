"""The discordstats collector: both sources land once, re-runs and a truncated source change nothing."""

import json
import sqlite3
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "container/services/discordstats"))
import collect

AUDIT = [{"ts": "2026-12-10T12:32:05.40281318-05:00", "event": "posted", "text": "secret", "author": "1"},
         {"ts": "2026-12-10T12:33:00-05:00", "event": "skip", "why": "x"}]
LOG = [{"time": "2026-12-10T12:32:05.1-05:00", "msg": "cleanroom: done", "outcome": "posted",
        "trigger": "discord-chime", "took": "1m2.5s", "since_message": "850ms"},
       {"time": "2026-12-10T12:32:06-05:00", "msg": "other", "outcome": "x"}]


class DiscordStats(unittest.TestCase):
    def test_collect(self):
        with tempfile.TemporaryDirectory() as d:
            d = Path(d)
            collect.DB, collect.AUDIT, collect.LOG = d / "db", d / "audit", d / "log"
            collect.AUDIT.write_text("\n".join(map(json.dumps, AUDIT)) + "\nnot json\n")
            collect.LOG.write_text("\n".join(map(json.dumps, LOG)) + "\n")
            collect.once()
            collect.once()
            collect.AUDIT.write_text("")  # truncated: history stays
            collect.once()
            con = sqlite3.connect(collect.DB)
            self.assertEqual(con.execute("select event from audit order by ts").fetchall(), [("posted",), ("skip",)])
            self.assertEqual(con.execute("select outcome, kind, took, since from done").fetchall(),
                             [("posted", "chime", 62.5, 0.85)])
            self.assertNotIn("secret", "".join(map(str, con.execute("select * from audit").fetchall())))


if __name__ == "__main__":
    unittest.main()
