"""bin/homun-gate's Elisp checks: a file the candidate changes must byte-compile clean, and a tree nothing could check fails."""

import os
import shutil
import subprocess
import sys
import tempfile

import tmpsafe  # noqa: F401, I001
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parents[2]
BIN = HERE / "bin/homun-gate"

CLEAN = """;;; {0}.el --- {0}  -*- lexical-binding: t; -*-
;;; Commentary:
;;; Code:
(defun {0}-one () "One." 1)
{1}(provide '{0})
;;; {0}.el ends here
"""
FREE = '(defun {0}-two () "Two." {0}-free)\n'
MORE = '(defun {0}-two () "Two." 2)\n'


def git(cwd, *a):
    return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *a], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class WarningGateTests(unittest.TestCase):
    """main holds a clean a.el, a clean widgetry/w.el and an old.el that already warns."""

    def setUp(self):
        self.repo = Path(tempfile.mkdtemp()) / "repo"
        (self.repo / "container/emacs/widgetry").mkdir(parents=True)
        (self.repo / "tests/el").mkdir(parents=True)
        git(self.repo, "init", "-b", "main")
        for f in ("entrypoint.sh", "start.sh"):
            (self.repo / "container" / f).write_text("#!/bin/sh\n")
        (self.repo / "tests/el/emacs.nix").write_text((HERE / "tests/el/emacs.nix").read_text())
        self.write("a", "")
        self.write("widgetry/w", "")
        self.write("old", FREE)
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-m", "base")
        git(self.repo, "checkout", "-b", "feat")

    def write(self, name, extra):
        stem = name.split("/")[-1]
        (self.repo / f"container/emacs/{name}.el").write_text(CLEAN.format(stem, extra.format(stem)))

    def gate(self, **env):
        return subprocess.run([sys.executable, BIN, self.repo], capture_output=True, text=True, env={**os.environ, **env})

    def test_a_suite_emacs_that_does_not_build_fails_the_gate(self):
        # Nothing checked the Elisp, so the tree must not pass as if something had
        self.write("a", MORE)
        (self.repo / "tests/el/emacs.nix").write_text('throw "no emacs today"\n')
        r = self.gate()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"^Elisp not checked: the suite Emacs .* does not build: .*no emacs today")

    def test_without_nix_the_gate_fails_unless_an_emacs_is_named(self):
        self.write("a", FREE)
        tools = Path(tempfile.mkdtemp())
        for tool in ("git", "sh"):
            (tools / tool).symlink_to(shutil.which(tool))
        r = self.gate(PATH=str(tools))
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"^Elisp not checked: nix is not installed.*NEOMOON_GATE_EMACS")
        # The named Emacs runs the same checks: here the one the suite builds, found before nix goes away
        emacs = subprocess.run(["nix", "build", "--impure", "--no-link", "--print-out-paths", "-f", HERE / "tests/el/emacs.nix"],
                               check=True, capture_output=True, text=True).stdout.strip() + "/bin/emacs"
        r = self.gate(PATH=str(tools), NEOMOON_GATE_EMACS=emacs)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"(?m)^container/emacs/a\.el:5:\d+: Warning: reference to free variable .a-free.$")
        r = self.gate(PATH=str(tools), NEOMOON_GATE_EMACS=str(tools / "absent"))
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"^Elisp not checked: NEOMOON_GATE_EMACS=\S+ is not an executable")

    def test_a_new_warning_is_refused_with_its_place(self):
        self.write("a", FREE)
        r = self.gate()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"(?m)^container/emacs/a\.el:5:\d+: Warning: reference to free variable .a-free.$")

    def test_a_warning_in_widgetry_is_refused(self):
        self.write("widgetry/w", FREE)
        r = self.gate()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"(?m)^container/emacs/widgetry/w\.el:5:\d+: Warning: ")

    def test_a_clean_change_passes(self):
        self.write("a", MORE)
        self.write("widgetry/w", MORE)
        r = self.gate()
        self.assertEqual((r.returncode, r.stdout), (0, ""), r.stderr)

    def test_only_changed_files_are_checked(self):
        # old.el warns on main already: a candidate that leaves it alone is not held for it
        self.write("a", MORE)
        r = self.gate()
        self.assertEqual((r.returncode, r.stdout), (0, ""), r.stderr)

    def test_each_file_compiles_in_its_own_emacs(self):
        # In one shared Emacs, b's (require 'a) would define a-var before c compiles and hide c's warning
        (self.repo / "container/emacs/a.el").write_text(CLEAN.format("a", "(defvar a-var 1)\n"))
        self.write("b", "(require 'a)\n")
        (self.repo / "container/emacs/c.el").write_text(CLEAN.format("c", '(defun c-two () "Two." a-var)\n'))
        git(self.repo, "add", "-A")
        r = self.gate()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"(?m)^container/emacs/c\.el:5:\d+: Warning: reference to free variable .a-var.$")
        self.assertNotIn("emacs/a.el", r.stdout)
        self.assertNotIn("emacs/b.el", r.stdout)


