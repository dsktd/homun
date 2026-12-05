;;; nm-board.el --- One tree of work: sessions, agents, tasks and the queue, with focus and pin -*- lexical-binding: t -*-

;; The view `board' is a tree of rows built from the replica and nothing
;; else (P1, P7): per role a container row, the session's row, then the
;; agents of `session/ROLE' (running ones nested under the agent that
;; started them, found by the block the Agent call is in) and the task
;; records that ran there; what is finished is one "N done" row, opened by
;; TAB (the fold is in ui/folds); then the tracker queue.  A row is data,
;; (KEY . PLIST), and its cells (`nm-board-cells') are the old board's
;; columns, so a script can compare the two (bin/neomoon-board-diff).  The
;; clock is read when a row is drawn, never kept in a row, so an idle board
;; does not redraw (P9).  Columns the session document does not carry yet
;; (activity cells, tokens, where) are empty, not guessed (P4).
;;
;; Focus is the document ui/focus: {role, id?, pinned?}.  RET (or n and p)
;; on a row focuses it and the main region follows: the session's transcript
;; for a session row, the detail for any other; with the pin on (P) the
;; focus stays where it is (P12: calm; nothing moves under the user's eyes).
;; A click or a tap on a row is RET.  In the narrow shape (ui/shape) a row
;; is two lines, its name and then what it is doing, so nothing is cut off.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'nm-state)
(require 'nm-view)
(require 'nm-api)
(require 'nm-theme)
(require 'nm-tools)
(require 'nm-detail)
(require 'nm-transcript)
(require 'nm-region)

(defcustom nm-board-context-window 1000000
  "Tokens that make a session's context 100 percent."
  :type 'integer :group 'nm)

(defvar nm-board-roles nil "The roles the board lists, in order; the owner of the list sets it.")

(defun nm-board--blocks (role) (nm-get (concat "session/" role) 'blocks))

(defun nm-board--latest (block)
  "What BLOCK, the last of an agent's, says it is doing."
  (pcase (and block (alist-get 'type block))
    ("tool_use" (downcase (or (alist-get 'tool block) "")))
    ((pred stringp) "text") (_ "")))

(defun nm-board--agent-row (role agent depth)
  "The row of AGENT, an entry of the agents of ROLE's session, at DEPTH."
  (let* ((blocks (nm-board--blocks role)) (id (alist-get 'id agent))
         (parent (nm-detail--find (alist-get 'parent_block agent) blocks))
         (input (alist-get 'input parent)))
    (list :key (concat role "/" id) :depth depth :kind 'agent
          :label (or (nm-tools--str input 'description) id) :type (alist-get 'type agent)
          :model (or (nm-tools--str input 'model) "") :since (alist-get 'started parent)
          :state (alist-get 'state agent) :target (cons role id)
          :latest (nm-board--latest (car (last (seq-filter (lambda (b) (and (equal (alist-get 'agent b) id)
                                                                      (member (alist-get 'type b) '("tool_use" "text"))))
                                                    blocks)))))))

(defun nm-board--task-row (role task depth)
  "The row of TASK, a record of the task store, under ROLE."
  (list :key (concat "task/" (alist-get 'id task)) :depth depth :kind (intern (or (alist-get 'kind task) "task"))
        :label (alist-get 'title task) :type "" :model "" :since (alist-get 'started task)
        :state (alist-get 'state task) :target (cons role (alist-get 'id task))
        :latest (or (alist-get 'note task) "")))

(defun nm-board--live-p (state) (member state '("running" "queued" "lost")))

(defun nm-board--folded (role live done)
  "The rows under ROLE's main row: LIVE ones, then a \"N done\" row.
The row opens to show DONE."
  (let ((key (concat "done/" role)))
    (append live
            (and done (cons (list :key key :depth 2 :kind 'done :label (format "%d done" (length done))
                                  :open (alist-get (intern key) (nm-get "ui/folds")) :target (cons role nil))
                            (and (alist-get (intern key) (nm-get "ui/folds"))
                                 (mapcar (lambda (r) (plist-put r :depth 3)) done)))))))

(defun nm-board--role-rows (role)
  "The rows of ROLE: container, session, then its agents and tasks."
  (let* ((key (concat "session/" role)) (blocks (nm-board--blocks role))
         (agents (nm-get key 'agents)) (linked (mapcar (lambda (a) (alist-get 'task_id a)) agents))
         (tasks (seq-filter (lambda (tk) (and (equal (alist-get 'where tk) role)
                                              (not (member (alist-get 'id tk) linked))))
                            (nm-detail-tasks)))
         (parent (lambda (a) (alist-get 'agent (nm-detail--find (alist-get 'parent_block a) blocks))))
         (live (seq-filter (lambda (a) (nm-board--live-p (alist-get 'state a))) agents))
         (tree (lambda (self up depth)
                 (mapcan (lambda (a) (cons (nm-board--agent-row role a depth)
                                           (funcall self self (alist-get 'id a) (1+ depth))))
                         (seq-filter (lambda (a) (if up (equal (funcall parent a) up)
                                                   (not (member (funcall parent a) (mapcar (lambda (l) (alist-get 'id l)) live)))))
                                     live))))
         (tokens (nm-get key 'usage 'context_tokens)))
    (append
     (list (list :key (concat "role/" role) :depth 0 :kind 'container :label role :type "" :model "")
           (list :key (concat "main/" role) :depth 1 :kind 'main :label role :type ""
                 :model (or (nm-get key 'session 'model) "") :since (nm-get key 'session 'started)
                 :state (nm-get key 'session 'state) :target (cons role nil)
                 :ctx (and tokens (> tokens 0) (/ (* 100 tokens) nm-board-context-window))))
     (nm-board--folded
      role
      (append (funcall tree tree nil 2)
              (mapcar (lambda (tk) (nm-board--task-row role tk 2))
                      (seq-filter (lambda (tk) (nm-board--live-p (alist-get 'state tk))) tasks)))
      (append (mapcar (lambda (a) (nm-board--agent-row role a 2))
                      (seq-remove (lambda (a) (nm-board--live-p (alist-get 'state a))) agents))
              (mapcar (lambda (tk) (nm-board--task-row role tk 2))
                      (seq-remove (lambda (tk) (nm-board--live-p (alist-get 'state tk))) tasks)))))))

(defun nm-board--queue-rows ()
  "A divider and a row per queued entry, in queue order."
  (let ((queue (nm-get "queue")) (rank 0))
    (when queue
      (cons (list :key "queue" :depth 0 :kind 'divider :label (format "QUEUED (%d)" (length queue)))
            (mapcar (lambda (e)
                      (list :key (concat "queue/" (alist-get 'id e)) :depth 1 :kind 'queued
                            :label (format "#%s %s" (alist-get 'id e) (alist-get 'title e))
                            :type (or (alist-get 'agent e) "implementer") :model (or (alist-get 'model e) "")
                            :state "queued" :rank (cl-incf rank) :go (alist-get 'go e)
                            :target (cons "queue" (alist-get 'id e))))
                    queue)))))

(defun nm-board-rows ()
  "Every row of the board, each a plist with :key, :depth, :kind and :label."
  (let* ((roles (append nm-board-roles
                        (cl-loop for k in (nm-state-keys)
                                 for r = (and (string-prefix-p "session/" k) (substring k 8))
                                 when (and r (not (member r nm-board-roles))) collect r)))
         (loose (seq-remove (lambda (tk) (member (alist-get 'where tk) roles)) (nm-detail-tasks))))
    (append (mapcan #'nm-board--role-rows roles)
            (and loose (cons (list :key "role/other" :depth 0 :kind 'container :label "other")
                             (mapcar (lambda (tk) (nm-board--task-row "other" tk 1)) loose)))
            (nm-board--queue-rows))))

(defun nm-board--model (name)
  "The model NAME short: claude-opus-5-5 reads opus 5.5."
  (replace-regexp-in-string "-" " " (replace-regexp-in-string "\\([0-9]\\)-\\([0-9]\\)" "\\1.\\2"
                                                              (string-remove-prefix "claude-" (or name "")))))

(defun nm-board--status (row)
  "The status cell of ROW: a mark and a word."
  (pcase (plist-get row :kind)
    ('container "◌ container") ((or 'divider 'done 'train) "")
    ('queued (format "◌ %s %d" (if (plist-get row :go) "go" "queued") (plist-get row :rank)))
    (kind (format "%s %s" (pcase (plist-get row :state)
                            ((or "running" "queued") "●") ("done" "✓") ((or "failed" "ended") "✗") ("lost" "⚠") (_ "○"))
                  (if (eq kind 'agent) (plist-get row :type) kind)))))

(defun nm-board-cells (row)
  "The ten cells of ROW, in the old board's columns.
They are task, type, model, age, context, activity, tokens, where, status
and latest."
  (let ((depth (plist-get row :depth)) (ctx (plist-get row :ctx)))
    (list (concat (make-string (max 0 (1- depth)) ?\s) (plist-get row :label))
          (or (plist-get row :type) "") (nm-board--model (plist-get row :model))
          (nm-detail-ago (plist-get row :since)) (if ctx (format "%d%%" ctx) "") "" "" "–"
          (nm-board--status row) (or (plist-get row :latest) ""))))

(defun nm-board-text ()
  "The rows as lines of cells joined by \" | \", the form of `board get'."
  (mapconcat (lambda (row) (string-join (nm-board-cells row) " | ")) (nm-board-rows) "\n"))

