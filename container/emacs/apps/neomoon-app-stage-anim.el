;;; neomoon-app-stage-anim.el --- The stage-anim app: animate ops tween a scene's numbers -*- lexical-binding: t -*-

;; neomoon-stage-anim.el.  The Stage asks it at patch time and draws what it answers.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'stage-anim :feature 'neomoon-stage-anim
                    :hooks '((stage-anim-start . neomoon-stage-anim-start)
                             (stage-anim-view . neomoon-stage-anim-view)))

(provide 'neomoon-app-stage-anim)
;;; neomoon-app-stage-anim.el ends here
