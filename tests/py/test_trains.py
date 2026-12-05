"""bin/homun-trains: item, move and state against a temp HOME, and the atomic write."""

# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

BIN = Path(__file__).resolve().parents[2] / "bin/homun-trains"

START = {
    "updated": "2026-11-30T17:00:00-05:00",
    "rules": ["a rule"],
    "trains": [
        {
            "id": "R1",
            "name": "Local",
            "state": "boarding",
            "eta": "17:30",
            "items": [
                {"t": "Fix the dock", "kind": "bug", "state": "working", "must": True},
                {"t": "Gate: suite green", "kind": "gate", "state": "queued", "must": True},
            ],
        },
        {"id": "R2", "name": "Next", "state": "planned", "eta": "tonight", "items": []},
    ],
}


class Trains(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.file = self.home / "claude/.services/manager/trains.json"
        self.file.parent.mkdir(parents=True)
        self.file.write_text(json.dumps(START))
        self.env = {**os.environ, "HOME": str(self.home)}

    def run_cli(self, *args):
        return subprocess.run(["nu", str(BIN), *args], env=self.env, capture_output=True, text=True)

    def data(self):
        return json.loads(self.file.read_text())

    def test_item_adds_then_updates(self):
        r = self.run_cli("item", "R2", "Sync step 3", "kind", "feature", "state", "queued", "must")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(
            self.data()["trains"][1]["items"],
            [{"t": "Sync step 3", "kind": "feature", "state": "queued", "must": True}],
        )
        # the same text again changes the item in place and keeps its must
        self.run_cli("item", "R2", "Sync step 3", "kind", "feature", "state", "landed")
        self.assertEqual(self.data()["trains"][1]["items"][0]["state"], "landed")
        self.assertTrue(self.data()["trains"][1]["items"][0]["must"])
        self.assertNotEqual(self.data()["updated"], START["updated"])
        self.assertEqual(self.data()["rules"], ["a rule"])

    def test_move_by_part_of_the_text(self):
        r = self.run_cli("move", "dock", "to", "R2")
        self.assertEqual(r.returncode, 0, r.stderr)
        d = self.data()
        self.assertEqual([i["t"] for i in d["trains"][0]["items"]], ["Gate: suite green"])
        self.assertEqual(d["trains"][1]["items"][0]["t"], "Fix the dock")
        self.assertEqual(d["trains"][1]["items"][0]["kind"], "bug")

    def test_move_refuses_an_unknown_or_ambiguous_text(self):
        self.assertNotEqual(self.run_cli("move", "nothing", "to", "R2").returncode, 0)
        self.assertNotEqual(self.run_cli("move", "i", "to", "R2").returncode, 0)  # both match
        self.assertEqual(self.data(), START)

    def test_state(self):
        self.assertEqual(self.run_cli("state", "R1", "leaving").returncode, 0)
        self.assertEqual(self.data()["trains"][0]["state"], "closed")
        self.assertNotEqual(self.run_cli("state", "R1", "sideways").returncode, 0)
        self.assertNotEqual(self.run_cli("state", "R9", "done").returncode, 0)
        self.assertEqual(self.data()["trains"][0]["state"], "closed")

    def test_write_is_atomic_and_leaves_no_temp_file(self):
        self.run_cli("state", "R2", "boarding")
        self.assertEqual([p.name for p in self.file.parent.iterdir()], ["trains.json"])


def record(tid, title, state, train=None, kind="agent"):
    r = {"v": 1, "id": tid, "kind": kind, "title": title, "state": state, "started": 1, "updated": 1,
         "where": "manager", "epoch": "e", "resumes": 0}
    if train:
        r["train"] = train
    return r


class TasksSource(Trains):
    """Items from the task records: show, diff, plan and a dry migration (apply calls the daemon)."""

    def setUp(self):
        super().setUp()
        self.records = self.home / "claude/.services/tasks/records"
        self.records.mkdir(parents=True)
        for r in (record("agent-dock", "Fix the dock", "done", "R1"),
                  record("build-x-1", "Build x", "running", "R1", "build")):
            (self.records / f"{r['id']}.json").write_text(json.dumps(r))

    def test_show_tasks_reads_states_from_the_records(self):
        r = self.run_cli("show", "tasks")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("[landed] Fix the dock", r.stdout)
        self.assertIn("[working] Build x", r.stdout)
        self.assertNotIn("Gate: suite green", r.stdout)
        env = {**self.env, "NEOMOON_TRAINS_SOURCE": "tasks"}
        out = subprocess.run(["nu", str(BIN), "show"], env=env, capture_output=True, text=True).stdout
        self.assertEqual(out, r.stdout)

    def test_diff_names_what_differs(self):
        out = self.run_cli("diff").stdout
        self.assertIn("state: agent-dock json working, tasks landed", out)
        self.assertIn("json only: [queued] Gate: suite green", out)
        self.assertIn("tasks only: [working] build-x-1 Build x", out)

    def test_plan_is_keyed_by_task_id(self):
        r = self.run_cli("plan", "build-x-1", "must", "order", "2", "notes", "after the dock")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.data()["plan"], {"build-x-1": {"must": True, "order": 2, "notes": "after the dock"}})
        self.assertIn("0/1 must",self.run_cli("show", "tasks").stdout)

    def test_migrate_dry_run_reports_unmatched_and_writes_nothing(self):
        out = self.run_cli("migrate").stdout
        self.assertIn("1 items matched, 1 not:", out)
        self.assertIn("R1 [queued] Gate: suite green", out)
        self.assertEqual(self.data(), START)


if __name__ == "__main__":
    unittest.main()
