;;; claude-compose-status.el --- Working status of the compose box -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; Working status of the compose box.  Split from claude-compose.el.

;;; Code:

(require 'claude-transcript-faces)
(require 'claude-transcript-model)
(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-host)
(require 'neomoon-apps)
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

(defvar claude-board-main-dir)
(defvar claude-compose--outbox)
(declare-function claude-compose--main-file "claude-compose")
(declare-function claude-compose--pump "claude-compose-queue")
(declare-function claude-compose-seen "claude-compose-queue")

;;; Working status
;; The main transcript is read on a file-notify change (debounced), and only the bytes added
;; since the last read, into a transcript model (`claude-transcript-model-feed'): its turn state
;; is the status, the user's words it took in are the outbox messages the transcript shows.
;; While the manager works a 1 s timer only advances the clock; idle, nothing runs.

(defvar claude-compose-status-interval 20
  "Seconds between clock updates of the working status while the manager works.")

(defvar claude-compose-tail-bytes 131072
  "How much of a transcript the first read takes, from its end.")

(defvar claude-compose--status-timer nil "The clock timer, alive only while the manager works.")
(defvar claude-compose--info nil "The current turn as (:start TIME :call BLOCK), nil when idle.")
(defvar claude-compose--status-watch nil)
(defvar claude-compose--session nil
  "The transcript model of the main session, fed here, whatever engine draws it.")

(defun claude-compose--arrived (strings)
  "Count the outbox messages that STRINGS carry as seen.
STRINGS is the text of the user and attachment entries just read.
A message sent mid-turn comes as hook context, an attachment or a system
reminder, not as a user entry: its text inside a <channel> tag counts.  Any
other entry (the manager's, a queue-operation that only notes the message
waits) would take the message out of the outbox before the transcript shows
it, so it would vanish and come back."
  (when claude-compose--outbox
    (dolist (s strings)
      (dolist (m claude-compose--outbox)
        (let ((text (string-trim (plist-get m :text))))
          (when (and (or (not (eq (plist-get m :state) 'failed))
                         (plist-get m :unconfirmed))
                     (or (string= (string-trim s) text)
                         (string-search (concat ">" text "</channel>") s)))
            (claude-compose-seen text)))))))

(defun claude-compose--session-read ()
  "Feed the model of the main transcript what it gained; return it."
  (setq claude-compose--session
        (claude-transcript-model-feed claude-compose--session (claude-compose--main-file)
                                      claude-compose-tail-bytes))
  (when claude-compose--session
    (claude-compose--arrived (claude-transcript-model-arrivals-drain claude-compose--session)))
  claude-compose--session)

(defun claude-compose--info-read ()
  "The current turn, or nil when the manager's turn has ended."
  (when-let* ((model (claude-compose--session-read)))
    (claude-transcript-model-working model)))

(defun claude-compose--status-string (info)
  "The working text for INFO, with the clock at the present."
  (let* ((call (plist-get info :call))
         (input (alist-get 'input call))
         (elapsed (and (plist-get info :start) (- (float-time) (plist-get info :start)))))
    ;; Fixed widths: the clock padded to three minute digits, the call to its widest,
    ;; so a tick moves nothing; in Neomacs the dot is the board's breathing shader glyph
    (concat " " (or (neomoon-apps-first 'board-fx-glyph 'pulse 'warning) "")
            (propertize (format "%s working" claude-agent-emoji) 'face 'warning)
            (format " %3dm" (/ (truncate (or elapsed 0)) 60))
            (propertize
             (string-pad (if call
                             (format "  %s %s" (alist-get 'name call)
                                     (truncate-string-to-width
                                      (or (alist-get 'description input) (alist-get 'command input) "")
                                      60 nil nil "…"))
                           "")
                         80)
             'face 'shadow))))

(defun claude-compose--status ()
  "What the manager is doing right now, or nil when its turn has ended."
  (when-let* ((info (claude-compose--info-read)))
    (claude-compose--status-string info)))

(defvar claude-compose-status-string nil "The manager's working status for the mode line, or nil.")
(put 'claude-compose-status-string 'risky-local-variable t)

(defun claude-compose--render ()
  "Rebuild `claude-compose-status-string' from the cached turn."
  (let ((string (and claude-compose--info (claude-compose--status-string claude-compose--info))))
    (unless (equal string claude-compose-status-string)
      (setq claude-compose-status-string string)
      (force-mode-line-update t))))

(defun claude-compose--status-update (&rest _)
  "Read what the transcript added; keep the clock timer only while the manager
works; pump when idle."
  (setq claude-compose--info (ignore-errors (claude-compose--info-read)))
  (cond ((and claude-compose--info (not claude-compose--status-timer))
         (setq claude-compose--status-timer
               (neomoon-sched-every claude-compose-status-interval #'claude-compose--render
                                    'compose-status-clock)))
        ((and (null claude-compose--info) claude-compose--status-timer)
         (neomoon-sched-cancel 'compose-status-clock)
         (setq claude-compose--status-timer nil)))
  (unless claude-compose--info (claude-compose--pump))
  (claude-compose--render))

;; The status sits in the header line of transcript buffers: no advice on a mode line package.
(defconst claude-compose--header '(:eval claude-compose-status-string))

(defun claude-compose--status-place ()
  "Show the working status in the mode line of every transcript buffer, now and
later."
  (add-hook 'claude-transcript-mode-hook #'claude-compose--header-set)
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (claude-transcript-buffer-p) (claude-compose--header-set)))))

(defvar neomoon-label-state)

(defun claude-compose--header-set ()
  "Put the working status in this transcript's `neomoon-label-state'."
  (unless (member claude-compose--header neomoon-label-state)
    (setq-local neomoon-label-state (append neomoon-label-state (list claude-compose--header)))))

;; The watch is on the directory: a transcript may be created after the watch.
(defun claude-compose--status-changed (event)
  "File-notify callback: a transcript changed (EVENT); read it once things settle."
  (when (string-suffix-p ".jsonl" (nth 2 event))
    (neomoon-sched-after-idle 0.3 #'claude-compose--status-update 'compose-status-debounce)))

(defun claude-compose--status-start ()
  "Show the working status in the mode line, driven by file-notify on the
transcripts."
  (require 'claude-board)
  (require 'filenotify)
  (claude-compose--status-place)
  (unless (and claude-compose--status-watch (file-notify-valid-p claude-compose--status-watch))
    (setq claude-compose--status-watch
          (file-notify-add-watch claude-board-main-dir '(change)
                                 #'claude-compose--status-changed)))
  (claude-compose--status-update))

(when (fboundp 'neomoon-sched-retime) (neomoon-sched-retime 'compose-status-clock claude-compose-status-interval))

(provide 'claude-compose-status)
;;; claude-compose-status.el ends here
