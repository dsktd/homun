"""The launcher tree the services resolve (the tools checkout, else the mount $NEOMOON_LAUNCHER),
in Python and in the services' run scripts. livefix's copy: test_livefix."""

import isolate  # noqa: F401, I001
import importlib.util
import os
import subprocess
import tempfile
import unittest
import unittest.mock
from pathlib import Path

SERVICES = Path(__file__).resolve().parents[2] / "container/services"


def load(name, rel):
    spec = importlib.util.spec_from_file_location(name, SERVICES / rel)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class LauncherPathTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.checkout = self.home / "claude/_tools/homun"

    def resolve(self, name, rel):
        """launcher() of the module at REL under HOME, without then with a checkout."""
        env = {"HOME": str(self.home), "NEOMOON_LAUNCHER": "/mnt/l"}
        with unittest.mock.patch.dict(os.environ, env):
            for k in ("NEOMOON_REPO", "HOMUN_REPO"):
                os.environ.pop(k, None)
            with unittest.mock.patch("sys.argv", ["x"]):  # status reads its port from argv
                mod = load(name, rel)
            fresh = str(mod.launcher())
            self.checkout.mkdir(parents=True)
            return fresh, str(mod.launcher())

    def test_python_services(self):
        for name, rel in [("errwatch_watch", "errwatch/watch.py"), ("agentstats_collect", "agentstats/collect.py"),
                          ("scheduler_serve", "scheduler/serve.py"), ("status_serve", "status/serve.py")]:
            with self.subTest(rel):
                self.assertEqual(self.resolve(name, rel), ("/mnt/l", str(self.checkout)))
                self.checkout.rmdir()

    def test_scheduler_usage_script(self):
        with unittest.mock.patch.dict(os.environ, {"HOME": str(self.home), "NEOMOON_LAUNCHER": "/mnt/l"}):
            os.environ.pop("CLAUDE_USAGE", None)
            self.assertEqual(load("scheduler_serve", "scheduler/serve.py").usage_script(), "/mnt/l/bin/claude-usage")

    def test_run_scripts(self):
        for rel in ("livefix/run", "agentviz/run"):
            line = next(ln for ln in (SERVICES / rel).read_text().splitlines() if ln.startswith('L="$HOME'))
            with self.subTest(rel):
                env = {"HOME": str(self.home), "PATH": os.environ["PATH"], "NEOMOON_LAUNCHER": "/mnt/l"}
                sh = lambda: subprocess.run(["sh", "-c", f'{line}; printf %s "$L"'], env=env,  # noqa: E731
                                            capture_output=True, text=True, check=True).stdout
                self.assertEqual(sh(), "/mnt/l")
                self.checkout.mkdir(parents=True)
                self.assertEqual(sh(), str(self.checkout))
                self.checkout.rmdir()


if __name__ == "__main__":
    unittest.main()
