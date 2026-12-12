;;; nm.el --- Neomoon next: the entry, load order and start -*- lexical-binding: t -*-

;; The clean implementation (design/neomoon-next/PLAN.md), built beside
;; container/emacs and run in Neomacs slot b.  Core is one replica of state
;; (`nm-state'), fed by the shim client (`nm-shim'); nothing else reads a
;; file and nothing but `nm-sched' makes a timer (P1, P9).  Modules load in
;; the order below, each requiring what it uses; core never requires an app
;; (P10).  Every name starts with nm-.

;;; Code:

(defconst nm-version "0.1.0" "The version of the new tree.")

(require 'nm-paths)
(require 'nm-sched)
(require 'nm-state)
(require 'nm-transport)
(require 'nm-shim)
(require 'nm-source)
(require 'nm-theme)
(require 'nm-view)
(require 'nm-region)
(require 'nm-md)
(require 'nm-tools)
(require 'nm-op)
(require 'nm-widget)
(require 'nm-blocks)
(require 'nm-inline)
(require 'nm-transcript)
(require 'nm-compose)
(require 'nm-approve)
(require 'nm-detail)
(require 'nm-board)
(require 'nm-inbox)
(require 'nm-stage)
(require 'nm-fx)
(require 'nm-inspect)
(require 'nm-api)
(require 'nm-reload)
(require 'nm-heal)
(require 'nm-settings)
(require 'nm-apps)
(require 'nm-keys)
(require 'nm-history)

(defcustom nm-roles (split-string (or (getenv "NM_ROLES") "") "," t)
  "The roles whose session this editor follows through their shim sockets.
Starts from $NM_ROLES, a comma-separated list."
  :type '(repeat string) :group 'nm)

(defvar nm-start-hook nil "Run at the end of `nm-start': the point where an app begins.")

(defun nm-talk (&optional role)
  "Open the compose box of ROLE (default: the first role) and go to it."
  (interactive)
  (pop-to-buffer (nm-compose-open (or role (car nm-roles) "manager"))))

(defun nm-approvals (&optional role)
  "Open the permission cards of ROLE (default: the first role)."
  (interactive)
  (pop-to-buffer (nm-approve-open (or role (car nm-roles) "manager"))))

(defun nm-start (&optional transport)
  "Follow the session of every role of `nm-roles' and lay the frame out.
TRANSPORT, `local' or `remote' (default: the one in use, `local'), is how
the editor reaches the owners (`nm-transport'): the desktop and a remote
client are this one function.
The work region shows the board, the main region follows its focus (a
role's transcript at first) and the foot region holds the compose box of
that role; the inspector is pinned to the stage region unless something
else is; the narrow shape shows the regions as tabs.  The links are the
shim's sockets, or the gateway's channel in a remote client.
Pending messages and drafts come back from their files first, so a
restart loses no text, and are sent again once the link is live.  Input
is off at the owner unless its role sets `session.shim_input': a refusal
is drawn where the message was (P4)."
  (when transport (nm-transport-use transport))
  (nm-settings-restore)
  (nm-op-restore)
  (nm-compose-restore)
  (nm-stage-restore)
  (dolist (role nm-roles) (nm-shim-connect role))
  (nm-board-start nm-roles)
  (nm-source-start)
  (nm-inbox-start)
  (nm-region-strip-add #'nm-link-strip)
  (unless noninteractive (nm-theme-frame))
  (nm-region-follow-size)
  (nm-region-default 'stage (lambda () (nm-view-open 'inspect)))
  (unless noninteractive (nm-region-update))
  (nm-keys-init)
  (nm-history-start)
  (nm-apps-load)
  (nm-reload-snapshot)
  (nm-heal-start)
  (when (and (nm-can 'cli) (not noninteractive)) (nm-api-serve))
  (run-hooks 'nm-start-hook))

(defun nm-link-strip ()
  "The strip's piece for every link that is not live: why, and Retry now (P4)."
  (cl-loop for key in (nm-state-keys)
           for link = (and (string-prefix-p "ui/shim/" key) (nm-get key))
           when (and link (not (memq (alist-get 'state link) '(live absent))))
           concat (let ((name (substring key 8)) (why (or (alist-get 'text link) "")))
                    (concat (propertize (format " %s: link %s%s " name (alist-get 'state link)
                                                (if (string-empty-p why) "" (concat ": " why)))
                                        'face 'nm-pending)
                            (nm-region-tap " Retry now " (lambda () (nm-shim-retry name))
                                           'nm-button-primary)))))

(defun nm-stop ()
  "Stop following: the links, the sources, the watch and the frame's size.
The views stay as they are; `nm-start' starts again."
  (interactive)
  (mapc #'nm-shim-disconnect nm-roles)
  (nm-source-stop)
  (nm-heal-stop)
  (when (nm-can 'cli) (nm-api-stop))
  (remove-hook 'window-size-change-functions #'nm-region--resized))

(provide 'nm)
;;; nm.el ends here
