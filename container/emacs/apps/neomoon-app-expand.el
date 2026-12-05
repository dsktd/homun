;;; neomoon-app-expand.el --- The expand app: ask for more on a bullet, the answer folds under it -*- lexical-binding: t -*-

;; claude-transcript-expand.el.  The transcript hides a request's prompt, keeps its answer in the
;; item's message node and draws it under the item, through these points.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'expand :feature 'claude-transcript-expand
                    :hooks '((prompt-hidden . claude-transcript-expand-request-p)
                             (answer-key . claude-transcript-expand-marker)
                             (text-strip . claude-transcript-expand-strip)
                             (text-draw . claude-transcript-expand-draw)
                             (text-items . claude-transcript-expand-items)
                             (view-reset . claude-transcript-expand-reset)))

(provide 'neomoon-app-expand)
;;; neomoon-app-expand.el ends here
