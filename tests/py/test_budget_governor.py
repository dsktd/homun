"""Tests of the budget-governor controller math (setpoint, feedforward, PI, limits)."""

import isolate  # noqa: F401, I001
from loadbin import load
import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[2] / "container/services/budget-governor/governor.py"
g = load("governor", SRC)

CFG = g.DEFAULTS
H = 3600


def inp(**kw):
    base = {"used": 50.0, "target": 50.0, "hours_left": 50.0, "end_pct": 100, "rate": 1.0,
            "agents": 0, "disk_gb": 500.0, "gaming": None,
            "integral": 0.0, "dt_h": 0.0}
    return {**base, **kw}


class SetpointTest(unittest.TestCase):
    def test_ends_at_deadline(self):
        self.assertEqual(g.setpoint(1000, 0, 10, 1000, 100), 100.0)
        self.assertEqual(g.setpoint(2000, 0, 10, 1000, 100), 100.0)

    def test_front_is_above_linear(self):
        front = g.setpoint(500, 0, 0, 1000, 100, "front")
        self.assertGreater(front, 50.0)
        self.assertEqual(g.setpoint(500, 0, 0, 1000, 100, "linear"), 50.0)


class RateTest(unittest.TestCase):
    def test_avg_agents_time_weighted(self):
        hist = [(0, 4), (H, 8)]
        self.assertAlmostEqual(g.avg_agents(hist, 0, 2 * H), 6.0)
        self.assertIsNone(g.avg_agents(hist, -H, 2 * H))  # history starts too late

    def test_measured_per_agent(self):
        # 1 % in 1.5 h with 9 agents: 0.074 %/h each
        samples = [(0, 5.0), (5400, 6.0)]
        r, base, src = g.estimate_rate(samples, [(0, 9)], 5400, CFG)
        self.assertEqual(src, "measured")
        self.assertAlmostEqual(r, 1 / 1.5 / 9)

    def test_ewma_smooths(self):
        samples = [(0, 5.0), (5400, 7.0)]
        r, _, _ = g.estimate_rate(samples, [(0, 9)], 5400, CFG, prev=0.1)
        raw = 2 / 1.5 / 9
        self.assertAlmostEqual(r, CFG["alpha"] * raw + (1 - CFG["alpha"]) * 0.1)

    def test_default_without_an_hour_of_history(self):
        samples = [(0, 5.0), (1800, 6.0)]
        self.assertEqual(g.estimate_rate(samples, [(0, 9)], 1800, CFG)[0], 0.12)
        samples = [(0, 5.0), (5400, 6.0)]
        self.assertEqual(g.estimate_rate(samples, [(3000, 9)], 5400, CFG)[2], "default")

    def test_base_load_subtracted(self):
        # no agents: the burn is base load; later it is taken off the per-agent burn
        samples = [(1800, 5.0), (7200, 6.0)]  # 1 % in 1.5 h
        _, base, src = g.estimate_rate(samples, [(0, 0)], 7200, CFG)
        self.assertEqual(src, "base")
        self.assertAlmostEqual(base, CFG["alpha"] * (1 / 1.5))
        r, _, _ = g.estimate_rate(samples, [(0, 5)], 7200, CFG, base=0.3)
        self.assertAlmostEqual(r, (1 / 1.5 - 0.3) / 5)

    def test_rolloff_counts_zero(self):
        samples = [(0, 10.0), (5400, 5.0)]
        self.assertEqual(g.estimate_rate(samples, [(0, 3)], 5400, CFG)[0], CFG["rate_min"])


