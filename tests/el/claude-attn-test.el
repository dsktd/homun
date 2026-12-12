;;; claude-attn-test.el --- ERT for the attention ladder -*- lexical-binding: t -*-
;; emacs --batch -L container/emacs -l tests/el/claude-attn-test.el -f ert-run-tests-batch-and-exit

(require 'ert)
(require 'claude-attn)
(require 'neomoon-test-helper)

(defmacro claude-attn-test--box (presence &rest body)
  `(neomoon-test-with-temp-dir (root "attn")
     (let* ((claude-attn-dir (expand-file-name "a/" root))
          (claude-attn-push-dir (expand-file-name "push/" root))
          (claude-attn--held nil) (claude-attn--recent nil)
          (shown nil)
          (claude-attn-notify-function (lambda (s) (push s shown))))
     ;; ntfy is set up: these tests are about pushes (neomoon-present-test: a host without)
     (cl-letf (((symbol-function 'claude-attn-presence) (lambda () ,presence))
               ((symbol-function 'neomoon-has) (lambda (c) (eq c 'ntfy))))
       ,@body))))

(ert-deftest claude-attn-levels-and-quiet-window ()
  (should (eq (claude-attn-level "🔺 down") 'interrupt))
  (should (eq (claude-attn-level "🔸 hm") 'nudge))
  (should (eq (claude-attn-level "fyi") 'ambient))
  (let ((claude-attn-quiet nil) (claude-attn-quiet-start 22) (claude-attn-quiet-end 7))
    (should-not (claude-attn-quiet-p 23)))
  (let ((claude-attn-quiet t) (claude-attn-quiet-start 22) (claude-attn-quiet-end 7))
    (should (claude-attn-quiet-p 23)) (should (claude-attn-quiet-p 3))
    (should-not (claude-attn-quiet-p 12)))
  (let ((claude-attn-quiet t) (claude-attn-quiet-start 0) (claude-attn-quiet-end 0))
    (should-not (claude-attn-quiet-p 3))))

(ert-deftest claude-attn-push-alarm-is-always-interrupt ()
  (claude-attn-test--box 'away
    (should (eq (claude-attn-handle '(:from "m" :alarm "push" :msg "   plain text")) 'push))
    (should (eq (claude-attn-handle '(:from "m" :alarm "push" :msg "  🔺 x")) 'push))
    (should (eq (nth 1 (car claude-attn--recent)) 'interrupt))))

(ert-deftest claude-attn-ladder-steps ()
  (should (eq (claude-attn-step 'interrupt 'desk nil) 'desk))
  (should (eq (claude-attn-step 'interrupt 'mobile nil) 'phone))
  (should (eq (claude-attn-step 'interrupt 'away nil) 'push))
  (should (eq (claude-attn-step 'interrupt 'away t) 'held))
  (should (eq (claude-attn-step 'nudge 'away nil) 'nudge)))

(ert-deftest claude-attn-away-pushes-and-every-event-is-logged ()
  (claude-attn-test--box 'away
    (should (eq (claude-attn-handle '(:from "m" :alarm "x" :msg "🔺 boom")) 'push))
    (should (eq (claude-attn-handle '(:msg "fyi")) 'ambient))
    (should (= 1 (length (directory-files claude-attn-push-dir nil "\\.json\\'"))))
    (claude-attn--flush)
    (should (= 2 (with-temp-buffer
                   (insert-file-contents (expand-file-name "log.jsonl" claude-attn-dir))
                   (count-lines (point-min) (point-max)))))))

(ert-deftest claude-attn-quiet-holds-then-releases ()
  (claude-attn-test--box 'away
    (let ((claude-attn-quiet t) (claude-attn-quiet-start 22) (claude-attn-quiet-end 7))
      (should (eq (claude-attn-handle '(:msg "🔺 boom") 23) 'held))
      (should-not (file-directory-p claude-attn-push-dir))
      (should-not (claude-attn-release 23))
      (should (= 1 (length claude-attn--held)))
      (let ((claude-attn-quiet nil))
        (should (= 1 (claude-attn-release 9))))
      (should-not claude-attn--held)
      (should (= 1 (length (directory-files claude-attn-push-dir nil "\\.json\\'")))))))

(ert-deftest claude-attn-show-again-keeps-the-lines-shown ()
  "Showing the ladder again adds the new decision on top and updates the first
line; a decision already shown keeps its text and markers."
  (claude-attn-test--box 'desk
    (unwind-protect
        (save-window-excursion
          (claude-attn-handle '(:msg "🔺 boom"))
          (claude-attn-show)
          (with-current-buffer "*claude-attn*"
            (should (string-prefix-p "presence: desk   held: 0\n" (buffer-string)))
            (goto-char (point-min)) (search-forward "boom")
            (let ((in-boom (copy-marker (point))))
              (claude-attn-handle '(:msg "fyi"))
              (claude-attn-show)
              (should (eq (marker-buffer in-boom) (current-buffer)))
              (goto-char in-boom)
              (should (looking-back "interrupt.*boom" (line-beginning-position)))
              (should (= (count-lines (point-min) (point-max)) 4))
              (goto-char (point-min)) (forward-line 2)
              (should (looking-at ".*ambient.*fyi")))))
      (when (get-buffer "*claude-attn*") (kill-buffer "*claude-attn*")))))

(ert-deftest claude-attn-desk-notifies-here ()
  (claude-attn-test--box 'desk
    (claude-attn-handle '(:msg "🔺 boom"))
    (should (equal shown '("🔺 boom")))))

(ert-deftest claude-attn-desk-interrupt-is-a-persistent-alert ()
  (neomoon-test-with-temp-dir (root "attn")
    (let ((claude-attn-dir (expand-file-name "a/" root)) (claude-attn--recent nil)
          (claude-attn-alerts nil) (claude-attn-notify-function #'claude-attn-notify))
      (cl-letf (((symbol-function 'claude-attn-presence) (lambda () 'desk))
                ((symbol-function 'neomoon-has) (lambda (_) t)))
        (should (eq (claude-attn-handle '(:msg "🔺 down https://x.test/a")) 'desk))
        (message "something else")
        (should (= 1 (length claude-attn-alerts)))
        (should (equal "https://x.test/a" (plist-get (car claude-attn-alerts) :url)))
        (claude-attn--flush)
        (should (file-exists-p (expand-file-name "alerts.json" claude-attn-dir)))
        (setq claude-attn-alerts nil)
        (claude-attn-alerts-restore)
        (should (= 1 (length claude-attn-alerts)))
        (claude-attn-alert-dismiss)
        (should-not claude-attn-alerts)
        (claude-attn--flush)
        (claude-attn-alerts-restore)
        (should-not claude-attn-alerts)
        (should (= 2 (with-temp-buffer
                       (insert-file-contents (expand-file-name "alerts.jsonl" claude-attn-dir))
                       (count-lines (point-min) (point-max)))))))))

(ert-deftest claude-attn-a-burst-of-desk-alarms-writes-and-draws-once ()
  "Each alarm only queues its log lines; one idle flush appends them with one
write per file, and saves and redraws the alerts once; a flush with no change
does neither."
  (progn
    (let ((claude-attn-dir (expand-file-name "a/" (make-temp-file "attn" t))) (claude-attn--recent nil)
          (claude-attn-alerts nil) (claude-attn--pending nil) (claude-attn--saved nil)
          (claude-attn-notify-function #'claude-attn-notify) (writes 0) (draws 0) (atomic 0))
      (cl-letf (((symbol-function 'claude-attn-presence) (lambda () 'desk))
                ((symbol-function 'neomoon-has) (lambda (_) t))
                ((symbol-function 'neomoon-sched-after-idle) #'ignore)
                ((symbol-function 'claude-attn--list-refresh) (lambda () (cl-incf draws)))
                ((symbol-function 'neomoon-data-write-atomic) (lambda (&rest _) (cl-incf atomic)))
                ((symbol-function 'write-region)
                 (lambda (&rest _) (cl-incf writes))))
        (dotimes (_ 20) (claude-attn-handle '(:msg "🔺 down")))
        (should (= 0 (+ writes draws atomic)))
        (claude-attn--flush)
        (should (equal (list 2 1 1) (list writes draws atomic)))
        (claude-attn--flush)
        (should (equal (list 2 1 1) (list writes draws atomic)))))))

(ert-deftest claude-attn-start-flushes-on-exit ()
  "The queued log lines and alert changes are written when Emacs exits, not only at idle."
  (let ((kill-emacs-hook nil) (claude-attn--tail 'x) (claude-attn--timer 'x))
    (cl-letf (((symbol-function 'claude-attn-alerts-restore) #'ignore))
      (claude-attn-start))
    (should (memq 'claude-attn--flush kill-emacs-hook))))

(ert-deftest claude-attn-alert-echoes-without-warning-and-lists ()
  "A desk alert is an echo-area line, never a *Warnings* window."
  (let ((claude-attn-alerts nil) (claude-attn-dir (make-temp-file "attn" t)) warned said)
    (cl-letf (((symbol-function 'display-warning) (lambda (&rest _) (setq warned t)))
              ((symbol-function 'message) (lambda (&rest a) (setq said (apply #'format a))))
              ((symbol-function 'neomoon-sched-after-idle) #'ignore))
      (claude-attn-notify "down https://x.test/a"))
    (should-not warned)
    (should (string-prefix-p "down https://x.test/a" said))
    (unwind-protect
        (with-current-buffer (get-buffer-create claude-attn-alert-buffer)
          (claude-attn-alerts-mode)
          (tabulated-list-print)
          (should (= 1 (count-lines (point-min) (point-max)))))
      (kill-buffer claude-attn-alert-buffer))))
