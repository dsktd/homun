;;; claude-board-shells.el --- Background shells as a spinner and count on their parent's row -*- lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; A background shell is no board row.  It is a spinner and a count on the row of the agent
;; or workflow batch that started it (the `board-fold' point folds the rows, `board-desc-mark'
;; draws the mark); help-echo lists the commands.  A failed shell turns the spinner into the
;; error mark in place.  A shell with no known parent goes under the Manager's row.

;;; Code:

(require 'seq)
(require 'subr-x)
(require 'widgetry-core)

(declare-function claude-board--before-p "claude-board")

(defun claude-board-shells-fold (rows)
  "ROWS with each background shell folded into the row that started it.
The parent gets it in :shells, (:command C :state S) with S `running' or
`failed'; one that ended well leaves.  A shell with no known parent goes to the
Manager's row, or stays a row when none is shown.  Parents are copied: rows may
be cached."
  (let* ((shell-p (lambda (r) (eq (plist-get r :kind) 'shell)))
         (rest (seq-remove shell-p rows))
         (manager (seq-find (lambda (r) (and (eq (plist-get r :kind) 'main)
                                             (eq (plist-get r :role) 'manager)))
                            rest))
         (added (make-hash-table :test #'eq))
         (kept nil))
    (dolist (shell (seq-filter shell-p rows))
      (let* ((id (or (plist-get shell :parent-agent) (plist-get shell :parent)))
             (parent (or (seq-find (lambda (r) (and id (equal (plist-get r :id) id))) rest)
                         manager))
             (state (cond ((plist-get shell :running) 'running)
                          ((eq (plist-get shell :status) 'failed) 'failed))))
        (cond ((null parent) (push shell kept))
              (state (puthash parent
                              (append (gethash parent added)
                                      (list (list :command (or (plist-get shell :command)
                                                               (plist-get shell :desc))
                                                  :state state)))
                              added)))))
    (sort (append (mapcar (lambda (r)
                            (if-let* ((more (gethash r added)))
                                (plist-put (copy-sequence r) :shells
                                           (append (plist-get r :shells) more))
                              r))
                          rest)
                  kept)
          #'claude-board--before-p)))

(defun claude-board-shells-mark (task)
  "A spinner and count for the running shells of TASK, the error mark and count
for the failed ones; help-echo lists every command."
  (let* ((shells (plist-get task :shells))
         (failed (seq-count (lambda (s) (eq (plist-get s :state) 'failed)) shells))
         (running (- (length shells) failed)))
    (propertize
     (string-join
      (delq nil
            (list (and (> running 0)
                       (propertize (format "%s %d" (widgetry-spinner-frame) running)
                                   'face 'widgetry-status-pending))
                  (and (> failed 0)
                       (propertize (format "✗ %d" failed) 'face 'widgetry-status-failed))))
      " ")
     'help-echo
     (mapconcat (lambda (s)
                  (format "%s %s" (if (eq (plist-get s :state) 'failed) "✗" "$")
                          (replace-regexp-in-string "[\n\r]+" " " (or (plist-get s :command) ""))))
                shells "\n"))))

(provide 'claude-board-shells)
;;; claude-board-shells.el ends here
