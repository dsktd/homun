;;; neomoon-unread.el --- Unread assistant messages of a session transcript -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; Unread is the assistant messages that arrived in a session's transcript file since the
;; user last had that transcript in a window of a focused frame.  A file is tracked once
;; `neomoon-unread-count' asked for it (the board does, for each persistent session): a
;; named `neomoon-store' follows only its assistant text entries (uuids), starting at the
;; end of the file, so nothing is unread at first.  The state is one index into the store's
;; records, the first one not seen.
;;
;; `neomoon-unread-sync' marks every tracked file whose transcript shows in a focused frame
;; as seen.  If something was unread it remembers where: the divider, the uuid of the first
;; unread message, which a view draws above that message.  The divider ends when no
;; focused window shows the file any more.  A change runs `neomoon-unread-changed-functions'
;; with the file.  Syncing runs at idle (`neomoon-sched'), after a window shows another
;; buffer, after a frame's focus changes and after a tracked file grew.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'neomoon-store)
(require 'neomoon-sched)

(defvar neomoon-unread-limit 500
  "How many assistant messages of a file are counted at most.")

(defvar neomoon-unread-changed-functions nil
  "Functions called with a session FILE after its unread count or divider changed.")

(defvar neomoon-unread--seen (make-hash-table :test #'equal)
  "Tracked session file to the store index of its first unread message.")

(defvar neomoon-unread--dividers (make-hash-table :test #'equal)
  "Session file to the uuid of the first message unread when it was looked at.")

(defvar neomoon-unread--attended (make-hash-table :test #'equal)
  "Tracked session file to non-nil when it was shown at the last sync.")

(defvar neomoon-unread--counted (make-hash-table :test #'equal)
  "Tracked session file to its unread count at the last sync.")

(defvar claude-transcript--file)

(defvar neomoon-unread--shown-function #'neomoon-unread--shown-in-transcript
  "Function of a session file: non-nil while a window of a focused frame shows it.")

(defun neomoon-unread--line (line)
  "The uuid of the assistant entry LINE when it holds a text block, else nil."
  (when (and (string-match-p "\"type\": *\"assistant\"" line)
             (string-match-p "\"type\": *\"text\"" line))
    (when-let* ((entry (ignore-errors (json-parse-string line :object-type 'alist)))
                ((equal (alist-get 'type entry) "assistant"))
                (content (alist-get 'content (alist-get 'message entry)))
                ((and (vectorp content)
                      (seq-some (lambda (b) (equal (alist-get 'type b) "text")) content))))
      (alist-get 'uuid entry))))

(defun neomoon-unread--store (file &optional track)
  "The store of the assistant messages of FILE, polled; nil if not tracked.
With TRACK, start following FILE from its end."
  (when (or track (gethash file neomoon-unread--seen))
    (let ((store (neomoon-store-limit
                  (neomoon-store-open 'lines file #'neomoon-unread--line 'unread)
                  neomoon-unread-limit)))
      (unless (gethash file neomoon-unread--seen)
        (neomoon-store-seek store (or (file-attribute-size (file-attributes file)) 0))
        (puthash file (neomoon-store-end store) neomoon-unread--seen)
        (neomoon-store-subscribe store (lambda (_) (neomoon-unread-sync-later)))
        (neomoon-store-watch store))
      (neomoon-store-poll store)
      store)))

(defun neomoon-unread-count (file)
  "How many assistant messages of FILE are unread; it starts tracking FILE."
  (if-let* (((and file (file-readable-p file)))
            (store (neomoon-unread--store file t)))
      (length (neomoon-store-records store (gethash file neomoon-unread--seen)))
    0))

(defun neomoon-unread-first (file)
  "The uuid of the first unread message of FILE, or nil."
  (when-let* ((store (neomoon-unread--store file)))
    (car (neomoon-store-records store (gethash file neomoon-unread--seen)))))

(defun neomoon-unread-divider (file)
  "The uuid of the reply the unread ones of FILE start at, while shown."
  (gethash file neomoon-unread--dividers))

(defun neomoon-unread-mark-seen (file &optional divide)
  "Mark everything in FILE as seen.  With DIVIDE, keep where the unread started as
its divider (a message that arrives under the user's eyes starts none).
Return non-nil when the count or the divider changed."
  (when-let* ((store (neomoon-unread--store file)))
    (let ((first (car (neomoon-store-records store (gethash file neomoon-unread--seen)))))
      (when first
        (puthash file (neomoon-store-end store) neomoon-unread--seen)
        (when (and divide (not (gethash file neomoon-unread--dividers)))
          (puthash file first neomoon-unread--dividers))
        t))))

(defun neomoon-unread--shown-in-transcript (file)
  "Non-nil while a window of a focused frame shows the transcript buffer of FILE."
  (seq-some (lambda (buffer)
              (and (equal (buffer-local-value 'claude-transcript--file buffer) file)
                   (seq-some (lambda (window) (frame-focus-state (window-frame window)))
                             (get-buffer-window-list buffer nil 'visible))))
            (seq-filter (lambda (b) (local-variable-p 'claude-transcript--file b))
                        (buffer-list))))

(defun neomoon-unread-sync (&rest _)
  "Mark seen the tracked files shown in a focused frame; end other dividers."
  (let (changed)
    (dolist (file (hash-table-keys neomoon-unread--seen))
      (when (neomoon-unread--store file)
        (let ((shown (funcall neomoon-unread--shown-function file)))
          (cond (shown
                 (when (neomoon-unread-mark-seen file (not (gethash file neomoon-unread--attended)))
                   (push file changed)))
                ((gethash file neomoon-unread--dividers)
                 (remhash file neomoon-unread--dividers)
                 (push file changed)))
          (puthash file (and shown t) neomoon-unread--attended)
          ;; Arrivals while away change the count the board shows
          (let ((n (length (neomoon-store-records (neomoon-unread--store file)
                                                  (gethash file neomoon-unread--seen)))))
            (unless (or (eql n (gethash file neomoon-unread--counted)) (memq file changed))
              (push file changed))
            (puthash file n neomoon-unread--counted)))))
    (dolist (file changed)
      (run-hook-with-args 'neomoon-unread-changed-functions file))
    changed))

(defun neomoon-unread-sync-later (&rest _)
  "`neomoon-unread-sync' once Emacs is idle; many calls make one."
  (neomoon-sched-after-idle 0 #'neomoon-unread-sync 'neomoon-unread-sync))

(add-hook 'window-buffer-change-functions #'neomoon-unread-sync-later)
(add-function :after after-focus-change-function #'neomoon-unread-sync-later)

(provide 'neomoon-unread)
;;; neomoon-unread.el ends here
