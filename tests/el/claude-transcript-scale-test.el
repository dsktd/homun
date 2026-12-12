;;; claude-transcript-scale-test.el --- render-all scales linearly -*- lexical-binding: t; -*-
;; A benchmark-style test: it compares the time per turn of two sizes of one
;; synthetic session, so the machine's speed cancels out.

;;; Code:

(require 'ert)
(require 'json)
(require 'claude-transcript)
(require 'neomoon-test-helper)

(defun claude-transcript-scale-tests--write (file turns)
  "Write a session of TURNS like turns to FILE: a prompt, a reply with a code
block, a Bash call and its result, and a closing line."
  (with-temp-file file
    (dotimes (i turns)
      (let ((time (format "2026-11-18T03:%02d:%02d.000Z" (% (/ i 60) 60) (% i 60)))
            (tool (format "toolu_%d" i)))
        (dolist (entry
                 `(((type . "user") (uuid . ,(format "u%d" i)) (timestamp . ,time)
                    (message (role . "user") (content . ,(format "Prompt %d with `code`" i))))
                   ((type . "assistant") (uuid . ,(format "a%d" i)) (timestamp . ,time)
                    (message (id . ,(format "m%d" i))
                             (content . [((type . "text")
                                          (text . "Some *text*.\n\n- one\n- two\n\n```sh\necho hi\n```"))
                                         ((type . "tool_use") (id . ,tool) (name . "Bash")
                                          (input (command . "ls /tmp") (description . "List")))])))
                   ((type . "user") (uuid . ,(format "r%d" i)) (timestamp . ,time)
                    (message (role . "user")
                             (content . [((type . "tool_result") (tool_use_id . ,tool)
                                          (content . "alpha\nbeta"))])))
                   ((type . "assistant") (uuid . ,(format "b%d" i)) (timestamp . ,time)
                    (message (id . ,(format "n%d" i))
                             (content . [((type . "text") (text . "Done."))])))))
          (insert (json-encode entry) "\n"))))))

(defun claude-transcript-scale-tests--time (turns)
  "Return the seconds one full render of the last TURNS turns takes."
  (garbage-collect)
  (car (benchmark-run 1 (claude-transcript--render turns t))))

(defun claude-transcript-scale-tests--ratio (small big)
  "How many times longer BIG turns take to render than SMALL turns.
Each is the fastest of three renders, taken in turn (small, big, small, ...), so
a busy stretch of the machine falls on both sizes and not on one of them."
  (claude-transcript--render big t)   ; warm: fonts, modes, caches
  (let ((fast-small most-positive-fixnum) (fast-big most-positive-fixnum))
    (dotimes (_ 3)
      (setq fast-small (min fast-small (claude-transcript-scale-tests--time small))
            fast-big (min fast-big (claude-transcript-scale-tests--time big))))
    (message "render-all: %d turns %.3f s, %d turns %.3f s, ratio %.1f"
             small fast-small big fast-big (/ fast-big fast-small))
    (/ fast-big fast-small)))

(ert-deftest claude-transcript-scale-tests-render-all-linear ()
  "Ten times the turns take well under thirty times as long to render.
A quadratic part (a list or marker chain walked per insert) makes the big
render's time per turn grow with the session; the bound leaves room for noise."
  (neomoon-test-with-temp-dir (dir "claude-transcript-scale")
    (let ((file (expand-file-name "session.jsonl" dir))
          (claude-transcript-projects-directory dir))
      (claude-transcript-scale-tests--write file 400)
      (with-temp-buffer
        (claude-transcript-mode)
        (setq claude-transcript--file file)
        ;; A bound loose enough for noise that still catches a gross quadratic
        ;; (100).  Other work on the machine can only
        ;; make a measurement slower, never a quadratic render look linear, so a
        ;; ratio over the bound is measured again before it counts: the test
        ;; fails only when three measurements in a row are over.
        (let ((ratio (claude-transcript-scale-tests--ratio 40 400)))
          (dotimes (_ 2)
            (when (>= ratio 30)
              (setq ratio (claude-transcript-scale-tests--ratio 40 400))))
          (should (< ratio 30)))))))

;;; claude-transcript-scale-test.el ends here
