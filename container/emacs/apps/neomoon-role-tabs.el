;;; neomoon-role-tabs.el --- One tab per role in the frame's tab bar -*- lexical-binding: t -*-

;; The tab bar lists `neomoon-role-list', the current role marked, and a click calls
;; `neomoon-role--go'.  A tab is a role, not a window configuration: the region layout stays as it
;; is and only the buffers in its windows change.  Each tab shows a mark (working, waiting on the
;; user) and the unread count; a role that needs the user wears the face `neomoon-role-tab-attention'
;; (static: the tab's pixels are not known to the frame shader).  The roles and their states are
;; kept until the unread counts, the permission requests or the questions change (their hooks), or
;; nothing polls.  A role lives in one frame: a click on the tab of a role another frame shows raises that frame, and the tab wears ⧉; a middle click (or `neomoon-role-tab-detach') gives a role a frame of its own, laid out as Neomoon lays out a frame.  A window showing another buffer only draws the bar again (the current mark).  Not on the phone, which keeps its own tabs.

;;; Code:

(require 'neomoon-role)
(require 'neomoon-unread)
(require 'seq)
(require 'subr-x)

(defvar tab-bar-format)
(defvar tab-bar-show)
(defvar claude-approve-changed-hook)
(defvar claude-questions-changed-hook)
(declare-function tab-bar-mode "tab-bar")
(declare-function claude-board--mains "claude-board")
(declare-function claude-board--waiting-p "claude-board")
(declare-function claude-transcript--busy-infer "claude-transcript-status")
(declare-function claude-role-name "claude-identity")

(defvar tab-bar-map)
(declare-function neomoon-layout-apply "neomoon-layout")
(declare-function tab-bar-mouse-close-tab "tab-bar")
(declare-function tab-bar--event-to-item "tab-bar")

(defface neomoon-role-tab-attention
  '((t :inherit bold :foreground "orange"))
  "The tab of a role that waits on the user."
  :group 'neomoon)

(defvar neomoon-role-tabs--cache nil
  "The roles as (ROLE NAME STATE UNREAD), or `none' when not read yet.")

(defun neomoon-role-tabs--state (main)
  "(STATE UNREAD) of the role whose board main row is MAIN: STATE is `waiting' for
a permission request, `working' for a turn under way, else nil."
  (let ((file (plist-get main :transcript)))
    (list (cond ((ignore-errors (claude-board--waiting-p main)) 'waiting)
                ((and file (ignore-errors (claude-transcript--busy-infer file))) 'working))
          (if file (neomoon-unread-count file) 0))))

(defun neomoon-role-tabs--rows ()
  "The roles as (ROLE NAME STATE UNREAD), read again only after a change."
  (if (listp neomoon-role-tabs--cache) neomoon-role-tabs--cache
    (setq neomoon-role-tabs--cache
          (let ((mains (ignore-errors (claude-board--mains))))
            (mapcar (lambda (role)
                      (pcase-let ((`(,state ,unread) (neomoon-role-tabs--state
                                                      (seq-find (lambda (m) (equal (symbol-name (plist-get m :role)) role))
                                                                mains))))
                        (list role (claude-role-name role) state unread)))
                    (neomoon-role-list))))))

