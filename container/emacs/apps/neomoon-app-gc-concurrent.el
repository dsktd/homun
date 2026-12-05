;;; neomoon-app-gc-concurrent.el --- The gc-concurrent app: one concurrent major collection when idle -*- lexical-binding: t -*-

;; neomoon-gc-concurrent.el.  Neomacs with `neomacs-garbage-collect-concurrent' only.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'gc-concurrent :feature 'neomoon-gc-concurrent :eager t)

(provide 'neomoon-app-gc-concurrent)
;;; neomoon-app-gc-concurrent.el ends here
