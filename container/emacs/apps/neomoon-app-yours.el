;;; neomoon-app-yours.el --- Yours: what waits on the user (tests, merges, decisions) as a view -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'yours :feature 'neomoon-yours
                    :hooks '((picker-views . neomoon-yours-picker-entry)))

(provide 'neomoon-app-yours)
;;; neomoon-app-yours.el ends here
