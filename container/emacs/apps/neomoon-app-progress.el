;;; neomoon-app-progress.el --- The progress app: milestone grid, notes and timeline of the Work page -*- lexical-binding: t -*-

;; neomoon-progress.el (the grid) and neomoon-progress-timeline.el (the time axis, as SVG or Neomacs
;; shader surfaces).  The Work page's milestone chips stay in core.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'progress :feature 'neomoon-progress
                    :commands '(neomoon-progress neomoon-progress-timeline)
                    :hooks '((work-ms-read . neomoon-progress-work-read)
                             (work-ms-open . neomoon-progress-work-open)
                             (work-ms-notes . neomoon-progress-work-notes)
                             (work-stop . neomoon-progress-work-stop)))

(provide 'neomoon-app-progress)
;;; neomoon-app-progress.el ends here
