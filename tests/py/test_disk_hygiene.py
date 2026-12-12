"""bin/claude-disk-hygiene against a temp ~/claude: only idle, clean, merged worktrees are cleaned."""

import isolate  # noqa: F401, I001
import fcntl
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

BIN = Path(__file__).resolve().parents[2] / "bin/claude-disk-hygiene"
ID = ["-c", "user.name=t", "-c", "user.email=t@t"]


def git(path, *args):
    subprocess.run(
        ["git", "-C", str(path), *ID, *args], check=True, capture_output=True
    )


class DiskHygiene(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        main = self.root / ".bare-main"
        main.mkdir()
        git(main, "init", "-q", "-b", "main")
        (main / ".gitignore").write_text("target/\n")
        (main / "a").write_text("a")
        git(main, "add", ".")
        git(main, "commit", "-qm", "one")
        self.main = main

    def wt(self, ws, branch):
        path = self.root / ws / "repo"
        path.parent.mkdir()
        git(self.main, "worktree", "add", "-q", str(path), "-b", branch)
        (path / "target").mkdir()
        (path / "target" / "x").write_text("x" * 100)
        old = time.time() - 10 * 86400
        for p in (path / "a", path / ".gitignore"):
            os.utime(p, (old, old))
        return path

    def run_clean(self, *args):
        env = {**os.environ, "CLAUDE_DIR": str(self.root)}
        return subprocess.run(
            [str(BIN), "clean", *args],
            env=env,
            capture_output=True,
            text=True,
            check=True,
        ).stdout

    def test_dry_run_and_apply(self):
        wt = self.wt("ws1", "b1")
        self.assertIn("would remove", self.run_clean())
        self.assertTrue((wt / "target").exists())
        self.assertIn("removed", self.run_clean("--apply"))
        self.assertFalse((wt / "target").exists())

    def test_patch_equivalent_commit_counts_as_merged(self):
        wt = self.wt("ws1", "b1")
        (wt / "f").write_text("f")
        git(wt, "add", "f")
        git(wt, "commit", "-qm", "f")
        git(self.main, "cherry-pick", "b1")
        os.utime(wt / "f", (time.time() - 9e5,) * 2)
        self.run_clean("--apply")
        self.assertFalse((wt / "target").exists())

    def test_dirty_unmerged_and_recent_are_kept(self):
        dirty = self.wt("ws1", "b1")
        (dirty / "new").write_text("n")
        unmerged = self.wt("ws2", "b2")
        (unmerged / "a").write_text("changed")
        git(unmerged, "commit", "-qam", "two")
        os.utime(unmerged / "a", (time.time() - 9e5,) * 2)
        recent = self.wt("ws3", "b3")
        (recent / "a").write_text("a")
        self.run_clean("--apply")
        for p in (dirty, unmerged, recent):
            self.assertTrue((p / "target").exists(), p)


class CargoBuildDirs(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / ".services/mechanic").mkdir(parents=True)
        (self.root / "live/repo").mkdir(parents=True)

    def bdir(self, name, src_ws, age_hours):
        d = self.root / ".build/cargo" / name[:2] / name[2:]
        (d / "debug/deps").mkdir(parents=True)
        (d / "debug/.cargo-lock").write_text("")
        (d / "debug/deps/blob").write_text("x" * 100)
        if src_ws:
            (d / "debug/deps/crate-1.d").write_text(
                f"{d}/debug/deps/crate-1: {self.root}/{src_ws}/repo/src/lib.rs\n"
            )
        t = time.time() - age_hours * 3600
        for p in [d, *d.rglob("*")]:
            os.utime(p, (t, t))
        return d

    def run_clean(self, *args):
        env = {**os.environ, "CLAUDE_DIR": str(self.root)}
        return subprocess.run(
            [str(BIN), "clean", *args], env=env, capture_output=True, text=True, check=True
        ).stdout

    def test_orphan_and_idle_pruned_live_recent_kept(self):
        orphan = self.bdir("aa11111111111111", "gone", 3)
        idle = self.bdir("bb22222222222222", "live", 100)
        live = self.bdir("cc33333333333333", "live", 3)
        fresh = self.bdir("dd44444444444444", "gone", 0.1)
        out = self.run_clean("--apply")
        self.assertIn(f"removed {orphan} ", out)
        self.assertIn("orphaned", out)
        self.assertFalse(orphan.exists())
        self.assertFalse(orphan.parent.exists())  # the empty prefix dir goes too
        self.assertFalse(idle.exists())
        self.assertTrue(live.exists())
        self.assertTrue(fresh.exists())
        self.assertIn("changed within the last hour", out)

    def test_dry_run_deletes_nothing(self):
        orphan = self.bdir("aa11111111111111", "gone", 3)
        out = self.run_clean()
        self.assertIn(f"would remove {orphan} ", out)
        self.assertTrue(orphan.exists())

    def test_held_lock_kept(self):
        orphan = self.bdir("aa11111111111111", "gone", 3)
        fd = os.open(orphan / "debug/.cargo-lock", os.O_RDONLY)
        self.addCleanup(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX)
        out = self.run_clean("--apply")
        self.assertIn("a build lock is held", out)
        self.assertTrue(orphan.exists())

    def test_allowlisted_kept(self):
        keep = self.bdir("aa11111111111111", "gone", 100)
        (self.root / ".services/mechanic/build-allow").write_text(
            f"# keep\n{self.root}/.build/cargo/aa/*\n"
        )
        out = self.run_clean("--apply")
        self.assertIn("kept by build-allow", out)
        self.assertTrue(keep.exists())

    def test_idle_hours_flag(self):
        d = self.bdir("aa11111111111111", None, 10)
        self.run_clean("--apply")
        self.assertTrue(d.exists())
        self.run_clean("--apply", "--build-idle-hours", "5")
        self.assertFalse(d.exists())


if __name__ == "__main__":
    unittest.main()