class AdviseTest(unittest.TestCase):
    def test_feedforward_on_target(self):
        a, _ = g.advise(inp(), CFG)  # 50 % left, 50 h, 1 %/h/agent: 1 agent
        self.assertEqual(a["target_agents"], 1)
        self.assertEqual(a["slots"], 1)

    def test_behind_adds_slots(self):
        a, _ = g.advise(inp(used=46.0, agents=0), CFG)  # 4 % behind; the trim never passes ff
        self.assertGreater(a["slots"], 0)
        self.assertEqual(a["error"], -4.0)

    def test_ahead_never_removes_slots(self):
        a, _ = g.advise(inp(used=60.0, target=50.0, agents=5, hours_left=100), CFG)
        self.assertEqual(a["slots"], 0)

    def test_integral_capped(self):
        _, i = g.advise(inp(used=100.0, target=0.0, integral=-99.0, dt_h=10, agents=5), CFG)
        self.assertEqual(i, CFG["i_cap"])

    def test_no_windup_while_behind_and_clamped(self):
        _, i = g.advise(inp(used=0.0, target=100.0, integral=-50.0, dt_h=10), CFG)
        self.assertEqual(i, -50.0)

    def test_holds(self):
        for kw, word in ((dict(gaming="lock file"), "gaming"), (dict(disk_gb=50.0), "disk")):
            a, _ = g.advise(inp(used=10.0, **kw), CFG)
            self.assertEqual(a["slots"], 0)
            self.assertIn(word, a["hold"])

    def test_max_agents(self):
        a, _ = g.advise(inp(used=0.0, rate=0.05, agents=3), CFG)
        self.assertEqual(a["target_agents"], CFG["max_agents"])
        a, _ = g.advise(inp(agents=15), CFG)
        self.assertLessEqual(a["target_agents"], CFG["max_agents"])
        self.assertLess(a["slots"], 0)


class TextTest(unittest.TestCase):
    def test_texts(self):
        self.assertEqual(g.advice_text({"hold": "disk low", "slots": 0, "error": 0}, True, "Opus"),
                         "hold (disk low)")
        self.assertEqual(
            g.advice_text({"hold": None, "slots": 2, "error": -4.1, "projected": 72.4,
                           "projected_advised": 99.6}, True, "Opus", "D"),
            "+2 slots (weekly behind curve 4.1%; ends at 72% by D as is, 100% with the advice; Opus)")
        self.assertEqual(
            g.advice_text({"hold": None, "slots": 1, "error": 3.2, "projected": 72.0,
                           "projected_advised": 99.6}, False, "Opus", "D"),
            "+1 slots (weekly ahead of curve 3.2%; ends at 72% by D as is, 100% with the advice; Opus)")


class ProjectionTest(unittest.TestCase):
    def test_ahead_of_curve_but_projecting_short_keeps_slots(self):
        # ahead of a front curve by 3.25 %, 1 agent at 0.72 %/h over 70 h lands near 63 %
        a, _ = g.advise(inp(used=13.0, target=9.75, hours_left=70.0, rate=0.717, agents=1,
                            integral=4.0), CFG)
        self.assertLess(a["projected"], 100)
        self.assertGreaterEqual(a["slots"], 0)

    def test_logged_state_is_consistent(self):
        # the state that advised "+3 slots (behind curve, projected 124%)": 2 agents at 0.409 %/h
        # plus 0.358 %/h base load, 64 % left over 54 h, integral wound up to -35.9
        s = inp(used=36.0, target=39.16, hours_left=54.0, rate=0.4088862, base=0.3584598,
                agents=2, integral=-35.9, dt_h=1 / 6)
        a, i = g.advise(s, CFG)
        self.assertAlmostEqual(a["feedforward"], 2.02, places=2)
        self.assertEqual(a["target_agents"], 2)
        self.assertEqual(a["slots"], 0)
        self.assertAlmostEqual(a["projected"], 99.5, places=1)  # at the 2 agents running now
        self.assertAlmostEqual(a["projected_advised"], 99.5, places=1)
        self.assertEqual(i, -35.9)  # clamped behind the curve: the integral is held

    def test_advised_slots_land_at_end_pct(self):
        s = inp(used=36.0, target=39.16, hours_left=54.0, rate=0.4088862, base=0.3584598,
                agents=1, integral=-35.9)
        a, _ = g.advise(s, CFG)
        self.assertGreater(a["slots"], 0)
        self.assertGreater(a["projected_advised"], a["projected"])
        self.assertLess(abs(a["projected_advised"] - 100), 0.5 * 0.4089 * 54)  # within half an agent

    def test_alarm_text_names_both_projections(self):
        a = {"hold": None, "slots": 1, "error": -3.2, "projected": 80.0, "projected_advised": 99.5}
        self.assertEqual(
            g.advice_text(a, True, "Opus", "D"),
            "+1 slots (weekly behind curve 3.2%; ends at 80% by D as is, 100% with the advice; Opus)")


class OverProjectionTest(unittest.TestCase):
    def test_ahead_and_projecting_over_stays_steady(self):
        a, _ = g.advise(inp(used=90.0, target=70.0, hours_left=5.0, agents=5), CFG)
        self.assertGreaterEqual(a["projected"], 100)
        self.assertEqual(a["slots"], 0)


