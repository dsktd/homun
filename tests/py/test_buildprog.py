"""container/homun_buildprog.py: the cargo and nix adapters of the build progress event, on
recorded fixtures (tests/fixtures/progress): cargo --message-format=json-render-diagnostics
(ok and failing) with its `cargo metadata` package list, and nix --log-format internal-json."""

# First: HOME and the bus go to a temp dir (tests/py/isolate.py).
import isolate  # noqa: F401, I001
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
FIX = ROOT / "tests/fixtures/progress"
sys.path.insert(0, str(ROOT / "container"))
import homun_buildprog as bp  # noqa: E402

CARGO_OK = (FIX / "cargo-ok.out").read_text().splitlines()
CARGO_FAIL = (FIX / "cargo-fail.out").read_text().splitlines()
NIX_OK = (FIX / "nix-ok.jsonl").read_text().splitlines()
NAMES = bp.names_from_metadata(json.loads((FIX / "cargo-metadata.json").read_text()))
EVENT_KEYS = {"id", "tool", "cmd", "cwd", "total", "done", "current", "eta_s", "first_error", "state"}


def run(adapter, lines):
    out = []
    for ln in lines:
        out += adapter.feed(ln)
    return out


class CargoTest(unittest.TestCase):
    def adapter(self, history=None, clock=None):
        prog = bp.Progress("p-1", "cargo", "cargo build", "/tmp/rec/app")
        return bp.CargoAdapter(prog, NAMES, history or {}, clock or (lambda: 0.0))

    def test_package_names_come_from_the_metadata(self):
        self.assertEqual(sorted(NAMES), ["a", "app", "b"])
        self.assertEqual(bp.package_name("registry+https://x/crates.io-index#serde@1.0.5"), "serde")
        self.assertEqual(bp.package_name("serde 1.0.5 (registry+https://x)"), "serde")

    def test_artifacts_count_up_to_the_total(self):
        a = self.adapter()
        self.assertEqual(a.prog.total, 3)
        run(a, CARGO_OK[:4])
        self.assertEqual((a.prog.done, a.prog.current), (1, "b"))
        run(a, CARGO_OK[4:])
        self.assertEqual((a.prog.done, a.prog.total, a.prog.state), (3, 3, "done"))
        self.assertEqual(a.prog.current, "app")

    def test_json_is_consumed_and_the_human_lines_pass(self):
        out = run(self.adapter(), CARGO_OK)
        self.assertTrue(all(not ln.startswith("{") for ln in out))
        self.assertIn("   Compiling app v0.1.0 (/tmp/rec/app)", out)
        self.assertTrue(any("Finished" in ln for ln in out))

    def test_the_first_error_is_seen_at_once(self):
        a = self.adapter()
        for ln in CARGO_FAIL:
            a.feed(ln)
            if ln.startswith("error[E0308]") or ln.startswith(" --> "):
                break
        self.assertIsNone(a.prog.first_error)  # the location line is not read yet
        a = self.adapter()
        run(a, CARGO_FAIL[: CARGO_FAIL.index(next(ln for ln in CARGO_FAIL if "-->" in ln)) + 1])
        self.assertEqual(a.prog.first_error, "src/main.rs:1:25 error[E0308]: mismatched types")
        self.assertEqual(a.prog.state, "running")
        run(a, CARGO_FAIL)
        self.assertEqual(a.prog.state, "failed")
        self.assertEqual(a.prog.first_error, "src/main.rs:1:25 error[E0308]: mismatched types")

    def test_eta_is_the_stored_time_of_the_crates_left(self):
        hist = {"crates": {"a": 10, "b": 20, "app": 30}, "total": 60}
        a = self.adapter(hist)
        self.assertEqual(a.prog.eta_s, 60)
        run(a, CARGO_OK[:4])  # b done
        self.assertEqual(a.prog.eta_s, 40)

    def test_crate_times_are_stored_per_crate(self):
        ticks = iter([0.0, 2.0, 5.0, 9.0, 9.5, 10.0, 11.0, 12.0])
        a = self.adapter(clock=lambda: next(ticks))
        run(a, CARGO_OK)
        times = a.crate_times()
        self.assertEqual(set(times), {"a", "b", "app"})
        self.assertTrue(all(t >= 0 for t in times.values()))

    def test_history_round_trips_by_command_and_cwd(self):
        with tempfile.TemporaryDirectory() as d:
            f = Path(d) / "history.json"
            bp.save_history(f, "cargo build", "/x", {"a": 1.5}, 3.0)
            bp.save_history(f, "cargo test", "/x", {"a": 9.0}, 9.0)
            h = bp.load_history(f, "cargo build", "/x")
            self.assertEqual(h["crates"], {"a": 1.5})
            self.assertEqual(bp.load_history(f, "cargo build", "/y"), {})

    def test_a_format_flag_of_the_user_is_kept(self):
        self.assertEqual(
            bp.cargo_args(["build", "-p", "x"]), ["build", "-p", "x", "--message-format=json-render-diagnostics"]
        )
        self.assertEqual(
            bp.cargo_args(["build", "--message-format", "short"]), ["build", "--message-format", "short"]
        )
        self.assertEqual(bp.cargo_args(["run", "--", "--message-format=x"])[-1], "--message-format=x")
        self.assertEqual(
            bp.cargo_args(["test", "--", "a"]), ["test", "--message-format=json-render-diagnostics", "--", "a"]
        )


