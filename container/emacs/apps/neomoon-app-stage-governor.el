;;; neomoon-app-stage-governor.el --- The stage-governor app: the budget governor panel on the Stage -*- lexical-binding: t -*-

;; neomoon-stage-governor.el.  SPC o g shows it (the `leader-open' entries).

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'stage-governor :feature 'neomoon-stage-governor
                    :commands '(neomoon-stage-governor-show)
                    :data '((leader-open . (("g" "Governor" neomoon-stage-governor-show)))))

(provide 'neomoon-app-stage-governor)
;;; neomoon-app-stage-governor.el ends here
