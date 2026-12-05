;;; nm-compose.el --- The compose box: a draft in state, sending is an op -*- lexical-binding: t -*-

;; One box per role.  What is typed is the draft, the document ui/draft (an
;; alist from role to text, kept in a file when the editor is idle), so a
;; restart gives the text back.  The first line is a read-only bar of
;; widgets (Send, Interrupt, Clear: P11) and the header line says where the
;; text goes, the state of the link and how many messages wait (P4).
;; Sending is `nm-op-say': the op's record is written to ui/ops first and
;; only then is the draft emptied, so a kill in between leaves the text
;; twice, never nowhere (P1).  Nothing is shown as sent until the owner's
;; user block arrives.  The header line is computed at redisplay, not by a
;; timer (P9).

;;; Code:

(require 'subr-x)
(require 'nm-op)
(require 'nm-api)
(require 'nm-paths)
(require 'nm-sched)
(require 'nm-state)
(require 'nm-widget)

(defvar-local nm-compose--role nil "The role this box talks to.")
(defvar-local nm-compose--subs nil "This box's subscriptions.")
(defvar-local nm-compose--start nil "The marker where the draft begins, after the bar.")

(defvar-keymap nm-compose-mode-map
  :parent text-mode-map
  "C-c C-c" #'nm-compose-send "C-<return>" #'nm-compose-send
  "C-c C-k" #'nm-compose-clear "C-c C-i" #'nm-compose-interrupt)

(define-derived-mode nm-compose-mode text-mode "Compose"
  "Major mode of a compose box: C-c C-c sends, C-c C-k clears, C-c C-i interrupts.")

(defun nm-compose--drafts (doc)
  "DOC as a document of drafts: an object of (ROLE-SYMBOL . TEXT).
An older file keyed by role strings is converted, an entry that is not a
pair of a role and a text is dropped."
  (when (proper-list-p doc)
    (delq nil (mapcar (lambda (c)
                        (when (and (consp c) (stringp (cdr c)) (or (stringp (car c)) (symbolp (car c))))
                          (cons (if (stringp (car c)) (intern (car c)) (car c)) (cdr c))))
                      doc))))

(defun nm-compose-restore ()
  "Load the drafts from their file; call once, at start."
  (nm-state-persist "ui/draft" (nm-ui-file "draft"))
  (nm-ui-set "draft" (nm-compose--drafts (nm-get "ui/draft"))))

(defun nm-compose--draft (role)
  "The draft text of ROLE, or the empty string."
  (or (alist-get (intern role) (nm-compose--drafts (nm-get "ui/draft"))) ""))

(defun nm-compose--text ()
  "The draft: the text after the bar."
  (buffer-substring-no-properties nm-compose--start (point-max)))

(defun nm-compose--store ()
  "Make the text of this box the draft of its role, in the replica."
  (let ((text (nm-compose--text)) (draft (nm-compose--drafts (nm-get "ui/draft")))
        (role (intern nm-compose--role)))
    (unless (equal text (alist-get role draft))
      (nm-ui-set "draft" (cons (cons role text)
                               (seq-remove (lambda (c) (eq (car c) role)) draft))))))

(defun nm-compose--changed (&rest _)
  "Store the draft once the editor is idle (P9: not on every key)."
  (let ((buf (current-buffer)))
    (nm-idle (lambda () (when (buffer-live-p buf) (with-current-buffer buf (nm-compose--store))))
             (list 'nm-compose nm-compose--role))))

(defun nm-compose--status ()
  "The header line: the target, the link, what waits."
  (let* ((link (nm-get (concat "ui/shim/" nm-compose--role)))
         (state (alist-get 'state link)) (why (alist-get 'text link))
         (ops (nm-op-list nm-compose--role)) (failed (seq-count (lambda (r) (eq (alist-get 'state r) 'failed)) ops)))
    (concat " To " nm-compose--role
            (if (eq state 'live) "" (format " · link %s%s" (or state "unknown") (if (string-empty-p (or why "")) "" (concat ": " why))))
            (and ops (format " · %d waiting" (- (length ops) failed)))
            (and (> failed 0) (format " · %d not sent" failed)))))

(defun nm-compose-send ()
  "Send the draft as a say op, then empty the box."
  (interactive)
  (let ((text (string-trim (nm-compose--text))))
    (when (string-empty-p text) (user-error "Nothing to send"))
    (nm-op-say nm-compose--role text)
    (delete-region nm-compose--start (point-max))
    (nm-compose--store)))

(defun nm-compose-clear ()
  "Empty the box and its draft."
  (interactive)
  (delete-region nm-compose--start (point-max))
  (nm-compose--store))

(defun nm-compose-interrupt ()
  "Interrupt the turn of this box's role."
  (interactive)
  (nm-op-interrupt nm-compose--role))

(defun nm-compose--bar ()
  "The read-only first line of widgets."
  (concat (nm-widget-button "Send" 'primary #'nm-compose-send :help "C-c C-c")
          " " (nm-widget-button "Interrupt" 'secondary #'nm-compose-interrupt :help "C-c C-i")
          " " (nm-widget-button "Clear" 'secondary #'nm-compose-clear :help "C-c C-k") "\n"))

(defun nm-compose--kill ()
  "Keep the draft and forget this box's subscriptions."
  (nm-compose--store)
  (mapc #'nm-unsubscribe nm-compose--subs))

(defun nm-compose-open (role)
  "The compose box of ROLE, holding the draft it had."
  (let ((buf (get-buffer-create (format "*nm:compose %s*" role))))
    (with-current-buffer buf
      (unless (derived-mode-p 'nm-compose-mode)
        (nm-compose-mode)
        (setq nm-compose--role role
              header-line-format '(:eval (nm-compose--status)))
        (let ((inhibit-read-only t) (bar (nm-compose--bar)))
          (insert (propertize bar 'read-only t 'rear-nonsticky t 'front-sticky '(read-only)))
          (setq nm-compose--start (copy-marker (point)))
          (insert (nm-compose--draft role)))
        (set-marker-insertion-type nm-compose--start nil)
        (setq nm-compose--subs
              (mapcar (lambda (p) (nm-subscribe p (lambda (_) (when (buffer-live-p buf)
                                                                (with-current-buffer buf (force-mode-line-update))))))
                      (list (list "ui/ops") (list (concat "ui/shim/" role)))))
        (add-hook 'after-change-functions #'nm-compose--changed nil t)
        (add-hook 'kill-buffer-hook #'nm-compose--kill nil t)
        (goto-char (point-max))))
    buf))

(nm-api-define "compose get" "The compose box: its status line, who it talks to, or the queued ops."
    ((what string :required t))
  (let* ((buf (seq-find (lambda (b) (string-prefix-p "*nm:compose " (buffer-name b)))
                        (buffer-list)))
         (role (if buf (buffer-local-value 'nm-compose--role buf) "manager")))
    (pcase what
      ("status" (if buf (with-current-buffer buf (nm-compose--status)) "no compose box"))
      ("who" role)
      ("queued" (mapcar (lambda (r) (alist-get 'id r)) (nm-op-list role)))
      (_ (nm-api-fail 'invalid "what is status, who or queued")))))

(provide 'nm-compose)
;;; nm-compose.el ends here