class RecordTickTest(unittest.TestCase):
    OUT = {"ts": 1000, "actual_used": 40.0, "target_used": 45.0, "projected": 98.5, "slots": 2,
           "agents": 3, "rate": 0.5, "advice": "+2 slots", "origin": {"ts": 100, "pct": 10.0}}

    def test_appends_one_row_per_tick_with_index(self):
        import sqlite3
        import tempfile

        with tempfile.TemporaryDirectory() as d:
            db = Path(d) / "usage.sqlite"
            g.record_tick(db, self.OUT, 9000, 100)
            g.record_tick(db, {**self.OUT, "ts": 1600, "slots": -1}, 9000, 100)
            c = sqlite3.connect(db)
            rows = c.execute(
                "select ts, actual_used, target_used, projected, slots, agents, rate, deadline, "
                "advice from governor order by ts"
            ).fetchall()
            idx = c.execute("select name from sqlite_master where type='index'").fetchall()
            c.close()
        self.assertEqual(rows[0], (1000, 40.0, 45.0, 98.5, 2, 3, 0.5, 9000, "+2 slots"))
        self.assertEqual([r[0] for r in rows], [1000, 1600])
        self.assertIn(("governor_ts",), idx)

    def test_missing_database_does_not_raise(self):
        g.record_tick("/nonexistent/dir/usage.sqlite", self.OUT, 9000, 100)


class QueueAlarmTest(unittest.TestCase):
    TOP = {"id": 7, "title": "Fix it", "agent": "implementer", "brief": "Do it", "go": False}

    def test_alarm_names_the_item_and_carries_the_entry(self):
        text = g.launch_alarm(f"+1 slots; {g.next_text(self.TOP)}", self.TOP)
        head, body = text.split("\n", 1)
        self.assertIn("next: #7 Fix it", head)
        self.assertEqual(g.json.loads(body)["brief"], "Do it")

    def test_go_pending_once_per_entry(self):
        go = {**self.TOP, "go": True}
        self.assertEqual(g.go_pending(go, None), go)
        self.assertIsNone(g.go_pending(go, 7))
        self.assertIsNone(g.go_pending(self.TOP, None))
        self.assertIsNone(g.go_pending(None, None))


