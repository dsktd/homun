"""container/buildlog/cargo-wrap.sh: the `go` function, with a fake go and a fake build progress
script: -v added, stderr merged, `filter go` called, exit code and output kept, other subcommands plain."""

import isolate  # noqa: F401, I001
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

WRAP = Path(__file__).resolve().parents[2] / "container/buildlog/cargo-wrap.sh"
FAKE_GO = '#!/bin/sh\necho "go $*"\necho "err" >&2\n[ "$1" = test ] && exit 3\nexit 0\n'
FAKE_PROG = ("import sys\nopen(sys.argv[0] + '.calls', 'a').write(' '.join(sys.argv[1:]) + '\\n')\n"
             "if sys.argv[1] == 'filter':\n    sys.stdout.write(sys.stdin.read())\n")


class GoWrap(unittest.TestCase):
    def setUp(self):
        self.d = Path(tempfile.mkdtemp())
        (self.d / "bin").mkdir()
        go = self.d / "bin/go"
        go.write_text(FAKE_GO)
        go.chmod(0o755)
        self.prog = self.d / "prog.py"
        self.prog.write_text(FAKE_PROG)
        (self.d / "containerenv").write_text("")

    def go(self, *args, container=True, script='. "{w}"; go "$@"'):
        env = dict(os.environ, PATH=f"{self.d}/bin:{os.environ['PATH']}", BUILDLOG_ROOT=str(self.d / "log"),
                   BUILDLOG_PROJECT="p", NEOMOON_BUILDPROG=str(self.prog),
                   NEOMOON_CONTAINERENV=str(self.d / ("containerenv" if container else "none")))
        return subprocess.run(["bash", "-c", script.format(w=WRAP), "x", *args], env=env,
                              capture_output=True, text=True, cwd=self.d)

    def test_a_child_bash_gets_the_helpers_and_a_bare_exported_go_runs_plain(self):
        r = self.go("build", script='. "{w}"; bash -c \'go "$@"\' x "$@"')
        self.assertEqual(r.returncode, 0)
        self.assertIn("go build -v", r.stdout)
        r = self.go("build", script='. "{w}"; unset -f _neom_wrap; go "$@"')
        self.assertEqual(r.returncode, 0)
        self.assertNotIn("-v", r.stdout)

    def calls(self):
        f = Path(str(self.prog) + ".calls")
        return f.read_text().splitlines() if f.exists() else []

    def test_build_gets_v_goes_through_the_filter_and_keeps_output(self):
        r = self.go("build", "./...")
        self.assertEqual(r.returncode, 0)
        self.assertIn("go build -v ./...", r.stdout)
        self.assertIn("err", r.stdout)
        self.assertTrue(self.calls()[0].startswith("filter go "))
        self.assertIn("--cmd go build ./...", self.calls()[0])
        self.assertTrue(self.calls()[1].startswith("finish ") and "--exit 0" in self.calls()[1])

    def test_exit_code_is_kept_and_v_is_not_doubled(self):
        r = self.go("test", "-v", "./...")
        self.assertEqual(r.returncode, 3)
        self.assertIn("go test -v ./...", r.stdout)
        self.assertIn("--exit 3", self.calls()[1])
        latest = json.loads((self.d / "log/p/latest.json").read_text())
        self.assertEqual((latest["exit"], latest["command"]), (3, "go test -v ./..."))

    def test_other_subcommands_and_the_host_run_plain(self):
        for r in (self.go("version"), self.go("build", container=False)):
            self.assertEqual(r.returncode, 0)
            self.assertNotIn("-v", r.stdout)
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
