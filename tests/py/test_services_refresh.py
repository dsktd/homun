"""claude-services refresh with fake runit: only a service whose own files changed restarts,
the editor never does (a changed run raises an alarm instead)."""

import isolate  # noqa: F401, I001
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SH = Path(__file__).resolve().parents[2] / "container/services.sh"
SV = """#!/bin/sh
case $1 in
status) [ -e "$2/up" ] && echo "run: x: (pid 1) 5s"; exit 0 ;;
down) rm -f "$2/up"; echo "down $(basename "$2")" >>"$SVLOG" ;;
-w) shift 2 ;;
esac
case $1 in
up) touch "$2/up"; echo "up $(basename "$2")" >>"$SVLOG" ;;
esac
exit 0
"""
NAMES = ("a", "b", "claude-neomacs")


class RefreshTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        r = self.r = Path(self.tmp.name)
        for d in ("bin", "svc", "bundled", "scan"):
            (r / d).mkdir()
        (r / "svc/scheduler").mkdir()
        for n in ("sv", "runsvdir", "chpst"):
            (r / "bin" / n).write_text(SV if n == "sv" else "#!/bin/sh\n")
            (r / "bin" / n).chmod(0o755)
        for n in NAMES:
            (r / "svc" / n).mkdir()
            (r / "svc" / n / "run").write_text("#!/bin/sh\nexec sleep 1\n")
            (r / "svc" / n / "run").chmod(0o755)
            (r / "scan" / n / "supervise").mkdir(parents=True)
            os.mkfifo(r / "scan" / n / "supervise" / "ok")
        self.env = {
            **os.environ,
            "PATH": f"{r}/bin:{os.environ['PATH']}",
            "CLAUDE_SERVICES_DIR": str(r / "svc"),
            "CLAUDE_SERVICES_BUNDLED": str(r / "bundled"),
            "CLAUDE_SERVICES_SCAN": str(r / "scan"),
            "SVLOG": str(r / "sv.log"),
            "CLAUDE_ROLE": "manager",
        }
        for n in NAMES:
            self.cs("start", n)
        (r / "sv.log").write_text("")

    def cs(self, *a):
        return subprocess.run(["sh", str(SH), *a], env=self.env, capture_output=True, text=True, timeout=60)

    def ups(self):
        return (self.r / "sv.log").read_text().split()

    def test_unchanged_restarts_nothing(self):
        self.cs("refresh")
        self.assertEqual(self.ups(), [])
        self.assertIn("unchanged", (self.r / "svc/a/log").read_text())

    def test_changed_run_restarts_only_that_one(self):
        (self.r / "svc/a/run").write_text("#!/bin/sh\nexec sleep 2\n")
        self.cs("refresh")
        self.assertIn("up", self.ups())
        self.assertIn("a", self.ups())
        self.assertNotIn("b", self.ups())
        self.assertIn("restarted", (self.r / "svc/a/log").read_text())

    def test_editor_never_restarts_and_alarms(self):
        (self.r / "svc/claude-neomacs/run").write_text("#!/bin/sh\nexec sleep 2\n")
        self.cs("refresh")
        self.assertEqual(self.ups(), [])
        events = self.r / "svc/scheduler/events"
        self.assertIn("editor restart needed: run changed", events.read_text())
        before = events.read_text()
        self.cs("refresh")
        self.assertEqual(before, events.read_text())

    def bundle(self, n, body):
        b = self.r / "bundled" / n
        b.mkdir(exist_ok=True)
        (b / "run").write_text("#!/bin/sh\nexec sleep 1\n")
        (b / "run").chmod(0o755)
        (b / "app.py").write_text(body)

    def test_refresh_recopies_wrapper_service_keeps_host_files(self):
        self.bundle("c", "v1\n")
        self.cs("install-bundled")
        (self.r / "scan/c/supervise").mkdir(parents=True)
        os.mkfifo(self.r / "scan/c/supervise/ok")
        self.cs("restart", "c")
        (self.r / "svc/c/state.json").write_text("{}")
        (self.r / "bundled/c/app.py").write_text("v2\n")
        (self.r / "sv.log").write_text("")
        self.cs("refresh")
        self.assertEqual((self.r / "svc/c/app.py").read_text(), "v2\n")
        self.assertEqual((self.r / "svc/c/state.json").read_text(), "{}")
        self.assertIn("c", self.ups())
        self.assertNotIn("a", self.ups())
        self.assertNotIn("b", self.ups())

    def test_refresh_leaves_host_owned_service_alone(self):
        self.bundle("b", "new\n")
        (self.r / "svc/b/app.py").write_text("mine\n")
        self.cs("refresh")
        self.assertEqual((self.r / "svc/b/app.py").read_text(), "mine\n")

    def test_every_shipped_run_is_executable(self):
        # install_bundled skips a service whose run is not executable, so it would never refresh
        for run in (SH.parent / "services").glob("*/run"):
            self.assertTrue(os.access(run, os.X_OK), run)

    def test_retire_drops_a_registry_entry_whose_directory_is_gone(self):
        reg = self.r / "registry/service/gone"
        reg.mkdir(parents=True)
        (reg / "info").write_text("x\n")
        self.env["REGISTRY_DIR"] = str(self.r / "registry")
        out = self.cs("retire", "gone")
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("registry entry service/gone removed", out.stdout)
        self.assertFalse(reg.exists())
        again = self.cs("retire", "gone")
        self.assertNotEqual(again.returncode, 0)
        self.assertIn("no such service", again.stderr)


if __name__ == "__main__":
    unittest.main()
