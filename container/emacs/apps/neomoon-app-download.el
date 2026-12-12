;;; neomoon-app-download.el --- The download app: download/NAME links open the gateway's file -*- lexical-binding: t -*-

;; claude-download.el.  A download link in the transcript asks the point `download-open' (NAME)
;; and does nothing without the app.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'download :feature 'claude-download
                    :hooks '((download-open . claude-download-open)))

(provide 'neomoon-app-download)
;;; neomoon-app-download.el ends here
