;;; neomoon-app-wisp.el --- The wisps app: the manager's wisps over the Neomacs shader -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'wisp :feature 'neomoon-wisp :eager t
                    :hooks '((board-row-pulse . neomoon-wisp-row-pulse)
                             (board-watch . neomoon-wisp-board-sync)))

(provide 'neomoon-app-wisp)
;;; neomoon-app-wisp.el ends here
