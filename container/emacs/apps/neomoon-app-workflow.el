;;; neomoon-app-workflow.el --- The workflow app: workflow runs as board rows, and the run view -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'workflow :feature 'claude-workflow
                    :hooks '((board-rows . claude-workflow-runs)
                             (board-open . claude-workflow-board-open))
                    :commands '(claude-workflow-open))

(provide 'neomoon-app-workflow)
;;; neomoon-app-workflow.el ends here
