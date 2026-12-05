;;; neomoon-app-agenda.el --- The agenda app: the Org agenda and the stage's agenda page -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(defun neomoon-app-agenda-peek ()
  "The agenda page's buffer when it is open, without loading the app."
  (get-buffer "*stage agenda*"))

(neomoon-app-define 'agenda :feature 'neomoon-agenda
                    :commands '(neomoon-agenda-page neomoon-agenda-open)
                    :data '((stage-tools . ((agenda "agenda" neomoon-app-agenda-peek neomoon-agenda-page)))
                            (tools-ops . (("a" "Agenda" org-agenda)))))

(provide 'neomoon-app-agenda)
;;; neomoon-app-agenda.el ends here