class NixTest(unittest.TestCase):
    def adapter(self):
        return bp.NixAdapter(bp.Progress("n-1", "nix", "nix build", "/tmp/rec"), {}, lambda: 0.0)

    def test_the_activity_counts_give_done_and_total(self):
        a = self.adapter()
        run(a, NIX_OK[:16])
        self.assertEqual((a.prog.done, a.prog.total), (0, 1))
        self.assertEqual(a.prog.current, "t")
        run(a, NIX_OK[16:])
        self.assertEqual((a.prog.done, a.prog.total), (1, 1))

    def test_the_human_lines_are_the_messages_and_the_build_log(self):
        out = run(self.adapter(), NIX_OK)
        self.assertIn("this derivation will be built:", out)
        self.assertIn("hi", out)
        self.assertTrue(all("@nix" not in ln for ln in out))

    def test_an_error_message_is_the_first_error(self):
        a = self.adapter()
        a.feed('@nix {"action":"msg","level":0,"msg":"error: builder for \'/nix/store/x-t.drv\' failed"}')
        self.assertEqual(a.prog.first_error, "error: builder for '/nix/store/x-t.drv' failed")

    def test_a_line_that_is_not_internal_json_passes(self):
        self.assertEqual(self.adapter().feed("plain text"), ["plain text"])


class GoTest(unittest.TestCase):
    def test_package_lines_count_and_a_compile_error_is_the_first_error(self):
        a = bp.GoAdapter(bp.Progress("g-1", "go", "go build", "/tmp/rec"), 5, {"total": 20}, lambda: 0.0)
        run(a, ["example.com/m/util", "github.com/x/y/v2", "# example.com/m", "./main.go:7:2: undefined: z"])
        self.assertEqual((a.prog.done, a.prog.total, a.prog.current), (2, 5, "github.com/x/y/v2"))
        self.assertEqual(a.prog.eta_s, 20)
        self.assertEqual(a.prog.first_error, "./main.go:7:2: undefined: z")

    def test_task_progress_is_sent_without_a_total_once_something_is_done(self):
        self.assertIsNone(bp.task_progress({"total": None, "done": 0}))
        self.assertEqual(json.loads(bp.task_progress({"total": None, "done": 3, "current": "x"})), {"done": 3, "current": "x"})


class EventTest(unittest.TestCase):
    def test_the_event_has_the_common_fields(self):
        p = bp.Progress("i", "cargo", "cargo build", "/c")
        self.assertEqual(set(p.event()), EVENT_KEYS)
        self.assertEqual(p.event()["state"], "running")

    def test_a_bad_state_is_impossible(self):
        with self.assertRaises(ValueError):
            bp.Progress("i", "cargo", "c", "/c").set_state("sleeping")

    def test_the_line_is_a_meter_with_the_crate_and_eta(self):
        p = bp.Progress("i", "cargo", "cargo build", "/c")
        p.total, p.done, p.current, p.eta_s = 80, 12, "serde", 45
        line = bp.progress_line(p)
        for part in ("12/80", "serde", "0:45"):
            self.assertIn(part, line)


