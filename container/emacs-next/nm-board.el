;;; nm-board.el --- One tree of work: sessions, agents, tasks and the queue, with focus and pin -*- lexical-binding: t -*-

;; The view `board' is a tree of rows built from the replica and nothing
;; else (P1, P7): per role a container row, the session's row, then the
;; agents of `session/ROLE' (running ones nested under the agent that
;; started them, found by the block the Agent call is in) and the task
;; records that ran there; finished work gets no row; then the tracker queue.  A row is data,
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
(require 'nm-settings)

(declare-function nm-compose-open "nm-compose")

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
          :label (or (nm-tools--str input 'description) (alist-get 'type agent) "agent") :type (alist-get 'type agent)
          :model (or (nm-tools--str input 'model) "") :since (alist-get 'started parent)
          :state (alist-get 'state agent) :target (cons role id)
          :latest (nm-board--latest (car (last (seq-filter (lambda (b) (and (equal (alist-get 'agent b) id)
                                                                      (member (alist-get 'type b) '("tool_use" "text"))))
                                                    blocks)))))))

(defun nm-board--task-row (role task depth)
  "The row of TASK, a record of the task store, under ROLE."
  (list :key (concat "task/" (alist-get 'id task)) :depth depth :kind (intern (or (alist-get 'kind task) "task"))
        :label (or (alist-get 'title task) (alist-get 'kind task) "task") :type "" :model "" :since (alist-get 'started task)
        :state (alist-get 'state task) :target (cons role (alist-get 'id task))
        :latest (let ((exit (alist-get 'exit (alist-get 'result task))))
                  (string-join (delq nil (list (if exit (format "exit %s" exit) (nm-detail-progress task))
                                               (alist-get 'note task)))
                               " · "))))

(defun nm-board--live-p (state) (member state '("running" "queued" "lost")))

(defcustom nm-board-linger 600
  "Seconds an ended task keeps its row, as on the old board."
  :type 'integer :group 'nm)

(defun nm-board--task-shown-p (task)
  "Whether TASK gets a row: live, or ended less than `nm-board-linger' ago.
The board draws on a change, so the row goes with the first one after that."
  (or (nm-board--live-p (alist-get 'state task))
      (let ((ended (alist-get 'ended task)))
        (and ended (< (- (float-time) ended) nm-board-linger)))))

(defun nm-board--agent-live-p (agent blocks)
  "Whether AGENT gets a row: running or queued, its Agent call without a result.
A lost agent or one whose result came is finished work, which has no row."
  (and (member (alist-get 'state agent) '("running" "queued"))
       (let ((use (alist-get 'use_id (nm-detail--find (alist-get 'parent_block agent) blocks))))
         (not (and use (seq-some (lambda (b) (and (equal (alist-get 'type b) "tool_result")
                                                  (equal (alist-get 'tool_use b) use)))
                                 blocks))))))

(defun nm-board--role-rows (role)
  "The rows of ROLE: container, session, then its agents and tasks."
  (let* ((key (concat "session/" role)) (blocks (nm-board--blocks role))
         (agents (nm-get key 'agents)) (linked (mapcar (lambda (a) (alist-get 'task_id a)) agents))
         (tasks (seq-filter (lambda (tk) (and (equal (alist-get 'where tk) role)
                                              (not (member (alist-get 'id tk) linked))))
                            (nm-detail-tasks)))
         (parent (lambda (a) (alist-get 'agent (nm-detail--find (alist-get 'parent_block a) blocks))))
         (live (seq-filter (lambda (a) (nm-board--agent-live-p a blocks)) agents))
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
                 :latest (if (seq-some (lambda (p) (equal (alist-get 'state p) "asked")) (nm-get key 'permissions))
                             (propertize "wait input" 'face 'nm-pending) "")
                 :ctx (and tokens (> tokens 0) (/ (* 100 tokens) nm-board-context-window))))
     (funcall tree tree nil 2)
     (mapcar (lambda (tk) (nm-board--task-row role tk 2))
             (seq-filter #'nm-board--task-shown-p tasks)))))

(defun nm-board--queue-rows ()
  "A divider and a row per queued entry, in queue order."
  (let ((queue (nm-detail-queue)) (rank 0))
    (when queue
      (cons (list :key "queue" :depth 0 :kind 'divider :label (format "QUEUED (%d)" (length queue)))
            (mapcar (lambda (e)
                      (list :key (concat "queue/" (alist-get 'id e)) :depth 1 :kind 'queued
                            :label (format "#%s %s" (alist-get 'id e) (alist-get 'title e))
                            :type (or (alist-get 'agent e) "implementer") :model (or (alist-get 'model e) "")
                            :state "queued" :rank (cl-incf rank) :go (alist-get 'go e)
                            :target (cons "queue" (alist-get 'id e))))
                    queue)))))

(defun nm-board-session-roles ()
  "The roles with a session document: `nm-board-roles' first, then the rest."
  (append nm-board-roles
          (cl-loop for k in (nm-state-keys)
                   for r = (and (string-prefix-p "session/" k) (substring k 8))
                   when (and r (not (member r nm-board-roles))) collect r)))

(defvar nm-board-rows-functions nil
  "A point: functions of no argument that return rows to list after the queue.")

(defun nm-board-rows ()
  "Every row of the board, each a plist with :key, :depth, :kind and :label."
  (let* ((roles (nm-board-session-roles))
         (loose (seq-remove (lambda (tk) (member (alist-get 'where tk) roles)) (nm-detail-tasks))))
    (append (mapcan #'nm-board--role-rows roles)
            (and loose (cons (list :key "role/other" :depth 0 :kind 'container :label "other")
                             (mapcar (lambda (tk) (nm-board--task-row "other" tk 1)) loose)))
            (nm-board--queue-rows)
            (mapcan #'funcall nm-board-rows-functions))))

(defun nm-board--model (name)
  "The model NAME short: claude-opus-5-5 reads opus 5.5."
  (replace-regexp-in-string "-" " " (replace-regexp-in-string "\\([0-9]\\)-\\([0-9]\\)" "\\1.\\2"
                                                              (string-remove-prefix "claude-" (or name "")))))

(defun nm-board--status (row)
  "The status cell of ROW: a mark and a word."
  (pcase (plist-get row :kind)
    ('container "◌ container") ((or 'divider 'train 'item) "")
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

(defconst nm-board--train-marks
  '(("open" . "●") ("closed" . "▶") ("planned" . "○") ("released" . "✓"))
  "A train's state, in the order the board lists them, and its mark.")

(defun nm-board--item-state (done tasks)
  "An item's state from its tracker entry being DONE and the TASKS that name it.
Landed, working (a task runs), lost, failed (the newest failed), else queued;
the same order as `bin/neom-trains show tasks'."
  (let ((states (mapcar (lambda (r) (alist-get 'state r)) tasks))
        (newest (car (sort (copy-sequence tasks) (lambda (a b) (> (or (alist-get 'started a) 0)
                                                                  (or (alist-get 'started b) 0)))))))
    (cond (done "landed") ((member "running" states) "working") ((member "lost" states) "lost")
          ((equal (alist-get 'state newest) "failed") "failed") (t "queued"))))

(defun nm-board--train-items (train)
  "The items of TRAIN in plan order, derived as `neom-trains show tasks' does.
The tracker entries of its milestone (id or name, not DROP), the tasks that
name no item but carry the train, and the hand-kept gates; plan fields come
from the document \"trains\", keyed by tracker id (or task id)."
  (let* ((plan (nm-get "trains" 'plan)) (tasks (nm-detail-tasks)) (id (format "%s" (alist-get 'id train)))
         (name (alist-get 'name train))
         (mk (lambda (key text kind state p)
               `((id . ,key) (t . ,text) (kind . ,kind) (state . ,state) (must . ,(and (alist-get 'must p) t))
                 (order . ,(or (alist-get 'order p) 1000000)))))
         (own (cl-loop for e in (nm-get "tracker")
                       for key = (alist-get 'id e)
                       when (and key (member (alist-get 'milestone e) (list id name))
                                 (not (equal (alist-get 'state e) "DROP")))
                       collect (funcall mk key (format "#%s %s" key (alist-get 'title e))
                                        (or (car (alist-get 'tags e)) "work")
                                        (nm-board--item-state
                                         (equal (alist-get 'state e) "DONE")
                                         (seq-filter (lambda (r) (equal (format "%s" (alist-get 'item r)) key)) tasks))
                                        (alist-get (intern key) plan))))
         (loose (cl-loop for r in tasks
                         when (and (member (alist-get 'item r) '(nil "")) (equal (alist-get 'train r) id))
                         collect (funcall mk (alist-get 'id r) (or (alist-get 'title r) (alist-get 'id r))
                                          (alist-get 'kind r) (nm-board--item-state nil (list r))
                                          (or (alist-get (intern (alist-get 'id r)) plan) (alist-get 'plan r)))))
         (gates (cl-loop for g in (nm-get "trains" 'gates)
                         when (equal (alist-get 'train g) id)
                         collect (funcall mk "" (alist-get 't g) "gate" (alist-get 'state g) g))))
    (sort (append own loose gates)
          (lambda (a b) (let ((x (alist-get 'order a)) (y (alist-get 'order b)))
                          (or (< x y) (and (= x y) (string< (alist-get 't a) (alist-get 't b)))))))))

(defun nm-board--train-rows (train)
  "The row of TRAIN, an entry of the document \"trains\", and, when open, its items."
  (let* ((items (nm-board--train-items train)) (must (seq-filter (lambda (i) (alist-get 'must i)) items))
         (landed (seq-count (lambda (i) (equal (alist-get 'state i) "landed")) must))
         (state (alist-get 'state train)) (id (format "%s" (alist-get 'id train))))
    (cons (list :key (concat "train/" id) :depth 1 :kind 'train
                :label (format "%s %s  %s  %d/%d must" (alist-get state nm-board--train-marks "○" nil #'equal)
                               (alist-get 'name train) (or (alist-get 'eta train) "")
                               (if (equal state "released") (length must) landed) (length must)))
          (and (equal state "open")
               (cl-loop for i in items for n from 0
                        collect (list :key (format "train/%s/%d" id n) :depth 2 :kind 'item
                                      :label (alist-get 't i) :type (or (alist-get 'kind i) "")
                                      :latest (or (alist-get 'state i) "")))))))

(defun nm-board--trains ()
  "A divider and the rows of the trains.
They come from the document \"trains\" (the manager's schedule), else a row
per train the task records name, with its counts."
  (if-let* ((trains (nm-get "trains" 'trains)) ((consp trains)))
      (let ((rank (lambda (tr) (or (seq-position (mapcar #'car nm-board--train-marks) (alist-get 'state tr)) 9))))
        (cons (list :key "trains" :depth 0 :kind 'divider :label "TRAINS")
              (mapcan #'nm-board--train-rows
                      (sort (copy-sequence trains) (lambda (a b) (< (funcall rank a) (funcall rank b)))))))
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
                         (nreverse groups)))))))

(defun nm-board--use (window)
  "The plan's use over WINDOW, a percentage: the forecast's, else a session's."
  (or (nm-get "usage" window 'used)
      (let ((u (nm-get (concat "session/" (or (car nm-board-roles) "")) 'usage 'rate_limits window 'utilization)))
        (and (numberp u) (round (if (<= u 1) (* 100 u) u))))))

(defcustom nm-board-peek-lines 4
  "Lines of an agent's last output a peek shows."
  :type 'integer :group 'nm)

(defun nm-board--peek (row)
  "The peek of the agent ROW: its last output, then its last three tools.
Nil unless ROW is an agent whose peek is open (`nm-board-peek')."
  (when (and (eq (plist-get row :kind) 'agent) (alist-get (intern (plist-get row :key))
                                                           (nm-get "ui/peeks")))
    (let* ((id (cdr (plist-get row :target)))
           (mine (seq-filter (lambda (b) (equal (alist-get 'agent b) id))
                             (nm-board--blocks (car (plist-get row :target)))))
           (text (alist-get 'text (car (last (seq-filter (lambda (b) (equal (alist-get 'type b) "text"))
                                                         mine)))))
           (tools (last (seq-filter (lambda (b) (equal (alist-get 'type b) "tool_use")) mine) 3))
           (lines (append (or (last (split-string (string-trim (or text "")) "\n" t)
                                    nm-board-peek-lines)
                              '("(no output yet)"))
                          (mapcar (lambda (b) (concat "⚙ " (nm-board--latest b))) tools))))
      (mapconcat (lambda (l) (concat "  " (truncate-string-to-width l 100 nil nil "…") "\n")) lines ""))))

(defun nm-board-peek ()
  "Open or close the peek under the agent row at point."
  (interactive)
  (let* ((row (nm-board--row-at)) (key (and row (eq (plist-get row :kind) 'agent) (plist-get row :key)))
         (open (nm-get "ui/peeks")))
    (unless key (user-error "No agent on this row"))
    (nm-ui-set "peeks" (if (alist-get (intern key) open) (assq-delete-all (intern key) (copy-sequence open))
                         (cons (cons (intern key) t) open)))))

(defun nm-board--nodes (_arg)
  "The nodes of the board: the usage line, a node per row, then the trains."
  (let ((focus (nm-get "ui/focus")) (narrow (eq (nm-get "ui/shape" 'name) 'narrow)))
    (cons (cons "usage" (list :kind 'usage :five (nm-get "usage" 'five_hour 'used) :seven (nm-board--use 'seven_day)))
          (mapcar (lambda (row)
                    (cons (plist-get row :key)
                          (plist-put (plist-put (plist-put row :narrow narrow) :peek (nm-board--peek row)) :focus
                                     (and (plist-get row :target)
                                          (equal (car (plist-get row :target)) (alist-get 'role focus))
                                          (equal (cdr (plist-get row :target)) (alist-get 'id focus))))))
                  (append (nm-board-rows) (nm-board--trains))))))

(defconst nm-board-optional-columns '(type model age context status latest)
  "The columns of a row that `nm-board-toggle-column' can hide.")

(defcustom nm-board-hidden-columns nil
  "Columns of `nm-board-optional-columns' a board row leaves out."
  :type '(repeat symbol) :group 'nm)

(defun nm-board-toggle-column (column)
  "Show or hide COLUMN of the board's rows; the choice is kept."
  (interactive
   (list (intern (completing-read
                  (format "Toggle column (hidden: %s) "
                          (or (mapconcat #'symbol-name nm-board-hidden-columns " ") "none"))
                  (mapcar #'symbol-name nm-board-optional-columns) nil t))))
  (unless (memq column nm-board-optional-columns) (user-error "No column %s" column))
  (nm-settings-set 'nm-board-hidden-columns
                   (if (memq column nm-board-hidden-columns)
                       (delq column (copy-sequence nm-board-hidden-columns))
                     (cons column nm-board-hidden-columns)))
  (nm-view-render))

(defun nm-board--draw (row _arg)
  "The text of the node ROW: one line, or two in the narrow shape."
  (if (eq (plist-get row :kind) 'usage)
      (propertize (format "%s7d %s%%\n" (if (plist-get row :five) (format "5h %s%% · " (plist-get row :five)) "") (or (plist-get row :seven) "–")) 'face 'nm-time)
    (let* ((cells (nm-board-cells row)) (narrow (plist-get row :narrow))
           (shown (lambda (name i) (and (not (memq name nm-board-hidden-columns)) (nth i cells))))
           (rest (seq-remove #'string-empty-p
                             (delq nil
                                   (mapcar (lambda (c) (funcall shown (car c) (cdr c)))
                                           (if narrow '((status . 8) (model . 2) (age . 3) (context . 4) (latest . 9))
                                             '((type . 1) (model . 2) (age . 3) (status . 8))))))))
      (propertize
       (concat (if (plist-get row :focus) "▶" " ") (nth 0 cells)
               (propertize (cond ((null rest) "")
                                 (narrow (concat "\n   " (string-join rest " · ")))
                                 (t (concat "  " (string-join rest "  "))))
                           'face 'nm-time)
               "\n" (and (plist-get row :peek) (propertize (plist-get row :peek) 'face 'shadow)))
       'face (pcase (plist-get row :state)
               ((or "failed" "lost") 'nm-error) ("queued" 'nm-pending)
               (_ (pcase (plist-get row :kind)
                    ('container 'nm-board-container)
                    ('main `(nm-board-session (:foreground ,(nm-role-colour (plist-get row :label))))))))))))

(defun nm-board-focus (role &optional id)
  "Focus ROLE's session, or its row ID, unless the focus is pinned."
  (if (nm-get "ui/focus" 'pinned) (message "The focus is pinned (P unpins)")
    (nm-ui-set "focus" `((role . ,role) ,@(and id `((id . ,id)))))))

(defun nm-board-pin ()
  "Pin the focus where it is, or unpin it."
  (interactive)
  (let ((focus (nm-get "ui/focus")))
    (nm-ui-set "focus" (if (alist-get 'pinned focus) (assq-delete-all 'pinned (copy-sequence focus))
                         (cons '(pinned . t) (or focus `((role . ,(nm-board-focus-role)))))))))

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
  "Focus the row clicked (EVENT) or at point.
With SHOW, also bring the main region forward where it is a tab."
  (interactive (list last-nonmenu-event t))
  (when (mouse-event-p event) (posn-set-point (event-start event)))
  (let ((row (nm-board--row-at)))
    (when (plist-get row :target)
      (nm-board-focus (car (plist-get row :target)) (cdr (plist-get row :target)))
      (when show (nm-region-show 'main)))))

(defun nm-board-move (n)
  "Move N rows and focus the one reached."
  (interactive "p")
  (forward-line n)
  (nm-board-select))

(nm-defview board
  :reads (lambda (_) (append '(("tasks") ("queue") ("usage") ("trains") ("tracker") ("local-model") ("ui/focus") ("ui/shape") ("ui/peeks") ("role-colours"))
                             (mapcar (lambda (r) (list (concat "session/" r))) nm-board-roles)))
  :nodes #'nm-board--nodes
  :draw #'nm-board--draw
  :keys (define-keymap "RET" #'nm-board-select "<mouse-1>" #'nm-board-select
                       "P" #'nm-board-pin "TAB" #'nm-board-peek
                       "c" #'nm-board-toggle-column
                       "n" (lambda () (interactive) (nm-board-move 1))
                       "p" (lambda () (interactive) (nm-board-move -1)) "g" #'nm-view-render))

(defun nm-board-focus-role ()
  "The role in focus, else the first role, else the manager."
  (or (nm-get "ui/focus" 'role) (car nm-board-roles) "manager"))

(defun nm-board-main-buffer ()
  "The buffer the main region shows.
It is the focused row's detail, else a session's transcript."
  (let ((id (nm-get "ui/focus" 'id)) (role (nm-board-focus-role)))
    (if id (nm-detail-open (concat role "/" id)) (nm-transcript-open role))))

(defun nm-board-start (roles)
  "List ROLES on the board, show it in the work region, follow the focus.
The main region then shows what the focus names and the foot region the
compose box of its role, so a pick on the board is also the recipient."
  (setq nm-board-roles roles)
  (nm-region-default 'work (lambda () (nm-view-open 'board)))
  (nm-region-default 'main #'nm-board-main-buffer)
  (nm-region-default 'foot (lambda () (nm-compose-open (nm-board-focus-role))))
  (nm-subscribe '("ui/focus") (lambda (_) (nm-region-update))))

(nm-api-define "board get" "The board's rows as cells joined by ' | ', at most MAX; REDRAW draws it again."
    ((max int :default 20) (redraw bool))
  (when redraw (dolist (b nm-view--live) (with-current-buffer b (nm-view-render))))
  (string-join (seq-take (split-string (nm-board-text) "\n" t) max) "\n"))

(provide 'nm-board)
;;; nm-board.el ends here
