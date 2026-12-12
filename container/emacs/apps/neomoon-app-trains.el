;;; neomoon-app-trains.el --- The trains app: the restart schedule on Work, the foot, the phone and ```live blocks -*- lexical-binding: t -*-

;; Its API entries register when it loads, so it starts with the daemon.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'trains :feature 'neomoon-trains :eager t :order 10
                    :hooks '((work-nodes . neomoon-trains-node)
                             (work-print . neomoon-trains-work-print)
                             (work-default-open . neomoon-trains-work-open)
                             (work-start . neomoon-trains-watch)
                             (work-stop . neomoon-trains-unwatch)
                             (glance-fields . neomoon-trains-glance)
                             (foot-segment . neomoon-trains-line)
                             (foot-watch-files . neomoon-trains-foot-file)
                             (live-text . neomoon-trains-live-text)
                             (live-start . neomoon-trains-live-start)))

(provide 'neomoon-app-trains)
;;; neomoon-app-trains.el ends here
