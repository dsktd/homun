;;; neomoon-app-md-view.el --- The md-view app: Markdown files open as a reading view -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'md-view :feature 'neomoon-md-view
                    :hooks '((open-view . neomoon-md-view-buffer)))

(provide 'neomoon-app-md-view)
;;; neomoon-app-md-view.el ends here
