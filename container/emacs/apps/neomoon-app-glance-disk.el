;;; neomoon-app-glance-disk.el --- The glance's disk field -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'glance-disk :feature 'neomoon-glance-disk :order 30
                    :hooks '((glance-fields . neomoon-glance-disk)))

(provide 'neomoon-app-glance-disk)
;;; neomoon-app-glance-disk.el ends here
