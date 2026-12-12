;;; neomoon-events.el --- Put an event on the Neomoon event log -*- lexical-binding: t -*-

;; `neomoon-events-emit' hands one event {src, kind, key, data} to `homund events emit -' through a
;; process (make-process, never call-process), so the caller waits for nothing.  It is a dual run
;; beside the older paths: a failure (no homund, an old homund without `events', the bus locked)
;; is written once to `neomoon-events-log-file' and never signals.  The shell and Python
;; counterparts are container/homun-emit.sh and container/homun_events.py.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'filenotify)
(require 'neomoon-paths)
(require 'neomoon-sched)

(defvar neomoon-events-program "homund"
  "The program that takes the event.
It is run as PROGRAM events emit -, with the JSON on stdin.")

(defvar neomoon-events-log-file (neomoon-root-file ".services/events/emit-failed.log")
  "Where the first failure to emit is written.
Later failures stay silent while the file exists.")

(defvar neomoon-events--logged nil "Non-nil once a failure was written by this Emacs.")

(defun neomoon-events--fail (why)
  "Write WHY to `neomoon-events-log-file' unless a failure was already written."
  (unless (or neomoon-events--logged (file-exists-p neomoon-events-log-file))
    (setq neomoon-events--logged t)
    (ignore-errors
      (make-directory (file-name-directory neomoon-events-log-file) t)
      (write-region (format "%s neomoon-events: %s\n" (format-time-string "%FT%T") why)
                    nil neomoon-events-log-file nil 'silent))))

(defun neomoon-events--sentinel (process _event)
  "Log a failed emit of PROCESS once."
  (when (memq (process-status process) '(exit signal))
    (unless (zerop (process-exit-status process))
      (neomoon-events--fail (format "emit %s failed (exit %s)" (process-name process)
                                  (process-exit-status process))))))

(defun neomoon-events-emit (src kind key &optional data)
  "Put the event SRC KIND KEY with DATA on the log.
DATA is a plist for JSON, or nil.  KEY is the entity id (a string or
number).  Asynchronous; return nil and never signal."
  (condition-case err
      (let* ((json (json-serialize (list :src src :kind kind :key (format "%s" key)
                                         :data (or data :null))))
             (proc (make-process :name (format "neomoon-emit-%s" kind)
                                 :command (list neomoon-events-program "events" "emit" "-")
                                 :connection-type 'pipe :noquery t :buffer nil
                                 :stderr nil :sentinel #'neomoon-events--sentinel)))
        (process-send-string proc json)
        (process-send-eof proc))
    (error (neomoon-events--fail (error-message-string err))))
  nil)

;;; Pending overlay keyed by command id

;; A local action (send a message, click a widget, stop an agent, toggle a setting) is a command:
;; `neomoon-events-command' gives it an id, carries the id in the event's data (`cmd_id') and keeps
;; it pending.  A view shows `confirmed + pending' (`neomoon-events-overlay') until an event
;; carrying the id arrives (`neomoon-events-ingest'), which drops the entry.  A command nobody
;; confirms in its timeout, or a `cmd.rejected' event, leaves a failed entry with the reason and
;; `neomoon-events-retry'.  An approval (:approval t) never changes the view: it reads "requested".

(defvar neomoon-events--pending (make-hash-table :test 'equal)
  "Command id -> plist.
Keys: :cmd :src :kind :key :data :approval :timeout :at :state :why.")

(defvar neomoon-events-pending-changed-hook nil
  "Run (no arguments) when a pending entry is added, dropped or failed.")

(defvar neomoon-events-command-timeout 15 "Seconds a command waits for its event.")

(defvar neomoon-events--counter 0)

(defun neomoon-events--new-id ()
  (format "c%x-%x-%x" (truncate (float-time)) (cl-incf neomoon-events--counter) (random 65536)))

(defun neomoon-events-pending-get (id)
  "The pending entry of command ID, or nil."
  (gethash id neomoon-events--pending))

(defun neomoon-events--changed () (run-hooks 'neomoon-events-pending-changed-hook))

(defun neomoon-events--send (entry)
  (apply #'neomoon-events-emit (plist-get entry :src) (plist-get entry :kind) (plist-get entry :key)
         (list (append (plist-get entry :data) (list :cmd_id (plist-get entry :cmd))))))

(defun neomoon-events--add (src kind key data approval timeout)
  (let* ((id (neomoon-events--new-id))
         (entry (list :cmd id :src src :kind kind :key (format "%s" key) :data data
                      :approval approval :timeout (or timeout neomoon-events-command-timeout)
                      :at (float-time) :state 'pending)))
    (puthash id entry neomoon-events--pending)
    (neomoon-events--send entry)
    (neomoon-events--changed)
    id))

(cl-defun neomoon-events-command (src kind key &optional data &key approval timeout)
  "Emit the event SRC KIND KEY with DATA as a command and keep it pending.
Return its id.  APPROVAL non-nil: never shown optimistically.
TIMEOUT in seconds."
  (neomoon-events--add src kind key data approval timeout))

(defun neomoon-events--fail-entry (id why)
  (when-let* ((entry (gethash id neomoon-events--pending)))
    (puthash id (plist-put (plist-put entry :state 'failed) :why why) neomoon-events--pending)
    (neomoon-events--changed)))

(defun neomoon-events-ingest (event)
  "Take EVENT (a plist from the log).  Drop the pending entry its `cmd_id' names.
Return non-nil when an entry was confirmed or failed."
  (let ((cmd (plist-get (plist-get event :data) :cmd_id)))
    (cond
     ((equal (plist-get event :kind) "cmd.rejected")
      (let ((id (plist-get event :key)))
        (when (gethash id neomoon-events--pending)
          (neomoon-events--fail-entry id (or (plist-get (plist-get event :data) :why) "rejected"))
          t)))
     ((and cmd (gethash cmd neomoon-events--pending))
      (remhash cmd neomoon-events--pending)
      (neomoon-events--changed)
      t))))

(defun neomoon-events-sweep (&optional now)
  "Fail the pending entries older than their timeout at NOW."
  (let ((now (or now (float-time))))
    (maphash (lambda (id e)
               (when (and (eq (plist-get e :state) 'pending)
                          (> (- now (plist-get e :at)) (plist-get e :timeout)))
                 (neomoon-events--fail-entry id "timed out")))
             neomoon-events--pending)))

(defun neomoon-events--entries (key)
  (let (out)
    (maphash (lambda (_ e) (when (equal (plist-get e :key) (format "%s" key)) (push e out)))
             neomoon-events--pending)
    (sort out (lambda (a b) (< (plist-get a :at) (plist-get b :at))))))

(defun neomoon-events-overlay (key confirmed fn)
  "CONFIRMED state of KEY with every live pending command applied.
Each is applied as (FN state entry).
Approvals and failed entries leave it unchanged."
  (let ((state confirmed))
    (dolist (e (neomoon-events--entries key) state)
      (when (and (eq (plist-get e :state) 'pending) (not (plist-get e :approval)))
        (setq state (funcall fn state e))))))

(defun neomoon-events-pending-label (key)
  "One inline word for KEY's newest pending command, or nil.
The word is requested, sending or the failure."
  (when-let* ((e (car (last (neomoon-events--entries key)))))
    (pcase (plist-get e :state)
      ('failed (format "failed: %s (retry)" (plist-get e :why)))
      (_ (if (plist-get e :approval) "requested" "sending")))))

(defun neomoon-events-retry (id)
  "Send the failed command ID again as a new command; return the new id."
  (when-let* ((e (gethash id neomoon-events--pending)))
    (remhash id neomoon-events--pending)
    (neomoon-events--add (plist-get e :src) (plist-get e :kind) (plist-get e :key)
                       (plist-get e :data) (plist-get e :approval) (plist-get e :timeout))))

;;; Subscription

;; `neomoon-events-subscribe' tails the log: a file watch on the events directory is the primary
;; wake, a stat poll of the `seq' file every `neomoon-events-poll-interval' seconds the fallback
;; for an inotify that never came on the bind mount.  A wake reads what is new with
;; `homund events read since <seq>' (a process, never blocking), hands each event to
;; `neomoon-events-ingest' and to every subscriber, in order.  Delivery is at-least-once, so a
;; subscriber must take an event twice harmlessly.  Without `events' in the running homund
;; the subscribe returns nil and the caller keeps its older path.

(defvar neomoon-events-dir (neomoon-root-file ".services/bus/events/")
  "The directory of the event log: `seq' is the last seq written.")

(defvar neomoon-events-poll-interval 60 "Seconds between the stat polls (the fallback wake).")

(defvar neomoon-events--subscribers nil "Alist NAME -> function of one event plist.")
(defvar neomoon-events--seq nil "The last seq handed to the subscribers.")
(defvar neomoon-events--watch nil)
(defvar neomoon-events--reading nil "The live read process, or nil.")

(defun neomoon-events-available-p ()
  "Non-nil when the running homund answers `events read'."
  (condition-case nil
      (zerop (call-process neomoon-events-program nil nil nil "events" "read" "since" "0" "limit" "1"))
    (error nil)))

(defun neomoon-events--tail-seq ()
  "The last seq written, from the `seq' file; 0 when there is none."
  (let ((file (expand-file-name "seq" neomoon-events-dir)))
    (or (ignore-errors ; an unreadable file signals
          (with-temp-buffer (insert-file-contents file) (string-to-number (buffer-string))))
        0)))

(defun neomoon-events--deliver (event)
  (setq neomoon-events--seq (max (or neomoon-events--seq 0) (or (plist-get event :seq) 0)))
  (neomoon-events-ingest event)
  (dolist (sub neomoon-events--subscribers)
    (condition-case err (funcall (cdr sub) event)
      (error (neomoon-events--fail (format "subscriber %s: %s" (car sub) (error-message-string err)))))))

(defun neomoon-events--read-done (buffer)
  (setq neomoon-events--reading nil)
  (when (buffer-live-p buffer)
    (let (events)
      (with-current-buffer buffer
        (goto-char (point-min))
        (while (not (eobp))
          (when-let* ((event (neomoon-sched-guard "events-parse"
                               (json-parse-buffer :object-type 'plist :null-object nil))))
            (push event events))
          (forward-line 1)))
      (kill-buffer buffer)
      (mapc #'neomoon-events--deliver (nreverse events))
      (when (and events neomoon-events--subscribers) (neomoon-events-wake)))))

(defun neomoon-events-wake ()
  "Read what is new on the log, unless a read runs or nothing is new."
  (when (and neomoon-events--subscribers (not neomoon-events--reading)
             (> (neomoon-events--tail-seq) (or neomoon-events--seq 0)))
    (let ((buffer (generate-new-buffer " *neomoon-events-read*")))
      (condition-case nil
          (setq neomoon-events--reading
                (make-process :name "neomoon-events-read" :buffer buffer :noquery t
                              :connection-type 'pipe :stderr nil
                              :command (list neomoon-events-program "events" "read" "since"
                                             (number-to-string (or neomoon-events--seq 0))
                                             "limit" "500")
                              :sentinel (lambda (p _) ; a failed read's buffer is stderr: drop it
                                          (when (memq (process-status p) '(exit signal))
                                            (or (eql (process-exit-status p) 0) (kill-buffer (process-buffer p)))
                                            (neomoon-events--read-done (process-buffer p))))))
        (error (kill-buffer buffer) (setq neomoon-events--reading nil))))))

(defun neomoon-events--tick ()
  (neomoon-events-sweep)
  (neomoon-events-wake))

(defun neomoon-events-subscribe (name function)
  "Call FUNCTION with each new event (a plist).
It runs until `neomoon-events-unsubscribe' NAME.
Return nil, subscribing nothing, when the running homund has no `events'."
  (when (or neomoon-events--subscribers (neomoon-events-available-p))
    (setf (alist-get name neomoon-events--subscribers) function)
    (unless (neomoon-sched-next-time 'neomoon-events)
      (setq neomoon-events--seq (neomoon-events--tail-seq))
      (neomoon-sched-every neomoon-events-poll-interval #'neomoon-events--tick 'neomoon-events)
      (when (file-directory-p neomoon-events-dir)
        (setq neomoon-events--watch
              (ignore-errors (file-notify-add-watch neomoon-events-dir '(change)
                                                    (lambda (_) (neomoon-events-wake)))))))
    t))

(defun neomoon-events-unsubscribe-all ()
  "Drop every subscriber, the timer and the watch."
  (setq neomoon-events--subscribers nil)
  (neomoon-sched-cancel 'neomoon-events)
  (when neomoon-events--watch (ignore-errors (file-notify-rm-watch neomoon-events--watch)))
  (when (process-live-p neomoon-events--reading) (delete-process neomoon-events--reading))
  (setq neomoon-events--watch nil neomoon-events--seq nil
        neomoon-events--reading nil))

(defun neomoon-events-unsubscribe (name)
  "Drop subscriber NAME; the last one stops the timer and the watch."
  (setq neomoon-events--subscribers (assq-delete-all name neomoon-events--subscribers))
  (unless neomoon-events--subscribers (neomoon-events-unsubscribe-all)))

(provide 'neomoon-events)
;;; neomoon-events.el ends here
