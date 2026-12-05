;;; neomoon-app-stage-kit.el --- The stage-kit app: PR, build, log, layout and buffer node types -*- lexical-binding: t -*-

;; neomoon-stage-kit-parts.el and neomoon-stage-kit-buffer.el.  `neomoon-stage-load-parts' loads
;; them through the point `stage-part-libraries'.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'stage-kit :feature 'neomoon-stage-kit-parts
                    :data '((stage-part-libraries . (neomoon-stage-kit-parts neomoon-stage-kit-buffer))))

(provide 'neomoon-app-stage-kit)
;;; neomoon-app-stage-kit.el ends here
