;;; claude-transcript-widgets-sync-test.el --- ERT for the widget sync -*- lexical-binding: t; -*-
;; emacs --batch -L container/emacs -L tests/el -l tests/el/claude-transcript-widgets-sync-test.el -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'claude-transcript)
(require 'claude-transcript-view)

(ert-deftest claude-transcript-widgets-sync-draws-only-moved-counts ()
  "A sync draws a message again once per change of its answer count, not on every tick."
  (let ((claude-transcript--widget-versions (make-hash-table :test #'equal))
        (claude-transcript-view--model t) (drawn 0))
    (with-temp-buffer
      (cl-letf (((symbol-function 'claude-transcript-view-redraw) (lambda (_) (cl-incf drawn))))
        (puthash "u1" 1 claude-transcript--widget-versions)
        (claude-transcript-view-widgets-sync)
        (should (= drawn 10))
        (claude-transcript-view-widgets-sync)
        (should (= drawn 10))
        (puthash "u1" 2 claude-transcript--widget-versions)
        (claude-transcript-view-widgets-sync)
        (should (= drawn 20))))))

(ert-deftest claude-transcript-widgets-store-read-skips-old-directories ()
  "Between full scans only the recently changed directories are read; a full scan finds the rest."
  (let* ((dir (file-name-as-directory (make-temp-file "wst" t)))
         (claude-transcript-widget-store dir)
         (claude-transcript--widget-states (make-hash-table :test #'equal))
         (claude-transcript--widget-store-time nil)
         (claude-transcript--widget-store-root-time nil)
         (claude-transcript--widget-store-full-at 0)
         (claude-transcript--widget-store-hot nil)
         (seen nil))
    (make-directory (concat dir "old"))
    (set-file-times (concat dir "old") (time-subtract nil 86400))
    (cl-letf (((symbol-function 'claude-transcript--widget-record) (lambda (text) (push text seen) (puthash text t claude-transcript--widget-states))))
      (claude-transcript--widget-store-read)
      (should-not claude-transcript--widget-store-hot)
      ;; a new answer in an old directory is not seen between full scans
      (write-region "late" nil (concat dir "old/x") nil 'silent)
      (set-file-times (concat dir "old") (time-subtract nil 86000))
      (setq claude-transcript--widget-store-full-at (float-time))
      (should-not (claude-transcript--widget-store-read))
      (should-not seen)
      ;; a minute later the full scan finds it
      (setq claude-transcript--widget-store-full-at 0)
      (should (claude-transcript--widget-store-read))
      (should (equal seen '("late"))))))

(ert-deftest claude-transcript-widget-apply-enters-only-buffers-with-groups ()
  (let ((buffers (cl-loop repeat 50 collect (generate-new-buffer " *apply-empty*")))
        (full (generate-new-buffer " *apply-full*")) (entered 0))
    (unwind-protect
        (progn
          (with-current-buffer full
            (setq claude-transcript--widget-groups (make-hash-table :test #'equal)))
          (cl-letf (((symbol-function 'claude-transcript-buffer-p)
                     (lambda (&rest _) (cl-incf entered) nil)))
            (claude-transcript-widget-apply))
          (should (= entered 1)))
      (mapc #'kill-buffer (cons full buffers)))))

(ert-deftest claude-transcript-widgets-sync-test-answer-store-failure-reported ()
  (let* ((blocker (make-temp-file "wstore"))
         (claude-transcript-widget-store blocker) seen)
    (cl-letf (((symbol-function 'claude-transcript--widget-record) #'ignore)
              ((symbol-function 'claude-errwatch-record) (lambda (_k label _e &rest _) (push label seen))))
      (claude-transcript--widget-answered "[clicked go on abc-1]"))
    (should (member "widget-store-write" seen))))

;;; claude-transcript-widgets-sync-test.el ends here
