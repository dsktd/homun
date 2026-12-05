;;; neomoon-app-stage-live.el --- The stage-live app: the live strip and the work-map rows -*- lexical-binding: t -*-

;; neomoon-stage-live.el (the strip and sparklines) and neomoon-stage-rows.el (the rows under the
;; work map, which requires it).  Both hook the Stage's render on load, so the app is eager.
;; The Live page is the stage-livepage app.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'stage-live :feature 'neomoon-stage-rows :eager t
                    :commands '(neomoon-stage-rows-open-at-point neomoon-stage-rows-up
                                neomoon-stage-rows-down neomoon-stage-rows-done-at-point)
                    :data '((menu-stage-scene . (("d" "mark the item done" neomoon-stage-rows-done-at-point)
                                                 ("M-<down>" "move the item down" neomoon-stage-rows-down)
                                                 ("M-<up>" "move the item up" neomoon-stage-rows-up)
                                                 ("RET" "open the item's detail" neomoon-stage-rows-open-at-point)))))

(provide 'neomoon-app-stage-live)
;;; neomoon-app-stage-live.el ends here
