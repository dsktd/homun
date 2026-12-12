;;; neomoon-app-stage-project.el --- The stage-project app: project scenes of the Stage -*- lexical-binding: t -*-

;; neomoon-stage-project.el.  `M-x neomoon-stage-project-show' picks a scene.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'stage-project :feature 'neomoon-stage-project
                    :commands '(neomoon-stage-project-show))

(provide 'neomoon-app-stage-project)
;;; neomoon-app-stage-project.el ends here
