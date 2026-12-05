;;; neomoon-app-cmd-tasks.el --- The cmd-tasks app: `neom cmd' tasks on the board, the glance and the phone -*- lexical-binding: t -*-

;; Rows under the container that ran them (state, step, bar, note, result), kept fresh by the
;; `task.*' events; the phone's Work tab lists them as COMMANDS and opens one in a view of its own.

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'cmd-tasks :feature 'neomoon-cmd-tasks
                    :hooks '((board-rows . neomoon-cmd-tasks-board-rows)
                             (board-status-cell . neomoon-cmd-tasks-board-status-cell)
                             (board-desc . neomoon-cmd-tasks-board-desc)
                             (board-activity . neomoon-cmd-tasks-board-activity)
                             (board-tooltip . neomoon-cmd-tasks-board-tooltip)
                             (board-detail . neomoon-cmd-tasks-board-detail)
                             (cmds-watch . neomoon-cmd-tasks-watch)
                             (glance-fields . neomoon-cmd-tasks-glance-field)
                             (phone-work . neomoon-cmd-tasks-phone-section)
                             (phone-view . neomoon-cmd-tasks-phone-view)))

(provide 'neomoon-app-cmd-tasks)
;;; neomoon-app-cmd-tasks.el ends here
