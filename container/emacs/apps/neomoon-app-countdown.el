;;; neomoon-app-countdown.el --- The countdown app: a widgetry block (countdown ID "Label" :until T) -*- lexical-binding: t -*-

;; neomoon-countdown.el.  The transcript asks the points `countdown-row' and
;; `countdown-make' and draws nothing without the app.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'countdown :feature 'neomoon-countdown
                    :hooks '((countdown-row . neomoon-countdown-row)
                             (countdown-make . neomoon-countdown-make)))

(provide 'neomoon-app-countdown)
;;; neomoon-app-countdown.el ends here
