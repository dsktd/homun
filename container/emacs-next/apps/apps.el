;;; apps.el --- The apps shipped in this directory -*- lexical-binding: t -*-

;; One list instead of one manifest per app (nm-apps).  Add an app's feature
;; here; a host's own apps go in `nm-apps'.

;;; Code:

(require 'nm-apps)

(setq nm-apps-index '(nm-wisp nm-notes nm-heavy nm-diff nm-search nm-term
                               nm-queue nm-doctor nm-questions
                               nm-update nm-code-buttons nm-code-format nm-pair))

;;; apps.el ends here
