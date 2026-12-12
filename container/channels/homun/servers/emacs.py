#!/usr/bin/env python3
"""Emacs MCP server (stdio): each entry of Neomoon's Emacs API as a typed tool.

Nothing is defined here: the tools are generated from the registry of
container/emacs/neomoon-api.el (`api schema`), and a call is forwarded as the entry and its
`key value` words, so no text a caller passes is evaluated as Lisp. A call goes to the
primary daemon (`neom editor use`, ~/claude/.services/editor/use), never another one
that happens to run, or to the other Neomacs slot, the dev slot (agents by default; NEOMOON_EMACS_TARGET=live|dev
overrides), through `homund rpc call` (the bus; its emacsclient fallback and the
fallback.jsonl note are there, nowhere else). Raw eval is not a tool.

COCKPIT_OBJECTS (space separated) narrows the tools to those objects; default all.
"""

import json
import os
import re
import subprocess
import sys
import time

SERVICE = os.path.expanduser("~/claude/.services/emacs")
CACHE = os.path.join(SERVICE, "api-schema.json")
TIMEOUT = 20
HIDDEN = ("api list", "api schema")
JSON_TYPES = {"int": "integer", "bool": "boolean"}
SYMBOL = "^[a-z][a-z0-9-]*$"
ROLE = os.environ.get("NEOMOON_ROLE") or os.environ.get("HOMUN_ROLE") or os.environ.get("CLAUDE_ROLE") or "manager"
INSTRUCTIONS = (
    "Typed calls into Neomoon's Emacs daemon, one tool per entry of its API registry "
    "(the same entries as the homun-emacs command). Prefer these over emacsclient --eval."
)


SLOTS = {"claude-neomacs": "a", "claude-neomacs-b": "b"}


def slot_target(slot, services=None):
    """"dev" or "live" for the slot a or b, by which one editor/dev and editor/active name; None for
    a slot that is neither."""
    services = services or os.path.expanduser("~/claude/.services")
    names = {}
    for link, target in (("dev", "dev"), ("active", "live")):
        path = os.path.join(services, "editor", link)
        if os.path.islink(path):
            names[SLOTS.get(os.path.basename(os.path.realpath(path)))] = target
    return names.get(slot)


def staged(slot=None):
    """True when calls go to the dev slot (the rpc call resolves the same way: a SLOT, a or b, or the
    NEOMOON_EMACS_SLOT env, wins; else the NEOMOON_EMACS_TARGET env, else dev for an agent a session
    started, else live). The emacsclient fallback below reaches the active daemon only, so a dev call
    never uses it."""
    slot = slot or os.environ.get("NEOMOON_EMACS_SLOT")
    if slot in ("a", "b"):
        return slot_target(slot) == "dev"
    target = os.environ.get("NEOMOON_EMACS_TARGET")
    return target == "dev" or (not target and bool(os.environ.get("CLAUDE_CODE_CHILD_SESSION")))


def dev_refusal(services=None, bus=None):
    """Why a dev call must not be sent, or None. The same checks as `dev_guard` of the rpc router, here
    too because the router is pinned on the host and an older one sends a dev call to live: editor/dev
    and editor/active name different Neomacs directories and sockets, and the dev daemon's
    registry reports a slot other than the active one."""
    services = services or os.path.expanduser("~/claude/.services")
    bus = bus or os.path.join(os.environ.get("NEOMOON_BUS_DIR") or os.path.join(services, "bus"), "editor", "rpc")
    names = {"claude-neomacs": ("neomacs", "a"), "claude-neomacs-b": ("b", "b")}
    dirs = {}
    for link in ("dev", "active"):
        path = os.path.join(services, "editor", link)
        if not os.path.islink(path):
            return f"refused: dev call blocked, no link {path} (neom editor use writes it); nothing sent"
        dirs[link] = os.path.realpath(path)
    dev, active = dirs["dev"], dirs["active"]
    if dev == active or os.path.basename(dev) not in names:
        return f"refused: dev call blocked, editor/dev is {dev}, active {active}; nothing sent"
    daemon, slot = names[os.path.basename(dev)]
    socket = os.path.join(dev, "socket")
    if not os.path.exists(socket):
        return f"noserver: dev slot not running (no socket); start its service: claude-services start {os.path.basename(dev)} in the editor container"
    if os.path.realpath(socket) == os.path.realpath(os.path.join(active, "socket")):
        return "refused: dev call blocked, the dev socket is the active one's; nothing sent"
    try:
        with open(os.path.join(bus, f"registry-{daemon}.json")) as f:
            reported = json.load(f).get("slot")
    except (OSError, ValueError):
        return f"noserver: dev slot not running (not serving the bus); start its service: claude-services start {os.path.basename(dev)} in the editor container"
    active_slot = names.get(os.path.basename(active), ("gnu", ""))[1]
    if reported != slot or reported == active_slot:
        return f"refused: dev call blocked, the dev daemon reports slot {reported!r}, the active slot is {active_slot!r}; nothing sent"
    return None


