;;; claude-board-heavy.el --- Heavy jobs (cargo, nix, ERT, GPU) as board rows under their agent -*- lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; The `heavy' service (container/services/heavy) reports each heavy job of the manager's container
;; as a task record of kind `heavy' (`task.*' events on the bus: its note holds what, where and CPU),
;; and a build is the cargo wrapper's own `build' task (its progress, its `owner' the agent the
;; service attributed it to).  This app keeps those records in memory,
;; read once and then changed only by the events (no polling), and hands the board one row per
;; running job in the same form as a `neom cmd' row (:kind cmd with a :cmd glance), so it is drawn
;; like every other row: status cell, title, progress bar (a GPU scene in Neomacs, text elsewhere),
;; age.  `neomoon-board-tree' nests it under the agent that started it (:parent-agent, from the
;; agent id in the job's environment) or, failing that, under the role's main session.  `x' on the
;; row asks for confirmation and writes a stop request the service turns into SIGTERM.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-paths)
(require 'neomoon-events)
(require 'neomoon-sched)
(require 'neomoon-cmd-tasks)
(require 'widgetry-meter)

(declare-function claude-board--refresh "claude-board")
(declare-function claude-board--task "claude-board")
(declare-function claude-confirm "claude-board")

(defvar claude-board-heavy--records (make-hash-table :test #'equal) "Running heavy task records by id.")
(defvar claude-board-heavy--live nil "Non-nil while the event log keeps the records fresh.")

(defun claude-board-heavy--stop-dir () (neomoon-service-file "heavy/stop"))

(defun claude-board-heavy--mine-p (record)
  "Non-nil when RECORD is a heavy job or a cargo `build' task."
  (member (plist-get record :kind) '("heavy" "build")))

(defun claude-board-heavy-ingest (event)
  "Keep the record of a heavy or build `task.*' EVENT; drop it when it ended."
  (when-let* (((equal (plist-get event :src) "task"))
              (record (plist-get event :data))
              ((claude-board-heavy--mine-p record))
              (id (plist-get record :id)))
    (if (equal (plist-get record :state) "running")
        (puthash id record claude-board-heavy--records)
      (remhash id claude-board-heavy--records))
    (claude-board-heavy--soon)))

(defun claude-board-heavy--running (file)
  "The record in FILE when it is a running heavy or build job, else nil."
  (when-let* ((r (ignore-errors
                   (with-temp-buffer
                     (insert-file-contents file)
                     (neomoon-cmd-tasks--parse (buffer-string)))))
              ((claude-board-heavy--mine-p r))
              ((equal (plist-get r :state) "running")))
    r))

(defun claude-board-heavy--read ()
  "Fill the records from the task records directory."
  (clrhash claude-board-heavy--records)
  (when (file-directory-p neomoon-cmd-tasks-records-dir)
    (dolist (file (directory-files neomoon-cmd-tasks-records-dir t "\\`\\(heavy\\|build\\)-.*\\.json\\'"))
      (when-let* ((r (claude-board-heavy--running file)))
        (puthash (plist-get r :id) r claude-board-heavy--records)))))

(defun claude-board-heavy--changed ()
  (dolist (buffer (buffer-list))
    (when (eq (buffer-local-value 'major-mode buffer) 'claude-board-mode)
      (claude-board--refresh buffer))))

(defun claude-board-heavy--soon ()
  (neomoon-sched-after-idle 0.2 #'claude-board-heavy--changed 'board-heavy))

(defun claude-board-heavy-watch ()
  "Read the records once and follow the event log."
  (unless claude-board-heavy--live
    (claude-board-heavy--read)
    (setq claude-board-heavy--live
          (and (neomoon-events-subscribe 'claude-board-heavy #'claude-board-heavy-ingest) t))))

(defun claude-board-heavy-task (record)
  "The board row of the heavy RECORD: a cmd row nested under its agent."
  (let ((g (neomoon-cmd-tasks-glance record)))
    (list :kind 'cmd :id (plist-get record :id) :heavy t :running t
          :desc (plist-get g :title) :cmd g
          :started (plist-get record :started)
          :role 'manager :container "claude-manager"
          :parent-agent (plist-get record :owner))))

(defun claude-board-heavy-rows ()
  "The running heavy jobs as board rows, the oldest first.
A job whose record file no longer says running goes: its end event was lost."
  (dolist (id (hash-table-keys claude-board-heavy--records))
    (unless (claude-board-heavy--running (expand-file-name (concat id ".json") neomoon-cmd-tasks-records-dir))
      (remhash id claude-board-heavy--records)))
  (sort (mapcar #'claude-board-heavy-task (hash-table-values claude-board-heavy--records))
        (lambda (a b) (< (or (plist-get a :started) 0) (or (plist-get b :started) 0)))))

(defun claude-board-heavy-glance ()
  "The glance field of the running build's line for the phone."
  (claude-board-heavy-watch)
  (list :builds
        (or (cl-loop for r being the hash-values of claude-board-heavy--records
                     when (equal (plist-get r :kind) "build")
                     return (let* ((g (neomoon-cmd-tasks-glance r)) (done (or (neomoon-cmd-tasks--get g :done) 0))
                                   (eta (plist-get (plist-get r :progress) :eta_s)))
                              (format "%s %s %s%s%s" (plist-get g :title)
                                      (widgetry-meter-string (or (neomoon-cmd-tasks-fraction g) 0.0) 6)
                                      (if-let* ((n (neomoon-cmd-tasks--get g :total))) (format "%d/%d" done n) done)
                                      (if-let* ((c (neomoon-cmd-tasks--get g :current))) (concat " " c) "")
                                      (if eta (format " · %d:%02d" (/ eta 60) (% eta 60)) ""))))
            :null)))

(defun claude-board-heavy-request-stop (id)
  "Write the stop request of job ID, for the service to turn into SIGTERM."
  (let ((dir (claude-board-heavy--stop-dir)))
    (make-directory dir t)
    (write-region "" nil (expand-file-name id dir) nil 'silent)))

(defun claude-board-heavy-line-stop ()
  "Stop the heavy job at point after a confirm; non-nil on such a row."
  (let ((task (ignore-errors (claude-board--task))))
    (when (and task (plist-get task :heavy))
      (when (claude-confirm (format "Stop %s (SIGTERM)? " (plist-get task :desc)))
        (claude-board-heavy-request-stop (plist-get task :id))
        (message "Stop requested: %s" (plist-get task :desc)))
      t)))

(provide 'claude-board-heavy)
;;; claude-board-heavy.el ends here
