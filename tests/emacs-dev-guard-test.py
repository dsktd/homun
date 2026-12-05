"""The Emacs MCP server's dev-slot guard (dev_refusal): a dev call reaches only the other slot."""

import importlib.util
import json
import os
import sys
import tempfile

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("emacs_server", os.path.join(HERE, "container/channels/homun/servers/emacs.py"))
emacs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(emacs)


def tree(active, dev, slots):
    root = tempfile.mkdtemp()
    services, bus = os.path.join(root, "services"), os.path.join(root, "bus")
    for d in ("claude-neomacs", "claude-neomacs-b", "emacs"):
        os.makedirs(os.path.join(services, d))
        open(os.path.join(services, d, "socket"), "w").close()
    os.makedirs(os.path.join(services, "editor"))
    os.makedirs(bus)
    os.symlink(f"../{active}", os.path.join(services, "editor", "active"))
    if dev:
        os.symlink(f"../{dev}", os.path.join(services, "editor", "dev"))
    for daemon, slot in slots.items():
        with open(os.path.join(bus, f"registry-{daemon}.json"), "w") as f:
            json.dump({"daemon": daemon, "slot": slot}, f)
    return services, bus


def check(label, got, prefix):
    if (got or "").startswith(prefix) if prefix else got is None:
        return
    sys.exit(f"FAIL {label}: {got!r}")


check("a active, b dev", emacs.dev_refusal(*tree("claude-neomacs", "claude-neomacs-b", {"neomacs": "a", "b": "b"})), None)
check("b active, a dev", emacs.dev_refusal(*tree("claude-neomacs-b", "claude-neomacs", {"neomacs": "a", "b": "b"})), None)
check("same", emacs.dev_refusal(*tree("claude-neomacs", "claude-neomacs", {"neomacs": "a"})), "refused:")
check("gnu dev", emacs.dev_refusal(*tree("claude-neomacs", "emacs", {"gnu": ""})), "refused:")
check("no link", emacs.dev_refusal(*tree("claude-neomacs", None, {})), "refused:")
check("claims a", emacs.dev_refusal(*tree("claude-neomacs", "claude-neomacs-b", {"b": "a"})), "refused:")
check("old daemon", emacs.dev_refusal(*tree("claude-neomacs", "claude-neomacs-b", {"b": None})), "refused:")
check("down", emacs.dev_refusal(*tree("claude-neomacs", "claude-neomacs-b", {"neomacs": "a"})), "noserver: dev slot not running")
s, b = tree("claude-neomacs", "claude-neomacs-b", {"b": "b"})
os.remove(os.path.join(s, "claude-neomacs-b", "socket"))
os.symlink(os.path.join(s, "claude-neomacs", "socket"), os.path.join(s, "claude-neomacs-b", "socket"))
check("shared socket", emacs.dev_refusal(s, b), "refused:")
print("ok")
