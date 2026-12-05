;;; neomoon-events-check.el --- The board's state from the event log, and the drift checker -*- lexical-binding: t -*-

;; `neomoon-events-board-apply' folds one event into a table of the running tasks the log
;; covers: (KIND . KEY) -> t, for subagents (agent.start/end) and jobs (job.start/end).
;; `neomoon-events-check' compares such a table, rebuilt from the whole log, with a fresh read of
;; the sources (the board's rows) and returns the drift, or nil.  `M-x neomoon-events-check-show'
;; runs it on the live log and reports.

;;; Code:

(require 'homun-obsolete)
(require 'cl-lib)
(require 'neomoon-events)

(defvar claude-board--finished)
(declare-function claude-board--tasks-read "claude-board")

(defconst neomoon-events-check--kinds
  '(("agent.start" subagent . t) ("agent.end" subagent . nil)
    ("job.start" job . t) ("job.end" job . nil))
  "Event kind -> (ROW-KIND . STARTS).")

(defun neomoon-events-board-apply (state event)
  "Fold EVENT into the table STATE; non-nil when a task appeared or went."
  (when-let* ((hit (assoc (plist-get event :kind) neomoon-events-check--kinds)))
    (let ((id (cons (cadr hit) (format "%s" (plist-get event :key)))))
      (if (cddr hit)
          (unless (gethash id state) (puthash id t state) t)
        (when (gethash id state) (remhash id state) t)))))

(defun neomoon-events-check--sort (ids)
  (sort ids (lambda (a b) (string< (format "%s%s" (car a) (cdr a)) (format "%s%s" (car b) (cdr b))))))

(defun neomoon-events-check (events rows)
  "Compare the tasks EVENTS say run with the running ROWS from the sources.
Return nil, or (:only-events IDS :only-sources IDS), each id (KIND . KEY).
Rows of kinds the log does not cover are ignored."
  (let ((state (make-hash-table :test 'equal)) (fresh (make-hash-table :test 'equal))
        only-events only-sources)
    (dolist (e events) (neomoon-events-board-apply state e))
    (dolist (row rows)
      (when (and (plist-get row :running) (memq (plist-get row :kind) '(subagent job)))
        (puthash (cons (plist-get row :kind) (format "%s" (plist-get row :id))) t fresh)))
    (maphash (lambda (id _) (unless (gethash id fresh) (push id only-events))) state)
    (maphash (lambda (id _) (unless (gethash id state) (push id only-sources))) fresh)
    (when (or only-events only-sources)
      (list :only-events (neomoon-events-check--sort only-events)
            :only-sources (neomoon-events-check--sort only-sources)))))

(defun neomoon-events-check--read-all ()
  "Every event on the log, oldest first, from `homund events read'."
  (with-temp-buffer
    (call-process neomoon-events-program nil t nil "events" "read" "since" "0")
    (goto-char (point-min))
    (let (events)
      (while (not (eobp))
        (when-let* ((e (ignore-errors (json-parse-buffer :object-type 'plist :null-object nil))))
          (push e events))
        (forward-line 1))
      (nreverse events))))

;;;###autoload
(defun neomoon-events-check-show ()
  "Check the event-derived board state against the sources and say what drifted."
  (interactive)
  (require 'claude-board)
  (if (not (neomoon-events-available-p))
      (message "neomoon-events-check: this homund has no events")
    (let ((drift (neomoon-events-check (neomoon-events-check--read-all)
                                     (let ((claude-board--finished nil)) (claude-board--tasks-read)))))
      (message "neomoon-events-check: %s"
               (if drift (format "drift, only in events %S, only in sources %S"
                                 (plist-get drift :only-events) (plist-get drift :only-sources))
                 "no drift"))
      drift)))

(provide 'neomoon-events-check)
;;; neomoon-events-check.el ends here
