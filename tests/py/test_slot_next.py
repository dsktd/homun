"""Slot b runs the new tree only while its service directory holds the file `next`; slot a never does."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SERVICES = Path(__file__).resolve().parents[2] / "container/services"


def start_b(next_text=None, stub=None):
    """Run slot b's `run` with a stub in place of slot a's and return what that stub saw."""
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "claude-neomacs-b").mkdir()
        (root / "claude-neomacs").mkdir()
        run = root / "claude-neomacs-b/run"
        run.write_text((SERVICES / "claude-neomacs-b/run").read_text())
        (root / "claude-neomacs/env").write_text("")
        (root / "claude-neomacs/run").write_text(stub or '# NEOMOON_SLOT_DIR\nif [ -e "$NEOMOON_SLOT_DIR/next" ]; then n=1; r=$(head -n1 "$NEOMOON_SLOT_DIR/next"); fi\necho "next=${n:-} roles=${r:-} slot=$NEOMOON_SLOT"\n')
        (root / "claude-neomacs-b/settings.eld").write_text("")
        if next_text is not None:
            (root / "claude-neomacs-b/next").write_text(next_text)
        p = subprocess.run(["sh", str(run)], capture_output=True, text=True, env=dict(os.environ, PATH=os.environ["PATH"]))
        return p.stdout.strip() if stub is None else p.stdout.strip() + "|" + p.stderr.strip()


class SlotNext(unittest.TestCase):
    def test_without_the_file_slot_b_is_the_old_tree(self):
        self.assertEqual(start_b(), "next= roles= slot=b")

    def test_with_the_file_slot_b_runs_the_new_tree(self):
        self.assertEqual(start_b("test\n"), "next=1 roles=test slot=b")

    def test_an_empty_file_follows_no_role(self):
        self.assertEqual(start_b(""), "next=1 roles= slot=b")

    def test_slot_a_takes_the_new_tree_only_from_the_variable(self):
        text = (SERVICES / "claude-neomacs/run").read_text()
        self.assertIn('[ -e "$slot/next" ]', text)
        self.assertIn('-l "$init"', text)
        self.assertNotIn("[ -e next ]", text)

    def test_an_old_slot_a_run_is_refused_with_a_message(self):
        out = start_b(stub='echo started\n')
        self.assertTrue(out.startswith("|"), out)
        self.assertIn("not the shipped one", out)


if __name__ == "__main__":
    unittest.main()
