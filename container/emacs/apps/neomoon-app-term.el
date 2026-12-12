;;; neomoon-app-term.el --- The term app: the host terminal's pending proposal, read only -*- lexical-binding: t -*-

;; neomoon-term.el.  The mirror of core/neomoon-term as a desktop view and the phone's TERMINAL
;; section of Work.  The views never write: the user presses RET in the terminal.

;;; Code:

(require 'neomoon-apps)

;; Eager: the library registers the API entries `term read' and `term propose'.
(neomoon-app-define 'term :feature 'neomoon-term :eager t
                    :commands '(neomoon-term)
                    :hooks '((glance-fields . neomoon-term-glance-field)
                             (phone-work . neomoon-term-phone-section)
                             (phone-view . neomoon-term-phone-view)))

(provide 'neomoon-app-term)
;;; neomoon-app-term.el ends here