class FilterTest(unittest.TestCase):
    """The command line the wrapper pipes through, with a stub emit helper and a temp root."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.emitted = self.root / "emitted"
        stub = self.root / "emit.sh"
        stub.write_text(f'homun_emit_json() {{ printf "%s\\n" "$1" >>"{self.emitted}"; }}\n')
        self.env = dict(os.environ, HOMUN_EMIT_SH=str(stub), HOME=self.tmp.name)

    def cli(self, *args, stdin=""):
        return subprocess.run(
            [sys.executable, "-I", str(ROOT / "container/homun_buildprog.py"), *args],
            input=stdin, capture_output=True, text=True, env=self.env, check=False,
        )

    def filt(self, tool, text, *extra):
        return self.cli(
            "filter", tool, "--id", "x-1", "--cmd", f"{tool} build", "--cwd", "/tmp/rec/app",
            "--root", str(self.root), "--metadata", str(FIX / "cargo-metadata.json"), *extra, stdin=text,
        )

    def test_the_filter_prints_text_writes_the_file_and_emits(self):
        r = self.filt("cargo", "\n".join(CARGO_OK) + "\n")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("Compiling app", r.stdout)
        self.assertNotIn("compiler-artifact", r.stdout)
        data = json.loads((self.root / "progress/x-1.json").read_text())
        self.assertEqual((data["done"], data["total"]), (3, 3))
        self.assertTrue(EVENT_KEYS <= set(data))
        self.assertGreater(data["pgid"], 0)
        events = [json.loads(ln) for ln in self.emitted.read_text().splitlines()]
        self.assertEqual({e["kind"] for e in events}, {"build.progress"})
        self.assertEqual(events[-1]["key"], "x-1")
        self.assertEqual(events[-1]["src"], "build")
        self.assertEqual(events[-1]["data"]["done"], 3)

    def test_finish_sets_the_state_from_the_exit_code_and_stores_the_times(self):
        self.filt("cargo", "\n".join(CARGO_FAIL) + "\n")
        self.cli("finish", "--id", "x-1", "--root", str(self.root), "--exit", "101")
        data = json.loads((self.root / "progress/x-1.json").read_text())
        self.assertEqual(data["state"], "failed")
        self.assertEqual(data["first_error"], "src/main.rs:1:25 error[E0308]: mismatched types")
        self.filt("cargo", "\n".join(CARGO_OK) + "\n")
        self.cli("finish", "--id", "x-1", "--root", str(self.root), "--exit", "0")
        self.assertEqual(json.loads((self.root / "progress/x-1.json").read_text())["state"], "done")
        hist = bp.load_history(self.root / "history.json", "cargo build", "/tmp/rec/app")
        self.assertEqual(set(hist["crates"]), {"a", "b", "app"})

    def test_a_failing_emit_helper_changes_nothing(self):
        (self.root / "emit.sh").write_text("homun_emit_json() { return 7; }\n")
        r = self.filt("cargo", "\n".join(CARGO_OK) + "\n")
        self.assertEqual(r.returncode, 0)
        self.assertIn("Compiling app", r.stdout)
        self.assertTrue((self.root / "progress/x-1.json").exists())

    def test_the_nix_filter_works_the_same(self):
        r = self.filt("nix", "\n".join(NIX_OK) + "\n")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("hi", r.stdout)
        data = json.loads((self.root / "progress/x-1.json").read_text())
        self.assertEqual((data["done"], data["total"], data["tool"]), (1, 1, "nix"))

    def test_a_control_file_nices_the_group_and_is_consumed(self):
        calls = []
        ctl = self.root / "progress" / "c-1.ctl"
        ctl.parent.mkdir(parents=True)
        ctl.write_text("nice\n")
        bp.handle_control(ctl, 4242, lambda *a: calls.append(("prio", *a)), lambda *a: calls.append(("kill", *a)))
        self.assertEqual(calls, [("prio", os.PRIO_PGRP, 4242, 19)])
        self.assertFalse(ctl.exists())

    def test_a_control_file_cancels_with_sigint(self):
        import signal
        calls = []
        ctl = self.root / "c.ctl"
        ctl.write_text("cancel")
        bp.handle_control(ctl, 4242, lambda *a: None, lambda *a: calls.append(a))
        self.assertEqual(calls, [(4242, signal.SIGINT)])

    def test_an_unknown_control_word_is_ignored(self):
        ctl = self.root / "c.ctl"
        ctl.write_text("reboot")
        calls = []
        bp.handle_control(ctl, 4242, lambda *a: calls.append(a), lambda *a: calls.append(a))
        self.assertEqual(calls, [])
        self.assertFalse(ctl.exists())

    def test_no_progress_line_without_a_terminal(self):
        r = self.filt("cargo", "\n".join(CARGO_OK) + "\n")
        self.assertNotIn("\r", r.stdout)
        self.assertNotIn("\x1b", r.stdout)


if __name__ == "__main__":
    io  # keep the import for debugging
    unittest.main()