(defun neomoon-role-frame (role)
  "The other frame whose transcript windows show ROLE (a string), if any.
One role's transcript lives in one frame; not on the phone."
  (unless (neomoon-role--phone-p)
    (seq-find (lambda (frame)
                (and (not (eq frame (selected-frame)))
                     (seq-some (lambda (w) (with-current-buffer (window-buffer w)
                                             (claude-transcript-buffer-p)))
                               (window-list frame 'nomini))
                     (equal role (neomoon-role-current frame))))
              (frame-list))))

(defun neomoon-role-tabs--item (row current)
  "The tab bar item of ROW, (ROLE NAME STATE UNREAD); CURRENT is the role shown."
  (pcase-let* ((`(,role ,name ,state ,unread) row)
               (here (equal role current))
               (mark (pcase state ('waiting " !") ('working " …") (_ "")))
               (count (if (> unread 0) (format " %d" unread) ""))
               (attention (or (eq state 'waiting) (and (> unread 0) (not here))))
               (text (concat " " name mark count (if (neomoon-role-frame role) " ⧉") " ")))
    `(,(intern (concat "neomoon-role-" role)) menu-item
      ,(propertize text 'face (append (if attention '(neomoon-role-tab-attention))
                                      (list (if here 'tab-bar-tab 'tab-bar-tab-inactive))))
      ,(lambda () (interactive) (neomoon-role--go role))
      :help ,(format "Show %s" name))))

(defun neomoon-role-tabs-format ()
  "The tab bar entry: one tab for each role of `neomoon-role-list'."
  (let ((current (neomoon-role-current)))
    (mapcar (lambda (row) (neomoon-role-tabs--item row current)) (neomoon-role-tabs--rows))))

(defun neomoon-role-tab-detach (&optional role)
  "Give ROLE (default: the current one) a frame of its own.
The frame is laid out like any Neomoon frame.  When this frame showed ROLE it
moves to another role; a frame that already shows ROLE is raised instead."
  (interactive)
  (let ((role (or role (neomoon-role-current))) (home (selected-frame)))
    (cond
     ((or noninteractive (not (display-graphic-p)) (neomoon-role--phone-p)))
     ((neomoon-role-frame role) (neomoon-role--go role))
     (t
      (when (equal role (neomoon-role-current))
        (neomoon-role--show
         (or (seq-find (lambda (r) (and (not (equal r role)) (not (neomoon-role-frame r))))
                       (neomoon-role-list))
             (user-error "No other role to leave in this frame"))))
      (let ((frame (make-frame `((name . ,(format "Neomoon: %s" (claude-role-name role)))))))
        (with-selected-frame frame
          (neomoon-layout-apply)
          (neomoon-role--show role))
        (select-frame-set-input-focus frame)
        (with-selected-frame home (neomoon-role-tabs-redraw)))))))

(defun neomoon-role-tab-mouse-2 (event)
  "Middle click: detach the role of the tab at EVENT; another tab closes as usual."
  (interactive "e")
  (let ((key (symbol-name (or (car (tab-bar--event-to-item (event-start event))) 'none))))
    (if (string-prefix-p "neomoon-role-" key)
        (neomoon-role-tab-detach (substring key (length "neomoon-role-")))
      (tab-bar-mouse-close-tab event))))

(defun neomoon-role-tabs-changed (&rest _)
  "Forget the roles' states and draw the tab bar again."
  (setq neomoon-role-tabs--cache 'none)
  (neomoon-role-tabs-redraw))

(defun neomoon-role-tabs-redraw (&rest _)
  "Draw the tab bar again: the role shown may have changed, the states have not."
  (force-mode-line-update t))

(defun neomoon-role-tabs-enable ()
  "Show the role tabs in the tab bar, unless this is the phone."
  (unless (neomoon-role--phone-p)
    (require 'tab-bar)
    (add-to-list 'tab-bar-format 'neomoon-role-tabs-format)
    (add-hook 'neomoon-unread-changed-functions #'neomoon-role-tabs-changed)
    (add-hook 'claude-approve-changed-hook #'neomoon-role-tabs-changed)
    (add-hook 'claude-questions-changed-hook #'neomoon-role-tabs-changed)
    (add-hook 'window-buffer-change-functions #'neomoon-role-tabs-redraw)
    (keymap-set tab-bar-map "<mouse-2>" #'neomoon-role-tab-mouse-2)
    (tab-bar-mode 1)))

(unless noninteractive (neomoon-role-tabs-enable))

(provide 'neomoon-role-tabs)
;;; neomoon-role-tabs.el ends here
