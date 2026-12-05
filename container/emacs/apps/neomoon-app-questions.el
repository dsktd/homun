;;; neomoon-app-questions.el --- The questions app: the agents' question buffers -*- lexical-binding: t -*-

;;; Code:

(require 'neomoon-apps)

(declare-function claude-questions--pending "claude-questions")
(declare-function neomoon-stage--empty-page "neomoon-stage-store")

(declare-function claude-dashboard--questions "claude-dashboard")
(declare-function claude-dashboard-ask-question "claude-dashboard")

(defun neomoon-tools-open-newest-question ()
  "Open the newest pending question in its answer buffer."
  (interactive)
  (if-let* ((question (car (last (claude-dashboard--questions)))))
      (claude-dashboard-ask-question question)
    (user-error "No pending question")))

(defun neomoon-app-questions-peek ()
  "The first pending question buffer, else the questions page when it is open."
  (require 'claude-questions)
  (or (car (claude-questions--pending)) (get-buffer "*stage questions*")))

(defun neomoon-app-questions-open ()
  "The first pending question buffer, else a page saying none waits."
  (require 'claude-questions)
  (or (car (claude-questions--pending))
      (neomoon-stage--empty-page "*stage questions*" "no question is waiting for an answer")))

(neomoon-app-define 'questions :feature 'claude-questions :eager t
                    :commands '(claude-questions-show claude-questions-menu claude-questions-submit
                                claude-questions-decline)
                    :data '((stage-tools . ((questions "questions" neomoon-app-questions-peek
                                                       neomoon-app-questions-open)))
                            (tools-now . (("q" "Questions" claude-questions-show)))
                            ;; in reverse, each lands after "A"
                            (tools-ask . (("x" "Decline" claude-questions-decline)
                                          ("y" "Submit answers" claude-questions-submit)
                                          ("m" "Question buffer menu" claude-questions-menu)
                                          ("n" "Newest question" neomoon-tools-open-newest-question)))))

(provide 'neomoon-app-questions)
;;; neomoon-app-questions.el ends here
