;;; neomoon-tree.el --- The Tree page of the stage: the work tree of each run -*- lexical-binding: t -*-

;; Draws `neomoon-tree-dir', one <run>.json per run as `bin/homun-tree' writes it: the
;; run's root, its streams as foldable branches and their tasks, one `neomoon-view' node
;; per tree node, so a change redraws only the nodes it touched.  A task row shows its
;; state glyph, title, its owner's live activity strip (the board's), its repo and
;; branch when it names one (else it lands on the launcher's main), its deps
;; (⇠ id), its age and first commit.  Ready and blocked, and every stream's
;; state, are derived here by the rules of `bin/homun-tree' (its docstring), never read.
;;
;; The directory is watched (file-notify); a one-second tick while the page is shown
;; checks modification times as a fallback and refreshes the activity strips.

;;; Code:

(require 'neomoon-paths)
(require 'neomoon-compat)
(require 'neomoon-backend)

(require 'cl-lib)
(require 'subr-x)
(require 'filenotify)
(require 'transient)
(require 'neomoon-view)
(require 'neomoon-work)

(defvar neomoon-label-state)
(defvar neomoon-stage-tab)
(declare-function claude-board--tasks "claude-board")
(declare-function claude-board--live-p "claude-board")
(declare-function claude-board-activity-text "claude-board")
(declare-function evil-define-key* "evil-core")

(defvar neomoon-tree-dir (neomoon-service-file "worktree/tree/")
  "The work tree store: one <run>.json per run.")
(defconst neomoon-tree-buffer "*stage tree*")

;;;; Data

(defun neomoon-tree-read (file)
  "The run in FILE as a plist (:run :nodes), each node a plist, or (:run :error)."
  (condition-case err
      (json-parse-string (with-temp-buffer (insert-file-contents file) (buffer-string))
                         :object-type 'plist :array-type 'list :null-object nil)
    (error (list :run (file-name-base file) :error (error-message-string err)))))

(defun neomoon-tree-states (nodes)
  "Hash of each of NODES' id to its derived state symbol."
  (let ((by-id (make-hash-table :test #'equal)) (out (make-hash-table :test #'equal)))
    (dolist (n nodes) (puthash (plist-get n :id) n by-id))
    (cl-labels
        ((state (id)
           (or (gethash id out)
               (puthash id (let ((n (gethash id by-id))) (if n (derive n) 'blocked)) out)))
         (derive (n)
           (let ((stored (plist-get n :state)))
             (or (if (and (not (equal (plist-get n :kind) "task")) (not (equal stored "dropped")))
                     (let* ((kids (cl-loop for c in nodes when (equal (plist-get c :parent) (plist-get n :id))
                                           collect (state (plist-get c :id))))
                            (live (remq 'dropped kids)))
                       (cond ((and live (cl-every (lambda (s) (eq s 'landed)) live)) 'landed)
                             ((memq 'running kids) 'running)
                             ((memq 'failed kids) 'failed)))
                   (and (not (equal stored "open")) (intern stored)))
                 (if (cl-every (lambda (d) (eq (state d) 'landed)) (plist-get n :deps)) 'ready 'blocked)))))
      (dolist (n nodes) (state (plist-get n :id))))
    out))

(defun neomoon-tree--owners ()
  "Hash of a board task's :id to the task, for the owners' activity."
  (let ((out (make-hash-table :test #'equal)))
    (ignore-errors
      (require 'claude-board)
      (dolist (task (neomoon-board))
        (when-let* ((id (plist-get task :id))) (puthash (format "%s" id) task out))))
    out))

;;;; Drawing

(defconst neomoon-tree--looks
  '((blocked "◌" shadow) (ready "○" default) (running "●" success)
    (landed "✓" success) (failed "✗" error) (dropped "–" shadow))
  "Per state: its glyph and face.")

(defvar neomoon-tree--folds nil "Alist of (RUN ID) to t (open) or `closed'; streams start open.")
(defvar neomoon-tree--runs nil "The runs read last, by file: alist FILE to (STAMP . RUN).")

(defun neomoon-tree--open-p (key) (not (eq (alist-get key neomoon-tree--folds nil nil #'equal) 'closed)))

(defun neomoon-tree--where (n)
  "The repo (its last two directories) and branch node N names itself, or nil.
A node that names neither lands on main of the launcher checkout."
  (when-let* ((parts (delq nil (list (when-let* ((repo (plist-get n :repo)))
                                       (string-join (last (split-string repo "/" t) 2) "/"))
                                     (plist-get n :branch)))))
    (string-join parts " ")))

(defun neomoon-tree--row (data)
  "Insert one tree node, DATA a plist
\(:run :node :state :depth :task :activity :now :open)."
  (let* ((n (plist-get data :node)) (state (plist-get data :state)) (now (plist-get data :now))
         (look (alist-get state neomoon-tree--looks))
         (kind (plist-get n :kind)) (branch (not (equal kind "task")))
         (start (point))
         (mark (propertize (car look) 'face (cadr look)))
         (since (or (plist-get n :finished) (plist-get n :claimed) (plist-get n :updated)))
         (right (string-join
                 (delq nil (list (and (plist-get n :owner) (format "%s" (plist-get n :owner)))
                                 (neomoon-tree--where n)
                                 (and (plist-get n :deps)
                                      (mapconcat (lambda (d) (concat "⇠ " d)) (plist-get n :deps) " "))
                                 (and since (neomoon-work--age (- now since)))
                                 (when-let* ((c (car (plist-get n :commits)))) (substring c 0 (min 8 (length c))))
                                 (and branch (symbol-name state))))
                 " · ")))
    (insert (make-string (* 2 (plist-get data :depth)) ?\s))
    (if branch
        (neomoon-work--fold-line (list (plist-get data :run) (plist-get n :id)) (plist-get data :open)
                               (concat (propertize (plist-get n :title) 'face
                                                   (if (equal kind "root") 'neomoon-work-heading 'bold))
                                       (propertize (concat "   " right) 'face 'shadow)))
      (neomoon-work--line nil mark (plist-get n :title) right))
    (when (and (plist-get data :activity) (not (string-empty-p (plist-get data :activity))))
      (insert (make-string (+ 4 (* 2 (plist-get data :depth))) ?\s)
              (propertize (plist-get data :activity) 'face 'shadow) "\n"))
    (when-let* ((why (plist-get n :why)))
      (neomoon-work--line 'error "!" (format "%s" why)))
    (add-text-properties start (point) (list 'neomoon-tree-node (list (plist-get data :run) (plist-get n :id))
                                             'claude-board-task (plist-get data :task)))))

(defun neomoon-tree-nodes (run owners now)
  "The `neomoon-view' nodes of RUN: its tree depth first.
A folded branch's children are left out."
  (let* ((id (plist-get run :run)) (nodes (plist-get run :nodes))
         (states (neomoon-tree-states nodes)) out)
    (if-let* ((e (plist-get run :error)))
        (list (list (list id 'error) e (list :error (format "%s: %s" id e))))
      (cl-labels
          ((walk (parent depth)
             (dolist (n nodes)
               (when (equal (plist-get n :parent) parent)
                 (let* ((key (list id (plist-get n :id)))
                        (state (gethash (plist-get n :id) states))
                        (task (and (plist-get n :owner) (eq state 'running)
                                   (gethash (format "%s" (plist-get n :owner)) owners)))
                        (live (and task (claude-board--live-p task)))
                        (data (list :run id :node n :state state :depth depth :task task :now now
                                    :activity (and live (claude-board-activity-text task))
                                    :open (neomoon-tree--open-p key))))
                   (push (list key (list n state (plist-get data :activity)
                                         (plist-get data :open) (floor now 60))
                               data)
                         out)
                   (when (plist-get data :open) (walk (plist-get n :id) (1+ depth))))))))
        (walk nil 0))
      (nreverse out))))

(defun neomoon-tree--print (data)
  (cond ((plist-get data :error) (neomoon-work--line 'error "!" (plist-get data :error) nil nil t))
        ((plist-get data :queue) (neomoon-work--line 'shadow "≡" (plist-get data :queue) nil nil t))
        (t (neomoon-tree--row data))))

(defvar neomoon-tree-merge-queue (neomoon-state-service-file "merge-queue/")
  "The spool of `bin/homun-land': one JSON file per entry.")

(defun neomoon-tree--queue-depth ()
  "Entries of the merge queue still queued or landing."
  (let ((dir (expand-file-name neomoon-tree-merge-queue)))
    (cl-count-if (lambda (f)
                   (with-temp-buffer
                     (ignore-errors (insert-file-contents f))
                     (re-search-forward "\"state\": \"\\(queued\\|landing\\)\"" nil t)))
                 (and (file-directory-p dir) (directory-files dir t "\\.json\\'")))))

(defun neomoon-tree-draw (&optional buf)
  "Draw the page BUF from the runs read last."
  (with-current-buffer (or buf (get-buffer neomoon-tree-buffer))
    (let ((owners (neomoon-tree--owners)) (now (float-time)) (depth (neomoon-tree--queue-depth)))
      (neomoon-view-draw
       (append
        (and (> depth 0)
             (list (list 'merge-queue depth
                         (list :queue (format "Merge queue: %d (bin/homun-land queue)" depth)))))
        (or (cl-loop for (_ . (_ . run)) in neomoon-tree--runs append (neomoon-tree-nodes run owners now))
            (list (list 'empty nil (list :error (format "No runs in %s (bin/homun-tree new)"
                                                        (abbreviate-file-name neomoon-tree-dir)))))))
       #'neomoon-tree--print))))

;;;; Refresh

(defvar neomoon-tree--watch nil)

(defun neomoon-tree--read ()
  "Read again each run whose file changed; non-nil when one did."
  (let* ((dir (expand-file-name neomoon-tree-dir))
         (files (and (file-directory-p dir) (directory-files dir t "\\`[^.].*\\.json\\'")))
         (changed (/= (length files) (length neomoon-tree--runs))))
    (setq neomoon-tree--runs
          (mapcar (lambda (f)
                    (let ((stamp (file-attribute-modification-time (file-attributes f)))
                          (old (assoc f neomoon-tree--runs)))
                      (if (and old (equal (cadr old) stamp)) old
                        (setq changed t)
                        (cons f (cons stamp (neomoon-tree-read f))))))
                  files))
    changed))

(defun neomoon-tree-tick ()
  "Read what changed and draw, while the page is shown."
  (if-let* ((buf (get-buffer neomoon-tree-buffer)))
      (progn (neomoon-tree--read)
             (when (get-buffer-window buf t) (neomoon-tree-draw buf)))
    (neomoon-tree--stop)))

(defun neomoon-tree-refresh ()
  "Read every run again and redraw."
  (interactive)
  (setq neomoon-tree--runs nil)
  (neomoon-tree-tick))

(defun neomoon-tree--stop ()
  (when neomoon-tree--watch (file-notify-rm-watch neomoon-tree--watch) (setq neomoon-tree--watch nil)))

(defun neomoon-tree-toggle ()
  "Fold or unfold the stream at point."
  (interactive)
  (let ((key (get-text-property (point) 'neomoon-work-fold)))
    (unless key (user-error "No stream here"))
    (setf (alist-get key neomoon-tree--folds nil nil #'equal) (if (neomoon-tree--open-p key) 'closed t))
    (neomoon-tree-draw)))

(defun neomoon-tree-expand-all ()
  "Open every stream; when all are open already, fold them all."
  (interactive)
  (let ((state (if (cl-some (lambda (f) (eq (cdr f) 'closed)) neomoon-tree--folds) t 'closed)))
    (setq neomoon-tree--folds
          (and (eq state 'closed)
               (cl-loop for (_ . (_ . run)) in neomoon-tree--runs
                        append (cl-loop for n in (plist-get run :nodes)
                                        unless (equal (plist-get n :kind) "task")
                                        collect (cons (list (plist-get run :run) (plist-get n :id)) 'closed)))))
    (neomoon-tree-draw)))

(defun neomoon-tree-open ()
  "Open the detail of the agent that owns the node at point, else fold it."
  (interactive)
  (if (get-text-property (point) 'claude-board-task) (claude-board-detail)
    (if (get-text-property (point) 'neomoon-work-fold) (neomoon-tree-toggle)
      (user-error "No running agent on this node"))))

(transient-define-prefix neomoon-menu-tree ()
  "Keys of the Tree page."
  [["At point"
    ("RET" "agent detail, or fold a stream" neomoon-tree-open)
    ("TAB" "fold" neomoon-tree-toggle)
    ("x" "stop agent" claude-board-stop)]
   ["Page"
    ("S-TAB" "fold all" neomoon-tree-expand-all)
    ("g" "refresh" neomoon-tree-refresh)
    ("h" "describe mode" describe-mode)
    ("q" "quit" quit-window)]])

(defvar-keymap neomoon-tree-mode-map
  :parent special-mode-map
  "RET" #'neomoon-tree-open
  "TAB" #'neomoon-tree-toggle
  "<mouse-1>" #'neomoon-work-click
  "<backtab>" #'neomoon-tree-expand-all
  "x" #'claude-board-stop
  "?" #'neomoon-menu-tree)
(require 'widgetry-click)
(widgetry-click-bind neomoon-tree-mode-map)

(with-eval-after-load 'evil
  (evil-define-key* '(normal motion) neomoon-tree-mode-map
    (kbd "RET") #'neomoon-tree-open (kbd "TAB") #'neomoon-tree-toggle (kbd "za") #'neomoon-tree-toggle
    (kbd "zR") #'neomoon-tree-expand-all (kbd "<backtab>") #'neomoon-tree-expand-all
    (kbd "x") #'claude-board-stop (kbd "?") #'neomoon-menu-tree))

(define-derived-mode neomoon-tree-mode special-mode "Tree"
  "The work tree of each run: streams, tasks, owners and deps.
\\{neomoon-tree-mode-map}"
  (setq-local truncate-lines t
              revert-buffer-function (lambda (&rest _) (neomoon-tree-refresh)))
  (setq neomoon-stage-tab "tree")
  (setq header-line-format nil)
  (setq neomoon-work-fold-command #'neomoon-tree-toggle)
  (setq-local imenu-generic-expression '(("Stream" "^ *▾ \\(.+?\\)   " 1)))
  (add-hook 'kill-buffer-hook #'neomoon-tree--stop nil t))

;;;###autoload
(defun neomoon-tree-page ()
  "The Tree page buffer, watched and drawn."
  (with-current-buffer (get-buffer-create neomoon-tree-buffer)
    (unless (derived-mode-p 'neomoon-tree-mode) (neomoon-tree-mode))
    (let ((dir (expand-file-name neomoon-tree-dir)))
      (make-directory dir t)
      (unless neomoon-tree--watch
        (setq neomoon-tree--watch
              (ignore-errors (file-notify-add-watch dir '(change) (lambda (_) (neomoon-tree-tick)))))))
    (neomoon-view-tick-while-shown #'neomoon-tree-tick)
    (neomoon-tree--read)
    (neomoon-tree-draw)
    (current-buffer)))

(provide 'neomoon-tree)
;;; neomoon-tree.el ends here
