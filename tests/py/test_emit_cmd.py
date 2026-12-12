"""A Python producer's command carries its id in the event's data (`cmd_id`), as the cockpit's
pending overlay (homun-events.el) expects, and the id is new each time."""

# First: the bus goes to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

from fakehomund import FakeHomund

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "container"))

import homun_events  # noqa: E402


class Command(FakeHomund):
    def setUp(self):
        super().setUp()
        self.enterContext(mock.patch.dict(os.environ, self.emit_env))

    def test_command_returns_its_id_and_emits_it(self):
        cmd = homun_events.command("approve", "approve.answer", "r1", {"allow": True})
        (e,) = self.calls(1)
        self.assertEqual(e["data"], {"allow": True, "cmd_id": cmd})

    def test_ids_differ(self):
        self.assertNotEqual(
            homun_events.command("a", "k", "1"), homun_events.command("a", "k", "1")
        )


if __name__ == "__main__":
    unittest.main()
