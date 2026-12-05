"""Tests of the budget-governor controller math (setpoint, feedforward, PI, limits)."""

import isolate  # noqa: F401, I001
import importlib.util
import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[2] / "container/services/budget-governor/governor.py"
spec = importlib.util.spec_from_file_location("governor", SRC)
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)

CFG = g.DEFAULTS
H = 3600


def inp(**kw):
    base = {"used": 50.0, "target": 50.0, "hours_left": 50.0, "end_pct": 100, "rate": 1.0,
            "agents": 0, "five_h_used": 10.0, "disk_gb": 500.0, "gaming": None,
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

    def test_nearly_full_5h_window_is_no_hold(self):
        a, _ = g.advise(inp(used=10.0, five_h_used=99.0), CFG)
        self.assertIsNone(a["hold"])
        self.assertGreater(a["slots"], 0)

    def test_max_agents(self):
        a, _ = g.advise(inp(used=0.0, rate=0.05, agents=3), CFG)
        self.assertEqual(a["target_agents"], CFG["max_agents"])
        a, _ = g.advise(inp(agents=15), CFG)
        self.assertLessEqual(a["target_agents"], CFG["max_agents"])
        self.assertLess(a["slots"], 0)


class TextTest(unittest.TestCase):
    def test_texts(self):
        self.assertEqual(g.advice_text({"hold": "5h at 92% used", "slots": 0, "error": 0}, True, "Opus"),
                         "hold (5h at 92% used)")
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


class FiveHourTest(unittest.TestCase):
    NOW, RESETS = 10 * H, 10 * H + 2 * H  # window started 3 h ago

    def test_curve_is_linear_from_window_start(self):
        p = g.pace_5h(self.NOW, 40.0, self.RESETS, None, 3, CFG)
        self.assertEqual(p["start"], self.RESETS - 5 * H)
        self.assertEqual(p["target"], 57.0)  # 95 % * 3/5

    def test_no_cap_when_window_will_not_run_out(self):
        p = g.pace_5h(self.NOW, 40.0, self.RESETS, 10.0, 3, CFG)  # 40 + 20 = 60
        self.assertEqual(p["projected"], 60.0)

    def test_projection_over_100_is_reported_only(self):
        p = g.pace_5h(self.NOW, 60.0, self.RESETS, 30.0, 6, CFG)  # 120 projected
        self.assertEqual(p["projected"], 120.0)
        self.assertNotIn("cap", p)
        a, _ = g.advise(inp(used=46.0, agents=0), CFG)
        self.assertGreater(a["target_agents"], 0)

    def test_burn_only_from_current_window(self):
        rows = [(self.NOW - 1500, 10.0, 1), (self.NOW - 1200, 50.0, 2), (self.NOW - 300, 55.0, 2)]
        self.assertAlmostEqual(g.burn_5h(rows, 2, self.NOW, CFG), 5.0 / (900 / 3600))
        self.assertIsNone(g.burn_5h(rows, 1, self.NOW, CFG))

    def test_text_shows_both_never_capped(self):
        a = {"hold": None, "slots": 2, "error": 3.2, "projected": 72.0,
             "projected_advised": 99.6}
        f = {"used": 60.0, "target": 57.0, "projected": 120.0}
        t = g.advice_text(a, True, "Opus", "D", f)
        self.assertTrue(t.endswith("5h 60% vs 57%; ends at 120%"))
        self.assertNotIn("capped", t)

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


if __name__ == "__main__":
    unittest.main()
