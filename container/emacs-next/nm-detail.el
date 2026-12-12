;;; nm-detail.el --- The one detail view of a row: an agent, a task or a queued entry -*- lexical-binding: t -*-

;; The view `detail' (argument "ROLE/ID") is what the main region shows when
;; the board's focus is a row that is not a whole session (P7: one view of
;; one row, whichever list it came from).  The ID is looked up as an agent
;; of session/ROLE (its goal from the Agent call's block, its current tool
;; and last output from the blocks that name it), else as a record of the
;; task store, else as a queued entry; every fact comes from the replica
;; and nothing is read from a file (P1).  One node per fact, so a change
;; redraws a line (P9).  Tokens are not in the session document yet and read
;; as a dash (P4: said, not guessed).
;;
;; s stops and m messages the agent through `nm-detail-send-function', which
;; the module that owns the ops sets; with none set the keys say so.  q
;; brings the whole session back.  Back and, for a running agent, Stop
;; (pressed twice) are also buttons under the title, for a pointer (P11).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-state)
(require 'nm-view)
(require 'nm-theme)
(require 'nm-tools)
(require 'nm-widget)

(defvar nm-detail-send-function nil
  "Called with (OP ROLE ID TEXT) to stop or message an agent.
OP is `stop' or `message'.")

(defun nm-detail-ago (since)
  "How long ago the epoch SINCE was, as 43s, 2m, 10h or 3d; empty without one."
  (if (not since) ""
    (let ((s (max 0 (- (float-time) since))))
      (cond ((< s 60) (format "%ds" s)) ((< s 3600) (format "%dm" (/ s 60)))
            ((< s 86400) (format "%dh" (/ s 3600))) (t (format "%dd" (/ s 86400)))))))

(defun nm-detail--find (id list)
  "The element of LIST whose id is ID."
  (seq-find (lambda (x) (equal (alist-get 'id x) id)) list))

(defun nm-detail-tasks ()
  "The task records, oldest first.
The document is the list `nm-source' reads or, on a device, the map by id
its owner serves."
  (let ((doc (nm-get "tasks")))
    (if (not (assq 'tasks doc)) doc
      (sort (mapcar #'cdr (alist-get 'tasks doc))
            (lambda (a b) (< (or (alist-get 'started a) 0) (or (alist-get 'started b) 0)))))))

(defun nm-detail-queue ()
  "The queued entries in queue order.
The document is the list `nm-source' reads or, on a device, the map by id
its owner serves, which is sorted here by order, then id."
  (let ((doc (nm-get "queue")))
    (if (not (assq 'queue doc)) doc
      (let ((key (lambda (e) (cons (string-to-number (or (alist-get 'order e) "1000000"))
                                   (string-to-number (or (alist-get 'id e) "0"))))))
        (sort (mapcar #'cdr (alist-get 'queue doc))
              (lambda (a b) (let ((x (funcall key a)) (y (funcall key b)))
                              (or (< (car x) (car y)) (and (= (car x) (car y)) (< (cdr x) (cdr y)))))))))))

(defun nm-detail--agent (role agent)
  "The facts of AGENT, an entry of session/ROLE's agents."
  (let* ((key (concat "session/" role)) (blocks (nm-get key 'blocks)) (id (alist-get 'id agent))
         (parent (nm-detail--find (alist-get 'parent_block agent) blocks))
         (input (alist-get 'input parent))
         (own (seq-filter (lambda (b) (equal (alist-get 'agent b) id)) blocks))
         (kind (lambda (type bs) (seq-filter (lambda (b) (equal (alist-get 'type b) type)) bs)))
         (answered (mapcar (lambda (b) (alist-get 'tool_use b)) (funcall kind "tool_result" own)))
         (uses (funcall kind "tool_use" own))
         (open (cl-find-if-not (lambda (b) (or (member (alist-get 'use_id b) answered)
                                               (member (alist-get 'id b) answered)))
                               uses :from-end t))
         (call (or open (car (last uses))))
         (wrap (lambda (b) (or (alist-get 'use_id b) (alist-get 'id b))))
         (result (cl-find-if (lambda (b) (member (alist-get 'tool_use b)
                                                 (list (funcall wrap parent) (alist-get 'id parent))))
                             (funcall kind "tool_result" blocks))))
    (list (or (nm-tools--str input 'description) id)
          (cons "Type" (alist-get 'type agent)) (cons "State" (alist-get 'state agent))
          (cons "Model" (or (nm-tools--str input 'model) (nm-get key 'session 'model)))
          (cons "Started" (nm-detail-ago (alist-get 'started parent)))
          (cons "Tokens" "–")
          (cons "Goal" (nm-tools-first-line (nm-tools--str input 'prompt) 300))
          (cons (if open "Now" "Last tool") (and call (nm-tools-label (alist-get 'tool call))))
          (cons "Last output" (nm-tools-first-line (alist-get 'text (car (last (funcall kind "text" own)))) 300))
          (cons "Result" (and result (nm-tools-first-line (alist-get 'text result) 300))))))

(defun nm-detail-progress (task)
  "The progress of TASK as \"12/345 syn\", or nil without one.
That is done, total and the current step."
  (let ((progress (alist-get 'progress task)))
    (and progress (string-trim-right (format "%s/%s %s" (alist-get 'done progress) (alist-get 'total progress)
                                             (or (alist-get 'current progress) ""))))))

(defun nm-detail--task (task)
  "The facts of TASK, a record of the task store."
  (let ((started (alist-get 'started task)) (ended (alist-get 'ended task))
        (exit (alist-get 'exit (alist-get 'result task))))
    (list (alist-get 'title task)
          (cons "Kind" (alist-get 'kind task)) (cons "State" (alist-get 'state task))
          (cons "Where" (alist-get 'where task))
          (cons "Started" (nm-detail-ago started))
          (cons "Took" (and started ended (nm-detail-ago (- (float-time) (- ended started)))))
          (cons "Exit" (and exit (format "%s" exit)))
          (cons "Progress" (nm-detail-progress task))
          (cons "Note" (alist-get 'note task)) (cons "Lost" (alist-get 'lost task))
          (cons "Resumed" (and (alist-get 'resumes task) (format "%s times" (alist-get 'resumes task))))
          (cons "Log" (alist-get 'log task))
          (cons "Result" (and (alist-get 'result task) (format "%S" (alist-get 'result task)))))))

(defun nm-detail--entry (entry)
  "The facts of ENTRY, a queued tracker entry."
  (list (format "#%s %s" (alist-get 'id entry) (alist-get 'title entry))
        (cons "State" "queued") (cons "Repo" (alist-get 'repo entry))
        (cons "Type" (alist-get 'agent entry)) (cons "Model" (alist-get 'model entry))
        (cons "Order" (alist-get 'order entry)) (cons "Go now" (and (alist-get 'go entry) "yes"))))

(defun nm-detail--facts (arg)
  "The facts of the row ARG, \"ROLE/ID\": its title, then (LABEL . TEXT) pairs."
  (let* ((i (string-search "/" arg)) (role (substring arg 0 i)) (id (substring arg (1+ i)))
         (agent (nm-detail--find id (nm-get (concat "session/" role) 'agents)))
         (task (nm-detail--find id (nm-detail-tasks)))
         (entry (nm-detail--find id (nm-detail-queue))))
    (cond (agent (nm-detail--agent role agent)) (task (nm-detail--task task))
          (entry (nm-detail--entry entry)) (t (list (format "%s is gone" id))))))

(defun nm-detail--nodes (arg)
  "The nodes of the detail of ARG: its title, then one per fact that has a value."
  (let* ((facts (nm-detail--facts arg)) (i (string-search "/" arg))
         (agent (nm-detail--find (substring arg (1+ i))
                                 (nm-get (concat "session/" (substring arg 0 i)) 'agents))))
    (cl-list* (cons "head" `(head ,(car facts)))
              (cons "actions" `(actions ,(equal (alist-get 'state agent) "running")))
          (cl-loop for (label . text) in (cdr facts)
                   when (and text (not (equal text ""))) collect (cons label `(fact ,label ,(format "%s" text)))))))

(defun nm-detail--draw (data _arg)
  "The text of the node DATA: (head TITLE), (actions RUNNING), (fact LABEL TEXT)."
  (pcase data
    (`(head ,title) (concat (propertize title 'face 'nm-title) "\n"))
    (`(actions ,running)
     (concat (nm-widget-button "‹ Back" 'secondary #'nm-detail-back :help "q")
             (and running (concat " " (nm-widget-button "Stop" 'danger (lambda () (nm-detail--act 'stop))
                                                        :confirm t :help "s")))
             "\n\n"))
    (`(fact ,label ,text) (format "%-12s %s\n" (propertize label 'face 'nm-time) text))))

(defun nm-detail--act (op)
  "Send OP, `stop' or `message', for the row shown.
It goes through `nm-detail-send-function'."
  (let* ((arg nm-view--arg) (i (string-search "/" arg)))
    (unless nm-detail-send-function (user-error "No way to %s yet: the op module is not loaded" op))
    (funcall nm-detail-send-function op (substring arg 0 i) (substring arg (1+ i))
             (and (eq op 'message) (read-string "Message: ")))))

(defun nm-detail-back ()
  "Bring the whole session of this row back to the main region."
  (interactive)
  (nm-ui-set "focus" `((role . ,(car (split-string nm-view--arg "/"))))))

(nm-defview detail
  :reads (lambda (arg) (list (list (concat "session/" (car (split-string arg "/")))) '("tasks") '("queue")))
  :nodes #'nm-detail--nodes
  :draw #'nm-detail--draw
  :keys (define-keymap "s" (lambda () (interactive) (nm-detail--act 'stop))
                       "m" (lambda () (interactive) (nm-detail--act 'message))
                       "q" #'nm-detail-back "g" #'nm-view-render))

(defun nm-detail-open (arg)
  "The buffer showing the detail of ARG, \"ROLE/ID\"."
  (nm-view-open 'detail arg))

(provide 'nm-detail)
;;; nm-detail.el ends here
