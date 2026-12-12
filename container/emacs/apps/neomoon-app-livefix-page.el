;;; neomoon-app-livefix-page.el --- The livefix page app: the live fixer's timeline -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'livefix-page :feature 'claude-livefix-page
                    :commands '(claude-livefix-page)
                    :data '((tools-ops . (("F" "Livefix" claude-livefix-page)))))

(provide 'neomoon-app-livefix-page)
;;; neomoon-app-livefix-page.el ends here
