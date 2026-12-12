"""A fake `homund` on PATH for the emit tests: it records each `events emit` call (argv, and stdin for
`emit -`) as one line in a log, and exits 1 instead when FAKE_HOMUND_FAIL is set."""

import json
import os
import shutil
import signal
import stat
import tempfile
import time
import unittest
from pathlib import Path

SCRIPT = """#!/bin/sh
[ -z "${FAKE_HOMUND_FAIL:-}" ] || exit 1
[ "$1 $2" = "events emit" ] || exit 2
shift 2
stdin=
[ "$1" = "-" ] && stdin=$(cat)
printf '%s\\t%s\\n' "$*" "$stdin" >>"$FAKE_HOMUND_LOG"
echo 1
"""


def children_of(path):
    """Pids of live processes started with the fake's log in `path` in their environment."""
    mark = f"FAKE_HOMUND_LOG={path}/".encode()
    pids = []
    for entry in Path("/proc").iterdir():
        if not entry.name.isdigit() or int(entry.name) == os.getpid():
            continue
        try:
            if mark in (entry / "environ").read_bytes():
                pids.append(int(entry.name))
        except OSError:
            continue
    return pids


def reap_children(path, wait=5.0):
    """Wait for the backgrounded emits of a test to exit, then kill what is left (a slow fake)."""
    end = time.time() + wait
    while children_of(path) and time.time() < end:
        time.sleep(0.05)
    for pid in children_of(path):
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
    end = time.time() + 2
    while children_of(path) and time.time() < end:
        time.sleep(0.05)


def rmtree_settled(path, tries=20):
    """Remove a temp dir a background child may still be writing into: wait for the children,
    retry, then ignore errors."""
    reap_children(path)
    for _ in range(tries):
        try:
            shutil.rmtree(path)
            return
        except FileNotFoundError:
            return
        except OSError:
            time.sleep(0.1)
    shutil.rmtree(path, ignore_errors=True)


class FakeHomund(unittest.TestCase):
    """Sets self.fake (the dir on PATH), self.calls() and self.emit_env."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(rmtree_settled, self.tmp)
        self.fake = self.tmp / "fakebin"
        self.fake.mkdir()
        exe = self.fake / "homund"
        exe.write_text(SCRIPT)
        exe.chmod(exe.stat().st_mode | stat.S_IEXEC)
        self.log = self.tmp / "emit.log"
        self.fail_log = self.tmp / "emit-failed.log"
        self.emit_env = {
            "PATH": f"{self.fake}:{os.environ['PATH']}",
            "FAKE_HOMUND_LOG": str(self.log),
            "HOMUN_EMIT_LOG": str(self.fail_log),
        }

    def calls(self, want=1, wait=5.0):
        """The recorded events as dicts {src, kind, key, data}, after waiting for `want` of them
        (an emit runs in the background)."""
        end = time.time() + wait
        while time.time() < end:
            lines = self.log.read_text().splitlines() if self.log.exists() else []
            if len(lines) >= want:
                break
            time.sleep(0.05)
        out = []
        for line in lines:
            argv, _, stdin = line.partition("\t")
            if stdin:
                out.append(json.loads(stdin))
                continue
            words = argv.split(" ", 3)
            out.append(
                {
                    "src": words[0],
                    "kind": words[1],
                    "key": words[2],
                    "data": json.loads(words[3]) if len(words) > 3 else None,
                }
            )
        return out

    def wait_for(self, path, wait=10.0):
        """Wait until `path` exists (a background child writes it); fails the test at the deadline."""
        end = time.time() + wait
        while not path.exists() and time.time() < end:
            time.sleep(0.05)
        self.assertTrue(path.exists(), f"{path} never appeared")

    def settle(self, seconds=0.5):
        time.sleep(seconds)
