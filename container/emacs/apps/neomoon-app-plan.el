;;; neomoon-app-plan.el --- The plan app: the plan document beside the transcript -*- lexical-binding: t -*-

;; neomoon-plan.el.  The p key of the tools menu toggles `neomoon-plan-mode'.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'plan :feature 'neomoon-plan :commands '(neomoon-plan-mode neomoon-plan-toggle)
                    :data '((tools-now . (("p" "Plan: document here, transcript on the stage"
                                           neomoon-plan-toggle)))))

(provide 'neomoon-app-plan)
;;; neomoon-app-plan.el ends here