class PyTestsGateTests(unittest.TestCase):
    """The gate runs the tree's tests/py/test_*.py, one process each, and names a failing file."""

    OK = "import unittest\nclass T(unittest.TestCase):\n    def test_a(self): pass\nunittest.main()\n"

    def setUp(self):
        self.repo = Path(tempfile.mkdtemp()) / "repo"
        (self.repo / "container").mkdir(parents=True)
        (self.repo / "tests/py").mkdir(parents=True)
        for f in ("entrypoint.sh", "start.sh"):
            (self.repo / "container" / f).write_text("#!/bin/sh\n")

    def put(self, name, body):
        (self.repo / "tests/py" / f"test_{name}.py").write_text(body)

    def gate(self):
        return subprocess.run([sys.executable, BIN, self.repo], capture_output=True, text=True)

    def test_a_failing_test_file_fails_the_gate(self):
        self.put("ok", self.OK)
        self.put("bad", "import unittest\nclass T(unittest.TestCase):\n    def test_b(self): self.fail('boom')\nunittest.main()\n")
        r = self.gate()
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"(?m)^tests/py/test_bad\.py: failed")
        self.assertIn("boom", r.stdout)
        self.assertNotIn("test_ok", r.stdout)

    def test_passing_tests_pass_the_gate(self):
        self.put("ok", self.OK)
        r = self.gate()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_the_gate_and_land_tests_are_not_run(self):
        # test_gate runs the gate itself and test_land lands for a minute: running them here would recurse or crawl
        self.put("gate", "raise SystemExit(1)\n")
        self.put("land", "raise SystemExit(1)\n")
        r = self.gate()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


class PathGateTests(unittest.TestCase):
    """The user-name and /home/ check of container/emacs, fed a bad file and a good one (no Emacs involved)."""

    def tree(self, text):
        repo = Path(tempfile.mkdtemp()) / "repo"
        (repo / "container/emacs").mkdir(parents=True)
        for f in ("entrypoint.sh", "start.sh"):
            (repo / "container" / f).write_text("#!/bin/sh\n")
        (repo / "container/emacs/fonts.conf").write_text(text)
        return repo

    def gate(self, repo):
        return subprocess.run([sys.executable, BIN, repo], capture_output=True, text=True)

    def test_a_home_path_is_refused_with_its_place(self):
        r = self.gate(self.tree('ok\n(setq d "/home/someone/claude")\n'))
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertRegex(r.stdout, r"(?m)^container/emacs/fonts\.conf:2: a user name or /home/ path")

    def test_a_user_name_is_refused(self):
        r = self.gate(self.tree("owner purplg\n"))
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("container/emacs/fonts.conf:1:", r.stdout)

    def test_a_clean_file_passes(self):
        r = self.gate(self.tree('(setq d (neomoon-root-file "x"))\n'))
        self.assertEqual((r.returncode, r.stdout), (0, ""), r.stderr)


if __name__ == "__main__":
    unittest.main()
