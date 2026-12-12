;;; nm-approve.el --- A card per permission that waits: Deny is an op -*- lexical-binding: t -*-

;; The view `approve' (argument: a role) draws one card for each entry of
;; permissions[] of session/<role> in state `asked' (P1: it reads the
;; replica).  Deny is a widget (P11) that sends the op `deny'.  There is no
;; Allow: the owner refuses one from a device, and allowing stays the
;; terminal's until the host verifier answers it (design/ask).  Nothing is
;; optimistic: while an answer waits for its ack the card says so and has no
;; buttons, and the card goes when the owner sets the permission's state.  A
;; refusal (input disabled, answered, unknown) stays on the card with its
;; reason and its buttons (P4).  An unanswered permission expires at the
;; owner after 300 s, which is a delta too.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-view)
(require 'nm-theme)
(require 'nm-op)
(require 'nm-widget)
(require 'nm-paths)
(require 'nm-source)

(defun nm-approve--summary (input)
  "One line saying what the tool wants, from its INPUT."
  (let ((key (seq-find (lambda (k) (stringp (alist-get k input)))
                       '(command file_path path url pattern query))))
    (truncate-string-to-width
     (replace-regexp-in-string "\n" "⏎" (if key (alist-get key input) (if input (format "%S" input) "")))
     120 nil nil "…")))

(defun nm-approve--answers (role id)
  "The records of ui/ops that answer permission ID of ROLE."
  (seq-filter (lambda (r) (equal (alist-get 'permission r) id)) (nm-op-list role)))

(defun nm-approve-allow-text (role ask)
  "What the card of ROLE says about allowing: ASK (an askd id) the host popup, a
headless ROLE the mode that has an allow, else the terminal."
  (let ((mode (ignore-errors
                (string-trim (nm-source-text (nm-service-file (format "%s/session-mode" role)))))))
    (cond (ask "allow in the host popup (neom sign)")
          ((equal mode "headless") (format "allowing needs the terminal: neom role mode %s terminal" role))
          (t "allow in the terminal"))))

(defun nm-approve--nodes (role)
  "The cards of ROLE's asked permissions.
Each is (ID . (perm ID TOOL SUMMARY ANSWERS ASK))."
  (or (cl-loop for p in (nm-get (concat "session/" role) 'permissions)
               when (equal (alist-get 'state p) "asked")
               collect (let ((id (alist-get 'id p)))
                         (cons id (list 'perm id (alist-get 'tool p) (nm-approve--summary (alist-get 'input p))
                                        (nm-approve--answers role id) (alist-get 'ask p)))))
      (list (cons "none" '(none)))))

(defun nm-approve-deny (role id)
  "Deny permission ID of ROLE."
  (dolist (r (nm-approve--answers role id)) (nm-op-discard (alist-get 'id r)))
  (nm-op-deny role id))

(defun nm-approve--draw (data role)
  "The card DATA of ROLE."
  (pcase data
    ('(none) (propertize "Nothing waits for approval.\n" 'face 'nm-time))
    (`(perm ,id ,tool ,summary ,answers . ,more)
     (let* ((ask (car more)) (failed (seq-find (lambda (r) (eq (alist-get 'state r) 'failed)) answers))
            (waiting (and answers (not failed))))
       (concat (propertize (format "Permission · %s" (or tool "tool")) 'face 'nm-title) "\n"
               "  " summary "\n"
               (cond (waiting (propertize "  … answering\n" 'face 'nm-pending))
                     (t (concat (and failed (propertize (format "  ✗ not answered: %s\n" (alist-get 'error failed))
                                                        'face 'nm-error))
                                "  " (nm-widget-button "Deny" 'danger (lambda () (nm-approve-deny role id)))
                                " " (propertize (nm-approve-allow-text role ask) 'face 'nm-time) "\n")))
               "\n")))))

(defun nm-approve--at (answer)
  "Call ANSWER, a function of role and permission id, for the card at point."
  (let ((id (nm-view-key-at)))
    (if (member id '(nil "none")) (user-error "No permission here") (funcall answer nm-view--arg id))))

(defun nm-approve-deny-at () "Deny the permission at point." (interactive) (nm-approve--at #'nm-approve-deny))

(defun nm-approve-count (role)
  "How many permissions of ROLE wait for the user (for a pill, P12)."
  (seq-count (lambda (p) (equal (alist-get 'state p) "asked")) (nm-get (concat "session/" role) 'permissions)))

(nm-defview approve
  :reads (lambda (role) (list (list (concat "session/" role)) (list "ui/ops")))
  :nodes #'nm-approve--nodes
  :draw #'nm-approve--draw
  :keys (define-keymap "d" #'nm-approve-deny-at)
  :args (lambda () (cl-loop for k in (nm-state-keys)
                            when (string-prefix-p "session/" k) collect (substring k 8))))

(defun nm-approve-open (role)
  "The buffer of ROLE's permission cards."
  (nm-view-open 'approve role))

(provide 'nm-approve)
;;; nm-approve.el ends here
