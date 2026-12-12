;;; neomoon-app-stage-livepage.el --- The stage-livepage app: every pinned scene, one tap from full size -*- lexical-binding: t -*-

;; neomoon-stage-livepage.el: the Live tool tab of the Stage, the phone's Live tab and the narrow
;; layout's Live view reach it through the points `stage-livepage' and `stage-livepage-insert'.

;;; Code:

(require 'neomoon-apps)

(defun neomoon-app-stage-livepage-peek ()
  "The Live page's buffer when it is open, without loading the app."
  (get-buffer "*stage live*"))

(neomoon-app-define 'stage-livepage :feature 'neomoon-stage-livepage
                    :hooks '((stage-livepage . neomoon-stage-livepage)
                             (stage-livepage-insert . neomoon-stage-livepage-insert))
                    :data '((stage-tools . ((live "live" neomoon-app-stage-livepage-peek neomoon-stage-livepage)))))

(provide 'neomoon-app-stage-livepage)
;;; neomoon-app-stage-livepage.el ends here
