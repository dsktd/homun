;;; nm-role-tabs.el --- One tab per role in the frame's tab bar -*- lexical-binding: t -*-

;; The tab bar lists the roles with a session, the one in focus marked.  A tab
;; is a role: a click is `nm-board-focus'.  Marks: " !" waits on the user (a
;; permission or a question), " …" a turn under way, then the unread replies
;; (`nm-catchup-count'); a role that needs the user wears `nm-role-tab-attention'.
;; The states come from the session documents, redrawn on `nm-state-flush-hook'
;; when they differ.  A role lives in one frame: the tab of a role another frame
;; shows raises that frame and wears ⧉; a middle click (or `nm-role-tab-detach')
;; gives a role a frame of its own, laid out by `nm-region-apply'.  gt / gT and
;; the mouse back / forward buttons step the roles.  Not on the phone.
;; Focus is one document, so a detached frame follows it like the first one.

;;; Code:

(require 'seq)
(require 'nm-apps)
(require 'nm-board)
(require 'nm-catchup)
(require 'nm-keys)
(require 'nm-region)
(require 'nm-state)
(require 'nm-tools)

(defvar tab-bar-format)
(defvar tab-bar-map)
(declare-function tab-bar-mode "tab-bar")
(declare-function tab-bar-mouse-close-tab "tab-bar")
(declare-function tab-bar--event-to-item "tab-bar")

(defface nm-role-tab-attention '((t :inherit (bold nm-pending)))
  "The tab of a role that waits on the user." :group 'nm)

(defvar nm-role-tabs--sig nil "The tab states last drawn, to redraw only on a change.")

(defun nm-role-tabs--state (role)
  "(MARK UNREAD ATTENTION) of ROLE: waiting, working, the unread replies."
  (let* ((key (concat "session/" role)) (state (nm-get key 'session 'state))
         (waiting (or (equal state "waiting")
                      (seq-some (lambda (p) (equal (alist-get 'state p) "asked")) (nm-get key 'permissions)))))
    (list (cond (waiting " !") ((equal state "running") " …") (t ""))
          (nm-catchup-count role) waiting)))

(defun nm-role-frame (role)
  "The other frame that shows ROLE, if any."
  (seq-find (lambda (f) (and (not (eq f (selected-frame))) (equal role (frame-parameter f 'nm-role))))
            (frame-list)))

(defun nm-role-tabs--item (role current)
  "The tab bar item of ROLE; CURRENT is the role in focus."
  (pcase-let* ((`(,mark ,unread ,waiting) (nm-role-tabs--state role))
               (here (equal role current))
               (text (concat " " (nm-role-name role) mark (if (> unread 0) (format " %d" unread) "")
                             (if (nm-role-frame role) " ⧉") " ")))
    `(,(intern (concat "nm-role-" role)) menu-item
      ,(propertize text 'face (append (if (or waiting (and (> unread 0) (not here))) '(nm-role-tab-attention)
                                        `((:foreground ,(nm-role-colour role))))
                                      (list (if here 'tab-bar-tab 'tab-bar-tab-inactive))))
      ,(lambda () (interactive) (nm-role-show role))
      :help ,(format "Show %s" (nm-role-name role)))))

(defun nm-role-tabs-format ()
  "The tab bar entry: one tab per role."
  (let ((current (nm-get "ui/focus" 'role)))
    (mapcar (lambda (role) (nm-role-tabs--item role current)) (nm-board-session-roles))))

(defun nm-role-show (role)
  "Show ROLE: raise the frame that has it, else focus its session here."
  (if-let* ((frame (nm-role-frame role)))
      (select-frame-set-input-focus frame)
    (nm-board-focus role)))

(defun nm-role-step (n)
  "Show the role N places on in the tab bar, wrapping."
  (let* ((roles (nm-board-session-roles)) (i (seq-position roles (nm-get "ui/focus" 'role))))
    (when roles (nm-role-show (nth (mod (+ (or i 0) n) (length roles)) roles)))))

(defun nm-role-tab-detach (&optional role)
  "Give ROLE (default: the one in focus) a frame of its own, laid out as usual.
A frame that has ROLE already is raised."
  (interactive)
  (let ((role (or role (nm-get "ui/focus" 'role))))
    (cond
     ((or noninteractive (not (display-graphic-p))))
     ((nm-role-frame role) (nm-role-show role))
     (t (let ((frame (make-frame `((name . ,(format "Neomoon: %s" (nm-role-name role)))
                                   (nm-role . ,role)))))
          (with-selected-frame frame (nm-region-apply) (nm-board-focus role))
          (select-frame-set-input-focus frame))))))

(defun nm-role-tab-mouse-2 (event)
  "Middle click: detach the role of the tab at EVENT; another tab closes as usual."
  (interactive "e")
  (let ((key (symbol-name (or (car (tab-bar--event-to-item (event-start event))) 'none))))
    (if (string-prefix-p "nm-role-" key)
        (nm-role-tab-detach (substring key (length "nm-role-")))
      (tab-bar-mouse-close-tab event))))

(defun nm-role-tabs--changed ()
  "Draw the tab bar again when a tab's state is not the one drawn."
  (let ((sig (list (nm-get "ui/focus" 'role) (mapcar (lambda (r) (cons r (nm-role-tabs--state r)))
                                                      (nm-board-session-roles)))))
    (unless (equal sig nm-role-tabs--sig)
      (setq nm-role-tabs--sig sig)
      (force-mode-line-update t))))

(defun nm-role-tabs-start ()
  "Show the tabs and take the role keys, unless this is the phone."
  (unless (eq system-type 'android)
    (require 'tab-bar)
    (add-to-list 'tab-bar-format 'nm-role-tabs-format)
    (keymap-set tab-bar-map "<mouse-2>" #'nm-role-tab-mouse-2)
    (keymap-global-set "<mouse-8>" #'nm-keys-tab-prev)
    (keymap-global-set "<mouse-9>" #'nm-keys-tab-next)
    (setq nm-keys-step-function #'nm-role-step)
    (tab-bar-mode 1)))

(nm-app nm-role-tabs
  :points ((nm-start-hook . nm-role-tabs-start) (nm-state-flush-hook . nm-role-tabs--changed)))

(provide 'nm-role-tabs)
;;; nm-role-tabs.el ends here
