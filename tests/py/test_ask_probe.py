"""The doctor's probe of the allow verifier (container/neomoon-ask-probe): it says ok only where
the permission hook would take an allow."""

from loadbin import load
import os
import socket
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

REPO = Path(__file__).resolve().parents[2]
probe = load("probe", REPO / "container/neomoon-ask-probe")


def table(point, options):
    return (
        "30 1 0:27 / / rw,relatime - overlay overlay rw\n"
        f"41 30 0:40 / {point} {options} shared:1 - ext4 /dev/sda1 rw\n"
    )


class AskProbeTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = os.path.realpath(tmp.name)
        self.ask = os.path.join(self.root, "ask")

    def state(self, launcher=None, mountinfo=None, writable=False):
        # access(2) lets root write any directory: the read-only mount is stood in for
        with mock.patch.object(probe.os, "access", return_value=writable):
            return probe.state(self.root, launcher or self.root, mountinfo or table(self.ask, "ro,relatime"))

    def askd(self, reply):
        server = socket.socket(socket.AF_UNIX)
        server.bind(os.path.join(self.root, "ask.sock"))
        server.listen()
        self.addCleanup(server.close)

        def serve():
            conn, _ = server.accept()
            conn.makefile().readline()
            conn.sendall(reply)
            conn.close()

        threading.Thread(target=serve, daemon=True).start()

    def test_ro_mount_point_reads_the_topmost_mount(self):
        self.assertTrue(probe.ro_mount_point(table("/run/neomoon/ask", "ro,relatime"), "/run/neomoon/ask"))
        self.assertFalse(probe.ro_mount_point(table("/run/neomoon/ask", "rw,relatime"), "/run/neomoon/ask"))
        self.assertFalse(probe.ro_mount_point(table("/run/neomoon", "ro"), "/run/neomoon/ask"), "a parent's mount")
        self.assertFalse(probe.ro_mount_point(table("/run/neomoon/ask", "rw,errors=remount-ro"), "/run/neomoon/ask"))
        over = table("/run/neomoon/ask", "ro") + table("/run/neomoon/ask", "rw").splitlines()[1] + "\n"
        self.assertFalse(probe.ro_mount_point(over, "/run/neomoon/ask"), "a writable mount on top")
        self.assertFalse(probe.ro_mount_point("", "/run/neomoon/ask"))

    def test_absent_then_writable(self):
        self.assertEqual(self.state(), "absent")
        os.mkdir(self.ask)
        self.assertEqual(self.state(writable=True), "writable")

    def test_a_directory_that_only_refuses_writes_is_untrusted(self):
        os.mkdir(self.ask)
        self.askd(b'{"ok":false,"error":"no such ask"}\n')
        self.assertIn("untrusted: ", self.state(mountinfo=table(self.root, "ro")))
        self.assertIn("not a read-only mount", self.state(mountinfo=table(self.ask, "rw")))
        self.assertIn("not the launcher's path", self.state(launcher="/run/neomoon"))

    def test_a_symlink_to_a_read_only_mount_is_untrusted(self):
        real = os.path.join(self.root, "real")
        os.mkdir(real)
        os.symlink(real, self.ask)
        self.assertIn("through a symlink", self.state(mountinfo=table(self.ask, "ro") + table(real, "ro")))

    def test_silent_then_ok(self):
        os.mkdir(self.ask)
        self.assertTrue(self.state().startswith("silent: "), self.state())
        self.askd(b'{"ok":false,"error":"no such ask"}\n')
        self.assertEqual(self.state(), "ok")

    def test_the_default_path_is_the_hooks(self):
        self.assertEqual(probe.LAUNCHER, "/run/neomoon")
        hook = next((REPO / "core").glob("*/src/approve.rs"))
        self.assertIn('"/run/neomoon/ask"', hook.read_text())


if __name__ == "__main__":
    unittest.main()
