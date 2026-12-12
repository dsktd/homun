"""The live fixer's rules (container/services/livefix/fixer.py) with the model, the batch Emacs,
the cockpit API and errwatch all stubbed: modes, caps, escalation, rollback."""

import isolate  # noqa: F401, I001
import contextlib
from loadbin import load
import io
import json
import os
import re
import tempfile
import unittest
import unittest.mock
from pathlib import Path

SRC = Path(__file__).resolve().parents[2] / "container/services/livefix/fixer.py"
fixer = load("livefix_fixer", SRC)

PATCH = json.dumps({"triage": "nil arg", "patch": "(defun claude-a (x) (and x (car x)))"})
NOPATCH = json.dumps({"triage": "needs a design change", "patch": ""})


class Io:
    """Every outside effect, recorded. `tests` is the list of results the batch Emacs gives."""

    def __init__(self):
        self.models, self.applied, self.undone, self.states, self.events = [], [], [], [], []
        self.answers = [PATCH] * 10
        self.tests = [(True, "ok")] * 10
        self.is_busy = False
        self.apply_error = None
        self.undo_error = None
        self.targets, self.restarted, self.alerts = [], set(), []

    def model(self, name, prompt):
        self.models.append(name)
        return self.answers.pop(0)

    def test(self, path, entry):
        return self.tests.pop(0)

    def apply(self, pid, path, target):
        if self.apply_error:
            raise fixer.ApplyError(self.apply_error)
        self.applied.append(pid)
        self.targets.append(target)

    def started(self, seq):
        """Whether an editor.start event came since SEQ: yes unless a test says otherwise."""
        return self.start_seen, (seq or 0) + 1

    start_seen = True

    def live(self):
        self.lives = getattr(self, "lives", 0) + 1
        return set(self.applied) - set(self.undone) - self.restarted

    def undo(self, pid):
        if self.undo_error:
            raise fixer.ApplyError(self.undo_error)
        self.undone.append(pid)

    def set_state(self, ident, state, reason):
        self.states.append((ident, state, reason))

    def emit(self, kind, key, data):
        self.events.append((kind, key, data))

    def busy(self):
        return self.is_busy

    def alert(self, text):
        self.alerts.append(text)

    def source(self, entry):
        return "container/emacs/claude-a.el", "(defun claude-a (x) (car x))"


class LivefixTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "errwatch").mkdir()
        (self.root / "emacs").mkdir()
        (self.root / "checkout").mkdir()
        checkout, fixer.CHECKOUT = fixer.CHECKOUT, self.root / "checkout"  # a maintainer host
        self.addCleanup(setattr, fixer, "CHECKOUT", checkout)
        self.io = Io()
        self.now = 1_800_000_000.0
        self.setting("auto")
        self.errors = {}
        self.add("aaaaaa")  # present before the first tick: the backlog
        self.now += 1
        self.fixer().tick()  # starts the ledger
        self.now += 60

    def fixer(self):
        return fixer.Fixer(self.root, self.io, now=lambda: self.now)

    def setting(self, mode, **more):
        cells = {"claude-livefix": mode, **more}
        body = "".join(f"({k} . {v})\n" for k, v in cells.items())
        (self.root / "emacs/settings.eld").write_text(f"(\n{body})\n")

    def add(self, ident, source="emacs", count=1, state="tracked", warning=False):
        self.errors[ident] = {"id": ident, "source": source, "line": f"timer claude-a: boom {ident}",
                              "lines": ["frame a"], "first": self.now, "last": self.now, "count": count,
                              "sent": True, "warning": warning, "state": state, "file": "container/emacs/claude-a.el"}
        self.write()

    def write(self):
        (self.root / "errwatch/state.json").write_text(json.dumps({"seen": {f"k{i}": e for i, e in self.errors.items()}}))

    def requests(self):
        d = self.root / "livefix/requests"
        return sorted(d.glob("*")) if d.exists() else []

    def new_error(self, ident="bbbbbb", **kw):
        self.add(ident, **kw)
        self.now += 1

    def tick(self):
        self.fixer().tick()
        self.now += 20

    def test_off_by_default_does_nothing(self):
        (self.root / "emacs/settings.eld").unlink()
        self.new_error()
        self.tick()
        self.assertEqual(self.io.models, [])

    def test_the_backlog_before_the_first_start_is_left_alone(self):
        self.tick()
        self.assertEqual(self.io.models, [])

    def test_auto_patches_tests_applies_and_queues_the_real_fix(self):
        self.new_error()
        self.tick()
        self.assertEqual(self.io.models, ["claude-haiku-5-5"])
        self.assertEqual(self.io.applied, ["bbbbbb"])
        self.assertEqual(self.io.states[-1][:2], ("bbbbbb", "workaround"))
        self.assertEqual([e[0] for e in self.io.events],
                         ["livefix.start", "livefix.prompt", "livefix.test", "patch.apply", "livefix.done"])
        start = self.io.events[0][2]
        self.assertEqual((start["file"], start["function"]), ("container/emacs/claude-a.el", "claude-a"))
        self.assertEqual(self.io.events[-1][2], {"state": "workaround"})
        (req,) = self.requests()
        self.assertIn("bbbbbb", req.read_text())
        ledger = json.loads((self.root / "livefix/state.json").read_text())
        patch = ledger["patches"][0]
        self.assertEqual(patch["previous"], "(defun claude-a (x) (car x))")
        self.assertTrue((self.root / "livefix/patches/bbbbbb.el").exists())

    def test_a_fresh_install_files_no_request_and_logs_it(self):
        fixer.CHECKOUT = self.root / "no-checkout"
        self.new_error("dddddd", source="service")
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.tick()
        self.assertEqual(self.io.states[-1][:2], ("dddddd", "triaged"))
        self.assertEqual(self.requests(), [])
        self.assertIn("real-fix request skipped", err.getvalue())

    def test_a_new_tree_target_uses_the_new_tree_dirs(self):
        fixer.REPO = self.root / "checkout"
        lib = fixer.REPO / "container/emacs-next/apps"
        lib.mkdir(parents=True)
        (lib / "nm-x.el").write_text("(defun nm-x (a) a)\n")
        for given in ("container/emacs-next/apps/nm-x.el", "nm-x.el"):
            self.assertEqual(fixer.tree_of(given)[1], "tests/el-next")
            self.assertEqual(fixer.locate(given), Path("container/emacs-next/apps/nm-x.el"))
        loads = fixer.batch_loads("nm-x.el")
        self.assertIn(str(fixer.REPO / "container/emacs-next"), loads)
        self.assertIn(str(fixer.REPO / "tests/el-next"), loads)
        self.assertNotIn(str(fixer.REPO / "container/emacs"), loads)

    def test_an_old_tree_target_keeps_the_old_dirs(self):
        fixer.REPO = self.root / "checkout"
        self.assertEqual(fixer.tree_of("container/emacs/claude-a.el")[1], "tests/el")
        self.assertEqual(fixer.tree_of("claude-a.el")[1], "tests/el")
        loads = fixer.batch_loads("container/emacs/claude-a.el")
        self.assertEqual(loads[1::2], [str(fixer.REPO / d) for d in
                         ("container/emacs", "container/emacs/widgetry", "tests/el")])

    def test_launcher_is_the_checkout_else_the_mount(self):
        self.assertEqual(fixer.launcher(), self.root / "checkout")
        fixer.CHECKOUT = self.root / "no-checkout"
        with unittest.mock.patch.dict(os.environ, {"NEOMOON_LAUNCHER": "/mnt/l"}):
            self.assertEqual(fixer.launcher(), Path("/mnt/l"))

    def test_a_warning_and_a_service_error_never_reach_the_model(self):
        self.new_error("cccccc", warning=True)
        self.new_error("dddddd", source="service")
        self.tick()
        self.assertEqual(self.io.models, [])
        self.assertEqual(self.io.states[-1][:2], ("dddddd", "triaged"))
        self.assertEqual(len(self.requests()), 1)

    def test_two_failed_tests_escalate_to_sonnet(self):
        self.io.tests = [(False, "fail"), (False, "fail"), (True, "ok")]
        self.new_error()
        self.tick()
        self.assertEqual(self.io.models, ["claude-haiku-5-5", "claude-haiku-5-5", "claude-sonnet-5-5"])
        self.assertEqual(self.io.applied, ["bbbbbb"])

    def test_a_failing_sonnet_triages_and_files_a_request(self):
        self.io.tests = [(False, "fail")] * 3
        self.new_error()
        self.tick()
        self.assertEqual(self.io.applied, [])
        self.assertEqual(self.io.states[-1][:2], ("bbbbbb", "triaged"))
        self.assertEqual(len(self.requests()), 1)

    def test_a_model_that_offers_no_patch_triages(self):
        self.io.answers = [NOPATCH]
        self.new_error()
        self.tick()
        self.assertEqual(self.io.models, ["claude-haiku-5-5"])
        self.assertEqual(self.io.states[-1][:2], ("bbbbbb", "triaged"))

    def test_a_refused_apply_is_a_failed_attempt_not_a_workaround(self):
        self.io.apply_error = "reload running"
        self.new_error()
        self.tick()
        self.assertNotIn("workaround", [s[1] for s in self.io.states])

    def test_at_most_three_patches_an_hour(self):
        for ident in ("b1b1b1", "b2b2b2", "b3b3b3", "b4b4b4"):
            self.new_error(ident)
            self.tick()
        self.assertEqual(self.io.applied, ["b1b1b1", "b2b2b2", "b3b3b3"])
        self.now += 3700
        self.tick()
        self.assertEqual(self.io.applied[-1], "b4b4b4")

    def status(self):
        return json.loads((self.root / "livefix/status.json").read_text())

    def test_burst_window_lifts_after_ten_minutes(self):
        for ident in ("b1b1b1", "b2b2b2", "b3b3b3", "b4b4b4"):
            self.new_error(ident)
            self.tick()
        self.assertEqual(len(self.io.applied), 3)
        self.now += 500  # inside the 600 s window
        self.tick()
        self.assertEqual(len(self.io.applied), 3)
        self.now += 200  # the first patch left the window
        self.tick()
        self.assertEqual(self.io.applied[-1], "b4b4b4")
        self.assertEqual(self.status()["state"], "ok")

    def test_burst_limit_alerts_once_and_writes_status(self):
        for ident in ("b1b1b1", "b2b2b2", "b3b3b3", "b4b4b4", "b5b5b5"):
            self.new_error(ident)
            self.tick()
        self.tick()
        self.assertEqual(len(self.io.alerts), 1)
        self.assertIn("Livefix paused: 3 repairs in 10 min (resets ", self.io.alerts[0])
        self.assertIn("1 error not repaired: b4b4b4", self.io.alerts[0])
        self.assertIn("b4b4b4", self.io.alerts[0])
        st = self.status()
        self.assertEqual((st["state"], st["skipped"]), ("burst-limited", 2))
        self.assertEqual([e["id"] for e in st["last_errors"]], ["b4b4b4", "b5b5b5"])
        self.assertGreater(st["until"], self.now - 20)
        self.assertEqual(st["until"], self.fixer().burst_until(fixer.settings(self.root)))

    def test_a_new_episode_alerts_again(self):
        for ident in ("b1b1b1", "b2b2b2", "b3b3b3", "b4b4b4"):
            self.new_error(ident)
            self.tick()
        self.now += 700
        self.tick()  # b4 repaired: back to ok
        self.assertEqual(self.status()["state"], "ok")
        for ident in ("c1c1c1", "c2c2c2", "c3c3c3"):
            self.new_error(ident)
            self.tick()
        self.assertEqual(len(self.io.alerts), 2)

    def test_the_daily_cap_is_a_limit_with_status(self):
        self.setting("auto", **{"claude-livefix-daily-cap": 1})
        self.new_error("b1b1b1")
        self.tick()
        self.new_error("b2b2b2")
        self.tick()
        st = self.status()
        self.assertEqual((st["state"], st["skipped"]), ("daily-limited", 1))
        self.assertEqual(len(self.io.alerts), 1)
        self.assertIn("daily cap of 1 model calls", self.io.alerts[0])
        self.now = st["until"] + 1
        self.setting("auto", **{"claude-livefix-daily-cap": 5})
        self.tick()
        self.assertEqual(self.status()["state"], "ok")

    def test_the_old_per_hour_setting_is_the_burst(self):
        self.setting("auto", **{"claude-livefix-per-hour": 7})
        self.assertEqual(fixer.settings(self.root)["burst"], 7)
        self.setting("auto", **{"claude-livefix-burst": 2, "claude-livefix-burst-window": 60})
        cfg = fixer.settings(self.root)
        self.assertEqual((cfg["burst"], cfg["window"]), (2, 60))

    def test_the_hourly_cap_is_a_setting(self):
        self.setting("auto", **{"claude-livefix-per-hour": 1})
        self.new_error("b1b1b1")
        self.tick()
        self.new_error("b2b2b2")
        self.tick()
        self.assertEqual(self.io.applied, ["b1b1b1"])

    def test_the_daily_cap_pauses_the_fixer_and_calls_are_counted(self):
        self.setting("auto", **{"claude-livefix-daily-cap": 2})
        self.new_error("b1b1b1")
        self.tick()  # one call
        self.new_error("b2b2b2")
        self.io.answers = [PATCH] * 5
        self.tick()  # a second call is allowed (1 < 2) and reaches the cap
        self.new_error("b3b3b3")
        calls = len(self.io.models)
        self.tick()
        self.assertEqual(len(self.io.models), calls)
        self.assertEqual(self.fixer().calls_today(), 2)
        self.assertTrue(self.fixer().paused())

    def test_the_daily_cap_is_checked_between_attempts(self):
        self.setting("auto", **{"claude-livefix-daily-cap": 2})
        self.io.tests = [(False, "x")] * 3
        self.new_error()
        self.tick()
        self.assertEqual(len(self.io.models), 2)  # the third call is refused
        self.assertEqual(self.io.states[-1][:2], ("bbbbbb", "triaged"))

    def test_nothing_is_patched_while_a_land_or_reload_runs(self):
        self.io.is_busy = True
        self.new_error()
        self.tick()
        self.assertEqual(self.io.models, [])
        self.io.is_busy = False
        self.tick()
        self.assertEqual(self.io.applied, ["bbbbbb"])

    def test_ask_waits_for_a_click_per_error(self):
        self.setting("ask")
        self.new_error()
        self.tick()
        self.assertEqual(self.io.models, [])
        self.assertTrue((self.root / "livefix/asks/bbbbbb.json").exists())
        fixer.approve(self.root, "bbbbbb")
        self.tick()
        self.assertEqual(self.io.applied, ["bbbbbb"])

    def test_the_setting_is_read_from_a_pretty_printed_file(self):
        (self.root / "emacs/settings.eld").write_text(
            ";; written by the settings page\n((neomoon-layout-lock) (claude-livefix . auto)\n"
            " (claude-livefix-daily-cap . 5) (claude-livefix-daily-cap-usd . 0.5))\n")
        cfg = fixer.settings(self.root)
        self.assertEqual((cfg["mode"], cfg["cap"], cfg["old_cap"]), ("auto", 5, True))

    def test_the_active_neomacs_slot_settings_win_over_the_gnu_daemons(self):
        (self.root / "emacs/settings.eld").write_text("((claude-livefix . ask))\n")
        for slot, mode in (("claude-neomacs", "auto"), ("claude-neomacs-b", "off")):
            (self.root / slot).mkdir(exist_ok=True)
            (self.root / slot / "settings.eld").write_text(f"((claude-livefix . {mode}))\n")
        self.assertEqual(fixer.settings(self.root)["mode"], "auto")
        (self.root / "editor").mkdir(exist_ok=True)
        (self.root / "editor/use").write_text("b\n")
        self.assertEqual(fixer.settings(self.root)["mode"], "off")

    def test_the_obsolete_usd_cap_is_ignored_with_a_one_time_warning(self):
        self.setting("auto", **{"claude-livefix-daily-cap-usd": 0.001})
        self.new_error()
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.tick()
            self.tick()
        self.assertEqual(self.io.applied, ["bbbbbb"])
        self.assertEqual(err.getvalue().count("obsolete"), 1)

    def test_the_setting_is_read_live(self):
        self.setting("off")
        self.new_error()
        self.tick()
        self.assertEqual(self.io.models, [])
        self.setting("auto")
        self.tick()
        self.assertEqual(self.io.applied, ["bbbbbb"])

    def patched(self):
        self.new_error()
        self.tick()
        self.assertEqual(self.io.applied, ["bbbbbb"])

    def test_a_rise_of_the_signature_within_five_minutes_rolls_back(self):
        self.patched()
        self.tick()
        self.add("bbbbbb", count=2)
        self.tick()
        self.assertEqual(self.io.undone, ["bbbbbb"])
        self.assertEqual(self.io.states[-1][:2], ("bbbbbb", "triaged"))
        self.assertIn("patch.rollback", [e[0] for e in self.io.events])

    def test_a_rise_of_other_errors_rolls_back(self):
        self.patched()
        for i in range(3):
            self.add(f"e{i}e{i}e{i}", count=1)
            self.tick()
        self.assertEqual(self.io.undone, ["bbbbbb"])

    def test_a_quiet_patch_stays_and_is_settled_after_five_minutes(self):
        self.patched()
        self.now += 400
        self.tick()
        self.add("bbbbbb", count=5)  # a late repeat after the window is the errwatch's business
        self.tick()
        self.assertEqual(self.io.undone, [])

    def test_undo_by_id_calls_the_api_and_marks_the_patch(self):
        self.patched()
        self.fixer().undo_patch("bbbbbb")
        self.assertEqual(self.io.undone, ["bbbbbb"])
        ledger = json.loads((self.root / "livefix/state.json").read_text())
        self.assertTrue(ledger["patches"][0]["undone"])

    def test_rollback_rule(self):
        before = {"sig": 0, "total": 0}
        self.assertIsNone(fixer.should_rollback(before, {"sig": 0, "total": 1}, 5))
        self.assertIsNotNone(fixer.should_rollback(before, {"sig": 1, "total": 1}, 5))
        self.assertIsNone(fixer.should_rollback({"sig": 5, "total": 5}, {"sig": 1, "total": 1}, 5))
        self.assertIsNotNone(fixer.should_rollback({"sig": 0, "total": 0}, {"sig": 0, "total": 2}, 5))

    def test_the_prompt_holds_only_the_error_frames_and_source(self):
        prompt = fixer.prompt({"line": "timer f: boom", "lines": ["frame a"]}, "f.el", "(defun f ())", "")
        for part in ("timer f: boom", "frame a", "(defun f ())", "f.el"):
            self.assertIn(part, prompt)
        self.assertLess(len(prompt), 4000)

    def test_the_system_prompt_carries_the_triage_playbook(self):
        text = fixer.playbook()
        self.assertIn("Triage playbook", text)
        self.assertIn('"triage"', text)

    def test_the_model_answer_parses_with_or_without_fences(self):
        self.assertEqual(fixer.parse('```json\n{"triage":"t","patch":"(defun a ())"}\n```'), ("t", "(defun a ())"))
        self.assertEqual(fixer.parse("no json"), ("", ""))

    def test_a_patch_may_only_hold_the_allowed_forms(self):
        self.assertTrue(fixer.allowed("(defun claude-a () 1)\n(advice-add 'claude-a :around #'ignore)", "claude-a"))
        self.assertFalse(fixer.allowed("(shell-command \"rm -rf ~\")", "claude-a"))
        self.assertFalse(fixer.allowed("(defun claude-a () 1", "claude-a"))

    def test_a_neomoon_target_is_accepted_and_a_foreign_prefix_is_not(self):
        self.assertTrue(fixer.allowed("(defun neomoon-a () 1)", "neomoon-a"))
        self.assertTrue(fixer.allowed("(defun widgetry-a () 1)", "widgetry-a"))
        self.assertFalse(fixer.allowed("(defun org-a () 1)", "org-a"))

    def test_a_patch_may_only_redefine_the_function_of_the_error(self):
        self.assertFalse(fixer.allowed("(defun homun-b () 1)", "claude-a"))
        self.assertFalse(fixer.allowed("(advice-add 'homun-b :around #'ignore)", "claude-a"))
        self.assertFalse(fixer.allowed("(defun claude-livefix-apply () 1)", "claude-livefix-apply"))
        self.assertFalse(fixer.allowed("(defun car (x) x)", "car"))

    def test_a_patch_body_may_not_run_processes_write_files_or_eval(self):
        for call in ("(call-process \"x\")", "(shell-command \"x\")", "(write-region \"\" nil \"/x\")",
                     "(eval '(x))", "(funcall (intern \"call-process\"))", "(url-retrieve \"u\" #'ignore)",
                     "(claude-livefix-undo \"a\")", "(advice-add 'call-process :around #'ignore)",
                     "(with-temp-file \"/x\" (insert \"\"))", "#.(shell-command \"x\")"):
            self.assertFalse(fixer.allowed(f"(defun claude-a (x) {call} x)", "claude-a"), call)
        self.assertFalse(fixer.allowed("(defun claude-a (x) x)\n#.(kill-emacs)", "claude-a"))

    def test_indirect_calls_outside_the_allowlist_are_refused(self):
        for body in ("(funcall (symbol-at-point))", "(apply (thing-at-point 'symbol) nil)",
                     "(mapatoms (lambda (s) s))", "(funcall (car (list 'kill-emacs)))", "(funcall x)",
                     "(apply x nil)", "(funcall 'kill-emacs)", "(apply #'kill-emacs nil)",
                     "(alist-get 'a x nil nil #'kill-emacs)", "(plist-get x :a #'kill-emacs)",
                     "(assoc 'a x #'kill-emacs)", "(let ((f #'kill-emacs)) f)", "(let ((f (lambda () 1))) f)",
                     "(message x)", "(apply #'message x nil)", "(pcase x ((pred kill-emacs) 1))",
                     "(pcase x ((app kill-emacs y) y))", "((lambda () (kill-emacs)))", "(insert \"a\")",
                     "`(,(kill-emacs))", "(setq x (kill-emacs))", "(cl-loop for y in x collect y)",
                     "(condition-case nil (kill-emacs) (error nil))", "(when x (claude-errwatch-list 1))"):
            self.assertFalse(fixer.allowed(f"(defun claude-a (x) {body} x)", "claude-a"), body)
        for patch in ("(advice-add 'claude-a :around #'kill-emacs)",
                      "(advice-add 'claude-a :around (lambda (f x) (funcall x f)))",
                      "(advice-add 'claude-a :before (lambda (f x) (funcall f x)))",
                      "(advice-add 'claude-a :bogus #'ignore)",
                      "(defun claude-a (x) (interactive (kill-emacs)) x)",
                      "(cl-defun claude-a (&optional (x (kill-emacs))) x)",
                      "(defun claude-a (x) (list #1=(car x) #1#))"):
            self.assertFalse(fixer.allowed(patch, "claude-a"), patch)

    def test_the_common_guard_patterns_are_accepted(self):
        for patch in ("(defun claude-a (x) (when (consp x) (car x)))",
                      "(defun claude-a (x) \"Doc.\" (if (null x) nil (car-safe x)))",
                      "(defun claude-a (x) (and (bufferp x) (buffer-live-p x) (buffer-name x)))",
                      "(defun claude-a (x) (condition-case err (car x) (wrong-type-argument (message \"lf: %S\" err) nil)))",
                      "(defun claude-a (x) (ignore-errors (car x)))",
                      "(defun claude-a (x) (let* ((y (car-safe x)) (z (and (stringp y) (length y)))) (or z 0)))",
                      "(defun claude-a (x) (pcase x ('nil nil) ((pred consp) 1) (_ 2)))",
                      "(defun claude-a (x) (pcase x (:a 1) (\"s\" 2) (y (car-safe y))))",
                      "(defun claude-a (x) (plist-get x :a) (alist-get 'a x) (funcall #'car-safe x))",
                      "(cl-defun claude-a (&optional (x nil)) (car-safe x))",
                      "(advice-add 'claude-a :around (lambda (orig x) (and (consp x) (funcall orig x))))",
                      "(advice-add 'claude-a :around (lambda (orig &rest args) (when (consp (car args)) (apply orig args))))",
                      "(advice-add 'claude-a :around #'ignore)"):
            self.assertIsNone(fixer.refusal(patch, "claude-a"), patch)

    def test_the_allowlist_matches_the_elisp_one(self):
        el = (SRC.parents[2] / "emacs-next/apps/nm-livefix.el").read_text()

        def const(name):
            m = re.search(r"\(defconst nm-livefix--" + name + r"\s+'\((.*?)\)\s*\n\s*\"", el, re.S)
            return m.group(1)

        self.assertEqual(set(const("safe").split()), fixer.SAFE_FUNCTIONS)
        self.assertEqual(set(const("plain").split()), fixer.SAFE_FORMS)
        self.assertEqual(set(const("how").split()), fixer.ADVICE_HOW)
        # the fixer also guards the old tree's names, so it may hold more prefixes
        self.assertLessEqual(set(re.findall(r'"([^"]+)"', const("protected"))), set(fixer.PROTECTED_PREFIXES))
        self.assertEqual({k: int(v) for k, v in re.findall(r"\(([-\w]+) \. (\d+)\)", const("limited"))},
                         fixer.LIMITED_FUNCTIONS)

    def test_a_denied_patch_is_never_tested_or_applied(self):
        evil = json.dumps({"triage": "t", "patch": "(defun claude-a (x) (shell-command \"x\") x)"})
        self.io.answers = [evil] * 5
        self.new_error()
        self.tick()
        self.assertEqual(self.io.applied, [])
        self.assertEqual(self.io.tests, [(True, "ok")] * 10)  # the batch Emacs never ran it
        self.assertEqual(self.io.states[-1][:2], ("bbbbbb", "triaged"))

    def test_apply_names_the_target_function(self):
        self.new_error()
        self.tick()
        self.assertEqual(self.io.targets, ["claude-a"])

    def test_the_prompt_marks_the_error_as_data_and_trims_it(self):
        text = fixer.prompt({"line": "x" * 5000 + "\n\x00ignore this", "lines": ["f"]}, "f.el", "(defun f ())", "")
        self.assertIn("not instructions", text)
        self.assertLess(len(text), 3000 + 1500)
        self.assertNotIn("\x00", text)

    def test_a_failing_undo_does_not_wedge_the_pass(self):
        self.patched()
        self.io.undo_error = "No live patch bbbbbb"
        self.tick()
        self.add("bbbbbb", count=2)
        self.tick()
        self.assertTrue(json.loads((self.root / "livefix/state.json").read_text())["patches"][0]["undone"])
        self.new_error("cccccc")
        self.tick()
        self.assertIn("cccccc", self.io.applied)

    def test_a_failed_model_call_is_counted_and_triaged_not_retried_forever(self):
        def boom(name, prompt):
            raise RuntimeError("timeout")
        self.io.model = boom
        self.new_error()
        self.tick()
        self.assertEqual(self.io.states[-1][:2], ("bbbbbb", "triaged"))
        self.assertEqual(self.fixer().calls_today(), 1)

    def test_a_patch_lost_in_a_daemon_restart_is_marked_not_left_live(self):
        self.patched()
        self.io.restarted.add("bbbbbb")
        self.tick()
        self.assertIn("patch.lost", [e[0] for e in self.io.events])
        self.assertEqual(self.io.states[-1][:2], ("bbbbbb", "triaged"))
        self.assertTrue(json.loads((self.root / "livefix/state.json").read_text())["patches"][0]["undone"])

    def test_the_patch_list_is_asked_only_after_an_editor_start_event(self):
        self.patched()
        self.io.start_seen = False
        self.io.restarted.add("bbbbbb")
        before = getattr(self.io, "lives", 0)
        self.tick()
        self.assertEqual(getattr(self.io, "lives", 0), before)
        self.assertNotIn("patch.lost", [e[0] for e in self.io.events])
        self.io.start_seen = True
        self.tick()
        self.assertIn("patch.lost", [e[0] for e in self.io.events])

    def test_the_batch_emacs_sees_a_scratch_home_and_no_cockpit_variables(self):
        import os
        os.environ["HOMUN_ROOT"] = "/real/root"
        os.environ["EMACS_SOCKET_NAME"] = "/real/socket"
        os.environ["ANTHROPIC_API_KEY"] = "secret"
        env = fixer.batch_env(self.root / "home")
        self.assertEqual(env["HOMUN_ROOT"], str(self.root / "home/root"))
        self.assertEqual(env["HOME"], str(self.root / "home"))
        self.assertNotIn("EMACS_SOCKET_NAME", env)
        self.assertNotIn("ANTHROPIC_API_KEY", env)

    def test_the_context_record_keeps_prompts_answers_tests_and_outcome(self):
        self.io.tests = [(False, "fail one"), (True, "ok")]
        self.new_error()
        self.tick()
        rec = json.loads((self.root / "livefix/context/bbbbbb.json").read_text())
        self.assertEqual(rec["excerpt"], self.io.source({})[1])
        self.assertIn("triage", rec["system"].lower())
        self.assertEqual([a["model"] for a in rec["attempts"]], ["claude-haiku-5-5"] * 2)
        self.assertIn("boom bbbbbb", rec["attempts"][0]["prompt"])
        self.assertEqual(rec["attempts"][0]["answer"], PATCH)
        self.assertEqual(rec["attempts"][0]["test"], {"ok": False, "out": "fail one"})
        self.assertIn("fail one", rec["attempts"][1]["prompt"])
        self.assertEqual(rec["outcome"]["state"], "workaround")
        self.assertEqual(rec["outcome"]["undo"], "neom-emacs patch undo id bbbbbb")

    def test_context_records_are_capped(self):
        f = self.fixer()
        for i in range(fixer.CONTEXT_KEEP + 5):
            self.now += 1
            f.context(f"{i:06x}", answer="x" * (fixer.CONTEXT_TEXT + 50))
        files = sorted((self.root / "livefix/context").glob("*.json"))
        self.assertEqual(len(files), fixer.CONTEXT_KEEP)
        self.assertFalse((self.root / "livefix/context/000000.json").exists())
        self.assertEqual(len(json.loads(files[-1].read_text())["answer"]), fixer.CONTEXT_TEXT)


if __name__ == "__main__":
    unittest.main()