(defun nm-board--trains ()
  "A divider and a row per train the task records name, with its counts."
  (let (groups)
    (dolist (tk (nm-detail-tasks))
      (when (alist-get 'train tk)
        (push (alist-get 'state tk) (alist-get (alist-get 'train tk) groups nil nil #'equal))))
    (and groups
         (cons (list :key "trains" :depth 0 :kind 'divider :label "TRAINS")
               (mapcar (lambda (g)
                         (list :key (concat "train/" (car g)) :depth 1 :kind 'train
                               :label (format "%s  %d running, %d of %d done" (car g)
                                              (seq-count #'nm-board--live-p (cdr g))
                                              (cl-count "done" (cdr g) :test #'equal) (length (cdr g)))))
                       (nreverse groups))))))

(defun nm-board--use (window)
  "The plan's use over WINDOW, a percentage: the forecast's, else a session's."
  (or (nm-get "usage" window 'used)
      (let ((u (nm-get (concat "session/" (or (car nm-board-roles) "")) 'usage 'rate_limits window 'utilization)))
        (and (numberp u) (round (if (<= u 1) (* 100 u) u))))))

(defun nm-board--nodes (_arg)
  "The nodes of the board: the usage line, a node per row, then the trains."
  (let ((focus (nm-get "ui/focus")) (narrow (eq (nm-get "ui/shape" 'name) 'narrow)))
    (cons (cons "usage" (list :kind 'usage :five (nm-board--use 'five_hour) :seven (nm-board--use 'seven_day)))
          (mapcar (lambda (row)
                    (cons (plist-get row :key)
                          (plist-put (plist-put row :narrow narrow) :focus
                                     (and (plist-get row :target)
                                          (equal (car (plist-get row :target)) (alist-get 'role focus))
                                          (equal (cdr (plist-get row :target)) (alist-get 'id focus))))))
                  (append (nm-board-rows) (nm-board--trains))))))

(defun nm-board--draw (row _arg)
  "The text of the node ROW: one line, or two in the narrow shape."
  (if (eq (plist-get row :kind) 'usage)
      (propertize (format "5h %s%% · 7d %s%%\n" (or (plist-get row :five) "–") (or (plist-get row :seven) "–")) 'face 'nm-time)
    (let* ((cells (nm-board-cells row)) (narrow (plist-get row :narrow))
           (rest (seq-remove #'string-empty-p
                             (if narrow (list (nth 8 cells) (nth 2 cells) (nth 3 cells) (nth 4 cells) (nth 9 cells))
                               (list (nth 1 cells) (nth 2 cells) (nth 3 cells) (nth 8 cells))))))
      (propertize
       (concat (if (plist-get row :focus) "▶" " ") (nth 0 cells)
               (propertize (cond ((null rest) "")
                                 (narrow (concat "\n   " (string-join rest " · ")))
                                 (t (concat "  " (string-join rest "  "))))
                           'face 'nm-time)
               "\n")
       'face (pcase (plist-get row :state)
               ((or "failed" "lost") 'nm-error) ("queued" 'nm-pending)
               (_ (and (eq (plist-get row :kind) 'container) 'nm-title)))))))

(defun nm-board-focus (role &optional id)
  "Focus ROLE's session, or its row ID, unless the focus is pinned."
  (if (nm-get "ui/focus" 'pinned) (message "The focus is pinned (P unpins)")
    (nm-ui-set "focus" `((role . ,role) ,@(and id `((id . ,id)))))))

(defun nm-board-pin ()
  "Pin the focus where it is, or unpin it."
  (interactive)
  (let ((focus (nm-get "ui/focus")))
    (nm-ui-set "focus" (if (alist-get 'pinned focus) (assq-delete-all 'pinned (copy-sequence focus))
                         (cons '(pinned . t) (or focus `((role . ,(or (car nm-board-roles) "manager")))))))))

(defun nm-board--row-at ()
  "The row at point."
  (let ((key (nm-view-key-at))) (and key (seq-find (lambda (r) (equal (plist-get r :key) key)) (nm-board-rows)))))

(defvar nm-board-row-functions nil
  "A point: functions of (KEY ROW) for a key an app binds on the rows.
KEY is the key's description and ROW the row at point, or nil; the first
function that returns non-nil has acted.")

(defun nm-board-row-key (key)
  "Give KEY, the key just pressed, and the row at point to the apps (P10).
An app binds its key on the board to this command and takes it at
`nm-board-row-functions'; a key no app takes on that row says so (P4)."
  (interactive (list (key-description (this-command-keys-vector))))
  (or (run-hook-with-args-until-success 'nm-board-row-functions key (nm-board--row-at))
      (user-error "%s does nothing on this row" key)))

(defun nm-board-select (&optional event show)
  "Focus the row clicked (EVENT) or at point; open or close an \"N done\" row.
With SHOW, also bring the main region forward where it is a tab."
  (interactive (list last-nonmenu-event t))
  (when (mouse-event-p event) (posn-set-point (event-start event)))
  (let ((row (nm-board--row-at)))
    (cond ((eq (plist-get row :kind) 'done) (nm-board-fold))
          ((plist-get row :target)
           (nm-board-focus (car (plist-get row :target)) (cdr (plist-get row :target)))
           (when show (nm-region-show 'main))))))

(defun nm-board-fold ()
  "Open or close the \"N done\" row at point."
  (interactive)
  (let* ((row (nm-board--row-at)) (k (and (eq (plist-get row :kind) 'done) (intern (plist-get row :key))))
         (folds (nm-get "ui/folds")))
    (when k (nm-ui-set "folds" (if (alist-get k folds) (assq-delete-all k (copy-sequence folds)) (cons (cons k t) folds))))))

(defun nm-board-move (n)
  "Move N rows and focus the one reached."
  (interactive "p")
  (forward-line n)
  (nm-board-select))

(nm-defview board
  :reads (lambda (_) (append '(("tasks") ("queue") ("usage") ("ui/focus") ("ui/folds") ("ui/shape"))
                             (mapcar (lambda (r) (list (concat "session/" r))) nm-board-roles)))
  :nodes #'nm-board--nodes
  :draw #'nm-board--draw
  :keys (define-keymap "RET" #'nm-board-select "<mouse-1>" #'nm-board-select
                       "TAB" #'nm-board-fold "P" #'nm-board-pin
                       "n" (lambda () (interactive) (nm-board-move 1))
                       "p" (lambda () (interactive) (nm-board-move -1)) "g" #'nm-view-render))

(defun nm-board-main-buffer ()
  "The buffer the main region shows.
It is the focused row's detail, else a session's transcript."
  (let* ((focus (nm-get "ui/focus")) (role (or (alist-get 'role focus) (car nm-board-roles) "manager")))
    (if (alist-get 'id focus) (nm-detail-open (concat role "/" (alist-get 'id focus)))
      (nm-transcript-open role))))

(defun nm-board-start (roles)
  "List ROLES on the board, show it in the work region, follow the focus.
The main region then shows what the focus names."
  (setq nm-board-roles roles)
  (nm-region-default 'work (lambda () (nm-view-open 'board)))
  (nm-region-default 'main #'nm-board-main-buffer)
  (nm-subscribe '("ui/focus") (lambda (_) (nm-region-update))))

(nm-api-define "board get" "The board's rows as cells joined by ' | ', at most MAX; REDRAW draws it again."
    ((max int :default 20) (redraw bool))
  (when redraw (dolist (b nm-view--live) (with-current-buffer b (nm-view-render))))
  (string-join (seq-take (split-string (nm-board-text) "\n" t) max) "\n"))

(provide 'nm-board)
;;; nm-board.el ends here
