;;; neomoon-app-board-fx.el --- The board-fx app: shader glyphs for the board and the activity feed -*- lexical-binding: t -*-

;; neomoon-board-fx.el.  The board, the activity feed and the compose status line ask the point
;; `board-fx-glyph' (KIND FACE) for a shader glyph and keep their text without the app.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'board-fx :feature 'neomoon-board-fx
                    :hooks '((board-fx-glyph . neomoon-board-fx-glyph)
                             (board-status-dot . neomoon-board-fx-led)
                             (board-gutter-spec . neomoon-board-fx-gutter)
                             (board-row-region-pulse . neomoon-board-fx-row-pulse)))

(provide 'neomoon-app-board-fx)
;;; neomoon-app-board-fx.el ends here
