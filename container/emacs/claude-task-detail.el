;;; claude-task-detail.el --- Detail of a board task: its tracker item and agent run -*- lexical-binding: t -*-

;; Tapping a task on the board (desktop) or Board view (phone) opens this view: the tracker
;; item the agent works on (title, state, priority, tags, body, notes, workspace and branches)
;; and the agent run itself (status, latest report line), with pills Back, Next, Done and Drop.
;; The item is found from the agent's row in the links store or a "#ID" in its description.
;; One renderer (`claude-task-detail-insert') serves both: the desktop gets its data from
;; the daemon, the phone from the API entries `tracker show' and `tracker state'.

(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-clock)
(require 'subr-x)
(require 'seq)
(require 'json)
(require 'neomoon-button)
(require 'neomoon-log-box)
(require 'neomoon-layout)
(require 'neomoon-view)
(require 'claude-identity)
(require 'claude-agent-usage)

(defvar neomoon-tools-tracker-file)
(declare-function neomoon-view-draw "neomoon-view")
(declare-function neomoon-agent-steps-insert "neomoon-agent-steps")
(declare-function claude-header"claude")
(declare-function claude-confirm "claude")
(declare-function claude-links-row "claude-links")
(declare-function claude-agent-info "claude-agent-info")
(declare-function claude-agent-info-request "claude-agent-info")
(declare-function claude-bus-send "claude-bus")
(declare-function claude-board--state "claude-board")
(declare-function claude-board--background-status "claude-board")
(declare-function claude-board--last-line "claude-board")

(declare-function claude-tracker-show "claude-tracker")
(declare-function claude-tracker-state "claude-tracker")

(defconst claude-task-detail-states '("next" "done" "drop")
  "The states the pills set, as `tracker state' takes them.")

(defun claude-task-detail-file ()
  "The tracker's Org file."
  (or (getenv "TRACKER_FILE")
      (and (boundp 'neomoon-tools-tracker-file) neomoon-tools-tracker-file)
      (neomoon-root-file "context/tracker.org")))

(defun claude-task-detail-tracker-id (task)
  "The tracker id the agent TASK (a board task plist) works on, or nil."
  (let ((row (and (fboundp 'claude-links-row) (plist-get task :id)
                  (claude-links-row (plist-get task :id)))))
    (cond ((and row (equal (alist-get 'kind row) "tracker"))
           (let ((id (alist-get 'task row)))
             (if (numberp id) id (and (stringp id) (string-match "\\`#?\\([0-9]+\\)\\'" id)
                                      (string-to-number (match-string 1 id))))))
          ((string-match "#\\([0-9]+\\)" (concat (and row (alist-get 'desc row)) " "
                                                 (plist-get task :desc)))
           (string-to-number (match-string 1 (concat (and row (alist-get 'desc row)) " "
                                                     (plist-get task :desc))))))))

(defun claude-task-detail--branches (workspace)
  "\"repo: branch\" for each worktree under ~/claude/WORKSPACE."
  (when (and (stringp workspace) (not (string-empty-p workspace)))
    (let ((root (expand-file-name workspace neomoon-root)))
      (delq nil
            (mapcar (lambda (dir)
                      (when (file-exists-p (expand-file-name ".git" dir))
                        (let ((branch (ignore-errors
                                        (car (process-lines "git" "-C" dir "branch" "--show-current")))))
                          (format "%s: %s" (file-name-nondirectory dir) (or branch "detached")))))
                    (and (file-directory-p root)
                         (directory-files root t directory-files-no-dot-files-regexp)))))))

(defun claude-task-detail-show-json (id)
  "Entry ID of the tracker as JSON, with the branches of its workspace."
  (require 'claude-tracker)
  (let ((entry (claude-tracker-show (claude-task-detail-file) id)))
    (json-serialize
     (append entry (list :branches (vconcat (claude-task-detail--branches (plist-get entry :workspace)))))
     :null-object :null :false-object :false)))

(defun claude-task-detail-set-state (id state)
  "Set tracker entry ID to STATE (one of `claude-task-detail-states'); ID."
  (unless (member state claude-task-detail-states)
    (error "State %s is not one of %s" state (string-join claude-task-detail-states ", ")))
  (require 'claude-tracker)
  (claude-tracker-state (claude-task-detail-file) id state))

(defun claude-task-detail-parse (json)
  "The plist a `tracker show' JSON string holds, lists for arrays and nil for null."
  (json-parse-string json :object-type 'plist :array-type 'list :null-object nil))

(defun claude-task-detail-agent-id (task)
  "The agent id of the board TASK when it is a background agent, else nil."
  (let ((id (plist-get task :id)))
    (and (stringp id) (string-match-p "\\`[a-f0-9]\\{8,40\\}\\'" id) id)))

(defun claude-task-detail-run-plist (json)
  "The run plist a `agent info' JSON string holds, lists for arrays."
  (json-parse-string json :object-type 'plist :array-type 'list :null-object nil))

(defun claude-task-detail-local (task)
  "The detail data of the board TASK, read in this daemon."
  (let ((id (claude-task-detail-tracker-id task))
        (agent-id (claude-task-detail-agent-id task)))
    (list :id id :agent-id agent-id
          :run (and agent-id (progn (require 'claude-agent-info)
                                    (ignore-errors (claude-agent-info agent-id))))
          :tracker (and id (ignore-errors (claude-task-detail-parse (claude-task-detail-show-json id))))
          :agent (list :title (string-trim (or (plist-get task :desc) ""))
                       :kind (format "%s" (plist-get task :kind))
                       :state (symbol-name (claude-board--state task (claude-board--background-status task)))
                       :last (claude-board--last-line task)))))

;;; Rendering

(defun claude-task-detail--label (text)
  (insert "\n" (propertize text 'face '(shadow bold)) "\n"))

(defun claude-task-detail--field (label value)
  (when (and value (not (equal value "")))
    (insert (propertize (format "%-10s" label) 'face 'shadow) value "\n")))

(defun claude-task-detail--insert-run (run actions phone)
  "Insert the agent RUN (see `claude-agent-info'): goal, live, touched, result,
then Stop and Message when it still runs.  ACTIONS holds :stop and :message."
  (let ((running (equal (plist-get run :status) "running")))
    (claude-task-detail--label "Goal")
    (if-let* ((goal (plist-get run :goal)))
        (dolist (line goal) (insert line "\n"))
      (insert (propertize "No brief found.\n" 'face 'shadow)))
    (claude-task-detail--label (if running "Live" "Run"))
    (claude-task-detail--field "Status" (plist-get run :status))
    (claude-task-detail--field "Model" (plist-get run :model))
    (when-let* ((elapsed (plist-get run :elapsed)))
      (claude-task-detail--field (if running "Elapsed" "Took") (neomoon-work-duration elapsed)))
    (when-let* ((usage (plist-get run :usage)))
      (claude-task-detail--field "Tokens" (claude-agent-usage-totals usage))
      (claude-task-detail--field (if running "Rate" "Avg rate")
                                 (concat (claude-agent-usage-rate (nth 2 usage)) " t/s")))
    (when-let* ((tool (plist-get run :tool)))
      (claude-task-detail--field (if (plist-get run :pending) "Running" "Last tool") tool))
    (when-let* ((output (plist-get run :output)))
      (neomoon-log-box-insert "Last output" output))
    (when (or (plist-get run :worktrees) (plist-get run :commits))
      (claude-task-detail--label "Touched")
      (dolist (tree (plist-get run :worktrees)) (claude-task-detail--field "Worktree" tree))
      (dolist (commit (plist-get run :commits)) (claude-task-detail--field "Commit" commit)))
    (dolist (message (plist-get run :messages))
      (let ((summary (plist-get message :summary)) (time (plist-get message :time)))
        (insert (propertize (concat "↪ message from " (claude-role-name "manager") (and (not (equal summary "")) (concat ": " summary))
                                    (and time (format-time-string "  %H:%M" time))
                                    "\n")
                            'face 'shadow))))
    (when-let* ((result (plist-get run :result)))
      (claude-task-detail--label "Result")
      (insert result "\n"))
    (when running
      (claude-task-detail--label "Agent")
      (insert (neomoon-button "Stop" 'danger (plist-get actions :stop) phone)
              " " (neomoon-button "Message" 'secondary (plist-get actions :message) phone) "\n"))))

(defun claude-task-detail-insert (data actions &optional phone)
  "Insert the detail DATA (see `claude-task-detail-local') at point.
ACTIONS is a plist of functions of no arguments: :back, :next, :done, :drop,
:stop, :message.  PHONE pads the pills to thumb height."
  (let* ((item (plist-get data :tracker))
         (agent (plist-get data :agent))
         (title (or (plist-get item :title) (plist-get agent :title) "Task")))
    (when phone (insert (neomoon-button "Back" 'secondary (plist-get actions :back) t) "\n"))
    (insert (propertize (if (plist-get item :id) (format "#%s " (plist-get item :id)) "") 'face 'shadow)
            (propertize title 'face 'bold) "\n")
    (when item
      (claude-task-detail--label "Tracker")
      (claude-task-detail--field "State" (plist-get item :state))
      (claude-task-detail--field "Priority" (plist-get item :priority))
      (claude-task-detail--field "Tags" (string-join (plist-get item :tags) " "))
      (claude-task-detail--field "Workspace" (plist-get item :workspace))
      (dolist (branch (plist-get item :branches))
        (claude-task-detail--field "Branch" branch))
      (unless (string-empty-p (or (plist-get item :body) ""))
        (claude-task-detail--label "Body")
        (insert (plist-get item :body) "\n"))
      (when (plist-get item :notes)
        (claude-task-detail--label "Notes")
        (dolist (note (plist-get item :notes))
          (insert (propertize (or (plist-get note :time) "") 'face 'shadow) "\n"
                  (or (plist-get note :text) "") "\n"))))
    (unless item
      (claude-task-detail--label "Tracker")
      (insert (propertize "No tracker item is linked to this task.\n" 'face 'shadow)))
    (when agent
      (claude-task-detail--label "Agent run")
      (claude-task-detail--field "Status" (plist-get agent :state))
      (claude-task-detail--field "Kind" (plist-get agent :kind))
      (claude-task-detail--field "Latest" (plist-get agent :last)))
    (when-let* ((run (plist-get data :run)))
      (claude-task-detail--insert-run run actions phone))
    (when-let* ((steps (plist-get data :steps)))
      (require 'neomoon-agent-steps)
      (neomoon-agent-steps-insert steps (plist-get data :steps-expanded)
                                  (plist-get actions :steps-toggle) phone))
    (claude-task-detail--label "Actions")
    (let ((pill (lambda (label role key)
                  (neomoon-button label role (plist-get actions key) phone))))
      (insert (funcall pill "Back" 'secondary :back))
      (when item
        (insert " " (funcall pill "Next" 'primary :next)
                " " (funcall pill "Done" 'primary :done)
                " " (funcall pill "Drop" 'danger :drop)))
      (insert "\n"))))

;;; Desktop

(defvar claude-task-detail-buffer "*claude-task*")
(defvar-local claude-task-detail--data nil "The data this buffer shows.")
(defvar-local claude-task-detail--timer nil "The redraw timer while the agent runs.")
(defvar-local claude-task-detail--task nil "The board task this buffer shows.")

(defvar claude-task-detail-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map "q" #'claude-task-detail-back)
    (define-key map "n" #'claude-task-detail-next)
    (define-key map "d" #'claude-task-detail-done)
    (define-key map "x" #'claude-task-detail-drop)
    (define-key map "s" #'claude-task-detail-stop)
    (define-key map "m" #'claude-task-detail-message)
    (define-key map "a" #'claude-task-detail-activity)
    map)
  "Keys of `claude-task-detail-mode'.")

(define-derived-mode claude-task-detail-mode special-mode "Task"
  "The detail of a board task: q back, n next, d done, x drop, s stop agent,
m message agent, a activity, g redraw.  While its agent runs the view redraws
every `claude-task-detail-interval' seconds.")

(with-eval-after-load 'evil
  (declare-function evil-define-key* "evil-core")
  (evil-define-key* '(normal motion) claude-task-detail-mode-map
    "q" #'claude-task-detail-back "n" #'claude-task-detail-next
    "d" #'claude-task-detail-done "x" #'claude-task-detail-drop
    "s" #'claude-task-detail-stop "m" #'claude-task-detail-message
    "a" #'claude-task-detail-activity))

(defun claude-task-detail--redraw ()
  (let ((inhibit-read-only t) (here (point))
        (data (claude-task-detail-local claude-task-detail--task)))
    (setq claude-task-detail--data data)
    ;; One node: an unchanged detail is not redrawn, so a pressed pill survives the
    ;; interval redraw while the agent runs
    (neomoon-view-draw
     (list (list 'detail data data))
     (lambda (data)
       (claude-task-detail-insert
        data (list :back #'claude-task-detail-back :next #'claude-task-detail-next
                   :done #'claude-task-detail-done :drop #'claude-task-detail-drop
                   :stop #'claude-task-detail-stop :message #'claude-task-detail-message))))
    (goto-char (min here (point-max)))))

(defun claude-task-detail-back ()
  "Leave the detail, back to the board."
  (interactive)
  (neomoon-layout-detail-back))

(defun claude-task-detail--set (state)
  (let ((id (plist-get claude-task-detail--data :id)))
    (unless id (user-error "No tracker item is linked to this task"))
    (claude-task-detail-set-state id state)
    (revert-buffer)
    (message "#%s: %s" id state)))

(defun claude-task-detail--agent ()
  "The id of the running agent this buffer shows; a user error when there is none."
  (let ((run (plist-get claude-task-detail--data :run)))
    (unless (equal (plist-get run :status) "running") (user-error "No agent is running here"))
    (plist-get run :agent)))

(defun claude-task-detail-request (op agent &optional text)
  "Ask the manager over the bus to do OP (stop or message) to AGENT, with TEXT."
  (require 'claude-agent-info)
  (require 'claude-bus)
  (require 'claude-tasks)
  (let ((request (claude-agent-info-request op agent text)))
    (claude-bus-send 'manager (car request) (cdr request))))

(defun claude-task-detail-stop ()
  "Ask the manager to stop the agent, after asking."
  (interactive)
  (let ((agent (claude-task-detail--agent)))
    (when (claude-confirm (format "Stop agent %s? " agent))
      (claude-task-detail-request "stop" agent)
      (message "Asked %s to stop %s" (claude-role-name "manager") agent))))

(defun claude-task-detail-message (text)
  "Ask the manager to relay TEXT to the agent, after asking."
  (interactive (list (read-string "Message to the agent: ")))
  (let ((agent (claude-task-detail--agent)))
    (when (claude-confirm (format "Send to agent %s? " agent))
      (claude-task-detail-request "message" agent text)
      (message "Asked %s to message %s" (claude-role-name "manager") agent))))

(defun claude-task-detail-next () "Set the item to NEXT." (interactive) (claude-task-detail--set "next"))
(defun claude-task-detail-done () "Set the item to DONE." (interactive) (claude-task-detail--set "done"))

(defun claude-task-detail-drop ()
  "Set the item to DROP, after asking."
  (interactive)
  (when (claude-confirm (format "Drop #%s? " (plist-get claude-task-detail--data :id)))
    (claude-task-detail--set "drop")))

(defcustom claude-task-detail-interval 5
  "Seconds between two redraws of the desktop detail while its agent runs."
  :type 'integer :group 'claude)

(defun claude-task-detail--arm (buffer)
  "Redraw BUFFER every `claude-task-detail-interval' seconds while it is shown and
its agent runs; the timer ends with the buffer."
  (with-current-buffer buffer
    (when (and (equal (plist-get (plist-get claude-task-detail--data :run) :status) "running")
               (not (bound-and-true-p claude-task-detail--timer)))
      (setq-local claude-task-detail--timer (cons 'task-detail buffer))
      (neomoon-sched-every
       claude-task-detail-interval
       (lambda ()
         (if (not (buffer-live-p buffer))
             (neomoon-sched-cancel (cons 'task-detail buffer))
           (with-current-buffer buffer
             (when (get-buffer-window buffer)
               (condition-case err (claude-task-detail--redraw)
                 (error (message "agent detail: %s" (error-message-string err)))))
             (unless (equal (plist-get (plist-get claude-task-detail--data :run) :status) "running")
               (neomoon-sched-cancel claude-task-detail--timer)
               (setq claude-task-detail--timer nil)))))
       claude-task-detail--timer)
      (add-hook 'kill-buffer-hook
                (lambda () (neomoon-sched-cancel claude-task-detail--timer))
                nil t))))

;;;###autoload
(declare-function neomoon-activity-open "neomoon-activity")
(declare-function neomoon-activity--task-target "neomoon-activity")

(defun claude-task-detail-activity ()
  "Follow this task's agent in the activity feed."
  (interactive)
  (require 'neomoon-activity)
  (neomoon-activity-open (or (neomoon-activity--task-target claude-task-detail--task)
                           (user-error "This task has no agent to follow"))))

(defun claude-task-detail-open (task)
  "Show the detail of the board TASK."
  (let ((buffer (get-buffer-create claude-task-detail-buffer)))
    (with-current-buffer buffer
      (claude-task-detail-mode)
      (setq claude-task-detail--task task)
      (setq-local revert-buffer-function (lambda (&rest _) (claude-task-detail--redraw)))
      (setq header-line-format (claude-header "Task" "n next · d done · x drop · a activity · gr redraw · q back"))
      (claude-task-detail--redraw)
      (claude-task-detail--arm buffer))
    (neomoon-layout-detail-open buffer)))

(provide 'claude-task-detail)
;;; claude-task-detail.el ends here
