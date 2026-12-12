;;; nm-heavy.el --- Stop a heavy job (cargo, nix, ERT, GPU) from its board row -*- lexical-binding: t -*-

;; The `heavy' service reports each heavy job as a task record of kind
;; `heavy', so the board already lists it from the "tasks" document, with
;; its note (what, where, CPU) and its detail (P1, P7: one row of one tree;
;; the old app's own record table and event reader are gone).  What is left
;; for the app is the action: x on the row of a running heavy job asks, then
;; writes the stop request heavy/stop/<id>, which the service turns into
;; SIGTERM; the row ends when the service's record does, as a change of the
;; document (P9).  The key comes through the board's point
;; `nm-board-row-functions', shared with the other apps that act on a row;
;; x on a row that none of them takes says so (P4).

;;; Code:

(require 'seq)
(require 'nm-paths)
(require 'nm-state)
(require 'nm-view)
(require 'nm-board)
(require 'nm-apps)

(defun nm-heavy--at ()
  "The heavy task record of the board row at point, or nil."
  (let ((key (nm-view-key-at)))
    (and key (string-prefix-p "task/" key)
         (seq-find (lambda (tk) (and (equal (alist-get 'id tk) (substring key 5))
                                     (member (alist-get 'kind tk) '("heavy" "build"))))
                   (nm-get "tasks")))))

(defun nm-heavy-request-stop (id)
  "Write the stop request of the job ID, for the service to act on."
  (let ((file (nm-service-file (concat "heavy/stop/" (file-name-nondirectory id)))))
    (make-directory (file-name-directory file) t)
    (write-region "" nil file nil 'silent)))

(defun nm-heavy-stop ()
  "Stop the running heavy job of the board row at point, after a confirm."
  (interactive)
  (let ((job (or (nm-heavy--at) (user-error "Not on a heavy job"))))
    (unless (equal (alist-get 'state job) "running")
      (user-error "%s is not running" (alist-get 'title job)))
    (when (y-or-n-p (format "Stop %s (SIGTERM)? " (alist-get 'title job)))
      (nm-heavy-request-stop (alist-get 'id job))
      (message "Stop requested: %s" (alist-get 'title job)))))

(defun nm-heavy-key (key _row)
  "Take KEY on the board: x on a heavy job's row stops it; non-nil when taken."
  (and (equal key "x") (nm-heavy--at) (progn (nm-heavy-stop) t)))

(keymap-set (nm-view-keymap 'board) "x" #'nm-board-row-key)

(nm-app nm-heavy :points ((nm-board-row-functions . nm-heavy-key)))

(provide 'nm-heavy)
;;; nm-heavy.el ends here
