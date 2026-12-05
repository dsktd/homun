;;; neomoon-app-agents-page.el --- The agents page app: running agents as a list -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'agents-page :feature 'neomoon-agents-page
                    :commands '(neomoon-agents-page)
                    :data '((tools-work . (("a" "Agents list" neomoon-agents-page)))))

(provide 'neomoon-app-agents-page)
;;; neomoon-app-agents-page.el ends here
