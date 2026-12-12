"""Tests of container/session-broker: the first turn every new claude needs."""

from loadbin import load
import json
import os
import tempfile

import tmpsafe  # noqa: F401, I001
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
broker = load("session_broker", ROOT / "container/session-broker")


class FirstTurnTest(unittest.TestCase):
    def prompt(self, **env: str) -> str:
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, env):
            if not env:
                os.environ.pop("BROKER_PROMPT", None)
            return broker.Session(Path(tmp), []).prompt

    def test_default_when_unset(self) -> None:
        self.assertEqual(broker.FIRST_TURN, self.prompt())

    def test_role_prompt_wins(self) -> None:
        self.assertEqual("hello", self.prompt(BROKER_PROMPT="hello"))

    def test_resume_opens_with_a_turn(self) -> None:
        # A resumed process drops channel events until its first turn, like a new one.
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"BROKER_PROMPT": "hello"}):
            session = broker.Session(Path(tmp), [])
            self.assertEqual("hello", session.opening())
            session.resumed = True
            self.assertEqual(broker.RESUME_TURN, session.opening())


class QuietCompactTest(unittest.TestCase):
    def make(self, tmp: str, tokens: int):
        fake = mock.Mock(busy=False, permits={}, dir=Path(tmp))
        fake.meter.tokens = tokens
        for name, value in (("SERVICES", Path(tmp)), ("APPROVE", Path(tmp) / "approve"),
                            ("COMPACT", Path(tmp) / "compact")):  # fmt: skip
            patch = mock.patch.object(broker, name, value)
            patch.start()
            self.addCleanup(patch.stop)
        (Path(tmp) / "compact").mkdir()
        quiet = broker.Quiet(fake, 1000)
        quiet.typed = 0
        return fake, quiet

    def test_once_per_crossing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fake, quiet = self.make(tmp, 2000)
            self.assertTrue(quiet.poll(10_000))
            self.assertFalse(quiet.poll(10_100))
            fake.say.assert_called_once_with("/compact")
            fake.meter.tokens = 500
            self.assertFalse(quiet.poll(10_200))
            fake.meter.tokens = 2000
            self.assertTrue(quiet.poll(10_300))

    def test_not_quiet(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake, quiet = self.make(tmp, 2000)
            fake.busy = True
            self.assertFalse(quiet.poll(10_000))
            fake.busy = False
            quiet.typed = 9_950  # less than QUIET_IDLE ago
            self.assertFalse(quiet.poll(10_000))
            quiet.typed = 0
            (root / "tasks").mkdir()
            (root / "tasks/links.jsonl").write_text('{"agent":"a","status":"running"}\n')
            self.assertFalse(quiet.poll(10_000))
            (root / "tasks/links.jsonl").write_text('{"agent":"a","status":"done"}\n')
            (root / "approve/requests").mkdir(parents=True)
            (root / "approve/requests/1.json").write_text("{}")
            self.assertFalse(quiet.poll(10_000))
            (root / "approve/requests/1.json").unlink()
            self.assertTrue(quiet.poll(10_000))


class LiveToolInputTest(unittest.TestCase):
    def ev(self, kind: str, **fields: object) -> dict:
        return {"type": "stream_event", "event": {"type": kind, **fields}}

    def test_partial_input_and_start(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            live = broker.Live(Path(tmp))
            live.fold(self.ev("message_start"))
            live.fold(self.ev("content_block_start",
                              content_block={"type": "tool_use", "name": "Bash"}))  # fmt: skip
            for part in ('{"command": "ec', 'ho \\"hi'):
                live.fold(self.ev("content_block_delta",
                                  delta={"type": "input_json_delta", "partial_json": part}))  # fmt: skip
            body = json.loads(live.body())
            self.assertEqual(body["tool"], "Bash")
            self.assertEqual(body["tool_input_partial"], '{"command": "echo \\"hi')
            self.assertIsNone(body["tool_started"])
            self.assertEqual(body["text"], "")
            live.fold(self.ev("content_block_stop"))
            body = json.loads(live.body())
            self.assertEqual(body["tool"], "Bash")
            self.assertIsInstance(body["tool_started"], float)
            live.fold({"type": "assistant"})
            self.assertEqual(json.loads(live.body())["tool"], "Bash")
            live.fold(self.ev("message_start"))
            body = json.loads(live.body())
            self.assertEqual((body["tool"], body["tool_input_partial"]), ("", ""))
            self.assertIsNone(body["tool_started"])


class PermitAnswerTest(unittest.TestCase):
    """answers/ is writable by any agent: it may deny, never allow a permission."""

    def test_allow_never_grants_a_permission(self) -> None:
        p = broker.Permit({"tool_name": "Bash", "input": {"command": "rm -rf x"}}, "manager")
        given = {"behavior": "allow", "updatedInput": {"command": "ls"}}
        self.assertEqual(p.custom(json.dumps(given))["behavior"], "deny")

    def test_deny_and_question_answers_still_work(self) -> None:
        p = broker.Permit({"tool_name": "Bash", "input": {}}, "manager")
        said = p.custom('{"behavior":"deny","message":"no"}')
        self.assertEqual(said, {"behavior": "deny", "message": "no"})
        q = broker.Permit({"tool_name": "AskUserQuestion", "input": {"questions": [1]}}, "manager")
        given = {"behavior": "allow", "updatedInput": {"answers": {"Q?": "A"}}}
        out = q.custom(json.dumps(given))
        self.assertEqual(out["updatedInput"], {"questions": [1], "answers": {"Q?": "A"}})


class AssistantMeterTest(unittest.TestCase):
    ASSISTANT = {"type": "assistant", "session_id": "s", "message": {"usage": {
        "input_tokens": 10, "cache_read_input_tokens": 600, "cache_creation_input_tokens": 90}}}

    def test_assistant_usage_sets_context(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            sample = Path(tmp) / "sample.json"
            script = Path(tmp) / "statusline.sh"
            script.write_text(f"cat > {sample}\n")
            with mock.patch.object(broker, "STATUSLINE", script):
                meter = broker.Meter()
                meter.see(self.ASSISTANT)
                self.assertEqual(meter.tokens, 700)
                result = {"type": "result", "session_id": "s", "modelUsage": {"m": {"contextWindow": 1000}}}
                meter.see(result)
            self.assertEqual(meter.percentage(), 70)
            used = json.loads(sample.read_text())["context_window"]["used_percentage"]
            self.assertEqual(used, 70)

    def test_a_rejected_rate_limit_alarms_once_per_reset(self) -> None:
        def event(status: str, reset: int) -> dict:
            return {"type": "rate_limit_event", "rate_limit_info": {
                "status": status, "rateLimitType": "seven_day", "resetsAt": reset}}

        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(broker, "SERVICES", Path(tmp)), \
                mock.patch.object(broker.subprocess, "run") as run:
            def alarms() -> list:
                return [c.args[0] for c in run.call_args_list if "usage-limit" in c.args[0]]

            meter = broker.Meter()
            meter.see(event("allowed_warning", 100))
            self.assertEqual(alarms(), [])
            meter.see(event("rejected", 100))
            broker.Meter().see(event("rejected", 100))
            self.assertEqual(len(alarms()), 1)
            self.assertEqual(alarms()[0][1:4], ["send", "manager", "usage-limit"])
            meter.see(event("rejected", 200))
            self.assertEqual(len(alarms()), 2)

    def test_nested_result_does_not_end_the_turn(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            session = broker.Session(Path(tmp), [])
            session.busy = True
            line = json.dumps({"type": "assistant", "message": {"content": [{"type": "result"}]}},
                              separators=(",", ":"))
            self.assertIn('"type":"result"', line)
            session.handle(line.encode() + b"\n")
            self.assertTrue(session.busy)
            self.assertFalse((Path(tmp) / "turns").exists())


if __name__ == "__main__":
    unittest.main()
