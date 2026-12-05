"""bin/claude-digest-page against a fixture root: one day, one repo, one note, no network."""

import isolate  # noqa: F401, I001
import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

BIN = Path(__file__).resolve().parents[2] / "bin/claude-digest-page"


class DigestPage(unittest.TestCase):
    def test_renders_fixture_day(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / ".bare/homun.git"
            repo.mkdir(parents=True)
            git = ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t"]
            subprocess.run([*git, "init", "-q", "-b", "main"], check=True)
            subprocess.run([*git, "commit", "-q", "--allow-empty", "-m",
                            "Board read <b>x</b> 1.1 MB -> 0.37 MB"], check=True)
            (root / "design").mkdir()
            (root / "design/morning-2026-12-03.md").write_text(
                "## Do first (host)\n\n1. Run `neom editor restart`\n\n## Decisions waiting\n\n- Flip Neomacs?\n")
            rev = root / ".services/reviews"
            rev.mkdir(parents=True)
            (rev / "reviews.jsonl").write_text(
                json.dumps({"status": "unread", "kind": "design", "title": "A design", "date": "d"}) + "\n")
            now = int(time.time())
            day = time.strftime("%Y-%m-%d", time.gmtime(now))
            notes = root / ".services/digest/notes"
            notes.mkdir(parents=True)
            (notes / f"{day}.md").write_text(
                "# Two things need you\n## evtc\nnew: Replay loads faster\ntry: open evtc web\nchip: needs your Update\n")
            out = root / "out/digest.html"
            env = {**os.environ, "CLAUDE_ROOT": str(root), "DIGEST_TRACKER": "false"}
            res = subprocess.run(["python3", str(BIN), "--out", str(out), "--now", str(now)],
                                 env=env, capture_output=True, text=True, check=True)
            page = out.read_text()
            self.assertEqual(res.stdout.splitlines()[1], "Two things need you")
            for want in ("Waiting on you", "<code>neom editor restart</code>", "Flip Neomacs?",
                         "1 unread reviews", "Replay loads faster", "needs your Update",
                         "Neomoon", "<details>", "1.1 MB", "0.37 MB"):
                self.assertIn(want, page)
            self.assertNotIn("<b>x</b>", page)


if __name__ == "__main__":
    unittest.main()
