"""The Python producers (task links, claude-job, claude-worker, the scheduler's ledger) put their
events on the log through a fake `homund`, and an emit failure changes nothing for them."""

# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import argparse
import contextlib
import importlib.machinery
import importlib.util
import io
import json
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

from fakehomund import FakeHomund

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "container"))


def load(name, path):
    if path.suffix == ".py":
        spec = importlib.util.spec_from_file_location(name, path)
    else:
        spec = importlib.util.spec_from_loader(
            name, importlib.machinery.SourceFileLoader(name, str(path))
        )
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


links = load("emit_task_links", ROOT / "container/claude-task-links")
job = load("emit_job", ROOT / "container/claude-job")
worker = load("emit_worker", ROOT / "bin/claude-worker")
serve = load("emit_serve", ROOT / "container/services/scheduler/serve.py")


class Producers(FakeHomund):
    def setUp(self):
        super().setUp()
        self.enterContext(mock.patch.dict(os.environ, self.emit_env))

    def kinds(self, want):
        return [(e["src"], e["kind"], e["key"]) for e in self.calls(want)]

    def test_link_set(self):
        store = links.Links(self.tmp / "links.jsonl")
        store.apply([json.dumps({"event": "start", "agent": "a1", "task": "7", "desc": "x"})])
        (e,) = self.calls(1)
        self.assertEqual(
            (e["src"], e["kind"], e["key"], e["data"]),
            ("task-links", "link.set", "a1", {"agent": "a1", "task": "7"}),
        )

    def test_job_start_and_end(self):
        self.enterContext(mock.patch.object(job, "JOBS_DIR", self.tmp / "jobs"))
        self.assertEqual(job.main(["start", "build", "--log", "/tmp/b.log", "--pid", "1"]), 0)
        self.assertEqual(job.main(["end", "build"]), 0)
        self.assertEqual(
            self.kinds(2), [("job", "job.start", "build"), ("job", "job.end", "build")]
        )

    def test_worker_start_and_end(self):
        tmp = self.tmp
        for name, value in {
            "WORKERS": tmp / "workers", "KEY_FILE": tmp / "api.key", "EVENTS": tmp / "events",
            "AGENTS": tmp / "agents", "CLAUDE": str(tmp / "claude"), "DAILY_CAP": 10.0,
            "START_BALANCE": 50.0,
        }.items():  # fmt: skip
            self.enterContext(mock.patch.object(worker, name, value))
        worker.KEY_FILE.write_text("sk-ant-api03-thisisthetestkey_123\n")  # mechanic: fake-secret
        worker.AGENTS.mkdir()
        (worker.AGENTS / "dev.md").write_text("---\ndescription: t\nmodel: haiku\n---\nGo.\n")
        (tmp / "claude").write_text("#!/bin/sh\ncat >/dev/null\necho '{\"result\":\"ok\"}'\n")
        (tmp / "claude").chmod(0o755)
        tree = tmp / "tree"
        tree.mkdir()
        prompt = tmp / "p.txt"
        prompt.write_text("go\n")
        args = argparse.Namespace(name="run1", agent_type="dev", worktree=str(tree),
                                  prompt_file=str(prompt), model=None, cap=2.0, quiet=True)  # fmt: skip
        with contextlib.redirect_stdout(io.StringIO()):
            worker.run(args)
        self.assertEqual(
            self.kinds(2),
            [("worker", "worker.start", "run1"), ("worker", "worker.end", "run1")],
        )

    def test_alarm_fire(self):
        ledger = serve.Ledger(str(self.tmp / "events"), str(self.tmp / "h"), str(self.tmp / "none.db"))
        (self.tmp / "events").write_text("")
        ledger.record(1000, "burn-5h", "msg", False, None, False)
        (e,) = self.calls(1)
        self.assertEqual((e["src"], e["kind"], e["key"]), ("scheduler", "alarm.fire", "burn-5h@1000"))
        self.assertEqual(e["data"]["alarm"], "burn-5h")
        self.assertEqual(e["data"]["id"], "burn-5h@1000")

    def test_failure_changes_nothing(self):
        self.enterContext(mock.patch.dict(os.environ, {"FAKE_HOMUND_FAIL": "1"}))
        self.enterContext(mock.patch.object(job, "JOBS_DIR", self.tmp / "jobs"))
        self.assertEqual(job.main(["start", "build", "--log", "/tmp/b.log"]), 0)
        self.assertTrue((self.tmp / "jobs" / "build.json").exists())
        self.assertEqual(job.main(["end", "build"]), 0)
        self.assertFalse((self.tmp / "jobs" / "build.json").exists())
        self.wait_for(self.fail_log)
        self.settle()
        self.assertEqual(len(self.fail_log.read_text().splitlines()), 1)

    def test_no_helper_at_all_changes_nothing(self):
        self.enterContext(mock.patch.dict(os.environ, {"HOMUN_EMIT_SH": "/nonexistent"}))
        self.enterContext(mock.patch.object(job, "JOBS_DIR", self.tmp / "jobs"))
        self.assertEqual(job.main(["start", "build", "--log", "/tmp/b.log"]), 0)


if __name__ == "__main__":
    unittest.main()
