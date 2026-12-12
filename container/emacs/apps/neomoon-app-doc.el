;;; neomoon-app-doc.el --- The doc app: Org plans as a formatted document -*- lexical-binding: t -*-

;; neomoon-doc.el.  Eager: its hook turns the view on for Org files under the design directory.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'doc :feature 'neomoon-doc :eager t :commands '(neomoon-doc-mode))

(provide 'neomoon-app-doc)
;;; neomoon-app-doc.el ends here
