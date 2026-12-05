;;; neomoon-app-describe.el --- The describe app: describe a new thing in a buffer of its own -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'describe :feature 'neomoon-describe
                    :commands '(neomoon-describe-buffer)
                    :data '((leader-open . (("n" "Describe new" neomoon-describe-buffer)))))

(provide 'neomoon-app-describe)
;;; neomoon-app-describe.el ends here
