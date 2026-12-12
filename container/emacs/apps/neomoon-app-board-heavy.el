;;; neomoon-app-board-heavy.el --- Heavy jobs as board rows under their agent -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'board-heavy :feature 'claude-board-heavy :order 1
                    :hooks '((board-rows . claude-board-heavy-rows)
                             (board-watch . claude-board-heavy-watch)
                             (glance-fields . claude-board-heavy-glance)
                             (board-line-stop . claude-board-heavy-line-stop)))

(provide 'neomoon-app-board-heavy)
;;; neomoon-app-board-heavy.el ends here
