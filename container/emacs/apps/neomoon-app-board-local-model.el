;;; neomoon-app-board-local-model.el --- The local model as a board row -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'board-local-model :feature 'claude-board-local-model :order 1
                    :hooks '((board-rows . claude-board-local-model-rows)
                             (board-watch . claude-board-local-model-watch)))

(provide 'neomoon-app-board-local-model)
;;; neomoon-app-board-local-model.el ends here
