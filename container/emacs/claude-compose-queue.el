;;; claude-compose-queue.el --- Outbox and bus delivery of the compose box -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; Outbox and bus delivery of the compose box.  Split from claude-compose.el.

;;; Code:

(require 'claude-transcript-faces)
(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-host)
(require 'neomoon-usage)
(require 'neomoon-layout)
(require 'ring)
(require 'claude)
(require 'claude-agent)
(require 'claude-outbox)
(require 'claude-identity)
(require 'neomoon-menu)
(require 'neomoon-button)
(require 'subr-x)
(require 'neomoon-data)
(require 'neomoon-draft)
(require 'cl-lib)

(defvar claude-compose--bus-watches)
(defvar claude-compose--info)
(declare-function claude-compose--session-read "claude-compose-status")
(declare-function claude-compose-touch "claude-compose-model")
(declare-function claude-transcript-model-offset "claude-transcript-model")
(declare-function claude-compose--main-file "claude-compose")
(declare-function claude-compose-route-send "claude-compose")
(declare-function claude-compose-route "claude-compose")
(declare-function claude-compose-route-role "claude-compose")
(declare-function claude-compose--route "claude-compose")
(declare-function claude-compose--show "claude-compose")
(declare-function claude-compose--input "claude-compose")
(declare-function claude-compose--set-input "claude-compose")
(declare-function claude-bus-user-withdraw "claude-bus")

;;; Outbox
;; Every message to the manager is first a file queue/<ns timestamp>, then sent one at a time, oldest
;; first, while the manager is idle; mid-turn cal-queue-hook.sh claims the files at the manager's next tool
;; step.  Both sides claim a file by renaming it (Emacs into queue/sending/, the hook into
;; queue/claimed/), so a message goes out once.  A failed one moves to queue/failed/ and writes
;; queue/paused, which holds the hook too, so nothing overtakes it; C-c C-r retries it,
;; C-c C-d drops it.  The transcript shows the outbox as the user's messages with their state.

(defvar claude-compose-queue-dir
  (expand-file-name "queue" (or (getenv "CAL_CHANNEL_DIR") (neomoon-service-file "cal")))
  "Where queued messages wait; the hook claims them from here.")

(defvar claude-compose--outbox nil
  "The user's messages the manager has not been seen to receive, oldest first:
plists (:id NAME :text TEXT :sha SHA
:state pending|held|sending|sent|failed :error TEXT :time FLOAT).")

(defvar claude-compose-outbox-functions nil
  "Functions called with no arguments, from a timer, after the outbox changed.")

(defvar claude-compose-sent-keep 3600
  "Seconds a sent message stays in the outbox when no transcript sees it arrive.")

(defcustom claude-compose-spin-min 0.6
  "Seconds a direct send shows as sending at least, so the spinner can be seen."
  :type 'number :group 'claude-compose)

(defcustom claude-compose-tick-keep 1.0
  "Seconds a delivered direct send shows its ✓ before it leaves the outbox."
  :type 'number :group 'claude-compose)

(defcustom claude-compose-start-grace 180
  "Seconds a message waits for the manager to bind the channel after a Manager
start.
A send refused as \"not listening\" inside this time (counted from the message)
while the Manager is starting stays queued and is retried; after it the message
fails."
  :type 'natnum :group 'claude-compose)

(defvar claude-compose-retry-interval 4 "Seconds between sends while the manager is starting.")
(defvar claude-compose--held nil
  "Non-nil while the transcript is focused with point away from its end: pending
messages are held, nothing is sent.")
(defvar claude-compose--hold-until 0.0 "Float time before which the pump does not send.")

(defvar claude-compose--process nil "The delivery in flight, or nil.")
(defvar claude-compose--queue-watch nil "The file-notify descriptor of the queue dir.")

(defun claude-compose--queue-path (id &optional sub)
  "The file of message ID in the queue dir, or in its subdirectory SUB."
  (expand-file-name id (if sub (expand-file-name sub claude-compose-queue-dir)
                         claude-compose-queue-dir)))

(defun claude-compose--queue-names (&optional sub)
  "The names of the messages in the queue dir (or its SUB), oldest first."
  (let ((dir (if sub (expand-file-name sub claude-compose-queue-dir) claude-compose-queue-dir)))
    (and (file-directory-p dir) (directory-files dir nil "\\`[0-9]+\\'"))))

(defun claude-compose--file-text (file)
  "The text in FILE, or nil when it is gone."
  (ignore-errors
    (with-temp-buffer
      (let ((coding-system-for-read 'utf-8)) (insert-file-contents file))
      (buffer-string))))

(defun claude-compose--sha (text)
  "The sha256 of TEXT as the channel logs it."
  (secure-hash 'sha256 (encode-coding-string text 'utf-8)))

(defun claude-compose--get (id)
  (seq-find (lambda (m) (equal (plist-get m :id) id)) claude-compose--outbox))

(defun claude-compose--failed ()
  "The failed message that holds the queue, or nil.  A stale one (a claimed file
that never arrived, :stale) is shown and can be retried or dropped, but holds
nothing."
  (seq-find (lambda (m) (and (eq (plist-get m :state) 'failed) (not (plist-get m :stale))))
            claude-compose--outbox))

(defun claude-compose--failed-any ()
  "A failed message of either kind, the one holding the queue first."
  (or (claude-compose--failed)
      (seq-find (lambda (m) (eq (plist-get m :state) 'failed)) claude-compose--outbox)))

(defvar claude-compose-claimed-stale 600
  "Seconds after which a file left in queue/claimed/ counts as not arrived.")

(defun claude-compose--claim-stale-p (id)
  (when-let* ((attrs (file-attributes (claude-compose--queue-path id "claimed"))))
    (> (- (float-time) (float-time (file-attribute-status-change-time attrs)))
       claude-compose-claimed-stale)))

(defun claude-compose--claimed-sync (claimed)
  "Match the outbox to the hook's CLAIMED files: logged ones are sent, old unlogged
ones show as failed (:stale), a stale one whose file went away leaves."
  (dolist (id claimed)
    (let ((m (claude-compose--get id)))
      (when (and (or (null m) (memq (plist-get m :state) '(pending held)))
                 (not (file-exists-p (claude-compose--queue-path id))))
        (let ((text (or (and m (plist-get m :text))
                        (claude-compose--file-text (claude-compose--queue-path id "claimed")))))
          (cond ((null text))
                ((claude-compose--logged-p (claude-compose--sha text))
                 (when m (claude-outbox-move m 'sent)))
                ((claude-compose--claim-stale-p id)
                 (when m (setq claude-compose--outbox (delq m claude-compose--outbox)))
                 (when-let* ((new (claude-compose--add id text 'failed
                                                       "claimed but may not have arrived")))
                   (plist-put new :stale t))))))))
  (dolist (m claude-compose--outbox)
    (when (and (plist-get m :stale) (not (plist-get m :unconfirmed)) (not (plist-get m :bus)) (not (member (plist-get m :id) claimed)))
      (setq claude-compose--outbox (delq m claude-compose--outbox)))))

(defvar claude-compose--dropped nil
  "Ids of the messages the user dropped: a later sync never brings them back.")

(defun claude-compose--add (id text state &optional error)
  "Put message ID with TEXT into the outbox in STATE, in name order.
Return the message, or nil for an id the user dropped."
  (unless (member id claude-compose--dropped)
    (let ((m (list :id id :text text :sha (claude-compose--sha text) :state state :error error
                   :time (float-time))))
      (setq claude-compose--outbox
            (sort (cons m claude-compose--outbox)
                  (lambda (a b) (string< (plist-get a :id) (plist-get b :id)))))
      (when (memq state '(pending sending)) (claude-outbox-emit "msg.queued" m))
      m)))

(defun claude-compose--set (m state &optional error)
  "Move message M to STATE (with ERROR when it failed)."
  (claude-outbox-move m state error)
  (claude-compose--changed))

(defun claude-compose--settle (m error)
  "Record the end of the direct send M (ERROR nil when delivered) in its state.
The state is the only thing the transcript draws from: it stays `sending' until
`claude-compose-spin-min' has passed, a delivered M is `sent' for
`claude-compose-tick-keep' and then leaves, a refused one is `failed' (retry or
drop).  M's :hold is the time before which `claude-compose-seen' leaves it in
place."
  (let ((wait (max 0 (- (+ (plist-get m :time) claude-compose-spin-min) (float-time)))))
    (plist-put m :hold (+ (float-time) wait (if error 0 claude-compose-tick-keep)))
    (run-at-time
     wait nil
     (lambda ()
       (when (memq m claude-compose--outbox)
         (if error
             (claude-compose--set m 'failed error)
           ;; Sent stays in the outbox until the transcript shows the message: a turn
           ;; blocked on a permission prompt logs nothing, and the echo must not vanish
           (claude-outbox-emit "msg.delivered" m)
           (claude-compose--set m 'sent)))))))

(defvar claude-compose-stop-grace 3
  "Seconds a Stop waits for the transcript tail to see a sent message before it is
marked not confirmed.")

(defun claude-compose--tail-caught-up-p (size)
  "Non-nil when the transcript tail has read the main file up to SIZE."
  (ignore-errors
    (let ((model (claude-compose--session-read)))
      (or (null size) (>= (claude-transcript-model-offset model) size)))))

(defun claude-compose--unconfirm (messages)
  "Mark the sent, unseen MESSAGES not confirmed (failed, with :unconfirmed)."
  (let (changed)
    (dolist (m messages)
      (when (and (memq m claude-compose--outbox) (eq (plist-get m :state) 'sent)
                 (not (plist-get m :seen)))
        (claude-outbox-move m 'failed "not confirmed: the turn ended without it showing")
        (plist-put m :stale t)
        (plist-put m :unconfirmed t)
        (setq changed t)))
    (when changed (claude-compose--changed))))

(defun claude-compose--confirm-wait (messages size deadline)
  "Mark MESSAGES not confirmed once the tail reached SIZE or DEADLINE passed."
  (if (or (claude-compose--tail-caught-up-p size) (>= (float-time) deadline))
      (claude-compose--unconfirm messages)
    (run-at-time 0.2 nil #'claude-compose--confirm-wait messages size deadline)))

(defun claude-compose-turn-ended (&optional time)
  "A turn ended at TIME (default now).
Mark the sent messages before it that the transcript does not show not
confirmed, once the transcript tail has caught up to the file as it is now (or
after `claude-compose-stop-grace' seconds).  The Stop and the tail are read
independently, so the message may be a moment behind."
  (let* ((time (or time (float-time)))
         (pending (seq-filter (lambda (m) (and (eq (plist-get m :state) 'sent)
                                               (not (plist-get m :seen))
                                               (< (plist-get m :time) time)))
                              claude-compose--outbox))
         (file (ignore-errors (claude-compose--main-file)))
         (size (and file (file-attribute-size (file-attributes file)))))
    (when pending
      (claude-compose--confirm-wait pending size (+ (float-time) claude-compose-stop-grace)))))

(add-hook 'claude-events-stop-hook #'claude-compose-turn-ended)

(defun claude-compose--pause (on)
  "Hold the hook (ON non-nil) or let it go again."
  (let ((file (claude-compose--queue-path "paused")))
    (cond ((and on (not (file-exists-p file))) (write-region "" nil file nil 'silent))
          ((and (not on) (file-exists-p file)) (ignore-errors (delete-file file))))))

(defun claude-compose--changed ()
  "Prune the outbox, hold the hook while a message failed, tell the viewers soon."
  (let ((now (float-time)))
    (setq claude-compose--outbox
          (seq-remove (lambda (m) (and (eq (plist-get m :state) 'sent)
                                       (> (- now (plist-get m :time)) claude-compose-sent-keep)))
                      claude-compose--outbox)))
  (claude-outbox-hold claude-compose--outbox claude-compose--held)
  (let ((hold (and (or (claude-compose--failed) claude-compose--held) t)))
    (ignore-errors (claude-compose--pause hold))
    (when (assq 'manager claude-compose--bus-watches)
      (ignore-errors (claude-bus-user-pause 'manager hold))))
  (claude-compose-touch)
  (neomoon-sched-defer (lambda () (run-hooks 'claude-compose-outbox-functions))
                       :name 'compose-notify))

(defun claude-compose--enqueue (text)
  "Write TEXT as the newest queued message and start delivering."
  (make-directory claude-compose-queue-dir t)
  (set-file-modes claude-compose-queue-dir #o700)
  (let ((id (neomoon-data-id))
        (tmp (make-temp-file (expand-file-name ".tmp" claude-compose-queue-dir))))
    (let ((coding-system-for-write 'utf-8-unix))
      (write-region text nil tmp nil 'silent))
    (rename-file tmp (claude-compose--queue-path id))
    (claude-compose--add id text 'pending)
    (claude-compose--changed)
    (claude-compose--pump)))

(defun claude-compose--logged-p (sha)
  "Non-nil when the channel log's tail has a message with SHA."
  (let ((log (expand-file-name "log.jsonl" (file-name-directory
                                            (directory-file-name claude-compose-queue-dir)))))
    (ignore-errors
      (with-temp-buffer
        (let ((size (file-attribute-size (file-attributes log))))
          (insert-file-contents-literally log nil (max 0 (- size 65536)) size))
        (search-forward sha nil t)))))

(defun claude-compose--sync (&rest _)
  "Match the outbox to the queue dir: adopt files written before this Emacs, and
mark the messages the hook took (gone from queue/ and queue/claimed/) by the
channel log."
  (let ((queued (claude-compose--queue-names))
        (claimed (claude-compose--queue-names "claimed")))
    (dolist (id queued)
      (unless (claude-compose--get id)
        (when-let* ((text (claude-compose--file-text (claude-compose--queue-path id))))
          (claude-compose--add id text 'pending))))
    (dolist (id (claude-compose--queue-names "failed"))
      (unless (claude-compose--get id)
        (when-let* ((text (claude-compose--file-text (claude-compose--queue-path id "failed"))))
          (claude-compose--add id text 'failed "failed before this Emacs started"))))
    (claude-compose--claimed-sync claimed)
    (neomoon-sched-guard 'claude-compose--bus-sync (claude-compose--bus-sync))
    (dolist (m claude-compose--outbox)
      (when (and (memq (plist-get m :state) '(pending held)) (not (plist-get m :bus))
                 (not (member (plist-get m :id) queued))
                 (not (member (plist-get m :id) claimed)))
        (if (claude-compose--logged-p (plist-get m :sha))
            (claude-outbox-move m 'sent)
          (claude-outbox-move m 'failed "left the queue but is not in the channel log"))))
    (claude-compose--changed)))

(defun claude-compose--start (command text done)
  "Run COMMAND with TEXT on its stdin; call DONE with nil, or the error text, when
it ends."
  (let ((out (generate-new-buffer " *claude-compose-send*" t)))
    (condition-case err
        (let ((proc (make-process
                     :name "claude-compose-send" :buffer out :noquery t :connection-type 'pipe
                     :coding 'utf-8-unix :command command
                     :sentinel
                     (lambda (proc _event)
                       (unless (process-live-p proc)
                         (let ((status (process-exit-status proc))
                               (output (with-current-buffer out (string-trim (buffer-string)))))
                           (kill-buffer out)
                           (funcall done
                                    (unless (eql status 0)
                                      (if (string-empty-p output)
                                          (format "exit %s" status)
                                        (string-remove-prefix "claude-cal: " output))))))))))
          (process-send-string proc text)
          (process-send-eof proc)
          proc)
      (error (kill-buffer out)
             (funcall done (error-message-string err))
             nil))))

(defvar claude-compose-manager-dir nil
  "The Manager's state directory (boot record, heartbeat); nil: `manager' beside
the cal directory.")

(defun claude-compose--manager-file (name)
  (expand-file-name name (or claude-compose-manager-dir
                             (expand-file-name
                              "manager" (file-name-directory
                                         (directory-file-name
                                          (file-name-directory
                                           (directory-file-name claude-compose-queue-dir))))))))

(defun claude-compose--file-age (file)
  "Seconds since FILE was modified, or nil when it is not there."
  (when-let* ((attrs (file-attributes file)))
    (- (float-time) (float-time (file-attribute-modification-time attrs)))))

(defun claude-compose--starting-p ()
  "Non-nil while the Manager is booting: its boot record is under five minutes old,
or its heartbeat under two minutes."
  (let ((boot (claude-compose--file-age (claude-compose--manager-file "boot")))
        (beat (claude-compose--file-age (claude-compose--manager-file "heartbeat"))))
    (or (and boot (< boot 300)) (and beat (< beat 120)))))

(defun claude-compose--wait-p (m error)
  "Non-nil when message M's send ERROR is just the manager not listening yet."
  (and (string-match-p "listening" error)
       (< (- (float-time) (plist-get m :time)) claude-compose-start-grace)
       (claude-compose--starting-p)))

(defun claude-compose--pump ()
  "Send the oldest queued message, unless one is in flight, one failed or the
manager works."
  (unless (or (process-live-p claude-compose--process) claude-compose--info
              (< (float-time) claude-compose--hold-until)
              claude-compose--held
              (claude-compose--failed))
    (when-let* ((id (car (claude-compose--queue-names))))
      (let ((sending (claude-compose--queue-path id "sending"))
            (m (or (claude-compose--get id)
                   (claude-compose--add id (or (claude-compose--file-text
                                                (claude-compose--queue-path id))
                                               "")
                                        'pending))))
        (make-directory (file-name-directory sending) t)
        (if (not (ignore-errors (rename-file (claude-compose--queue-path id) sending) t))
            (claude-compose--sync)      ; the hook took it first
          (claude-compose--set m 'sending)
          (setq claude-compose--process
                (claude-compose--start
                 (claude-compose-route-send (claude-compose-route 'manager))
                 (plist-get m :text)
                 (lambda (error)
                   (setq claude-compose--process nil)
                   (cond
                    ((and error (claude-compose--wait-p m error))
                     ;; Back into the queue, tried again soon: the Manager is still starting
                     (ignore-errors (rename-file sending (claude-compose--queue-path id) t))
                     (setq claude-compose--hold-until (+ (float-time) claude-compose-retry-interval))
                     (run-at-time claude-compose-retry-interval nil #'claude-compose--pump)
                     (claude-compose--set m 'pending "The manager is starting — will send when listening"))
                    (error
                       (progn
                         (make-directory (file-name-directory (claude-compose--queue-path id "failed")) t)
                         (ignore-errors (rename-file sending (claude-compose--queue-path id "failed") t))
                         (claude-compose--set m 'failed error)
                         (message "Not sent to %s: %s%s" claude-agent-name error (neomoon-key-hint " (C-c C-r retry, C-c C-d drop)"))))
                    (t
                     (ignore-errors (delete-file sending))
                     (claude-compose--set m 'sent)
                     (claude-compose--pump)))))))))))

(defun claude-compose-retry ()
  "Queue the failed message again, first in line."
  (interactive)
  (when-let* ((m (claude-compose--failed-any)) ((plist-get m :unconfirmed)))
    (claude-compose--tail-caught-up-p nil)) ; it may have shown up since: then no resend
  (let ((m (or (claude-compose--failed-any) (user-error "No failed message")))
        (coding-system-for-write 'utf-8-unix))
    (if (plist-get m :bus)
        (progn (claude-bus-user-retry (plist-get m :bus) (plist-get m :id))
               (claude-compose--set m 'pending))
    (write-region (plist-get m :text) nil (claude-compose--queue-path (plist-get m :id)) nil 'silent)
    (dolist (sub '("failed" "claimed"))
      (ignore-errors (delete-file (claude-compose--queue-path (plist-get m :id) sub))))
    (plist-put m :stale nil)
    (plist-put m :unconfirmed nil)
    (claude-compose--set m 'pending)
    (claude-compose--pump))))

(defun claude-compose--drop-target ()
  "The message C-c C-d means: the one at point, else the failed one, else the
newest not sent."
  (or (when-let* ((id (get-text-property (point) 'claude-compose-id)))
        (claude-compose--get id))
      (claude-compose--failed-any)
      (car (last (seq-filter (lambda (m) (memq (plist-get m :state) '(pending held sent)))
                             claude-compose--outbox)))
      (user-error "No pending message")))

(defun claude-compose-drop ()
  "Drop a message that is not in the transcript yet; the ones after it go on.
The failed one goes at once; a pending one (at point, else the newest) asks
first."
  (interactive)
  (let* ((m (claude-compose--drop-target))
         (failed (eq (plist-get m :state) 'failed)))
    (when (eq (plist-get m :state) 'sending) (user-error "Still sending"))
    (when (or failed
              (claude-confirm (format "Drop pending message \"%s\"? "
                                (truncate-string-to-width (plist-get m :text) 40 nil nil "…"))))
      (if (plist-get m :bus)
          (claude-bus-user-drop (plist-get m :bus) (plist-get m :id))
        (dolist (sub '(nil "failed" "claimed"))
          (ignore-errors (delete-file (claude-compose--queue-path (plist-get m :id) sub)))))
      (claude-outbox-move m 'cancelled)
      (push (plist-get m :id) claude-compose--dropped)
      (setq claude-compose--outbox (delq m claude-compose--outbox))
      (claude-compose--changed)
      (claude-compose--pump)
      (message "dropped: %s" (truncate-string-to-width (plist-get m :text) 40 nil nil "…")))))

(defun claude-compose-seen (text)
  "A transcript shows the user's message TEXT: drop the oldest outbox message with
that text.
Return non-nil when there was one."
  (when-let* ((text (string-trim text))
              (m (seq-find (lambda (m) (and (or (not (eq (plist-get m :state) 'failed))
                                                (plist-get m :unconfirmed))
                                            (not (plist-get m :seen))
                                            (equal (string-trim (plist-get m :text)) text)))
                           claude-compose--outbox)))
    (when (plist-get m :unconfirmed)    ; it arrived after all
      (claude-outbox-move m 'sent)
      (plist-put m :unconfirmed nil)
      (plist-put m :stale nil))
    (claude-outbox-emit "msg.seen" m)
    ;; A direct send's mark goes on showing, on the logged line, until its time is over
    (if (> (or (plist-get m :hold) 0) (float-time))
        (plist-put m :seen t)
      (setq claude-compose--outbox (delq m claude-compose--outbox)))
    (claude-compose--changed)
    t))

(defun claude-compose--recover ()
  "After a restart: a message left in queue/sending/ may or may not have arrived."
  (dolist (id (claude-compose--queue-names "sending"))
    (make-directory (file-name-directory (claude-compose--queue-path id "failed")) t)
    (ignore-errors (rename-file (claude-compose--queue-path id "sending")
                                (claude-compose--queue-path id "failed") t))
    (when-let* ((text (claude-compose--file-text (claude-compose--queue-path id "failed"))))
      (unless (claude-compose--get id)
        (claude-compose--add id text 'failed "interrupted while sending; it may have arrived")))))

(defun claude-compose--own-file-p (file)
  "Non-nil when FILE is the pause flag or an enqueue temp file of the queue dir."
  (let ((name (and file (file-name-nondirectory file))))
    (and name (or (equal name "paused") (string-prefix-p ".tmp" name)))))

(defun claude-compose--queue-watch ()
  "Watch the queue dir with file-notify (again, after a reload)."
  (require 'filenotify)
  (make-directory claude-compose-queue-dir t)
  (when claude-compose--queue-watch (ignore-errors (file-notify-rm-watch claude-compose--queue-watch)))
  (setq claude-compose--queue-watch
        (file-notify-add-watch claude-compose-queue-dir '(change)
                               (lambda (event)
                                 ;; Our own `paused' flag and the enqueue temp files are no
                                 ;; news: syncing on them lets two Emacs on one queue
                                 ;; toggle `paused' at each other for ever.
                                 (unless (claude-compose--own-file-p (nth 2 event))
                                   (claude-compose--sync)
                                   (claude-compose--pump))))))

;;; Taking a queued message back

(defun claude-compose--withdraw (m)
  "Take queued message M back before it is claimed: t, or `claimed' when it went
out first.
The bus box has Neomoon as its only writer; the local queue is claimed by
rename."
  (if-let* ((role (plist-get m :bus)))
      (claude-bus-user-withdraw role (plist-get m :id))
    (let ((file (claude-compose--queue-path (plist-get m :id))))
      ;; The pump and the hook claim by renaming too: whoever renames first has it
      (if (ignore-errors (rename-file file (concat file ".withdrawn")) t)
          (progn (ignore-errors (delete-file (concat file ".withdrawn"))) t)
        'claimed))))

(defun claude-compose--take-back (id)
  "Withdraw the pending or held message ID from the outbox as cancelled; return it,
or nil after saying why not."
  (let ((m (claude-compose--get id)))
    (cond ((not (and m (memq (plist-get m :state) '(pending held))))
           (message "That message is not queued any more") nil)
          ((eq (claude-compose--withdraw m) 'claimed)
           (claude-compose--sync)
           (message "Too late: %s took that message already" claude-agent-name) nil)
          (t (claude-outbox-move m 'cancelled)
             (setq claude-compose--outbox (delq m claude-compose--outbox))
             (claude-compose--changed)
             (claude-compose--pump)
             m))))

(defun claude-compose-queued-cancel (id)
  "Cancel the pending message ID: it is not sent."
  (when-let* ((m (claude-compose--take-back id)))
    (message "cancelled: %s" (truncate-string-to-width (plist-get m :text) 40 nil nil "…"))))

(defun claude-compose-queued-edit (id)
  "Take the pending message ID out of the queue into the compose box (above a draft
there), and go there; send it again as usual."
  (when-let* ((m (claude-compose--take-back id)))
    (claude-compose--show)
    (let ((draft (string-trim (claude-compose--input))))
      (claude-compose--set-input
       (if (string-empty-p draft) (plist-get m :text) (concat (plist-get m :text) "\n\n" draft)))
      (goto-char (point-max)))
    (message "back in compose: edit it%s" (neomoon-key-hint ", C-c C-c sends"))))

;;; Focus: while the transcript is focused away from its end the queue holds

(declare-function claude-transcript--point-at-end-p "claude-transcript-follow")

(defun claude-compose--focus-update (&rest _)
  "Hold the queue while the transcript is focused with point away from its end.
Sending resumes once the transcript is left or point returns to the end."
  (let ((held (and (claude-outbox-focused-p)
                   (with-current-buffer (window-buffer (selected-window))
                     (not (claude-transcript--point-at-end-p)))
                   t)))
    (unless (eq held claude-compose--held)
      (setq claude-compose--held held)
      (claude-compose--changed)
      (unless held (claude-compose--pump)))))

(add-hook 'window-selection-change-functions #'claude-compose--focus-update)
(add-hook 'window-buffer-change-functions #'claude-compose--focus-update)
(add-function :after after-focus-change-function #'claude-compose--focus-update)

(defun claude-compose--focus-update-in-transcript ()
  "Re-evaluate the hold after a command in a transcript, where point may have
moved to or from the end."
  (when (claude-transcript-buffer-p)
    (claude-compose--focus-update)))

(add-hook 'post-command-hook #'claude-compose--focus-update-in-transcript)

(defun claude-compose--claim-check ()
  "Look at the claimed files; the scheduler skips it while the user is busy."
  (when (claude-compose--queue-names "claimed")
    (neomoon-sched-guard 'claude-compose--sync (claude-compose--sync))))

(defun claude-compose--claim-timer ()
  "Once a minute, look at the hook's claimed files (a file just gets old: no
event)."
  (neomoon-sched-every 60 #'claude-compose--claim-check 'compose-claim))

;;; Sending over the bus

(declare-function claude-bus-reader-ok-p "claude-bus")
(declare-function claude-bus-user-write "claude-bus")
(declare-function claude-bus-user-where "claude-bus")
(declare-function claude-bus-user-dir "claude-bus")
(declare-function claude-bus-user-counts "claude-bus")
(declare-function claude-bus-user-pause "claude-bus")
(declare-function claude-bus-user-retry "claude-bus")
(declare-function claude-bus-user-drop "claude-bus")
(declare-function claude-bus-user-prune "claude-bus")
(declare-function claude-bus-roles "claude-bus")
(declare-function claude-bus-user-error "claude-bus")
(defvar claude-bus-user-max-bytes)

(defvar claude-compose--bus-watches nil "Alist (ROLE . DESCRIPTORS) of the bus dirs watched.")

(defun claude-compose--bus-p (route)
  "Non-nil when ROUTE's role reads the user's words from the bus now."
  (and (require 'claude-bus nil t)
       (claude-bus-reader-ok-p (claude-compose-route-role route))))

(defun claude-compose--bus-changed (role)
  "Something moved in ROLE's bus dirs: update the outbox (the Manager's) and the
headers."
  (when (eq role 'manager) (claude-compose--sync))
  (claude-compose-touch))

(defun claude-compose--bus-watch (role)
  "Watch ROLE's box and its reader's markers (made on first use) for changes."
  (unless (assq role claude-compose--bus-watches)
    (require 'filenotify)
    (push (cons role
                (mapcar (lambda (sub)
                          (let ((dir (claude-bus-user-dir role sub)))
                            (make-directory dir t)
                            (ignore-errors (set-file-modes dir #o700))
                            (file-notify-add-watch dir '(change)
                                                   (lambda (_) (claude-compose--bus-changed role)))))
                        '(nil "sending" "claimed" "failed")))
          claude-compose--bus-watches)
    (neomoon-sched-every 60 #'claude-compose--bus-prune 'compose-prune)))

(defun claude-compose--bus-prune ()
  "Remove delivered messages from every watched role's box (Neomoon is its only
writer)."
  (dolist (w claude-compose--bus-watches)
    (ignore-errors (claude-bus-user-prune (car w)))))

(defun claude-compose--bus-send (route text)
  "Write TEXT for ROUTE's role on the bus; the Manager's goes into the outbox too."
  (let ((size (string-bytes text)))
    (when (> size claude-bus-user-max-bytes)
      (user-error "Message is %d bytes, over the limit of %d KB; send it as a file"
                  size (/ claude-bus-user-max-bytes 1024))))
  (let* ((role (claude-compose-route-role route))
         (id (claude-bus-user-write role text)))
    (claude-compose--bus-watch role)
    (if (eq role 'manager)
        (progn (plist-put (claude-compose--add id text 'pending) :bus role)
               (claude-compose--changed))
      (message "queued for %s" role))))

(defun claude-compose--bus-sync ()
  "Match the outbox messages sent over the bus to where their files are."
  (dolist (m claude-compose--outbox)
    (when-let* ((role (plist-get m :bus)))
      (pcase (claude-bus-user-where role (plist-get m :id))
        ('queued nil)
        ('sending (claude-outbox-move m 'sending))
        ('failed (claude-outbox-move
                  m 'failed
                  (or (claude-bus-user-error role (plist-get m :id))
                      "the channel server could not deliver it (no reason in its log)")))
        (_ (when (memq (plist-get m :state) '(pending held sending)) ; claimed, or gone: delivered
             (claude-outbox-emit "msg.delivered" m)
             (claude-outbox-move m 'sent)))))))

(provide 'claude-compose-queue)
;;; claude-compose-queue.el ends here
