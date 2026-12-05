"""haiku: one short Claude Haiku call for Neomoon, made with this container's Claude sign-in.

Neomoon's container has no Claude sign-in, so this runs in the manager's container and the
Neomoon (and the Neomoon gateway, for a phone) asks it over the Unix socket HAIKU_DIR/sock,
HTTP, one request:

    POST /   {"kind": "actions"|"complete"|"explain", "prompt": "...", "system": "...",
              "max_tokens": 1..400}          (system and max_tokens optional; body at most 8 KB)
    200      {"text": "...", "latency_ms": n}
    4xx/5xx  {"error": "one printable line"}

Nothing else is answered: another method, path, key or type is refused, as is a request past
HAIKU_RATE (default 30) a minute. The model is fixed.

The call is made by Claude Code (`claude -p`, HAIKU_CLAUDE names the program), so with the
sign-in of this container and nothing of it in here. A process takes about half a second to
start and the turns of one process share their context, so HAIKU_POOL (default 1) processes
are started ahead, each answers one request and ends, and its replacement starts at once: no
request sees another's text. They run without tools, customizations or a stored session, in
the empty directory HAIKU_DIR/empty, and Neomoon's hooks skip them (NEOMOON_ASK); the request goes in on stdin, never in the
arguments. The request's `system` leads the user turn as an <instructions> block. The model
thinks before it answers and Claude Code caps thinking and answer together (CLI_TOKENS), so
`max_tokens` is exact only on the API path; an answer cut at the cap is returned as far as
it got. A process that has not answered in HAIKU_TIMEOUT (default 20) seconds is killed.

The Messages API with the key of HAIKU_KEY_FILE (~/.config/anthropic/api.key) is the fallback,
tried only when Claude Code failed, the file is there and the API has not refused that very
key. The key is read at each such call and goes only into the x-api-key header: never into a
reply, the log or the environment. Of either answer only the text leaves; of an error only
its status and type.

Every container of the user shares ~/claude and the uid, so any role can ask: the limits above
are what a caller gets. The log has one line per request: kind, sizes, status, milliseconds
and who answered (cli or api); never a prompt or a reply. HAIKU_API overrides the API's
address (tests).
"""

import collections
import http.client
import json
import os
import socketserver
import subprocess
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler
from pathlib import Path

DIR = Path(os.environ.get("HAIKU_DIR") or Path(__file__).resolve().parent)
KEY_FILE = Path(os.environ.get("HAIKU_KEY_FILE") or Path.home() / ".config/anthropic/api.key")
API = os.environ.get("HAIKU_API", "https://api.anthropic.com")
RATE = int(os.environ.get("HAIKU_RATE", "30"))
CLAUDE = os.environ.get("HAIKU_CLAUDE", "claude")
POOL = int(os.environ.get("HAIKU_POOL", "1"))
TIMEOUT = float(os.environ.get("HAIKU_TIMEOUT", "20"))  # seconds Claude Code has for one answer
CLI_TOKENS = 1000  # thinking and answer together
CLI_SYSTEM = (
    "You answer one short request from a text editor. When the message opens with an "
    "<instructions> block, follow it exactly. Give the answer only: no preamble, no questions."
)
SPARE_AGE = 1800  # seconds a waiting process is kept before a new one replaces it
MODEL = "claude-haiku-5-5"
KINDS = ("actions", "complete", "explain")
MAX_BODY = 8192
MAX_TOKENS = 400
FIELDS = {"kind", "system", "prompt", "max_tokens"}


class Reject(Exception):
    def __init__(self, status, reason):
        super().__init__(reason)
        self.status, self.reason = status, reason


def validate(raw):
    """The request in the bytes RAW as (kind, system, prompt, max_tokens), or Reject."""
    if len(raw) > MAX_BODY:
        raise Reject(413, f"request over {MAX_BODY} bytes")
    try:
        req = json.loads(raw)
    except ValueError:  # bad JSON, or not UTF-8
        raise Reject(400, "request is not JSON") from None
    if not isinstance(req, dict):
        raise Reject(400, "request is not an object")
    if extra := sorted(set(req) - FIELDS):
        raise Reject(400, f"unknown field {extra[0]!r:.40}")
    kind, prompt, system = req.get("kind"), req.get("prompt"), req.get("system", "")
    tokens = req.get("max_tokens", MAX_TOKENS)
    if not isinstance(kind, str) or kind not in KINDS:
        raise Reject(400, "kind is actions, complete or explain")
    if not isinstance(prompt, str) or not prompt.strip():
        raise Reject(400, "prompt is a non-empty string")
    if not isinstance(system, str):
        raise Reject(400, "system is a string")
    if type(tokens) is not int or not 1 <= tokens <= MAX_TOKENS:
        raise Reject(400, f"max_tokens is 1 to {MAX_TOKENS}")
    return kind, system, prompt, tokens


