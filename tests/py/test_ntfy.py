"""The ntfy service against a fake ntfy server: publish, accept a valid reply, reject the rest."""

from loadbin import load
import json
import tempfile

import tmpsafe  # noqa: F401, I001
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ntfy = load("ntfy", Path(__file__).parents[2] / "container/services/ntfy/ntfy.py")

RID = "1795559057942126550-32781"


class Fake(BaseHTTPRequestHandler):
    log = []  # noqa: RUF012

    def handle_one(self):
        n = int(self.headers.get("Content-Length") or 0)
        Fake.log.append((self.command, self.path, dict(self.headers), self.rfile.read(n).decode()))
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"{}")

    do_POST = do_DELETE = handle_one

    def do_GET(self):
        Fake.log.append((self.command, self.path, dict(self.headers), ""))
        self.send_response(200)
        self.end_headers()
        self.wfile.write(Fake.poll)

    poll = b""

    def log_message(self, *a):
        pass


class NtfyTest(unittest.TestCase):
    def setUp(self):
        Fake.log = []
        self.srv = HTTPServer(("127.0.0.1", 0), Fake)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.tmp = Path(tempfile.mkdtemp())
        ntfy.APPROVE = self.tmp
        (self.tmp / "requests").mkdir()
        self.n = ntfy.Notifier(
            {"URL": f"http://127.0.0.1:{self.srv.server_port}", "TOPIC": "t"}, "main-tok", "reply-tok"
        )
        self.req(RID)

    def tearDown(self):
        self.srv.shutdown()

    def req(self, rid):
        body = {"id": rid, "tool": "Bash", "summary": "run it", "input": {"command": "ls\nrm x"}, "since": time.time()}
        (self.tmp / "requests" / f"{rid}.json").write_text(json.dumps(body))

    def reply(self, text, t=None):
        return {"event": "message", "id": text + str(len(Fake.log)), "time": t or int(time.time()), "message": text}

    def nonce(self):
        return self.n.sent[RID][0]

    def test_publish_once_with_actions(self):
        self.n.scan()
        self.n.scan()
        posts = [e for e in Fake.log if e[0] == "POST"]
        self.assertEqual(len(posts), 1)
        _, path, headers, body = posts[0]
        self.assertEqual(path, f"/t/{RID}")
        self.assertEqual(body, "ls\nrm x")
        acts = json.loads(headers["Actions"])
        self.assertEqual(acts[0]["url"], f"{self.n.base}/t-reply")
        self.assertEqual(acts[0]["body"], f"{RID} {self.nonce()} deny")
        self.assertEqual([a["label"] for a in acts], ["Deny", "Open"])
        self.assertEqual(acts[1]["action"], "view")
        self.assertEqual(acts[0]["headers"]["Authorization"], "Bearer reply-tok")

    def test_outbox_pushed_then_kept_in_sent(self):
        ntfy.SVC = self.tmp
        (self.tmp / "outbox").mkdir()
        (self.tmp / "outbox" / "a.json").write_text(json.dumps({"id": "a", "title": "x: 🔺", "body": "disk full"}))
        (self.tmp / "outbox" / "b.json").write_text("{")
        self.n.push_outbox()
        posts = [e for e in Fake.log if e[1] == "/t"]
        self.assertEqual([p[3] for p in posts], ["disk full"])
        self.assertTrue((self.tmp / "outbox" / "sent" / "a.json").exists())
        self.n.last_pub = 0
        self.n.push_outbox()
        self.assertTrue((self.tmp / "outbox" / "b.bad").exists())  # kept, not dropped

    def test_valid_reply_answers_once(self):
        self.n.scan()
        self.assertTrue(self.n.handle(self.reply(f"{RID} {self.nonce()} deny")))
        self.assertEqual((self.tmp / "answers" / RID).read_text(), "deny")
        self.assertIn('"via": "ntfy"', (self.tmp / "journal.jsonl").read_text())
        self.assertFalse(self.n.handle(self.reply(f"{RID} anything allow")))

    def test_poll_answers_and_advances_since(self):
        self.n.scan()
        msg = {"event": "message", "id": "m1", "time": int(time.time()), "message": f"{RID} {self.nonce()} deny"}
        Fake.poll = (json.dumps({"event": "open"}) + "\n" + json.dumps(msg) + "\n").encode()
        self.assertEqual(self.n.poll_replies(5), "m1")
        self.assertEqual((self.tmp / "answers" / RID).read_text(), "deny")
        self.assertTrue(any("poll=1&since=5" in e[1] for e in Fake.log if e[0] == "GET"))
        Fake.poll = b""

    def test_allow_reply_is_never_honoured(self):
        self.n.scan()
        self.assertFalse(self.n.handle(self.reply(f"{RID} {self.nonce()} allow")))
        self.assertFalse((self.tmp / "answers" / RID).exists())

    def test_rejections(self):
        self.n.scan()
        good = self.nonce()
        self.assertFalse(self.n.handle(self.reply(f"{RID} wrong allow")))
        self.assertFalse(self.n.handle(self.reply(f"1-2 {good} allow")))
        self.assertFalse(self.n.handle(self.reply(f"{RID} {good} allow", t=1)))
        self.assertFalse(self.n.handle(self.reply(f"{RID} {good} maybe")))
        self.assertFalse((self.tmp / "answers" / RID).exists())

    def test_answered_elsewhere_is_rejected_and_cleared(self):
        self.n.scan()
        good = self.nonce()
        (self.tmp / "answers").mkdir()
        (self.tmp / "answers" / RID).write_text("allow")
        self.assertFalse(self.n.handle(self.reply(f"{RID} {good} deny")))
        self.n.scan()
        self.assertEqual(Fake.log[-1][:2], ("DELETE", f"/t/{RID}"))


if __name__ == "__main__":
    unittest.main()
