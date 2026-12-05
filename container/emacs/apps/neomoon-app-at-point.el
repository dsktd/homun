;;; neomoon-app-at-point.el --- The at-point app: ask the manager about, or act on, the thing at point -*- lexical-binding: t -*-

;; The user's own keys bind the two commands.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'at-point :feature 'neomoon-at-point
                    :commands '(neomoon-ask-at-point neomoon-dwim-at-point))

(provide 'neomoon-app-at-point)
;;; neomoon-app-at-point.el ends here