class Rate:
    """At most LIMIT calls in any PER seconds."""

    def __init__(self, limit, per=60.0, now=time.monotonic):
        self.limit, self.per, self.now = limit, per, now
        self.lock = threading.Lock()
        self.times = collections.deque()

    def take(self):
        with self.lock:
            t = self.now()
            while self.times and t - self.times[0] >= self.per:
                self.times.popleft()
            if len(self.times) >= self.limit:
                return False
            self.times.append(t)
            return True


class Upstream:
    """The Messages API behind kept connections: a call takes an idle one or opens one."""

    KEEP = 4

    def __init__(self, url, timeout=20):
        u = urllib.parse.urlsplit(url)
        self.cls = http.client.HTTPSConnection if u.scheme == "https" else http.client.HTTPConnection
        self.host, self.port, self.timeout = u.hostname, u.port, timeout
        self.lock = threading.Lock()
        self.idle = []

    def post(self, body, key):
        """POST BODY (bytes) as KEY; the answer's (status, bytes)."""
        headers = {"x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json"}
        with self.lock:
            conn = self.idle.pop() if self.idle else None
        kept = conn is not None
        while True:
            conn = conn or self.cls(self.host, self.port, timeout=self.timeout)
            try:
                conn.request("POST", "/v1/messages", body, headers)
                resp = conn.getresponse()
                data = resp.read()
            except (http.client.HTTPException, OSError) as err:
                conn.close()
                # a kept connection the API closed meanwhile: once more on a new one
                if not kept or isinstance(err, TimeoutError):
                    raise
                conn, kept = None, False
                continue
            with self.lock:
                if resp.will_close or len(self.idle) >= self.KEEP:
                    conn.close()
                else:
                    self.idle.append(conn)
            return resp.status, data


def line(text):
    """TEXT as one printable line of at most 200 characters."""
    return "".join(c for c in str(text) if c.isprintable()).strip()[:200]


