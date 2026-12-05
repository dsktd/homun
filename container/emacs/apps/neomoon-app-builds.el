;;; neomoon-app-builds.el --- The builds app: the Builds section of Work, build logs, the phone's line -*- lexical-binding: t -*-

;; neomoon-buildlog.el (the log's major mode) belongs to it and loads from neomoon-builds.el.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'builds :feature 'neomoon-builds :order 20
                    :hooks '((work-nodes . neomoon-builds-node)
                             (work-print . neomoon-builds-work-print)
                             (work-start . neomoon-builds-watch)
                             (work-stop . neomoon-builds-unwatch)
                             (glance-fields . neomoon-builds-glance)))

(provide 'neomoon-app-builds)
;;; neomoon-app-builds.el ends here