class StaleWindowTest(unittest.TestCase):
    END = "2026-12-09T07:00-05:00"

    def test_ended_window_rolls_to_next_week(self):
        end = g.parse_ts(self.END)
        self.assertEqual(g.roll_window(self.END, end - 5, end - 10), (self.END, False))
        d, rolled = g.roll_window(self.END, end + 600, end + 300)
        self.assertTrue(rolled)
        self.assertEqual(g.parse_ts(d), end + g.WEEK)

    def test_ended_window_without_newer_data_does_not_roll(self):
        end = g.parse_ts(self.END)
        self.assertEqual(g.roll_window(self.END, end + 600, end - 300), (None, False))

    def test_advice_key_ignores_percentages(self):
        a = {"hold": None, "slots": 9, "error": 34.0}
        b = {"hold": None, "slots": 9, "error": 33.0}
        self.assertEqual(g.advice_key(a, "Opus", None), g.advice_key(b, "Opus", None))
        self.assertNotEqual(g.advice_key(a, "Opus", None), g.advice_key({**a, "slots": 8}, "Opus", None))

    TOP = {"id": 7, "title": "Fix it", "agent": "implementer", "brief": "Do it", "go": False}

    def run_once(self, rows, now, state, top=TOP):
        import tempfile
        from unittest import mock
        sent = []
        with tempfile.TemporaryDirectory() as d:
            g.DIR = Path(d)
            g.write_json(g.DIR / "state.json", state)
            g.write_json(g.DIR / "target.json", {"deadline": self.END, "end_pct": 100})
            with mock.patch.object(g, "db_rows", return_value=rows), \
                    mock.patch.object(g, "count_agents", return_value={"manager": 1}), \
                    mock.patch.object(g, "queue_open", return_value=9), \
                    mock.patch.object(g, "queue_top", return_value=top), \
                    mock.patch.object(g, "gaming", return_value=None), \
                    mock.patch.object(g, "record_tick"), \
                    mock.patch.object(g, "five_back", return_value=False), \
                    mock.patch.object(g.shutil, "disk_usage", return_value=mock.Mock(free=5e11)), \
                    mock.patch.object(g, "alarm", sent.append):
                out = g.once(now)
            return out, sent, g.read_json(g.DIR / "state.json", {}), g.read_json(g.DIR / "target.json", {})

    def test_five_back_alarms_once_on_a_live_5h_window(self):
        from unittest import mock
        sent = []
        with mock.patch.object(g, "db_rows", return_value=[(2000,)]), \
                mock.patch.object(g, "alarm", lambda t, k: sent.append(k)):
            self.assertTrue(g.five_back(None, 1000, False))
            self.assertTrue(g.five_back(None, 1000, True))
        with mock.patch.object(g, "db_rows", return_value=[(500,)]):
            self.assertFalse(g.five_back(None, 1000, True))
        self.assertEqual(sent, ["usage-limit"])

    def test_stale_data_stays_quiet(self):
        now = g.parse_ts(self.END) - 10 * H
        out, sent, st, _ = self.run_once([(now - 3 * H, "m", 40.0)], now, {})
        self.assertIsNone(out)
        self.assertEqual(sent, [])
        self.assertIn("stale", st["quiet"])

    def test_ended_window_rolls_and_unchanged_advice_does_not_repeat(self):
        now = g.parse_ts(self.END) + 600
        rows = [(now - 60, "m", 2.0)]
        out, sent, st, tgt = self.run_once(rows, now, {})
        self.assertEqual(g.parse_ts(tgt["deadline"]), g.parse_ts(self.END) + g.WEEK)
        self.assertEqual(len(sent), 1)
        out2, sent2, _, _ = self.run_once(rows, now + 600, {**st, "history": out["history"]})
        self.assertEqual(sent2, [])

    def test_steady_advice_is_no_alarm(self):
        from unittest import mock
        now = g.parse_ts(self.END) - 10 * H
        steady = {"hold": None, "slots": 0, "error": 0.0, "projected": 90.0, "projected_advised": 90.0}
        with mock.patch.object(g, "advise", return_value=(steady, 0.0)):
            out, sent, _, _ = self.run_once([(now - 60, "m", 40.0)], now, {})
        self.assertTrue(out["advice"].startswith("steady"))
        self.assertEqual(sent, [])

    def advised(self, a, top=TOP):
        from unittest import mock
        now = g.parse_ts(self.END) - 10 * H
        base = {"hold": None, "slots": 0, "error": 0.0, "projected": 90.0, "projected_advised": 90.0}
        with mock.patch.object(g, "advise", return_value=({**base, **a}, 0.0)):
            return self.run_once([(now - 60, "m", 40.0)], now, {}, top)[1]

    def test_only_an_action_alarms(self):
        self.assertEqual(len(self.advised({"slots": 2})), 1)  # free slots and a startable entry
        self.assertEqual(self.advised({"slots": 2}, None), [])  # nothing to start
        self.assertEqual(self.advised({"hold": "game running"}), [])
        self.assertEqual(len(self.advised({"slots": -1})), 1)  # too many agents


class IdleCheckTest(unittest.TestCase):
    TOP = {"id": 7, "title": "Fix it", "agent": "implementer", "brief": "Do it", "go": False}

    def test_queue_empty_once_per_drop_and_only_with_startable_work(self):
        import tempfile
        from unittest import mock
        sent, running, top = [], [1], [self.TOP]
        with tempfile.TemporaryDirectory() as d, \
                mock.patch.object(g, "DIR", Path(d)), \
                mock.patch.object(g, "SERVICES", Path(d)), \
                mock.patch.object(g, "link_agents", lambda: {"manager": running[0]}), \
                mock.patch.object(g, "queue_top", lambda: top[0]), \
                mock.patch.object(g, "alarm", lambda t, k="budget": sent.append(k)):
            g.idle_check()
            self.assertEqual(sent, [])  # one running
            running[0] = 0
            g.idle_check()
            self.assertEqual(sent, ["queue-empty"])
            g.idle_check()
            self.assertEqual(sent, ["queue-empty"])  # once per drop
            running[0], top[0] = 1, None
            g.idle_check()
            running[0] = 0
            g.idle_check()
            self.assertEqual(sent, ["queue-empty"])  # nothing startable: quiet


if __name__ == "__main__":
    unittest.main()