class Cli:
    """Claude Code processes started ahead: each answers one request and ends."""

    def __init__(self, program, size, timeout, cwd):
        self.program, self.size, self.timeout, self.cwd = program, size, timeout, cwd
        cwd.mkdir(exist_ok=True)
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("ANTHROPIC_")}
        self.env |= {"NEOMOON_ASK": "1", "HOMUN_ASK": "1","CLAUDE_CODE_MAX_OUTPUT_TOKENS": str(CLI_TOKENS)}
        self.lock = threading.Lock()
        self.spare = collections.deque()  # (process, started), oldest first
        self.renew()

    def spawn(self):
        """A new process waiting for its one request on stdin, or None."""
        argv = [self.program, "-p", "--model", MODEL, "--tools", "", "--system-prompt", CLI_SYSTEM]
        argv += ["--no-session-persistence", "--safe-mode", "--strict-mcp-config", "--disable-slash-commands"]
        argv += ["--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
        try:
            return subprocess.Popen(
                argv, cwd=self.cwd, env=self.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL
            )
        except OSError:
            return None

    def renew(self):
        """Drop the waiting processes that ended or grew old, and start what is missing."""
        with self.lock:
            now = time.monotonic()
            for proc, born in list(self.spare):
                if proc.poll() is not None or now - born > SPARE_AGE:
                    self.spare.remove((proc, born))
                    end(proc)
            while len(self.spare) < self.size and (proc := self.spawn()):
                self.spare.append((proc, now))

    def take(self):
        """A process for one request: a waiting one when there is one, else a new one."""
        with self.lock:
            proc = None
            while self.spare and proc is None:
                proc, _ = self.spare.popleft()
                if proc.poll() is not None:
                    proc = end(proc)
        self.renew()
        return proc or self.spawn()

    def ask(self, system, prompt):
        """The model's text for PROMPT under SYSTEM, or Reject."""
        proc = self.take()
        if proc is None:
            raise Reject(503, "Claude Code cannot be started here")
        text = f"<instructions>\n{system}\n</instructions>\n\n{prompt}" if system else prompt
        turn = {"type": "user", "message": {"role": "user", "content": text}}
        late = threading.Event()
        timer = threading.Timer(self.timeout, lambda: (late.set(), proc.kill()))
        timer.start()
        said, result = [], None
        try:
            proc.stdin.write(json.dumps(turn).encode() + b"\n")
            proc.stdin.flush()
            for raw in proc.stdout:
                try:
                    event = json.loads(raw)
                except ValueError:
                    continue
                if not isinstance(event, dict):
                    continue
                message = event.get("message")
                message = message if isinstance(message, dict) else {}
                if event.get("type") == "assistant" and message.get("model") != "<synthetic>":
                    blocks = message.get("content")
                    said += [b.get("text", "") for b in blocks or [] if isinstance(b, dict) and b.get("type") == "text"]
                elif event.get("type") == "user":  # Claude Code's own turn: the answer hit the cap
                    break
                elif event.get("type") == "result":
                    result = event
                    break
        except OSError:
            pass
        finally:
            timer.cancel()
            end(proc)
        if late.is_set():
            raise Reject(504, f"Claude Code gave no answer in {self.timeout:g} s")
        if result is None and said:
            return "".join(said)
        if result is None or result.get("is_error") or not isinstance(result.get("result"), str):
            status = result.get("api_error_status") if result else None
            raise Reject(502, line(f"Claude Code gave an error {status if type(status) is int else ''}"))
        if not result["result"]:
            raise Reject(502, "Claude Code gave no text")
        return result["result"]


def end(proc):
    """Kill and reap the process PROC and close its pipes."""
    proc.kill()
    proc.wait()
    for pipe in (proc.stdin, proc.stdout):
        try:
            pipe.close()
        except OSError:  # what could not be written to it any more
            pass


class Key:
    """The API key file, less a key the API refused: that one is not sent again."""

    def __init__(self, path):
        self.path, self.refused = path, None

    def stamp(self):
        try:
            st = self.path.stat()
        except OSError:
            return None
        return st.st_mtime_ns, st.st_size

    def read(self):
        """The key, or an empty string when there is none worth sending."""
        stamp = self.stamp()
        if stamp is None or stamp == self.refused:
            return ""
        try:
            return self.path.read_text().strip()
        except OSError:
            return ""

    def refuse(self):
        self.refused = self.stamp()


def ask(server, system, prompt, tokens):
    """The model's text for PROMPT under SYSTEM and who gave it (cli or api), or Reject."""
    try:
        return server.cli.ask(system, prompt), "cli"
    except Reject as no:
        if no.status == 504:  # the caller has waited long enough
            raise
        try:
            return ask_api(server.upstream, server.key, system, prompt, tokens), "api"
        except Reject:
            raise no from None


def ask_api(upstream, keys, system, prompt, tokens):
    """The Messages API's text for PROMPT under SYSTEM, or Reject."""
    key = keys.read()
    if not key:
        raise Reject(503, "no API key here")
    payload = {"model": MODEL, "max_tokens": tokens, "messages": [{"role": "user", "content": prompt}]}
    if system:
        payload["system"] = system
    try:
        status, data = upstream.post(json.dumps(payload).encode(), key)
    except (http.client.HTTPException, OSError) as err:
        raise Reject(502, f"the API cannot be reached ({type(err).__name__})") from None
    finally:
        del key
    try:
        answer = json.loads(data)
    except ValueError:
        answer = {}
    if not isinstance(answer, dict):
        answer = {}
    if status in (401, 403):
        keys.refuse()
    if status != 200:
        error = answer.get("error")
        kind = error.get("type", "") if isinstance(error, dict) else ""
        raise Reject(502, line(f"the API answered {status} {kind}"))
    content = answer.get("content")
    blocks = content if isinstance(content, list) else []
    text = "".join(b.get("text", "") for b in blocks if isinstance(b, dict) and b.get("type") == "text")
    if not text:
        raise Reject(502, "the API gave no text")
    return text


class Handler(BaseHTTPRequestHandler):
    timeout = 10  # a caller that sends nothing
    server_version = "haiku"
    sys_version = ""

    def log_message(self, *_):
        pass

    def address_string(self):
        return "unix"

    def answer(self, status, body):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        t0 = time.monotonic()
        kind, size, status, by = "-", 0, 200, "-"
        try:
            if self.path != "/":
                raise Reject(404, "the one endpoint is POST /")
            try:
                size = int(self.headers.get("Content-Length", ""))
            except ValueError:
                raise Reject(411, "Content-Length is needed") from None
            if not 0 <= size <= MAX_BODY:
                raise Reject(413, f"request over {MAX_BODY} bytes")
            kind, system, prompt, tokens = validate(self.rfile.read(size))
            if not self.server.rate.take():
                raise Reject(429, f"over {self.server.rate.limit} requests a minute")
            text, by = ask(self.server, system, prompt, tokens)
            ms = round((time.monotonic() - t0) * 1000)
            self.answer(200, {"text": text, "latency_ms": ms})
        except Reject as no:
            status = no.status
            self.close_connection = True
            self.answer(status, {"error": no.reason})
        finally:
            print(f"{kind} {size}b {status} {round((time.monotonic() - t0) * 1000)}ms {by}", flush=True)


class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

    def __init__(self, path, cli, upstream, key, rate):
        self.cli, self.upstream, self.key, self.rate = cli, upstream, key, rate
        super().__init__(path, Handler)


def keep(cli):
    """Every minute, have CLI replace its waiting processes that ended or grew old."""
    while True:
        time.sleep(60)
        cli.renew()


def main():
    sock = DIR / "sock"
    sock.unlink(missing_ok=True)
    cli = Cli(CLAUDE, POOL, TIMEOUT, DIR / "empty")
    old = os.umask(0o177)
    try:
        server = Server(str(sock), cli, Upstream(API), Key(KEY_FILE), Rate(RATE))
    finally:
        os.umask(old)
    threading.Thread(target=keep, args=(cli,), daemon=True).start()
    print(f"haiku: listening on {sock}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
