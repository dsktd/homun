;;; neomoon-task-row.el --- One shape for a board task -*- lexical-binding: t -*-
(require 'claude-agent-usage)
(declare-function claude-glance--task "claude-glance")

(defun neomoon-task-row (task &optional action unseen)
  "Row plist (:title :state :kind :age :where :tokens :last :unseen :action).
TASK is a glance task (JSON, a missing value is :null) or, with :desc or :id,
a desktop one."
  (let* ((tk (if (or (plist-member task :desc) (plist-member task :id)) (claude-glance--task task) task))
         (str (lambda (k) (let ((v (plist-get tk k))) (and (stringp v) (not (string-empty-p v)) v))))
         (tokens (plist-get tk :tokens)))
    (list :title (plist-get tk :title) :state (or (funcall str :state) "running")
          :kind (format "%s" (plist-get tk :kind)) :age (or (funcall str :age) "")
          :where (funcall str :where) :last (funcall str :last)
          :tokens (and (sequencep tokens) (= 3 (length tokens)) (append tokens nil))
          :unseen unseen :action action)))

(defun neomoon-task-sub (row width)
  "The sub-line of ROW: state, kind, age, where, then its tokens in WIDTH."
  (let ((sub (string-join (delq nil (mapcar (lambda (k) (plist-get row k)) '(:state :kind :age :where))) " · ")))
    (if-let* ((tokens (plist-get row :tokens)))
        (concat sub " · " (string-trim (claude-agent-usage-cell
                                        tokens (equal (plist-get row :state) "running")
                                        (< (- width (string-width sub) 3) (1- claude-agent-usage-cell-width)))))
      sub)))

(provide 'neomoon-task-row)
