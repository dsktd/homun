;;; neomoon-app-diff.el --- The diff app: Edit and Write calls drawn as diffs -*- lexical-binding: t -*-

;; claude-transcript-diff.el.  The transcript's tool rows and bodies ask it through the points
;; `tool-summary' (+N -M after the file), `tool-body' (the diff) and `tool-file' (a repo-relative path).

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'diff :feature 'claude-transcript-diff
                    :hooks '((tool-summary . claude-transcript-diff-summary)
                             (tool-body . claude-transcript-diff-body)
                             (tool-file . claude-transcript-diff-file)))

(provide 'neomoon-app-diff)
;;; neomoon-app-diff.el ends here
