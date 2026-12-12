;;; nm-compose.el --- The compose box: a draft in state, sending is an op -*- lexical-binding: t -*-

;; One box per role.  What is typed is the draft, the document ui/draft (an
;; alist from role to text, kept in a file when the editor is idle), so a
;; restart gives the text back.  The header line holds a bar of widgets
;; (Send, Interrupt, Clear: P11), then says where the text goes, the state
;; of the link and how many messages wait (P4).  The bar is not buffer
;; text, so the whole buffer is the draft and every editing command works.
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
;; Re-running the mode (normal-mode, a theme or layout refresh) calls
;; kill-all-local-variables; the role must outlive it or a send has no target.
(put 'nm-compose--role 'permanent-local t)
(defvar-local nm-compose--subs nil "This box's subscriptions.")
(defvar-local nm-compose--bar-string nil "The bar of widgets, built once per box.")
(defvar-local nm-compose--hint nil "The overlay that shows the placeholder while the box is empty.")
(defvar-local nm-compose--browse nil "Position in the sent history while browsing, else nil.")
(defvar-local nm-compose--typed nil "The text typed before browsing the history.")

(defvar nm-compose-emoji "🗂️" "The emoji in the working status.")
(defvar nm-compose-history-size 100 "How many sent messages M-p reaches.")
(defconst nm-compose-placeholder "Write a message; C-c C-c sends."
  "The hint an empty box shows.  It is an overlay, never buffer text.")

(defvar-keymap nm-compose-mode-map
  :parent text-mode-map
  "C-c C-c" #'nm-compose-send "C-<return>" #'nm-compose-send
  "C-c C-e" #'emoji-insert "M-p" #'nm-compose-previous "M-n" #'nm-compose-next
  "C-c C-k" #'nm-compose-clear "C-c C-d" #'nm-compose-drop "C-c C-i" #'nm-compose-interrupt
  "C-c C-b" #'nm-compose-background)

(define-derived-mode nm-compose-mode text-mode "Compose"
  "Major mode of a compose box: C-c C-c sends, C-c C-k clears, C-c C-i interrupts.\nC-c C-b moves the running commands to the background.")

(with-eval-after-load 'evil
  ;; C-k is evil's digraph prompt in insert state; a compose box wants the
  ;; Emacs kill-line there (M-j and M-k belong to the prompt navigation).
  (with-no-warnings
    (evil-define-key* 'insert nm-compose-mode-map (kbd "C-k") #'kill-line)))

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
  "The draft: the whole buffer."
  (buffer-substring-no-properties (point-min) (point-max)))

(defun nm-compose--store ()
  "Make the text of this box the draft of its role, in the replica."
  (let ((text (nm-compose--text)) (draft (nm-compose--drafts (nm-get "ui/draft")))
        (role (intern nm-compose--role)))
    (unless (equal text (alist-get role draft))
      (nm-ui-set "draft" (cons (cons role text)
                               (seq-remove (lambda (c) (eq (car c) role)) draft))))))

(defun nm-compose--hint-update ()
  "Show the placeholder overlay while the box is empty."
  (unless nm-compose--hint
    (setq nm-compose--hint (make-overlay (point-min) (point-min) nil t nil)))
  (overlay-put nm-compose--hint 'after-string
               (and (= (point-min) (point-max))
                    (propertize nm-compose-placeholder 'face 'shadow 'cursor t)))
  (move-overlay nm-compose--hint (point-min) (point-min)))

(defun nm-compose--history ()
  "The sent messages, newest first."
  (nm-get "ui/history"))

(defun nm-compose--remember (text)
  "Put TEXT first in the sent history."
  (nm-ui-set "history" (seq-take (cons text (delete text (copy-sequence (nm-compose--history))))
                                 nm-compose-history-size)))

(defun nm-compose--step (n)
  "Browse the history by N (older when positive); past the newest, the typed text."
  (let* ((hist (nm-compose--history)) (i (+ (or nm-compose--browse -1) n)))
    (unless nm-compose--browse (setq nm-compose--typed (nm-compose--text)))
    (when (>= i (length hist)) (user-error "No older message"))
    (setq nm-compose--browse (and (>= i 0) i))
    (erase-buffer)
    (insert (if nm-compose--browse (nth i hist) nm-compose--typed))))

(defun nm-compose-previous () "Show the previous sent message." (interactive) (nm-compose--step 1))
(defun nm-compose-next () "Show the next sent message, then the typed text." (interactive) (nm-compose--step -1))

(defun nm-compose--working ()
  "The working status of the role's turn, or nil when it is idle.
The clock is read at redisplay, so an idle box runs nothing (P9)."
  (when (equal (nm-get (concat "session/" nm-compose--role) 'session 'state) "running")
    (let ((start (alist-get 'started (car (last (nm-get (concat "session/" nm-compose--role) 'turns))))))
      (format " · %s working%s" nm-compose-emoji
              (if (numberp start) (format " %dm" (/ (max 0 (truncate (- (float-time) start))) 60)) "")))))

