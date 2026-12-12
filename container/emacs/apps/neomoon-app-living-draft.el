;;; neomoon-app-living-draft.el --- The living-draft app: edit past messages as a draft -*- lexical-binding: t -*-

;; claude-living-draft.el.  Insert state in a living transcript starts the draft through the
;; point `living-draft-start'.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'living-draft :feature 'claude-living-draft
                    :hooks '((living-draft-start . claude-living-draft-start)))

(provide 'neomoon-app-living-draft)
;;; neomoon-app-living-draft.el ends here
