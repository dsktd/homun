;;; claude-glance-board-test.el --- ERT: the glance loads the board itself and gets its rows and usage -*- lexical-binding: t -*-
;; bin/neom-ert tests/el/claude-glance-board-test.el

(require 'ert)
(require 'cl-lib)
(require 'claude-glance)
(require 'neomoon-usage)

(ert-deftest claude-glance-board-loads-for-tasks-and-usage ()
  "With `claude-board' not yet loaded (as in the daemon at the first tick), the glance gets tasks and usage."
  (let ((claude-glance--rows nil) (claude-glance--rows-dirty t) (claude-glance--events nil)
        (errs nil))
    (should-not (featurep 'claude-board))
    ;; The board's own definition lands on load, so the stub goes in right after it.
    (with-eval-after-load 'claude-board
      (defun claude-board--tasks-read () (list (list :id "t1" :desc "x"))))
    (cl-letf (((symbol-function 'claude-errwatch-record) (lambda (&rest a) (push a errs)))
              ((symbol-function 'neomoon-usage-data) (lambda () (list :five 12 :five-reset 100 :seven 34 :seven-reset 200))))
      (should (equal (claude-glance--rows) (list (list :id "t1" :desc "x"))))
      (should (equal (plist-get (claude-glance-data) :usage) '(:five 12 :five_reset 100 :seven 34 :seven_reset 200)))
      ;; Only the board's reads count: other fields need modules the daemon loads at start.
      (should-not (seq-filter (lambda (e) (member (nth 1 e) '("glance-tasks" "glance-usage"))) errs)))))
