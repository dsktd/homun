;;; neomoon-app-neomacs-fx.el --- The neomacs-fx app: renderer effects of Neomoon on Neomacs -*- lexical-binding: t -*-

;; neomoon-neomacs-fx.el.  Loaded at start (it sets the renderer's effects as it loads); the
;; shader users (board-fx, wisps, the stream spinner) read its switch `neomoon-neomacs-fx' and
;; stay off without it.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'neomacs-fx :feature 'neomoon-neomacs-fx :eager t)

(provide 'neomoon-app-neomacs-fx)
;;; neomoon-app-neomacs-fx.el ends here
