;;; apps.el --- The apps shipped in this directory -*- lexical-binding: t -*-

;; One list instead of one manifest per app (nm-apps).  Add an app's feature
;; here; a host's own apps go in `nm-apps'.

;;; Code:

(require 'nm-apps)

(setq nm-apps-index '(nm-wisp nm-wisp-persona nm-moments nm-notes nm-heavy nm-diff nm-search nm-term
                               nm-queue nm-next nm-doctor nm-questions
                               nm-update nm-code-buttons nm-code-format nm-pair
                               nm-look nm-warnings nm-livefix nm-signin
                               nm-rewind nm-mermaid nm-toolbox nm-behavior nm-modal nm-plan nm-living
                               nm-role-tabs nm-local-model))

;;; apps.el ends here
