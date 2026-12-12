"""neomoon-ask-local against a tiny fake OpenAI-compatible server: an answer, the key header, the
refusals (undeclared, off, gaming, GPU busy, unreachable) and their exit codes."""

import isolate  # noqa: F401, I001
import fcntl
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

BIN = Path(__file__).resolve().parents[2] / "container/cmd/neomoon-ask-local"
SEEN = []


class Fake(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, obj):
        data = json.dumps(obj).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        SEEN.append((self.path, self.headers.get("Authorization"), None))
        if self.path == "/props":
            return self.reply({"model_path": "/m/qwen.gguf"})
        if self.path == "/slots":
            return self.reply([{"is_processing": False}, {"is_processing": True}])
        if self.path == "/metrics":
            data = b"# HELP x\nllamacpp:predicted_tokens_seconds 42.5\n"
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            return self.wfile.write(data)
        self.reply({"data": [{"id": "fake-model"}]})

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        SEEN.append((self.path, self.headers.get("Authorization"), body))
        self.reply({"choices": [{"message": {"content": "pong"}}]})


class AskLocal(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.srv = HTTPServer(("127.0.0.1", 0), Fake)
        cls.port = cls.srv.server_port
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()

    def setUp(self):
        SEEN.clear()
        self.tmp = Path(tempfile.mkdtemp(prefix="ask-local-"))
        self.svc = self.tmp / "services"
        (self.svc / "locks").mkdir(parents=True)
        self.cfg = self.tmp / "config.json"
        self.declare(model=None)

    def declare(self, **kw):
        local = {"endpoint": f"http://127.0.0.1:{self.port}/v1", "port": self.port, **kw}
        self.cfg.write_text(json.dumps({"local_model": {k: v for k, v in local.items() if v is not None}}))

    def run_ask(self, *args, stdin=None):
        env = dict(os.environ, NEOMOON_CONFIG=str(self.cfg), CLAUDE_SERVICES_DIR=str(self.svc),
                   NEOMOON_CONTAINERENV=str(self.tmp / "no-container"))
        return subprocess.run([sys.executable, "-I", str(BIN), *args], env=env, input=stdin,
                              capture_output=True, text=True, timeout=30)

    def test_answer_takes_first_model_and_stdin(self):
        r = self.run_ask("--system", "be brief", "--max-tokens", "7", stdin="ping")
        self.assertEqual((r.returncode, r.stdout.strip()), (0, "pong"), r.stderr)
        _, _, body = SEEN[-1]
        self.assertEqual(body["model"], "fake-model")
        self.assertEqual(body["max_tokens"], 7)
        self.assertEqual([m["role"] for m in body["messages"]], ["system", "user"])

    def test_json_and_key_file_header(self):
        key = self.tmp / "key"
        key.write_text("s3cret\n")
        self.declare(model="m1", key_file=str(key))
        r = self.run_ask("--json", "hi")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(json.loads(r.stdout)["choices"][0]["message"]["content"], "pong")
        self.assertEqual(SEEN[-1][1], "Bearer s3cret")
        self.assertEqual(SEEN[-1][2]["model"], "m1")
        self.assertNotIn("s3cret", r.stdout + r.stderr)

    def test_undeclared_and_off(self):
        self.cfg.write_text("{}")
        self.assertEqual(self.run_ask("hi").returncode, 3)
        self.declare()
        (self.svc / "local-model").mkdir()
        (self.svc / "local-model/off").touch()
        r = self.run_ask("hi")
        self.assertEqual(r.returncode, 3)
        self.assertEqual(len(r.stderr.strip().splitlines()), 1)
        self.assertEqual(SEEN, [])

    def test_gaming(self):
        (self.svc / "locks/gaming").touch()
        self.assertEqual(self.run_ask("hi").returncode, 4)
        (self.svc / "locks/gaming").unlink()
        (self.svc / "status").mkdir()
        (self.svc / "status/status.json").write_text('{"game":{"running":true}}')
        self.assertEqual(self.run_ask("hi").returncode, 4)
        self.assertEqual(SEEN, [])

    def test_gpu_busy_and_wait(self):
        fd = os.open(self.svc / "locks/gpu.lock", os.O_RDWR | os.O_CREAT)
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            t = time.monotonic()
            r = self.run_ask("--gpu-wait", "1", "hi")
            self.assertEqual(r.returncode, 5)
            self.assertGreaterEqual(time.monotonic() - t, 1)
            threading.Timer(0.8, os.close, [fd]).start()  # released while it waits
            r = self.run_ask("--gpu-wait", "10", "hi")
            self.assertEqual((r.returncode, r.stdout.strip()), (0, "pong"), r.stderr)
        finally:
            try:
                os.close(fd)
            except OSError:
                pass

    def test_unreachable(self):
        self.declare(port=1, endpoint="http://127.0.0.1:1/v1")
        self.assertEqual(self.run_ask("hi").returncode, 6)

    def test_status_file_for_the_board(self):
        state = self.svc / "local-model"
        self.assertEqual(self.run_ask("hi").returncode, 0)
        self.assertFalse((state / "caller.json").exists())  # the caller is cleared on exit
        state.mkdir(exist_ok=True)
        (state / "caller.json").write_text('{"role":"mechanic"}')
        self.assertEqual(self.run_ask("--status").returncode, 0)
        got = json.loads((state / "status.json").read_text())
        self.assertEqual((got["up"], got["busy"], got["model"], got["tps"], got["caller"]),
                         (True, True, "qwen.gguf", 42.5, "mechanic"))
        self.declare(port=1, endpoint="http://127.0.0.1:1/v1")
        self.run_ask("--status")
        self.assertEqual(json.loads((state / "status.json").read_text())["up"], False)
        (state / "off").touch()
        self.run_ask("--status")
        self.assertFalse((state / "status.json").exists())


if __name__ == "__main__":
    unittest.main()
