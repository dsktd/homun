;;; neomoon-app-repair-context.el --- The repair-context app: the error context of a Work error row -*- lexical-binding: t -*-

;; The c key on the Work page and in its menu, and the mouse-3 menu of an error row.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'repair-context :feature 'neomoon-repair-context
                    :hooks '((work-error-item . neomoon-repair-context-item))
                    :commands '(neomoon-repair-context)
                    :data '((work-keys . (("c" . neomoon-repair-context)))
                            (work-menu . (("c" "error context" neomoon-repair-context)))))

(provide 'neomoon-app-repair-context)
;;; neomoon-app-repair-context.el ends here
