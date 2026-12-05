;;; neomoon-board-tree.el --- The board's rows as a tree: container, session, subagents -*- lexical-binding: t -*-

;; Pure: tasks in (the board's plists), rows out.  `neomoon-board-tree' groups the main
;; sessions under the container they run in (`neomoon-board-tree-containers' by :role), each
;; session's subagents under it, and a subagent's own subagents (its meta file's
;; parentAgentId, as :parent-agent) or a workflow run's agents under their parent.  Running
;; work comes first, oldest first; finished siblings fold into one "N done" row unless its
;; key is in OPEN.  `neomoon-board-tree-rows' flattens that into rows with a :depth,
;; which the board's Task cell draws as indent.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defvar neomoon-board-tree-containers
  '((manager . "claude-manager") (mechanic . "claude-mechanic"))
  "The container each role's session runs in.
Work of no listed session is \"other\".")

(defun neomoon-board-tree-session (task)
  "The id of the session TASK belongs to: its own for a main session, its
parent's for a subagent (<dir>/<session>/subagents/agent-*.jsonl), its :session
for a background shell command, else nil."
  (if-let* ((file (plist-get task :transcript)))
      (if (eq (plist-get task :kind) 'main)
          (file-name-base file)
        (when (string-match "/\\([^/]+\\)/subagents/\\(?:workflows/[^/]+/\\)?[^/]+\\'" file)
          (match-string 1 file)))
    (plist-get task :session)))

(defun neomoon-board-tree-project (task)
  "The project directory of TASK's transcript: <dir> of <dir>/<session>.jsonl or
<dir>/<session>/subagents/[workflows/<run>/]agent-*.jsonl, else nil."
  (when-let* ((file (plist-get task :transcript)))
    (file-name-directory
     (if (string-match "/[^/]+/subagents/\\(?:workflows/[^/]+/\\)?[^/]+\\'" file)
         (substring file 0 (1+ (match-beginning 0)))
       file))))

(defun neomoon-board-tree--key (task)
  "What TASK's children name as their parent: a workflow's run, else its id."
  (if (eq (plist-get task :kind) 'workflow) (cons 'run (plist-get task :run)) (plist-get task :id)))

(defun neomoon-board-tree--parent (task)
  "The key of TASK's parent: the agent that spawned it, or its workflow run."
  (or (plist-get task :parent-agent)
      (and (not (eq (plist-get task :kind) 'workflow)) (plist-get task :run)
           (cons 'run (plist-get task :run)))))

(defun neomoon-board-tree--node (task kids live)
  "The node of TASK over the nodes KIDS: running ones first, the oldest first,
finished ones in :done.  LIVE says whether a task runs; a finished one with a
running descendant counts as running."
  (let* ((running-p (lambda (node) (plist-get node :live)))
         (old-first (lambda (a b) (< (or (plist-get (plist-get a :task) :started) most-positive-fixnum)
                                     (or (plist-get (plist-get b :task) :started) most-positive-fixnum)))))
    (list :task task
          :live (or (funcall live task) (and (seq-find running-p kids) t))
          :kids (sort (seq-filter running-p kids) old-first)
          :done (sort (seq-remove running-p kids) old-first))))

(defun neomoon-board-tree--forest (task tasks live)
  "The node of TASK over those of TASKS whose parent it is, at any depth.
A task whose parent is not among TASKS is a child of TASK itself."
  (let ((keys (delq nil (mapcar #'neomoon-board-tree--key tasks))))
    (cl-labels ((under (key)
                  (mapcar (lambda (kid)
                            (neomoon-board-tree--node
                             kid (and (neomoon-board-tree--key kid) (under (neomoon-board-tree--key kid))) live))
                          (seq-filter (lambda (kid)
                                        (let ((parent (neomoon-board-tree--parent kid)))
                                          (if key (equal parent key)
                                            (not (and parent (member parent keys))))))
                                      tasks))))
      (neomoon-board-tree--node task (under nil) live))))

(defun neomoon-board-tree (tasks &optional live)
  "TASKS as container nodes (plists :task :live :kids :done; see `--node').
LIVE (default: the :running flag) says if a task runs.  A subagent of an
unlisted session in a main session's project belongs to an older session: it
is dropped.  Work of no listed session goes under the container \"other\".
A `neom cmd' task (:kind cmd) is a row of its own under its :container, after
the sessions, never folded; a heavy job (a cmd row with :heavy) nests like
a subagent, under its :parent-agent or its role's main session."
  (let* ((live (or live (lambda (task) (plist-get task :running))))
         (loose-cmd (lambda (task) (and (eq (plist-get task :kind) 'cmd) (not (plist-get task :heavy)))))
         (cmds (seq-filter loose-cmd tasks))
         (tasks (seq-remove loose-cmd tasks))
         (mains (seq-filter (lambda (task) (eq (plist-get task :kind) 'main)) tasks))
         ;; A heavy job (a cmd row with :heavy) without a session sits under its role's main session
         (tasks (mapcar (lambda (task)
                          (let ((main (and (plist-get task :heavy) (not (plist-get task :session))
                                           (seq-find (lambda (m) (eq (plist-get m :role) (or (plist-get task :role) 'manager)))
                                                     mains))))
                            (if main
                                (plist-put (copy-sequence task) :session (neomoon-board-tree-session main))
                              task)))
                        tasks))
         (listed (mapcar #'neomoon-board-tree-session mains))
         (projects (mapcar #'neomoon-board-tree-project mains))
         (rest (seq-remove (lambda (task)
                             (or (eq (plist-get task :kind) 'main)
                                 (let ((own (neomoon-board-tree-session task)))
                                   (and own (plist-get task :transcript) (not (member own listed))
                                        (member (neomoon-board-tree-project task) projects)))))
                           tasks))
         (groups nil))
    (dolist (main mains)
      (let* ((session (neomoon-board-tree-session main))
             (mine (seq-filter (lambda (task) (equal (neomoon-board-tree-session task) session)) rest))
             (name (or (alist-get (plist-get main :role) neomoon-board-tree-containers)
                       (if (plist-get main :role) (symbol-name (plist-get main :role)) "other"))))
        (setq rest (seq-difference rest mine #'eq))
        (push (neomoon-board-tree--forest main mine live) (alist-get name groups nil nil #'equal))))
    (dolist (cmd cmds)
      (push (list :task cmd :live t)
            (alist-get (or (plist-get cmd :container) "other") groups nil nil #'equal)))
    (let ((containers (mapcar (lambda (group)
                                (list :task (list :kind 'container :running t
                                                  ;; the role's display name, else the container's
                                                  :desc (or (plist-get (plist-get (car (last (cdr group))) :task) :name)
                                                            (car group)))
                                      :live t :kids (nreverse (cdr group))))
                              (nreverse groups))))
      (if rest
          (append containers
                  (list (neomoon-board-tree--forest (list :kind 'container :desc "other" :running t)
                                                    rest live)))
        containers))))

(defun neomoon-board-tree-emoji (task)
  "The emoji that starts the description of TASK, or the empty string."
  (let ((word (car (split-string (or (plist-get task :desc) "")))))
    (if (and word (string-match-p "[^[:ascii:]]" word)) word "")))

(defun neomoon-board-tree-done-key (task)
  "The key of the \"N done\" row under TASK, for OPEN."
  (or (plist-get task :transcript) (plist-get task :desc)))

(defun neomoon-board-tree-leaf-p (task)
  "Whether TASK is a row that hangs off an agent and folds with it: a shell,
a monitor or a command (heavy job)."
  (memq (plist-get task :kind) '(shell monitor cmd)))

(defun neomoon-board-tree-rows (containers &optional open unfolded)
  "The rows of CONTAINERS (`neomoon-board-tree'), parents before children.
The shell, monitor and cmd rows under a subagent are folded away unless its :id
is in UNFOLDED; the agent's row then has :children N and :unfolded.
A container and a session row have no :depth; the rows under them get :depth 1,
one more for each ancestor agent, and the session's :emoji.  A :desc carries no
branch glyph: the board shows the depth as indent.  The finished children of a
node are one row (:kind done :count N :key K) unless K is in OPEN, which lists
them under it."
  (let ((rows nil))
    (cl-labels
        ((row (task depth emoji)
           (let ((row (copy-sequence task)))
             (when depth
               (setq row (plist-put row :emoji emoji))
               (setq row (plist-put row :depth depth)))
             (push row rows)))
         (kids (node depth emoji &optional hide)
           (let ((done (seq-remove (lambda (n) (and hide (neomoon-board-tree-leaf-p (plist-get n :task))))
                                   (plist-get node :done))))
             (dolist (kid (plist-get node :kids))
               (unless (and hide (neomoon-board-tree-leaf-p (plist-get kid :task)))
                 (walk kid depth emoji)))
             (when done
               (let* ((key (neomoon-board-tree-done-key (plist-get node :task)))
                      (open-p (member key open)))
                 (row (list :kind 'done :count (length done) :key key
                            :desc (format "%d done %s" (length done) (if open-p "⌄" "›")))
                      depth emoji)
                 (when open-p
                   (dolist (kid done) (walk kid (1+ depth) emoji)))))))
         (walk (node depth emoji)
           (let* ((task (plist-get node :task))
                  (leaves (and (eq (plist-get task :kind) 'subagent)
                               (seq-count (lambda (n) (neomoon-board-tree-leaf-p (plist-get n :task)))
                                          (append (plist-get node :kids) (plist-get node :done)))))
                  (open-p (member (plist-get task :id) unfolded)))
             (row (if (and leaves (> leaves 0))
                      (plist-put (plist-put (copy-sequence task) :children leaves) :unfolded (and open-p t))
                    task)
                  depth emoji)
             (kids node (1+ depth) emoji (and leaves (> leaves 0) (not open-p))))))
      (dolist (container containers)
        (row (plist-get container :task) nil nil)
        (dolist (session (plist-get container :kids))
          (let ((task (plist-get session :task)))
            (if (eq (plist-get task :kind) 'main)
                (progn (row task nil nil) (kids session 1 (neomoon-board-tree-emoji task)))
              (walk session 1 ""))))
        (when (plist-get container :done)
          (kids (list :task (plist-get container :task) :done (plist-get container :done)) 1 ""))))
    (nreverse rows)))

(provide 'neomoon-board-tree)
;;; neomoon-board-tree.el ends here
