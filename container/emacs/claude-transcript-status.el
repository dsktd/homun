;;; claude-transcript-status.el --- Busy state of the main session -*- coding: utf-8; lexical-binding: t -*-

;; SPDX-License-Identifier: Unlicense

;;; Commentary:

;; Busy state of the main session.  Split from claude-transcript.el.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'neomoon-dir)
(require 'neomoon-paths)
(require 'neomoon-store)
(require 'neomoon-data)

(defvar claude-transcript--file)

;;;; Busy state
;; The Manager's busy-status hook keeps `claude-transcript--busy-file'.  Without it (hooks
;; not installed until a rebuild) the state is read from the end of the session file.

(defconst claude-transcript--busy-file
  (neomoon-service-file "busy/status")
  "Status line the busy-status hook keeps: state, tool, since, tool_since.")

(defconst claude-transcript--tail-bytes 65536
  "How much of the end of a session file the first look at it reads.")

(defun claude-transcript--entry-line (line)
  "LINE's entry when it is a user or assistant one, else nil."
  (let ((e (ignore-errors (json-parse-string line :object-type 'alist))))
    (and (member (alist-get 'type e) '("user" "assistant")) e)))

(defun claude-transcript--last-entry (file)
  "The last user or assistant entry of session FILE (from its tail), or nil.
The busy line asks every second: the store reads the last 64 KB once, then only
the bytes appended since."
  (when (file-attributes file)
    (let ((store (neomoon-store-limit
                  (neomoon-store-open 'lines file #'claude-transcript--entry-line 'busy) 1)))
      (when (zerop (neomoon-store-revision store))
        (neomoon-store-seek store (- claude-transcript--tail-bytes)))
      (neomoon-store-poll store)
      (car (neomoon-store-records store)))))

(defun claude-transcript--busy-infer (file)
  "Busy state inferred from the tail of session FILE: an alist like the status
file, or nil."
  (when-let* ((entries (claude-transcript--last-entry file)))
    (let* ((message (alist-get 'message entries))
           (done (and (equal (alist-get 'type entries) "assistant")
                      (equal (alist-get 'stop_reason message) "end_turn")))
           (time (neomoon-data-iso-time (alist-get 'timestamp entries))))
      (when (and time (not done) (< (- (float-time) time) 300))
        `((state . "busy") (since . ,time) (tool_since . ,time))))))

(defun claude-transcript--json-file (file)
  "Parsed JSON object of FILE, or nil; read again only when it changed."
  (let ((store (neomoon-store-open 'json file)))
    (neomoon-store-poll store)
    (neomoon-store-value store)))

(defun claude-transcript-busy-state ()
  "Alist of the Manager's busy state (state, tool, since, tool_since), or nil when
idle."
  (let* ((attrs (file-attributes claude-transcript--busy-file))
         (json (if attrs
                   (claude-transcript--json-file claude-transcript--busy-file)
                 (claude-transcript--busy-infer claude-transcript--file))))
    ;; A busy line nobody updated for 30 minutes is a crashed session, not work
    (and json (equal (alist-get 'state json) "busy")
         (or (not attrs)
             (< (- (float-time) (float-time (file-attribute-modification-time attrs))) 1800))
         json)))

(defun claude-transcript-busy-label (state)
  "Return (VERB . SECONDS) for the busy STATE: what the agent does and for how
long."
  (let ((tool (alist-get 'tool state)))
    (if (and tool (not (string-empty-p tool)))
        (cons (concat "running " tool) (- (float-time) (alist-get 'tool_since state)))
      (cons "thinking" (- (float-time) (or (alist-get 'tool_since state)
                                           (alist-get 'since state)))))))

(defvar-local claude-transcript--main-cache nil
  "(TIME . VALUE): the last answer of `claude-transcript--main-buffer-p'.")

(defun claude-transcript--main-buffer-p ()
  "Non-nil when the current buffer shows the main session.
The answer reads the pin file and resolves both paths, and the busy line asks it
on every clock tick, so it is kept for a second."
  (let ((now (float-time)))
    (cdr (if (and claude-transcript--main-cache (< (- now (car claude-transcript--main-cache)) 1))
             claude-transcript--main-cache
           (setq claude-transcript--main-cache
                 (cons now (and (fboundp 'claude-compose--main-file-p)
                                (ignore-errors
                                  (claude-compose--main-file-p claude-transcript--file)))))))))

(defun claude-transcript--busy-mode-line ()
  "Mode line text of the busy state, or nil."
  (when-let* (((claude-transcript--main-buffer-p))
              (state (claude-transcript-busy-state)))
    (let ((label (claude-transcript-busy-label state)))
      (propertize (format " %s %ds" (car label) (cdr label)) 'face 'warning))))

(provide 'claude-transcript-status)
;;; claude-transcript-status.el ends here
