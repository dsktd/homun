;;; claude-remote-home-talk-bottom-test.el --- The phone's Talk tab doubles as Bottom  -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'claude-remote-home)
(require 'claude-transcript)

(defvar claude-remote-home-talk-bottom-test--opened nil "Files `claude-transcript-open' was asked for.")

(defun claude-remote-home-talk-bottom-test--tap (label)
  "Tap LABEL in the bottom line as the transcript window draws it, from the selected window."
  (let* ((line (with-selected-window (neomoon-layout-window 'transcript) (claude-remote-home-tabs)))
         (i (or (string-search label line) (error "No %s in %S" label line))))
    (funcall (lookup-key (get-text-property i 'keymap line) [mode-line mouse-1]))))

(defmacro claude-remote-home-talk-bottom-test--phone (&rest body)
  "Run BODY on a phone: the streamed transcript (200 lines, shown from its top, not
following) over a selected compose window.  `talk' and `compose' are the windows."
  (declare (indent 0))
  `(save-window-excursion
     (delete-other-windows)
     (let* ((neomoon-layout-phone t) (claude-transcript-phone t)
            (claude-phone-view 'talk) (claude-remote-home--view 'talk)
            (talk (selected-window)) (compose (split-window talk -4))
            (file "/tmp/streamed.jsonl"))
       (setq claude-remote-home-talk-bottom-test--opened nil)
       (cl-letf (((symbol-function 'claude-remote-transcript-file) (lambda () file))
                 ((symbol-function 'claude-transcript-open)
                  (lambda (f) (push f claude-remote-home-talk-bottom-test--opened))))
         (with-temp-buffer
           (claude-transcript-mode)
           (let ((inhibit-read-only t)) (dotimes (i 200) (insert (format "line %d\n" i))))
           (setq-local claude-transcript--file file)
           (set-window-buffer talk (current-buffer))
           (set-window-parameter talk 'neomoon-region 'transcript)
           (set-window-start talk (point-min))
           (set-window-point talk (point-min))
           (set-window-parameter talk 'claude-transcript-follow (cons nil 1))
           (unwind-protect
               (with-temp-buffer
                 (set-window-buffer compose (current-buffer))
                 (select-window compose)
                 ,@body)
             (set-window-parameter talk 'neomoon-region nil)
             (set-window-parameter talk 'claude-transcript-follow nil)))))))

(ert-deftest claude-remote-home-talk-from-another-tab-opens-the-transcript ()
  "Talk tapped while Board is the tab shown opens the streamed transcript; it does not scroll."
  (claude-remote-home-talk-bottom-test--phone
    (setq claude-phone-view 'board)
    (claude-remote-home-talk-bottom-test--tap "Talk")
    (should (equal claude-remote-home-talk-bottom-test--opened (list file)))
    (should (eq claude-phone-view 'talk))
    (should (= (window-point talk) (with-current-buffer (window-buffer talk) (point-min))))))

(ert-deftest claude-remote-home-talk-on-talk-is-bottom ()
  "Talk tapped while it is the tab shown puts the transcript at its end, following again,
and leaves the selected window (the compose text) selected."
  (claude-remote-home-talk-bottom-test--phone
    (claude-remote-home-talk-bottom-test--tap "Bottom")
    (should-not claude-remote-home-talk-bottom-test--opened)
    (should (= (window-point talk) (with-current-buffer (window-buffer talk) (point-max))))
    (should (claude-transcript--following-p talk))
    (should (eq (selected-window) compose))))

(ert-deftest claude-remote-home-talk-on-another-transcript-opens-the-streamed-one ()
  "Talk shown, but its window holds another transcript (a subagent's): Talk goes back to
the streamed one, as before."
  (claude-remote-home-talk-bottom-test--phone
    (with-current-buffer (window-buffer talk) (setq-local claude-transcript--file "/tmp/agent.jsonl"))
    (claude-remote-home-talk-bottom-test--tap "Talk")
    (should (equal claude-remote-home-talk-bottom-test--opened (list file)))))

(ert-deftest claude-remote-home-talk-label-says-what-a-tap-does ()
  "The Talk pill reads \"↓ Bottom\" only while a tap would scroll: Talk shown and scrolled up."
  (claude-remote-home-talk-bottom-test--phone
    (cl-flet ((line () (with-selected-window talk (claude-remote-home-tabs))))
      (should (string-search "↓ Bottom" (line)))
      (should-not (string-search "Talk" (line)))
      (should (string-match-p "Bottom.*Work.*Settings" (line)))
      ;; at the end: Talk again
      (claude-remote-home-talk-bottom-test--tap "Bottom")
      (should (string-search "Talk" (line)))
      (should-not (string-search "Bottom" (line)))
      ;; another tab shown
      (set-window-parameter talk 'claude-transcript-follow (cons nil 1))
      (setq claude-phone-view 'board)
      (should (string-search "Talk" (line)))
      (should-not (string-search "Bottom" (line))))))

;;; claude-remote-home-talk-bottom-test.el ends here
