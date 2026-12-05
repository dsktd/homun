;;; neomoon-app-fade.el --- The fade app: new transcript entries come in with a fade -*- lexical-binding: t -*-

;; claude-transcript-fade.el.  Eager: its settings (Motion) are variables that file defines.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'fade :feature 'claude-transcript-fade :eager t
                    :hooks '((view-entered . claude-transcript-fade-entered)))

(provide 'neomoon-app-fade)
;;; neomoon-app-fade.el ends here
