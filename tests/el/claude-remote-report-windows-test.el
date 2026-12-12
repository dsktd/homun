;;; claude-remote-report-windows-test.el --- ERT for the status windows fact -*- lexical-binding: t -*-

(require 'ert)
(require 'claude-remote-report)

(ert-deftest claude-remote-report-windows-fact ()
  "The status lists every window with its region, buffer, dedication and selection."
  (save-window-excursion
    (delete-other-windows)
    (let ((other (split-window)))
      (set-window-parameter other 'neomoon-region 'compose)
      (set-window-dedicated-p other t)
      (let* ((ws (alist-get 'windows (claude-remote-report--facts)))
             (json (json-encode ws)))
        (should (= 2 (length ws)))
        (should (equal "compose" (alist-get 'region (aref ws 1))))
        (should (equal "t" (alist-get 'dedicated (aref ws 1))))
        (should (eq t (alist-get 'selected (aref ws 0))))
        (should (string-match-p "\"edges\":\\[" json))))))
