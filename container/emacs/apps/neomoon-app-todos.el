;;; neomoon-app-todos.el --- The todos app: the session's todo list -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(defvar claude-todos-view-name)
(declare-function claude-todos "claude-todos-view")

(defun neomoon-app-todos-peek ()
  "The todo view's buffer when it is open."
  (require 'claude-todos-view)
  (get-buffer claude-todos-view-name))

(defun neomoon-app-todos-open ()
  "The todo view's buffer, made when absent."
  (require 'claude-todos-view)
  (save-window-excursion (claude-todos))
  (get-buffer claude-todos-view-name))

(neomoon-app-define 'todos :feature 'claude-todos-view
                    :commands '(claude-todos)
                    :data '((board-select-modes . (claude-todos-view-mode))
                            (stage-tools . ((todos "todos" neomoon-app-todos-peek neomoon-app-todos-open)))
                            (tools-now . (("k" "Session todos" claude-todos)))))

(provide 'neomoon-app-todos)
;;; neomoon-app-todos.el ends here
