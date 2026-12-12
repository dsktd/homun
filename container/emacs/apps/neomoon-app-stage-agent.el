;;; neomoon-app-stage-agent.el --- The stage-agent app: a subagent or headless role live on the Stage -*- lexical-binding: t -*-

;; neomoon-stage-agent.el.  The board and the agent view open a subagent through the point
;; `stage-agent-open' (nothing happens without the app).

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'stage-agent :feature 'neomoon-stage-agent
                    :hooks '((stage-agent-open . neomoon-stage-agent-open))
                    :commands '(neomoon-stage-agent-open-role))

(provide 'neomoon-app-stage-agent)
;;; neomoon-app-stage-agent.el ends here