(defun nm-compose--changed (&rest _)
  "Store the draft once the editor is idle (P9: not on every key)."
  (nm-compose--hint-update)
  (let ((buf (current-buffer)))
    (nm-idle (lambda () (when (buffer-live-p buf) (with-current-buffer buf (nm-compose--store))))
             (list 'nm-compose nm-compose--role))))

(defun nm-compose--status ()
  "The header line: the target, the link, what waits."
  (let* ((link (nm-get (concat "ui/shim/" nm-compose--role)))
         (state (alist-get 'state link)) (why (alist-get 'text link))
         (ops (nm-op-list nm-compose--role)) (failed (seq-count (lambda (r) (eq (alist-get 'state r) 'failed)) ops)))
    (concat " To " nm-compose--role
            (if (memq state '(live absent)) "" (format " · link %s%s" (or state "unknown") (if (string-empty-p (or why "")) "" (concat ": " why))))
            (nm-compose--working)
            (and ops (format " · %d waiting" (- (length ops) failed)))
            (and (> failed 0) (format " · %d not sent" failed)))))

(defun nm-compose-send ()
  "Send the draft as a say op, then empty the box."
  (interactive)
  (let ((text (string-trim (nm-compose--text))))
    (when (string-empty-p text) (user-error "Nothing to send"))
    (when (equal text nm-compose-placeholder) (user-error "That is a placeholder, not a message"))
    (nm-op-say nm-compose--role text)
    (nm-compose--remember text)
    (setq nm-compose--browse nil)
    (erase-buffer)
    (nm-compose--store)))

(defun nm-compose-clear ()
  "Empty the box and its draft."
  (interactive)
  (erase-buffer)
  (nm-compose--store))

(defun nm-compose-drop ()
  "Drop the newest message of this role that is not in the transcript yet.
A failed one goes at once; a waiting one asks first."
  (interactive)
  (let ((rec (car (last (seq-filter
                         (lambda (r) (and (equal (alist-get 'op r) "say")
                                          (memq (alist-get 'state r) '(failed pending))))
                         (nm-op-list nm-compose--role))))))
    (unless rec (user-error "No pending message"))
    (when (or (eq (alist-get 'state rec) 'failed)
              (y-or-n-p (format "Drop pending message \"%s\"? "
                                (truncate-string-to-width (alist-get 'text rec) 40 nil nil "…"))))
      (nm-op-discard (alist-get 'id rec)))))

(defun nm-compose-interrupt ()
  "Interrupt the turn of this box's role."
  (interactive)
  (nm-op-interrupt nm-compose--role))

(defun nm-compose-background ()
  "Move the running foreground commands of this box's role to the background."
  (interactive)
  (nm-op-background nm-compose--role))

(defvar nm-compose--bar-map
  (define-keymap "<header-line> <mouse-1>" #'nm-compose-bar-press)
  "The keymap of the bar's buttons in the header line.")

(defun nm-compose-bar-press (event)
  "Run the action of the bar button clicked in EVENT.
A terminal reports a header click without the string under it, so the
column picks the character of the bar."
  (interactive "e")
  (let* ((posn (event-start event)) (str (posn-string posn))
         (col (car (posn-col-row posn)))
         (action (if str (get-text-property (cdr str) 'nm-widget (car str))
                   (and col (< col (length nm-compose--bar-string))
                        (get-text-property col 'nm-widget nm-compose--bar-string)))))
    (when action
      (with-selected-window (posn-window posn) (funcall action)))))

(defun nm-compose--bar ()
  "The widgets of the header line: Send, Interrupt, Clear."
  (let ((bar (concat (nm-widget-button "Send" 'primary #'nm-compose-send :help "C-c C-c")
                     " " (nm-widget-button "Interrupt" 'secondary #'nm-compose-interrupt :help "C-c C-i")
                     " " (nm-widget-button "Clear" 'secondary #'nm-compose-clear :help "C-c C-k"))))
    (put-text-property 0 (length bar) 'keymap nm-compose--bar-map bar)
    bar))

(defun nm-compose--kill ()
  "Keep the draft and forget this box's subscriptions."
  (nm-compose--store)
  (mapc #'nm-unsubscribe nm-compose--subs))

(defun nm-compose-open (role)
  "The compose box of ROLE, holding the draft it had."
  (let ((buf (get-buffer-create (format "*nm:compose %s*" role))))
    (with-current-buffer buf
      (unless (and (derived-mode-p 'nm-compose-mode) nm-compose--subs)
        (mapc #'nm-unsubscribe nm-compose--subs)
        (erase-buffer)
        (nm-compose-mode)
        (setq nm-compose--role role
              nm-compose--bar-string (nm-compose--bar)
              header-line-format '(:eval (concat nm-compose--bar-string (nm-compose--status))))
        (insert (nm-compose--draft role))
        (setq nm-compose--subs
              (mapcar (lambda (p) (nm-subscribe p (lambda (_) (when (buffer-live-p buf)
                                                                (with-current-buffer buf (force-mode-line-update))))))
                      (list (list "ui/ops") (list (concat "ui/shim/" role))
                            (list (concat "session/" role)))))
        (add-hook 'after-change-functions #'nm-compose--changed nil t)
        (add-hook 'kill-buffer-hook #'nm-compose--kill nil t)
        (nm-compose--hint-update)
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
