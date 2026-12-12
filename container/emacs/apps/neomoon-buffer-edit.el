;;; neomoon-buffer-edit.el --- Agents edit a visited file inside its live buffer -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense

;; Serves MISSION principles 4 (nothing silent) and 7 (agents are present).
;;
;; `buffer edit' replaces text in the buffer that visits a file, never on disk, so
;; neither the user nor the agent overwrites the other.  The old text is found by its
;; exact content and must be unique.  The change is one undo unit and is not saved.
;; A file nobody visits is an error (no disk fallback).  When point of a window
;; showing the buffer is in the region, the call is refused: the user is editing there.
;; The agent's place is a marker per agent (`neomoon-wisp-edit--spots'); its wisp
;; flies there and leaves its place mark when it goes.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-api)
(require 'neomoon-wisp)
(require 'neomoon-wisp-edit)

(defvar neomoon-doc-inhibit-user-text)

(defun neomoon-buffer-edit--target (file name)
  "The live buffer of FILE (visited) or NAME; exactly one of them is given."
  (unless (= 1 (length (delq nil (list file name))))
    (neomoon-api--fail 'invalid "give one of file, name"))
  (if name
      (or (get-buffer name) (neomoon-api--fail 'invalid "no buffer %s" name))
    (or (find-buffer-visiting (expand-file-name file))
        (neomoon-api--fail 'invalid "%s is not open in Emacs; nothing is written to disk"
                           file))))

(defun neomoon-buffer-edit--find (old)
  "The (BEG . END) of the one exact occurrence of OLD in the widened buffer."
  (let ((case-fold-search nil) hits)
    (save-excursion
      (goto-char (point-min))
      (while (search-forward old nil t)
        (push (cons (match-beginning 0) (match-end 0)) hits)
        (goto-char (1+ (match-beginning 0)))))
    (pcase (length hits)
      (1 (car hits))
      (0 (neomoon-api--fail 'invalid "old text not found"))
      (n (neomoon-api--fail 'invalid "old text found %d times, must be unique" n)))))

(defun neomoon-buffer-edit--editing-p (buf region)
  "Non-nil when point of a window showing BUF is within REGION."
  (seq-some (lambda (w) (<= (car region) (window-point w) (cdr region)))
            (get-buffer-window-list buf nil t)))

(defun neomoon-buffer-edit--user-overlays (region)
  "The user-text overlays that overlap REGION, a (BEG . END) pair."
  (seq-filter (lambda (o) (overlay-get o 'neomoon-doc-user))
              (overlays-in (car region) (cdr region))))

(defun neomoon-buffer-edit-apply (buf old new agent &optional accept)
  "Replace the one OLD in BUF by NEW as AGENT; return a one-line answer.
User-text overlays the edit overlaps are dropped whole.  With ACCEPT,
NEW may equal OLD and only those overlays are dropped."
  (when (string-empty-p old) (neomoon-api--fail 'invalid "old text is empty"))
  (when (and (equal old new) (not accept))
    (neomoon-api--fail 'invalid "new text equals old text"))
  (with-current-buffer buf
    (when buffer-read-only (neomoon-api--fail 'invalid "%s is read-only" (buffer-name)))
    (save-restriction
      (widen)
      (let ((region (neomoon-buffer-edit--find old)))
        (when (neomoon-buffer-edit--editing-p buf region)
          (neomoon-api--fail 'failed "user is editing there, retry"))
        (let ((user (neomoon-buffer-edit--user-overlays region))
              (neomoon-doc-inhibit-user-text t))
          (when (and accept (null user))
            (neomoon-api--fail 'invalid "no user text there to accept"))
          (unless (equal old new)
            (undo-boundary)
            (save-excursion
              (goto-char (car region))
              (delete-region (car region) (cdr region))
              (insert new))
            (undo-boundary))
          (mapc #'delete-overlay user))
        (let* ((last (max (car region) (1- (+ (car region) (length new)))))
               (id (or agent neomoon-wisp--manager-id))
               (from (neomoon-wisp-edit--arrive id buf last)))
          (when buffer-file-name
            (neomoon-wisp-edit--fly id buffer-file-name (line-number-at-pos last) from))
          (format "edited %s at line %d: -%d +%d chars, not saved" (buffer-name)
                  (line-number-at-pos (car region)) (length old) (length new)))))))

(neomoon-api-define "buffer edit" "In the live buffer of FILE (it must be open) or NAME, replace the one exact occurrence of OLD by NEW as AGENT, as one undo unit, without saving.  Fails when OLD is missing or not unique, or when the user's point is in it.  The user's own text (overlay) the edit touches reverts to document text.  ACCEPT true: NEW may equal OLD (the user's text) and only that mark is cleared."
    ((file string) (name string) (old string :required) (new string :required)
     (agent string) (accept boolean))
  (neomoon-buffer-edit-apply (neomoon-buffer-edit--target file name) old new agent accept))

(provide 'neomoon-buffer-edit)
;;; neomoon-buffer-edit.el ends here
