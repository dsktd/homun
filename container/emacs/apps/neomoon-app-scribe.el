;;; neomoon-app-scribe.el --- Scribe: a wisp-chat persona that files notes and ideas -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'scribe :feature 'neomoon-scribe
                    :commands '(neomoon-scribe-open)
                    :data '((leader-notify . (("s" "Scribe" neomoon-scribe-open)))))

(provide 'neomoon-app-scribe)
;;; neomoon-app-scribe.el ends here
