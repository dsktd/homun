;;; neomoon-app-wisp-help.el --- The wisp-help app: right-click asks the manager, a wisp answers -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'wisp-help :feature 'neomoon-wisp-help :eager t
                    :commands '(neomoon-wisp-help-here))

(provide 'neomoon-app-wisp-help)
;;; neomoon-app-wisp-help.el ends here
