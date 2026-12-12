"""Tests of container/mechanic/takeover: detection (tick) and the handback, against temp dirs."""

# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

TAKEOVER = Path(__file__).resolve().parents[2] / "container/mechanic/takeover"


class TakeoverCase(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.svc = self.tmp / "services"
        self.dir = self.svc / "mechanic"
        self.manager = self.svc / "manager"
        self.update = self.svc / "update"
        for d in (self.dir, self.manager, self.update):
            d.mkdir(parents=True)
        self.sent = self.tmp / "sent.log"
        stub = self.tmp / "msg"
        stub.write_text(f'#!/bin/sh\nprintf "%s|%s|%s\\n" "$2" "$3" "$4" >>"{self.sent}"\n')
        stub.chmod(0o755)
        lease = self.tmp / "lease"
        lease.write_text(f'#!/bin/sh\necho "$@" >>"{self.tmp}/lease.log"\nrm -f "{self.dir}/lease"\n')
        lease.chmod(0o755)
        self.env = {
            **os.environ,
            "MECHANIC_DIR": str(self.dir),
            "NEOMOON_MSG": str(stub),
            "MECHANIC_LEASE_CMD": str(lease),
        }

    def run_(self, *args):
        return subprocess.run(
            ["python3", str(TAKEOVER), *args], env=self.env, capture_output=True, text=True
        )

    def beat(self, ago):
        p = self.manager / "heartbeat"
        p.touch()
        t = time.time() - ago
        os.utime(p, (t, t))

    def tick(self):
        out = self.run_("tick").stdout.strip()
        return json.loads(out) if out else None

    def state(self):
        p = self.dir / "takeover.json"
        return json.loads(p.read_text()) if p.exists() else None

    def test_fresh_heartbeat_no_takeover(self):
        self.beat(60)
        self.assertIsNone(self.tick())
        self.assertIsNone(self.state())

    def test_short_outage_waits(self):
        self.beat(700)
        self.assertIsNone(self.tick())

    def test_long_outage_takes_over_once(self):
        self.beat(1300)
        self.assertEqual(self.tick()["alarm"], "takeover")
        self.assertIsNotNone(self.state())
        self.assertIsNone(self.tick())

    def test_missing_heartbeat_takes_over(self):
        self.assertEqual(self.tick()["alarm"], "takeover")

    def test_update_running_holds(self):
        self.beat(1300)
        (self.update / "update-1.log").write_text("x")
        self.assertIsNone(self.tick())

    def test_recent_boot_holds(self):
        self.beat(1300)
        (self.manager / "boot").write_text("{}")
        self.assertIsNone(self.tick())

    def test_return_asks_handback_then_auto(self):
        self.beat(1300)
        self.tick()
        st = self.state()
        st["since"] -= 10
        (self.dir / "takeover.json").write_text(json.dumps(st))
        self.beat(0)
        self.assertEqual(self.tick()["alarm"], "handback")
        self.assertIsNone(self.tick())
        self.env["MECHANIC_HANDBACK_GRACE"] = "0"
        self.tick()
        self.assertIsNone(self.state())
        self.assertIn("automatic", (self.dir / "takeover.last.json").read_text())

    def test_handback_releases_own_lease_and_notes(self):
        self.tick()
        (self.dir / "lease").write_text('{"holder":"mechanic","since":1,"scope":"x"}')
        r = self.run_("handback", "fixed proxy; agent X still open")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("release mechanic", (self.tmp / "lease.log").read_text())
        sent = self.sent.read_text().splitlines()
        self.assertTrue(any(s.startswith("manager|handback|") for s in sent))
        self.assertTrue(any(s.startswith("user|takeover|") for s in sent))
        self.assertEqual(len(list((self.dir / "handbacks").glob("*.md"))), 1)
        self.assertIsNone(self.state())

    def test_handback_leaves_manager_lease(self):
        self.tick()
        (self.dir / "lease").write_text('{"holder":"manager","since":1,"scope":"x"}')
        self.assertEqual(self.run_("handback", "n").returncode, 0)
        self.assertFalse((self.tmp / "lease.log").exists())
        self.assertTrue((self.dir / "lease").exists())

    def test_handback_without_takeover_refused(self):
        self.assertEqual(self.run_("handback", "n").returncode, 1)

    def test_brief_hides_user_lines_unless_down(self):
        bus = self.svc / "bus" / "manager"
        bus.mkdir(parents=True)
        (bus / "inbox.jsonl").write_text(
            json.dumps({"ts": int(time.time()) + 5, "from": "user", "alarm": "say", "msg": "hello"}) + "\n"
        )
        self.beat(60)
        self.assertNotIn("hello", self.run_("brief").stdout)
        self.beat(1300)
        self.tick()
        self.assertIn("hello", self.run_("brief").stdout)

    def stuck_setup(self, busy="1", stream_ago=3600, asked_ago=3500, replied=False):
        self.beat(60)
        (self.manager / "busy").write_text(busy)
        (self.manager / "stream").mkdir(exist_ok=True)
        st = self.manager / "stream" / "stream.jsonl"
        st.write_text("{}")
        t = time.time() - stream_ago
        os.utime(st, (t, t))
        lines = [("user", "manager", asked_ago)] if asked_ago is not None else []
        lines += [("manager", "user", 100)] if replied else []
        for who, to, ago in lines:
            d = self.svc / "bus" / to
            d.mkdir(parents=True, exist_ok=True)
            row = {"ts": int(time.time()) - ago, "from": who, "to": to, "alarm": "say", "msg": "hi"}
            with open(d / "inbox.jsonl", "a") as f:
                f.write(json.dumps(row) + "\n")

    def test_stuck_turn_suspected_once(self):
        self.stuck_setup()
        self.assertEqual(self.tick()["alarm"], "takeover-suspect")
        self.assertIsNone(self.tick())
        self.assertIsNone(self.state())

    def test_long_turn_with_stream_growth_not_stuck(self):
        self.stuck_setup(stream_ago=60)
        self.assertIsNone(self.tick())

    def test_no_user_line_not_stuck(self):
        self.stuck_setup(asked_ago=None)
        self.assertIsNone(self.tick())

    def test_answered_or_idle_not_stuck(self):
        self.stuck_setup(replied=True)
        self.assertIsNone(self.tick())
        self.stuck_setup(busy="0")
        self.assertIsNone(self.tick())


if __name__ == "__main__":
    unittest.main()
