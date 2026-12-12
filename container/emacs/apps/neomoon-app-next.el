;;; neomoon-app-next.el --- Next: all waiting work (the tracker's NEXT entries) as a view -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'next :feature 'neomoon-next
                    :hooks '((picker-views . neomoon-next-picker-entry)))

(provide 'neomoon-app-next)
;;; neomoon-app-next.el ends here
