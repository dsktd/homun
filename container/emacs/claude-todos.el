;;; claude-todos.el --- Session todos: where the list is -*- lexical-binding: t; -*-

;; One Org file per main session in `claude-todos-dir', named by session id.
;; The manager writes it directly (TODO/DONE headings, notes under them); Work
;; and claude-links read it.  The view and mode are the todos app,
;; apps/claude-todos-view.el.  Agents tied to a heading are written in by the
;; claude-task-links script (see claude-links.el).

(require 'neomoon-paths)
(require 'claude)

(defvar claude-todos-dir (neomoon-service-file "session-todos/")
  "Where the session todo files are, one SESSION-ID.org each.")

(defun claude-todos-file ()
  "The todo file of the main session."
  (let ((id (claude-main-session-id)))
    (expand-file-name (concat (or id "current") ".org")
                      claude-todos-dir)))

(autoload 'claude-todos "claude-todos-view"
  "Show the main session's todos in a side window on the right." t)

(provide 'claude-todos)
;;; claude-todos.el ends here
