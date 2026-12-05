;;; neomoon-app-vibe.el --- Vibe: a calm ambient mode, a row at the top of the board -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'vibe :feature 'neomoon-vibe
                    :hooks '((board-top-rows . neomoon-vibe-board-row)))

(provide 'neomoon-app-vibe)
;;; neomoon-app-vibe.el ends here
