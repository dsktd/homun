;;; neomoon-app-role-tabs.el --- The role-tabs app: one tab per role in the tab bar -*- lexical-binding: t -*-

;; neomoon-role-tabs.el.  Eager: it puts its entry in the tab bar at start.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'role-tabs :feature 'neomoon-role-tabs :eager t)

(provide 'neomoon-app-role-tabs)
;;; neomoon-app-role-tabs.el ends here
