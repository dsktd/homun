"""container/cmd/neomoon-track: the per-tool progress parsers on lines of each tool, and whole runs
against a fake daemon that logs its argv: the task of a long command, none for a short one, the
exit code, the log and a terminal."""

import isolate  # noqa: F401, I001
import loadbin
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "container" / "cmd" / "neomoon-track"
FAKE = """#!/bin/sh
printf '%s\\n' "$*" >>"$FAKE_LOG"
"""


def load():
    module = loadbin.load("neomoon_track", SCRIPT)
    return module


track = load()


def read(*lines):
    out = track.Output()
    out.feed("\n".join(lines).encode() + b"\n")
    return out


class Parsers(unittest.TestCase):
    def test_cargo_bar_and_crate(self):
        out = read("   Compiling libc v0.2.1", "    Building [=====>      ] 12/345: syn, serde(build)")
        self.assertEqual(out.progress, {"done": 12, "total": 345, "current": "syn"})
        out.feed(b"   Compiling serde v1.0.0\n")
        self.assertEqual(out.progress, {"done": 12, "total": 345, "current": "serde"})
        self.assertEqual(out.last, "Compiling serde v1.0.0")

    def test_cargo_without_a_bar_has_no_progress(self):
        self.assertIsNone(read("   Compiling libc v0.2.1", "    Finished dev profile").progress)

    def test_nix_bar(self):
        self.assertEqual(read("[1 copied, 3/10 built, 2.1 MiB DL] building foo").progress, {"done": 3, "total": 10})

    def test_nix_plain_log_counts_derivations(self):
        drv = "building '/nix/store/" + "a" * 32 + "-{}.drv'..."
        out = read("these 3 derivations will be built:", drv.format("one-1.0"))
        self.assertEqual(out.progress, {"done": 0, "total": 3, "current": "one-1.0"})
        out.feed((drv.format("two") + "\n" + drv.format("three") + "\n").encode())
        self.assertEqual(out.progress, {"done": 2, "total": 3, "current": "three"})

    def test_cargo_test(self):
        out = read("running 3 tests", "test a::one ... ok", "test a::two ... FAILED")
        self.assertEqual(out.progress, {"done": 2, "total": 3, "current": "a::two"})
        out.feed(b"running 2 tests\ntest b ... ignored\n")
        self.assertEqual(out.progress, {"done": 3, "total": 5, "current": "b"})

    def test_ert_and_pytest(self):
        self.assertEqual(read("   passed   3/12  nm-board-rows (0.01 sec)").progress,
                         {"done": 3, "total": 12, "current": "nm-board-rows"})
        self.assertEqual(read("tests/test_a.py ....F..                    [ 45%]").progress, {"done": 45, "total": 100})

    def test_rsync(self):
        self.assertEqual(read("  1,234,567  45%    1.20MB/s    0:01:12").progress, {"done": 45, "total": 100, "eta_s": 72})
        self.assertEqual(read("  1,234,567  45%  1.20MB/s  0:00:12 (xfr#3, to-chk=7/20)").progress, {"done": 13, "total": 20})

    def test_pv_updates_on_carriage_returns(self):
        out = track.Output()
        out.feed(b"1.2GiB 0:00:10 [ 100MiB/s] [====>      ] 45% ETA 0:00:12\r")
        out.feed(b"1.3GiB 0:00:11 [ 100MiB/s] [=====>     ] 50% ETA 0:00:11\r")
        self.assertEqual(out.progress, {"done": 50, "total": 100, "eta_s": 11})

    def test_last_line_is_plain_and_split_reads_join(self):
        out = track.Output()
        out.feed(b"\x1b[32mhal")
        out.feed(b"f done\x1b[0m\n\n   \n")
        self.assertEqual(out.last, "half done")
        self.assertIsNone(out.progress)
        out.feed(b"no newline at the end")
        out.flush()
        self.assertEqual(out.last, "no newline at the end")


class Runs(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        fake = self.dir / "fake"
        fake.write_text(FAKE)
        fake.chmod(0o755)
        self.env = dict(os.environ, NEOMOON_DAEMON=str(fake), FAKE_LOG=str(self.dir / "log"))
        self.env.pop("CLAUDE_ROLE", None)

    def track(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), *args], env=self.env, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, check=False)

    def calls(self):
        log = self.dir / "log"
        return log.read_text().splitlines() if log.exists() else []

    def test_long_command_is_a_task_with_last_line_progress_and_exit(self):
        out = self.track("--after", "0", "--title", "demo", "--", "sh", "-c",
                         "echo 'running 2 tests'; echo 'test a ... ok'; echo oops >&2; sleep 0.2; echo bye; exit 3")
        self.assertEqual(out.returncode, 3)
        self.assertEqual(out.stdout, "running 2 tests\ntest a ... ok\nbye\n")
        self.assertEqual(out.stderr, "oops\n")
        calls = self.calls()
        self.assertRegex(calls[0], r'^task start cmd-sh-\d+-\d+ cmd demo pid \d+ resume \{"kind": "cmd", "argv": \["sh"')
        updates = " ".join(c for c in calls if c.startswith("task update "))
        self.assertIn('progress {"done":1,"total":2,"current":"a"}', updates)
        self.assertIn("note bye", updates)
        self.assertRegex(calls[-1], r'^task end cmd-sh-\d+-\d+ failed \{"exit": 3, "last": "bye"\}$')

    def test_short_command_leaves_no_task(self):
        out = self.track("sh", "-c", "echo quick")
        self.assertEqual((out.returncode, out.stdout), (0, "quick\n"))
        self.assertEqual(self.calls(), [])

    def test_done_and_log(self):
        log = self.dir / "out.log"
        out = self.track("--after", "0", "--log", str(log), "echo", "hello")
        self.assertEqual(out.returncode, 0)
        self.assertEqual(log.read_text(), "hello\n")
        self.assertIn(f" log {log.resolve()} ", self.calls()[0])
        self.assertRegex(self.calls()[-1], r'^task end cmd-echo-\d+-\d+ done \{"exit": 0, "last": "hello"\}$')

    def test_killed_command_is_cancelled(self):
        out = self.track("--after", "0", "sh", "-c", "kill -TERM $$")
        self.assertEqual(out.returncode, 143)
        self.assertRegex(self.calls()[-1], r'failed \{"exit": 143, "cancelled": true\}$')

    def test_missing_command(self):
        out = self.track("--after", "0", "no-such-command-xyz")
        self.assertEqual(out.returncode, 127)
        self.assertEqual(self.calls(), [])

    def test_on_a_terminal_the_command_has_one_too(self):
        import pty
        master, slave = pty.openpty()
        proc = subprocess.Popen([sys.executable, str(SCRIPT), "--after", "0", "sh", "-c", "test -t 1 && echo on-a-tty; exit 4"],
                                env=self.env, stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
        os.close(slave)
        seen = b""
        try:
            while chunk := os.read(master, 1024):
                seen += chunk
        except OSError:  # EIO: the last writer closed
            pass
        os.close(master)
        self.assertEqual(proc.wait(timeout=30), 4)
        self.assertIn(b"on-a-tty", seen)
        self.assertRegex(self.calls()[-1], r'failed \{"exit": 4, "last": "on-a-tty"\}$')

    def test_usage(self):
        self.assertEqual(self.track().returncode, 2)


if __name__ == "__main__":
    unittest.main()
