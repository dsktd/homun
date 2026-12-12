;;; nm-rewind.el --- Rewind a session to one of your messages -*- lexical-binding: t -*-

;; R on one of your messages in a transcript (or `M-x nm-rewind', which the
;; `?' menu lists) asks, then sends the owner the op `rewind' with the id of
;; that block.  The owner knows the block's entry in the session file; the
;; editor holds no session file and names nothing else (P1).  The owner pins
;; a copy of the session cut just before the message and restarts on it:
;; the old session is kept, files the session changed stay changed, and the
;; blocks after the cut stay in the transcript as history, under the owner's
;; note.  The op is a record of ui/ops like every other, so a refusal
;; ("input disabled", "no session entry for that message yet") is drawn on
;; its row with Retry and Discard (P4).  Once the owner accepts, the words of
;; the message go back into the compose box when it is empty, else onto the
;; kill ring; a refusal leaves the compose box alone.

;;; Code:

(require 'seq)
(require 'nm-state)
(require 'nm-view)
(require 'nm-op)
(require 'nm-apps)
(require 'nm-transcript)
(require 'nm-compose)

(defun nm-rewind--at ()
  "The role and the user block of the transcript node at point: (ROLE . BLOCK).
Nil when point is not on one of the user's messages."
  (when (and (derived-mode-p 'nm-view-mode)
             (eq (nm-view--def-name nm-view--def) 'transcript))
    (let* ((role nm-view--arg) (id (nm-view-key-at))
           (block (seq-find (lambda (b) (equal (alist-get 'id b) id))
                            (nm-get (concat "session/" role) 'blocks))))
      (and (equal (alist-get 'type block) "user") (cons role block)))))

(defun nm-rewind-give-back (role text)
  "Put TEXT into ROLE's compose box when it is empty, else on the kill ring.
Non-nil when the box took it."
  (with-current-buffer (nm-compose-open role)
    (if (> (buffer-size) 0) (ignore (kill-new text))
      (insert text)
      t)))

(defun nm-rewind ()
  "Rewind the session to just before your message at point, after a confirm.
The owner restarts the session on a copy cut there.  Files stay as they
are and the old session is kept.  Your words go back to the compose box."
  (interactive)
  (pcase-let ((`(,role . ,block) (or (nm-rewind--at)
                                     (user-error "Not on one of your messages"))))
    (when (y-or-n-p "Rewind the conversation to before this message? Files stay as they are. ")
      (let ((text (or (alist-get 'text block) "")))
        (nm-op-send role `((op . "rewind") (block . ,(alist-get 'id block)))
                    (lambda ()
                      (message "Rewound; your words are %s"
                               (if (nm-rewind-give-back role text)
                                   "in the compose box" "on the kill ring"))))
        (message "Rewind asked")))))

(keymap-set (nm-view-keymap 'transcript) "R" #'nm-rewind)

(nm-app nm-rewind :commands ((nm-rewind "R" "talk")))

(provide 'nm-rewind)
;;; nm-rewind.el ends here
