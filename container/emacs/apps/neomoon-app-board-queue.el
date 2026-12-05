;;; neomoon-app-board-queue.el --- The board's work queue: NEXT, LATER, WAITING, DONE TODAY -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(neomoon-app-define 'board-queue :feature 'claude-board-queue
                    :hooks '((board-head-node . claude-board-queue-head-node)
                             (board-tail-node . claude-board-queue-tail-node)
                             (board-watch . claude-board-queue-watch)
                             (board-queued-rows . claude-board-queue-rows)
                             (board-queued-row . claude-board-queue-row-cells)
                             (board-line-go . claude-board-queue-line-go)
                             (board-line-open . claude-board-queue-line-open)
                             (board-line-stop . claude-board-queue-line-stop)
                             (board-line-fold . claude-board-queue-line-fold))
                    :data '((board-keys . (("M-<up>" . claude-board-queue-move-up)
                                           ("M-<down>" . claude-board-queue-move-down)
                                           ("M-k" . claude-board-queue-move-up)
                                           ("M-j" . claude-board-queue-move-down)
                                           ("P" . claude-board-queue-prepare)
                                           ("S" . claude-board-queue-go)
                                           ("r" . claude-board-queue-reopen)))))

(provide 'neomoon-app-board-queue)
;;; neomoon-app-board-queue.el ends here
