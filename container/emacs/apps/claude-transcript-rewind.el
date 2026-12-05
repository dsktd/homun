;;; claude-transcript-rewind.el --- Rewind a role's session to one of your messages -*- lexical-binding: t; -*-

;;; Commentary:

;; R on one of your messages (interface state, or the transcript menu) asks the role's
;; start.sh, through ~/claude/.services/<role>/rewind, to pin a copy of the session cut just
;; before that message (container/session-fork) and restart its claude on the copy.  The
;; original transcript is kept as it is.  The message's text goes back into the compose box.
;; Conversation only: files the session changed since stay changed.

;;; Code:

(require 'neomoon-paths)
(require 'neomoon-data)

(require 'json)

(declare-function claude-compose--route-for-file "claude-compose")
(declare-function claude-compose-route-role "claude-compose")
(declare-function claude-compose--show "claude-compose")
(declare-function claude-compose--set-input "claude-compose")
(declare-function claude-transcript--text-of "claude-transcript")
(declare-function claude-transcript--current "claude-transcript")
(declare-function claude-transcript-node-kind "claude-transcript-model")
(declare-function claude-transcript-node-key "claude-transcript-model")
(declare-function claude-transcript-view-node-parent "claude-transcript-view")
(declare-function claude-transcript--unwrap-channel "claude-transcript")
(declare-function claude-confirm "claude")
(defvar claude-transcript--file)

(defvar claude-transcript-rewind-services (neomoon-service-file "")
  "Where the roles' state directories are.")

(defun claude-transcript-rewind--entry (file uuid)
  "The entry of FILE whose uuid is UUID, as an alist, or nil."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (when (search-forward (format "\"uuid\":\"%s\"" uuid) nil t)
      (json-parse-string (buffer-substring (line-beginning-position) (line-end-position))
                         :object-type 'alist))))

(defun claude-transcript-rewind--text (entry)
  "The words of the user ENTRY, without a channel's tags."
  (claude-transcript--unwrap-channel
   (claude-transcript--text-of (alist-get 'content (alist-get 'message entry)))))

(defun claude-transcript-rewind--request (role uuid)
  "Ask ROLE's start.sh to rewind its session to just before UUID."
  (let* ((dir (expand-file-name (concat role "/") claude-transcript-rewind-services))
         (file (expand-file-name "rewind" dir)))
    (neomoon-data-write-atomic file (json-serialize `((uuid . ,uuid))) t)))

(defun claude-transcript-rewind--turn-uuid (thing)
  "The uuid of the turn of THING, a node, or nil."
  (while (and thing (not (eq (claude-transcript-node-kind thing) 'prompt)))
    (setq thing (claude-transcript-view-node-parent thing)))
  (and thing (cadr (claude-transcript-node-key thing))))

;;;###autoload
(defun claude-transcript-rewind (section)
  "Rewind the role's session to just before your message SECTION.
A copy of the session, cut there, becomes the role's session; the message goes
back into the compose box."
  (interactive (list (claude-transcript--current)))
  (require 'claude-compose)
  (let* ((uuid (claude-transcript-rewind--turn-uuid section))
         (entry (and (stringp uuid) (claude-transcript-rewind--entry claude-transcript--file uuid)))
         (route (claude-compose--route-for-file claude-transcript--file)))
    (unless (equal (alist-get 'type entry) "user")
      (user-error "Not one of your messages"))
    (unless route (user-error "Only a role's main session rewinds"))
    (when (claude-confirm "Rewind the conversation to before this message? Files stay as they are, the old session is kept. ")
      (claude-transcript-rewind--request (symbol-name (claude-compose-route-role route)) uuid)
      (let ((window (claude-compose--show route)))
        (with-current-buffer (if window (window-buffer window) (current-buffer))
          (claude-compose--set-input (claude-transcript-rewind--text entry))))
      (message "Rewinding: the session restarts in a few seconds"))))

(provide 'claude-transcript-rewind)
;;; claude-transcript-rewind.el ends here
