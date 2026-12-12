;;; neomoon-app-board-shells.el --- Background shells as a mark on their agent's row -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'board-shells :feature 'claude-board-shells :order 1
                    :hooks '((board-fold . claude-board-shells-fold)
                             (board-desc-mark . claude-board-shells-mark)))

(provide 'neomoon-app-board-shells)
;;; neomoon-app-board-shells.el ends here
