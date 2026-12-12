;;; neomoon-app-warnings.el --- The warnings app: resolved warnings leave *Warnings* -*- lexical-binding: t -*-

;; Eager: it tags every warning from the start.  The `errors resolve' API entry is in the app.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'warnings :feature 'neomoon-warnings :eager t)

(provide 'neomoon-app-warnings)
;;; neomoon-app-warnings.el ends here
