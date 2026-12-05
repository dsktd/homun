;;; neomoon-app-org-claude.el --- The org-claude app: the Org look of question and note buffers -*- lexical-binding: t -*-

;; Used by the questions app (`claude-questions' draws its buffers in `org-claude-mode').

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'org-claude :feature 'org-claude :commands '(org-claude-modern))

(provide 'neomoon-app-org-claude)
;;; neomoon-app-org-claude.el ends here
