;;; neomoon-role.el --- Switch Neomoon between the roles that have a session -*- lexical-binding: t -*-

;; `neomoon-switch-role' moves the transcript windows and the compose box to the next role
;; (`neomoon-switch-role-previous': the one before; a prefix argument asks by name).  The roles
;; are those of the host's registry with a readable main transcript, the Manager first; their
;; names are the host-local identities (`claude-role-name'), never written here.  The layout is
;; kept: `claude-compose-to' swaps the buffers in the windows that show them, and the window
;; that was selected stays selected.

;;; Code:

(require 'claude-transcript-faces)
(require 'neomoon-box-chat)
(require 'seq)
(require 'subr-x)

(defvar claude-transcript-phone)
(defvar claude-remote-home-role)
(declare-function neomoon-tools--roles "neomoon-tools")
(declare-function claude-board--mains "claude-board")
(declare-function claude-role-name "claude-identity")
(declare-function claude-compose-to "claude-compose")
(declare-function claude-compose-route-role "claude-compose")
(declare-function claude-compose--route "claude-compose")
(declare-function claude-compose--route-for-file "claude-compose")
(declare-function claude-remote-home--choose-role "claude-remote-home")
(declare-function claude-remote-home--roles "claude-remote-home")

(defcustom neomoon-role-recent-days 7
  "A role with a transcript is listed when it was written within this many days."
  :type 'number :group 'neomoon)

(defun neomoon-role--keys ()
  "The role keys of the registry: the Manager, the Mechanic, then the rest."
  (let ((keys (mapcar (lambda (role) (symbol-name (car role)))
                      (ignore-errors (neomoon-tools--roles)))))
    (delete-dups (append '("manager" "mechanic") keys))))

(defun neomoon-role--alive ()
  "The keys of the roles `neomoon-api--state-roles' reports alive."
  (when (fboundp 'neomoon-api--state-roles)
    (seq-keep (lambda (row) (and (eq t (alist-get 'alive row)) (alist-get 'role row)))
              (ignore-errors (neomoon-api--state-roles)))))

(defun neomoon-role--recent-p (file)
  "Non-nil when FILE was written within `neomoon-role-recent-days'."
  (let ((time (file-attribute-modification-time (file-attributes file))))
    (and time (< (float-time (time-since time)) (* 86400.0 neomoon-role-recent-days)))))

(defun neomoon-role--phone-p ()
  "Non-nil on the phone: it has no local transcripts, its role is the recipient."
  (and (bound-and-true-p claude-transcript-phone) (fboundp 'claude-remote-home--choose-role)))

(defun neomoon-role-list ()
  "The roles with a main transcript that is recent or whose role is alive, as
strings: the Manager first, then the Mechanic, then the registry's order.
On the phone, the roles its compose can write to."
  (require 'claude-board)
  (if (neomoon-role--phone-p) (claude-remote-home--roles)
    (let ((alive (neomoon-role--alive))
          (files (mapcar (lambda (m) (cons (symbol-name (plist-get m :role)) (plist-get m :transcript)))
                         (ignore-errors (claude-board--mains)))))
      (seq-filter (lambda (key)
                    (or (neomoon-box-chat-socket key) ; a box role with a chat is always there
                        (when-let* ((file (cdr (assoc key files)))
                                    ((file-readable-p file)))
                          (or (member key alive) (neomoon-role--recent-p file)))))
                  (neomoon-role--keys)))))

(defun neomoon-role-current (&optional frame)
  "The role FRAME's (default: the selected one) selected window's session belongs
to, else its first transcript window's, as a string; the Manager's when nothing
says.  FRAME is never selected for it.  On the phone, the recipient of its
compose."
  (require 'claude-compose)
  (if (neomoon-role--phone-p) claude-remote-home-role
    (let (found)
      (dolist (window (cons (frame-selected-window frame) (window-list frame 'nomini)))
        (unless found
          (with-current-buffer (window-buffer window)
            (setq found
                  (cond (neomoon-box-chat--role)
                        ((bound-and-true-p claude-compose-mode)
                         (symbol-name (claude-compose-route-role (claude-compose--route))))
                        ((claude-transcript-buffer-p)
                         (when-let* ((route (ignore-errors
                                              (claude-compose--route-for-file (claude-transcript-file)))))
                           (symbol-name (claude-compose-route-role route)))))))))
      (or found "manager"))))

(defun neomoon-role-next (step &optional roles current)
  "The role STEP places after CURRENT (default: the current one) in ROLES
(default: `neomoon-role-list'), wrapping; nil without any."
  (let* ((roles (or roles (neomoon-role-list)))
         (index (or (seq-position roles (or current (neomoon-role-current))) -1)))
    (when roles (nth (mod (+ index step) (length roles)) roles))))

(defun neomoon-role--go (role)
  "Show ROLE where the current transcript is, or raise the frame that shows it."
  (if-let* ((frame (and (fboundp (quote neomoon-role-frame)) (neomoon-role-frame role))))
      (select-frame-set-input-focus frame)
    (neomoon-role--show role)))

(defun neomoon-role--show (role)
  "Show ROLE's transcript and compose box where the current ones are."
  (let ((window (selected-window)))
    (if (neomoon-role--phone-p)
        (claude-remote-home--choose-role role)
      (claude-compose-to (intern role))
      (when (window-live-p window) (select-window window)))
    (message "Role: %s" (claude-role-name role))))

;;;###autoload
(defun neomoon-switch-role (&optional arg)
  "Switch the transcript and the compose box to the next role with a session.
With a prefix argument ARG, ask which one."
  (interactive "P")
  (let* ((roles (or (neomoon-role-list) (user-error "No role has a session")))
         (role (if arg
                   (let ((names (mapcar (lambda (key) (cons (claude-role-name key) key)) roles)))
                     (cdr (assoc (completing-read "Role: " names nil t) names)))
                 (neomoon-role-next 1 roles))))
    (neomoon-role--go role)))

;;;###autoload
(defun neomoon-switch-role-previous ()
  "Switch the transcript and the compose box to the previous role with a session."
  (interactive)
  (neomoon-role--go (or (neomoon-role-next -1) (user-error "No role has a session"))))

(provide 'neomoon-role)
;;; neomoon-role.el ends here
