# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "bin/homun-lease"  # the shim over `homund lease`
HOMUND = os.environ.get("HOMUND") or str(ROOT / "core/homund/target/debug/homund")


@unittest.skipUnless(Path(HOMUND).exists(), "homund is not built")
class LeaseTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.file = Path(self.dir.name) / "lease"
        self.addCleanup(self.dir.cleanup)
        self.env = {
            **os.environ,
            "HOMUND": HOMUND,
            "LEASE_FILE": str(self.file),
            "MANAGER_DIR": str(Path(self.dir.name) / "manager"),
        }
        self.env.pop("HOMUN_ROLES", None)  # the shim's own: this checkout's roles.toml

    def run_tool(self, *args):
        return subprocess.run(
            [sys.executable, str(TOOL), *args], capture_output=True, text=True, env=self.env, check=False
        )

    def write(self, holder, age):
        self.file.write_text(json.dumps({"holder": holder, "since": int(time.time()) - age, "scope": "x"}))

    def test_take_creates(self):
        self.assertEqual(self.run_tool("take", "manager", "edit").returncode, 0)
        lease = json.loads(self.file.read_text())
        self.assertEqual((lease["holder"], lease["scope"]), ("manager", "edit"))

    def test_take_conflict(self):
        self.write("intake", 60)
        r = self.run_tool("take", "manager", "edit")
        self.assertEqual(r.returncode, 1)
        self.assertIn("intake", r.stderr)
        self.assertEqual(json.loads(self.file.read_text())["holder"], "intake")

    def test_wait_times_out(self):
        self.write("intake", 60)
        t = time.time()
        self.assertEqual(self.run_tool("take", "manager", "edit", "wait", "1").returncode, 1)
        self.assertGreaterEqual(time.time() - t, 0.9)

    def test_wait_gets_it_after_release(self):
        self.write("intake", 60)
        p = subprocess.Popen(
            [sys.executable, str(TOOL), "take", "manager", "e", "wait", "10"], env=self.env
        )
        time.sleep(0.5)
        self.assertEqual(self.run_tool("release", "intake").returncode, 0)
        self.assertEqual(p.wait(15), 0)
        self.assertEqual(json.loads(self.file.read_text())["holder"], "manager")

    def test_release_by_other_refused(self):
        self.write("intake", 60)
        r = self.run_tool("release", "manager")
        self.assertEqual(r.returncode, 1)
        self.assertIn("intake", r.stderr)
        self.assertTrue(self.file.exists())

    def test_release_own(self):
        self.run_tool("take", "manager", "e")
        self.assertEqual(self.run_tool("release", "manager").returncode, 0)
        self.assertFalse(self.file.exists())

    def test_stale_is_void(self):
        self.write("intake", 8000)
        self.assertEqual(self.run_tool("take", "manager", "e").returncode, 0)
        self.assertEqual(json.loads(self.file.read_text())["holder"], "manager")

    def test_old_with_fresh_heartbeat_holds(self):
        self.write("mechanic", 8000)
        (self.file.parent / "heartbeat").write_text("")
        self.assertEqual(self.run_tool("take", "manager", "e").returncode, 1)

    def test_tally_alive_by_manager_heartbeat(self):
        mgr = Path(self.dir.name) / "manager"
        mgr.mkdir()
        (mgr / "heartbeat").write_text("")
        self.write("manager", 8000)
        self.assertEqual(self.run_tool("take", "intake", "e").returncode, 1)

    def test_unknown_holder_refused(self):
        r = self.run_tool("take", "nobody", "e")
        self.assertEqual(r.returncode, 2)
        self.assertFalse(self.file.exists())

    def test_show(self):
        self.assertEqual(self.run_tool("show").returncode, 1)
        self.run_tool("take", "manager", "edit")
        r = self.run_tool("show")
        self.assertEqual(r.returncode, 0)
        self.assertEqual(json.loads(r.stdout)["holder"], "manager")

    def test_same_holder_takes_again(self):
        self.run_tool("take", "manager", "a")
        self.assertEqual(self.run_tool("take", "manager", "b").returncode, 0)
        self.assertEqual(json.loads(self.file.read_text())["scope"], "b")

    def test_process_race_has_one_winner(self):
        holders = ["manager", "mechanic", "auditor", "coach", "digest", "intake"]
        procs = [
            subprocess.Popen(
                [sys.executable, str(TOOL), "take", h, "r"], env=self.env, stderr=subprocess.DEVNULL
            )
            for h in holders
        ]
        wins = [h for h, p in zip(holders, procs, strict=True) if p.wait(30) == 0]
        self.assertEqual(len(wins), 1)
        self.assertEqual(json.loads(self.file.read_text())["holder"], wins[0])

    def test_without_homund_is_neither_held_nor_taken(self):
        self.env["HOMUND"] = str(Path(self.dir.name) / "no-homund")
        r = self.run_tool("take", "manager", "e")
        self.assertEqual(r.returncode, 127)
        self.assertIn("homund", r.stderr)
        self.assertFalse(self.file.exists())


if __name__ == "__main__":
    unittest.main()
