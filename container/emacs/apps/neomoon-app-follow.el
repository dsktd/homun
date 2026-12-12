;;; neomoon-app-follow.el --- The follow app: what Claude sessions edit, as a Magit-like page -*- lexical-binding: t -*-

;; claude-follow.el (the edits tree, auto-follow, diffs and logs).  An agent's page shows its edits
;; and the link to all of them through the `agent-*' points.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'follow :feature 'claude-follow
                    :commands '(claude-follow claude-follow-toggle-auto)
                    :hooks '((agent-edits . claude-follow--agent-edits)
                             (agent-visit . claude-follow--agent-visit)
                             (agent-folds . claude-follow--bind-folds)
                             (agent-edit-count . claude-follow-agent-count)
                             (open-stage . claude-follow--visit-buffer))
                    :data '((agent-keys . (("d" . claude-follow-diff) ("D" . claude-follow-difftastic)
                                           ("l" . claude-follow-log)))
                            (board-select-modes . (claude-follow-mode))
                            (board-toggles . (("f" claude-follow-auto "Follow edits"
                                               "an agent's new edit refreshes its Magit, diff and file buffers, nothing raised"
                                               claude-follow)))
                            (tools-now . (("F" "Toggle auto-follow" claude-follow-toggle-auto)
                                          ("f" "Follow edits" claude-follow)))))

(provide 'neomoon-app-follow)
;;; neomoon-app-follow.el ends here
