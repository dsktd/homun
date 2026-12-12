;;; neomoon-app-notes.el --- Notes: SPC n n captures a note into context/notes.org -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'notes :feature 'neomoon-notes
                    :commands '(neomoon-notes-capture)
                    :data '((leader-notify . (("n" "Note" neomoon-notes-capture)))))

(provide 'neomoon-app-notes)
;;; neomoon-app-notes.el ends here
