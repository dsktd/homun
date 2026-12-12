"""The task door's one-per-start warning (container/neomoon-task) and the doctor's task check."""

import isolate  # noqa: F401, I001
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
NOW = 1800000000


class Base(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.fake = self.root / "daemon"

    def daemon(self, body):
        self.fake.write_text("#!/bin/sh\n" + body + "\n")
        self.fake.chmod(0o755)


class WarnTest(Base):
    def run_hook(self, event):
        env = dict(os.environ, NEOMOON_DAEMON=str(self.fake), CLAUDE_SERVICES_DIR=str(self.root),
                   NEOMOON_TASK_WARN_MARK=str(self.root / "mark"), NEOMOON_TASKS_DIR=str(self.root / "t/records"))
        return subprocess.run([str(ROOT / "container/neomoon-task"), "lost-alarm"], env=env,
                              capture_output=True, text=True, check=False)

    def rows(self):
        file = self.root / "emacs/errors.jsonl"
        return [json.loads(x) for x in file.read_text().splitlines()] if file.exists() else []

    def test_failure_warns_once_and_exits_zero(self):
        self.daemon("echo 'unknown verb' >&2; exit 2")
        for _ in range(3):
            self.assertEqual(self.run_hook(None).returncode, 0)
        rows = self.rows()
        self.assertEqual(len(rows), 1)
        self.assertEqual((rows[0]["kind"], rows[0]["source"]), ("task-door", "task-door"))

    def test_missing_daemon_warns(self):
        self.fake = self.root / "absent"
        self.assertEqual(self.run_hook(None).returncode, 0)
        self.assertEqual(len(self.rows()), 1)

    def test_working_daemon_is_silent(self):
        self.daemon("exit 0")
        self.run_hook(None)
        self.assertEqual(self.rows(), [])


    def end_unknown(self, stderr):
        from loadbin import load
        from unittest import mock
        env = mock.patch.dict(os.environ, NEOMOON_DAEMON=str(self.fake), CLAUDE_SERVICES_DIR=str(self.root),
                              NEOMOON_TASK_WARN_MARK=str(self.root / "mark"))
        env.start()
        self.addCleanup(env.stop)
        door = load("door", ROOT / "container/neomoon-task")
        self.daemon(f"echo '{stderr}' >&2; exit 1")
        return door.task("end", "agent-x", "done", absent_ok=True)

    def test_ending_an_unknown_agent_is_silent(self):
        self.assertIsNone(self.end_unknown("task: no task `agent-x`"))
        self.assertEqual(self.rows(), [])

    def test_ending_still_warns_on_other_failures(self):
        self.end_unknown("task: database locked")
        self.assertEqual(len(self.rows()), 1)

@unittest.skipUnless(shutil.which("nu"), "nu missing")
class DoctorTest(Base):
    def row(self):
        env = dict(os.environ, CLAUDE_SERVICES_DIR=str(self.root), HOME=str(self.root), NEOMOON_DAEMON=str(self.fake),
                   NEOMOON_DOCTOR_PROBE='{"pid":1,"version":"1","uptime_s":1,"frames":1,"buffers":1}')
        p = subprocess.run(["nu", str(ROOT / "container/homun-doctor"), "json"], env=env, capture_output=True, text=True, check=False)
        return next(c for c in json.loads(p.stdout)["checks"] if c["id"] == "neomoon.tasks")

    def store(self, record_age, link_end):
        rec = self.root / "tasks/records"
        rec.mkdir(parents=True)
        (rec / ".lock").touch()
        f = rec / "a.json"
        f.write_text("{}")
        os.utime(f, (record_age, record_age))
        (self.root / "tasks/links.jsonl").write_text(json.dumps({"start": 1, "end": link_end}) + "\n")

    def test_without_the_verb_fails(self):
        self.daemon("exit 2")
        self.store(NOW, 5)
        self.assertEqual(self.row()["status"], "fail")

    def test_current_records_are_ok(self):
        self.daemon("exit 0")
        self.store(NOW, NOW - 10)
        self.assertEqual(self.row()["status"], "ok")

    def test_links_newer_than_records_warn(self):
        self.daemon("exit 0")
        self.store(NOW - 100, NOW)
        self.assertEqual(self.row()["status"], "warn")


if __name__ == "__main__":
    unittest.main()
