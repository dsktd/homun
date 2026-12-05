;;; neomoon-app-behavior.el --- Behaviour: SPC t v steers the agents in the world -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'behavior :feature 'neomoon-behavior
                    :hooks '((board-rows . neomoon-behavior-board-rows))
                    :data '((leader-toggle . (("v" "Behaviour" neomoon-behavior)))))

(provide 'neomoon-app-behavior)
;;; neomoon-app-behavior.el ends here
