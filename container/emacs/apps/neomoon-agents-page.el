;;; neomoon-agents-page.el --- Agents page: running agents from the board's data -*- lexical-binding: t -*-

;; A tabulated list of what the board shows (subagents, jobs, watches, sessions): kind,
;; description, age, model, where.  g refreshes, RET opens the transcript of the row.

;;; Code:

(require 'tabulated-list)
(require 'seq)
(require 'cl-lib)

(declare-function claude-board--tasks-read "claude-board")

(defun neomoon-agents-page--age (started)
  "STARTED (epoch seconds) as a short age."
  (if (numberp started)
      (let ((s (max 0 (- (float-time) started))))
        (cond ((< s 90) (format "%ds" s))
              ((< s 5400) (format "%dm" (/ s 60)))
              (t (format "%dh" (/ s 3600)))))
    ""))

(defun neomoon-agents-page--str (value)
  (if (stringp value) value (if value (format "%s" value) "")))

(defun neomoon-agents-page--rows (tasks)
  "The `tabulated-list-entries' of board TASKS."
  (let ((n 0))
    (mapcar (lambda (task)
              (list (cons (cl-incf n) (plist-get task :transcript))
                    (vector (neomoon-agents-page--str (plist-get task :kind))
                            (neomoon-agents-page--str (or (plist-get task :desc) (plist-get task :cmd)))
                            (neomoon-agents-page--age (plist-get task :started))
                            (neomoon-agents-page--str (plist-get task :model))
                            (neomoon-agents-page--str (plist-get task :where)))))
            tasks)))

(defun neomoon-agents-page-refresh ()
  "Read the board's rows again and redraw."
  (interactive)
  (require 'claude-board)
  (setq tabulated-list-entries (neomoon-agents-page--rows (claude-board--tasks-read)))
  (tabulated-list-print t))

(defun neomoon-agents-page-open ()
  "Open the transcript of the agent at point."
  (interactive)
  (let ((file (cdr (tabulated-list-get-id))))
    (if (and (stringp file) (file-exists-p file))
        (find-file-read-only file)
      (user-error "No transcript for this row"))))

(defvar-keymap neomoon-agents-page-mode-map
  :parent tabulated-list-mode-map
  "g" #'neomoon-agents-page-refresh
  "RET" #'neomoon-agents-page-open)

(define-derived-mode neomoon-agents-page-mode tabulated-list-mode "Agents"
  "The running agents as a list."
  (setq tabulated-list-format [("Kind" 9 t) ("What" 50 nil) ("Age" 6 nil) ("Model" 14 t) ("Where" 0 t)])
  (tabulated-list-init-header))

;;;###autoload
(defun neomoon-agents-page ()
  "Open the agents page."
  (interactive)
  (with-current-buffer (get-buffer-create "*neomoon: agents*")
    (neomoon-agents-page-mode)
    (neomoon-agents-page-refresh)
    (pop-to-buffer (current-buffer))))

(provide 'neomoon-agents-page)
;;; neomoon-agents-page.el ends here
