;;; claude-transcript-arrive-test.el --- ERT: open and resume show the newest message -*- lexical-binding: t; -*-
;; emacs --batch -L container/emacs -l tests/el/claude-transcript-arrive-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'claude-transcript)

(defmacro claude-transcript-arrive-tests--with (follow &rest body)
  "Run BODY in a focused transcript of 200 lines shown in the selected window, point
at the top (a stale restored point), its follow state FOLLOW."
  (declare (indent 1))
  `(let ((buffer (generate-new-buffer "*transcript: arrive*"))
         (focus nil))
     (unwind-protect
         (cl-letf (((symbol-function 'claude-outbox-focused-p) (lambda () t))
                   ((symbol-function 'frame-focus-state) (lambda (&rest _) focus))
                   ;; Batch has no redisplay: the tail is the end, point there
                   ((symbol-function 'neomoon-layout-tail)
                    (lambda (w) (set-window-point
                                 w (with-current-buffer (window-buffer w) (point-max))))))
           (with-current-buffer buffer
             (claude-transcript-mode)
             (let ((inhibit-read-only t))
               (dotimes (i 200) (insert (format "line %d\n" i))))
             (setq claude-transcript-follow ,follow))
           (set-window-buffer (selected-window) buffer)
           ;; the one batch window keeps the follow state an earlier test left
           (set-window-parameter (selected-window) 'claude-transcript-follow nil)
           (set-window-point (selected-window) 1)
           (set-buffer buffer)
           ,@body)
       (kill-buffer buffer))))

(defun claude-transcript-arrive-tests--append (text)
  "Append TEXT the way new entries arrive."
  (claude-transcript--keeping-windows
   1 (lambda () (let ((inhibit-read-only t))
                  (save-excursion (goto-char (point-max)) (insert text))))))

(ert-deftest claude-transcript-arrive-cold-start ()
  "A restored layout with a stale point shows the end; the catch-up that follows
keeps the focused window there; after the user's first command it no longer moves."
  (claude-transcript-arrive-tests--with 'on
    (run-hooks 'neomoon-layout-restored-hook)
    (should (= (window-point) (point-max)))
    (claude-transcript-arrive-tests--append "caught up\n")
    (should (= (window-point) (point-max)))
    (let ((this-command 'handle-focus-in)) (claude-transcript--follow-check))
    (should claude-transcript--arrived)
    (let ((this-command 'previous-line)) (claude-transcript--follow-check))
    (should-not claude-transcript--arrived)
    (set-window-point (selected-window) 100)
    (let ((before (window-point)))
      (claude-transcript-arrive-tests--append "live\n")
      (should (= (window-point) before)))))

(ert-deftest claude-transcript-arrive-resume ()
  "A frame that gains focus shows the end and keeps it while entries catch up."
  (claude-transcript-arrive-tests--with 'on
    (let ((claude-transcript--focused nil))
      (setq focus t)
      (claude-transcript--focus-change)
      (should (= (window-point) (point-max)))
      (claude-transcript-arrive-tests--append "caught up\n")
      (should (= (window-point) (point-max)))
      ;; Focus staying put is no new resume
      (setq claude-transcript--arrived nil)
      (set-window-point (selected-window) 1)
      (claude-transcript--focus-change)
      (should (= (window-point) 1)))))

(ert-deftest claude-transcript-arrive-press-keeps-point ()
  "A press right after a resume (still arrived): a streamed entry moves nothing
until the release, so the click lands on what was under the pointer."
  (claude-transcript-arrive-tests--with 'on
    (run-hooks 'neomoon-layout-restored-hook)
    (set-window-point (selected-window) 100)
    (let ((widgetry-mouse-down (float-time)))
      (claude-transcript-arrive-tests--append "streamed\n")
      (should (= (window-point) 100)))
    ;; Released: the next entry is followed again
    (claude-transcript-arrive-tests--append "after the release\n")
    (should (= (window-point) (point-max)))))

(ert-deftest claude-transcript-arrive-scrolled-up-stays ()
  "The user scrolled up in this session (following paused): open and resume leave point."
  (claude-transcript-arrive-tests--with 'paused
    (let ((claude-transcript--focused nil))
      (run-hooks 'neomoon-layout-restored-hook)
      (setq focus t)
      (claude-transcript--focus-change)
      (should (= (window-point) 1))
      (claude-transcript-arrive-tests--append "new\n")
      (should (= (window-point) 1)))))

(ert-deftest claude-transcript-arrive-focused-at-end-follows ()
  "Focused after the first command: point at the end keeps following new entries,
point away from it stays put."
  (claude-transcript-arrive-tests--with 'on
    (setq claude-transcript--arrived nil)
    (set-window-point (selected-window) (point-max))
    (claude-transcript-arrive-tests--append "at end\n")
    (should (= (window-point) (point-max)))
    (set-window-point (selected-window) 100)
    (claude-transcript-arrive-tests--append "away\n")
    (should (= (window-point) 100))))

;;; claude-transcript-arrive-test.el ends here