class Daemon:
    """The primary Neomoon daemon, reached through `homund rpc call` (which owns the fallback)."""

    def call(self, words, slot=None):
        """(ok, body) of one registry call, to SLOT (a or b) when given."""
        slot = slot or os.environ.get("NEOMOON_EMACS_SLOT")
        if slot in ("a", "b") and slot_target(slot) is None:
            return False, f"refused: slot {slot} is neither the active nor the dev slot; nothing sent"
        if staged(slot):
            why = dev_refusal()
            if why:
                return False, why
        try:
            p = subprocess.run(
                ["homund", "rpc", "call"] + words,
                capture_output=True,
                timeout=TIMEOUT + 10,
                env=dict(os.environ, NEOMOON_EVAL_KIND="emacs-mcp", HOMUN_EVAL_KIND="emacs-mcp",
                         **({"NEOMOON_EMACS_TARGET": "dev" if staged(slot) else "live"} if slot else {})),
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as e:
            return False, f"timeout: homund rpc call: {e}"
        if p.returncode == 0:
            return True, p.stdout.decode(errors="replace").removesuffix("\n")
        why = p.stderr.decode(errors="replace").strip()
        if "not serving" in why and not staged(slot):
            # A homund older than its own fallback: do what the new one does
            self.note_fallback(why)
            return self.eval(words)
        return False, why

    @staticmethod
    def note_fallback(why):
        """One line in fallback.jsonl, beside the bus registry, which the doctor reads."""
        bus = os.environ.get("NEOMOON_BUS_DIR") or os.environ.get("HOMUN_BUS_DIR") or os.path.expanduser("~/claude/.services/bus")
        folder = os.path.join(bus, "editor", "rpc")
        try:
            os.makedirs(folder, exist_ok=True)
            with open(os.path.join(folder, "fallback.jsonl"), "a") as f:
                f.write(json.dumps({"ts": int(time.time()), "client": "emacs-mcp", "why": why[:200]}) + "\n")
        except OSError:
            pass

    def eval(self, words):
        """(ok, body) of the call as `(homun-rpc)` through emacsclient to the primary's socket."""
        services = os.path.expanduser("~/claude/.services")
        active = os.path.join(services, "editor", "active")
        if os.path.islink(active):
            # The active daemon's service directory (container/editor-socket keeps the link)
            socket = os.path.join(os.path.realpath(active), "socket")
        else:
            try:
                with open(os.path.join(services, "editor", "use")) as f:
                    gnu = f.read().strip() == "gnu"
            except OSError:
                gnu = False
            socket = os.path.join(services, "emacs/socket" if gnu else "claude-neomacs/socket")
        if not os.path.exists(socket):
            return False, f"noserver: the primary daemon serves neither the bus nor {socket}"
        wrapper = os.environ.get("NEOMOON_EVAL_WRAPPER") or os.environ.get("HOMUN_EVAL_WRAPPER") or "/opt/homun/homun-eval"
        cmd = ["python3", "-I", wrapper] if os.path.exists(wrapper) else ["emacsclient"]
        cmd += ["-s", socket, "--eval", "(homun-rpc)"]
        if any(w.startswith("-") for w in words):
            cmd.append("--")
        try:
            p = subprocess.run(
                cmd + words,
                capture_output=True,
                timeout=TIMEOUT,
                env=dict(os.environ, NEOMOON_EVAL_KIND="emacs-mcp", HOMUN_EVAL_KIND="emacs-mcp"),
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as e:
            return False, f"noserver: emacsclient failed: {e}"
        text = p.stdout.decode(errors="replace").strip()
        if p.returncode != 0 or not (len(text) >= 2 and text[0] == text[-1] == '"'):
            return False, "noserver: emacsclient failed: " + (p.stderr.decode(errors="replace").strip() or text)
        text = re.sub(
            r"\\(.)",
            lambda m: {"n": "\n", "t": "\t", "f": "\x0c", "e": "\x1b"}.get(m[1], m[1]),
            text[1:-1],
        )
        head, _, body = text.partition("\n")
        if head == "ok":
            return True, body
        return False, f"{head[4:] or head}: {body}"


class Tool:
    """One registry entry as an MCP tool."""

    def __init__(self, entry):
        self.entry = entry["name"]
        self.name = re.sub(r"[^a-z0-9]+", "_", self.entry)
        self.doc = entry["doc"]
        self.args = entry.get("args", [])
        self.caller = entry.get("caller", False)

    def described(self):
        required = [a["key"] for a in self.args if a.get("required")]
        schema = {
            "type": "object",
            "properties": {a["key"]: self.property(a) for a in self.args},
            "additionalProperties": False,
        }
        if required:
            schema["required"] = required
        schema["properties"]["neomacs_slot"] = {"type": "string", "enum": ["a", "b"],
                                        "description": "the Neomacs slot to ask (default: the usual one)"}
        return {"name": self.name, "description": self.doc, "inputSchema": schema}

    @staticmethod
    def property(arg):
        kind = arg["type"]
        if kind == "json":
            return {"description": "a JSON value (object or array)"}
        out = {"type": JSON_TYPES.get(kind, "string")}
        if kind == "enum":
            out["enum"] = arg["choices"]
        if kind == "symbol":
            out["pattern"] = SYMBOL
        if kind == "data":
            out["description"] = "Lisp data as text, e.g. (:value 1.0) or t"
        if "max" in arg:
            out["maximum"] = arg["max"]
        if "default" in arg:
            out["default"] = arg["default"]
        return out

    def words(self, given):
        """The call as words; raises ValueError on a value the wire cannot carry."""
        words = self.entry.split(" ")
        given = {k: v for k, v in given.items() if k != "neomacs_slot"}
        if "caller" in given:
            raise ValueError("caller: filled in by the server")
        for key, value in given.items():
            if value is None:
                continue
            if isinstance(value, (dict, list)):
                value = json.dumps(value)
            elif isinstance(value, bool):
                value = "yes" if value else "no"
            elif isinstance(value, float) and value.is_integer():
                value = int(value)
            if str(value) == "":
                raise ValueError(f"{key}: empty value")
            words += [key, str(value)]
        if self.caller:
            words += ["caller", ROLE]
        return words


class Registry:
    """The daemon's entries as tools; the last good list is kept for when it is down."""

    def __init__(self, daemon, objects):
        self.daemon = daemon
        self.objects = objects
        self.tools = {}

    def load(self):
        ok, body = self.daemon.call(["api", "schema"])
        try:
            if ok:
                entries = json.loads(body)
                self.keep(body)
            else:
                with open(CACHE) as f:
                    entries = json.load(f)
        except (OSError, ValueError):
            entries = []
        tools = [Tool(e) for e in entries if e["name"] not in HIDDEN]
        if self.objects:
            tools = [t for t in tools if t.entry.split(" ")[0] in self.objects]
        self.tools = {t.name: t for t in tools}
        return tools

    @staticmethod
    def keep(body):
        try:
            with open(CACHE + ".tmp", "w") as f:
                f.write(body)
            os.replace(CACHE + ".tmp", CACHE)
        except OSError:
            pass

    def call(self, name, given):
        """(ok, text) of the tool NAME called with the arguments GIVEN."""
        tool = self.tools.get(name) or {t.name: t for t in self.load()}.get(name)
        if tool is None:
            return False, f"no tool {name}"
        try:
            return self.daemon.call(tool.words(given), given.get("neomacs_slot"))
        except ValueError as e:
            return False, f"invalid: {e}"


class Server:
    """JSON-RPC over stdio, one message per line: initialize, ping, tools/list, tools/call."""

    def __init__(self, registry):
        self.registry = registry

    def result(self, method, params):
        if method == "initialize":
            return {
                "protocolVersion": params.get("protocolVersion", "2024-11-05"),
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "emacs", "version": "1"},
                "instructions": INSTRUCTIONS,
            }
        if method == "ping":
            return {}
        if method == "tools/list":
            return {"tools": [t.described() for t in self.registry.load()]}
        if method == "tools/call":
            ok, text = self.registry.call(
                params.get("name"), params.get("arguments") or {}
            )
            return {"content": [{"type": "text", "text": text}], "isError": not ok}
        return None

    def reply(self, message):
        """The answer to one message, or None for a notification."""
        if "id" not in message:
            return None
        answer = {"jsonrpc": "2.0", "id": message["id"]}
        result = self.result(message.get("method"), message.get("params") or {})
        if result is None:
            answer["error"] = {
                "code": -32601,
                "message": f"no method {message.get('method')}",
            }
        else:
            answer["result"] = result
        return answer

    def serve(self, lines, out):
        for line in lines:
            try:
                message = json.loads(line)
            except ValueError:
                continue
            answer = self.reply(message) if isinstance(message, dict) else None
            if answer is not None:
                out.write(json.dumps(answer) + "\n")
                out.flush()


if __name__ == "__main__" and sys.argv[1:] == ["dev-check"]:
    # For bin/neom-emacs: exit 1 with the reason when a dev call must not be sent
    refusal = dev_refusal()
    if refusal:
        sys.exit(refusal)
elif __name__ == "__main__":
    Server(Registry(Daemon(), os.environ.get("COCKPIT_OBJECTS", "").split())).serve(
        sys.stdin, sys.stdout
    )
