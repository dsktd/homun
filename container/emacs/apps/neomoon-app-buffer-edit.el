;;; neomoon-app-buffer-edit.el --- The buffer-edit app: agents edit the user's live buffers -*- lexical-binding: t -*-

;; Loads at start so its `buffer edit' API entry (and so the emacs MCP tool) exists.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'buffer-edit :feature 'neomoon-buffer-edit :eager t)

(provide 'neomoon-app-buffer-edit)
;;; neomoon-app-buffer-edit.el ends here
