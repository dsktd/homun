;;; neomoon-app-harper.el --- The harper app: spelling and grammar hints -*- lexical-binding: t -*-

;; neomoon-harper.el.  Eager: it hooks org and text files itself; a compose buffer asks the point
;; `compose-buffer-setup' once, when it is set up (no checking without the app).

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'harper :feature 'neomoon-harper :eager t
                    :hooks '((compose-buffer-setup . neomoon-harper-compose-setup)))

(provide 'neomoon-app-harper)
;;; neomoon-app-harper.el ends here
