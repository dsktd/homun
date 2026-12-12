;;; neomoon-app-living.el --- The living app: the transcript as a living document -*- lexical-binding: t -*-

;; claude-living.el.  `neomoon-living' (core's setting) turns it on and off through the point
;; `living-mode' (called with 1 or -1); nothing happens without the app.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'living :feature 'claude-living
                    :hooks '((living-mode . claude-living-mode)))

(provide 'neomoon-app-living)
;;; neomoon-app-living.el ends here
