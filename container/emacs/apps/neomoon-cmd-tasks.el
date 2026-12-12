;;; neomoon-cmd-tasks.el --- Running `neom cmd' tasks: title, step, progress, note, result -*- lexical-binding: t -*-

;; A `neom cmd' script writes its task record (kind cmd) through the cmd API
;; (container/cmd/neomoon-cmd.nu|sh); every write is a `task.start', `task.update' or
;; `task.end' event on the bus with the whole record as its data.  This file keeps the cmd
;; records in memory: read once from `neomoon-cmd-tasks-records-dir' when it starts, then
;; changed only by those events (no polling).  `neomoon-cmd-tasks' lists what to show:
;; the running ones and those that ended less than `neomoon-cmd-tasks-linger' seconds ago,
;; whose result dims after `neomoon-cmd-tasks-fade'.  One timer, armed only while something
;; is shown, fires at the next of those moments.  Views redraw from
;; `neomoon-cmd-tasks-changed-hook' (the board, the phone's glance, the detail).
;;
;; Views: rows under their container on the board (claude-board.el), the COMMANDS section of
;; the phone's Work tab (claude-phone.el, from the glance's :cmds), and the detail
;; (`neomoon-cmd-tasks-detail-open', RET on a row; `neomoon-cmd-tasks-detail-insert' draws it
;; on both).  The views take the glance form of a record (`neomoon-cmd-tasks-glance'), so the
;; phone draws the same thing from the glance alone.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-clock)
(require 'neomoon-events)

(defvar neomoon-label-state)
(defvar neomoon-board-tree-containers)
(declare-function neomoon-layout-detail-open "neomoon-layout")
(declare-function widgetry-scene-backend-for "widgetry-scene")
(declare-function widgetry-scene-parse "widgetry-scene")
(declare-function widgetry-scene-insert "widgetry-scene")
(declare-function claude-transcript-blocks-progress-scene-form "claude-transcript-blocks")

(defgroup neomoon-cmd-tasks nil "Running `neom cmd' tasks." :group 'neomoon)

(defvar neomoon-cmd-tasks-records-dir (neomoon-service-file "tasks/records")
  "The task records, one JSON file each.")

(defcustom neomoon-cmd-tasks-linger 600
  "Seconds an ended cmd task stays shown." :type 'integer :group 'neomoon-cmd-tasks)

(defcustom neomoon-cmd-tasks-fade 60
  "Seconds an ended cmd task's result shows at full strength; then it dims."
  :type 'integer :group 'neomoon-cmd-tasks)

(defvar neomoon-cmd-tasks-changed-hook nil
  "Run, without arguments, after the shown cmd tasks changed.")

(defface neomoon-cmd-tasks-faded '((t :inherit shadow))
  "An ended cmd task after `neomoon-cmd-tasks-fade'." :group 'neomoon-cmd-tasks)

(defvar neomoon-cmd-tasks--records (make-hash-table :test #'equal)
  "The cmd task records by id, as plists.")
(defvar neomoon-cmd-tasks--live nil "Non-nil while the event log keeps the records fresh.")

;;; The records

(defun neomoon-cmd-tasks--parse (text)
  (json-parse-string text :object-type 'plist :array-type 'list :false-object nil :null-object nil))

(defun neomoon-cmd-tasks--read-dir ()
  "The cmd records of `neomoon-cmd-tasks-records-dir'; unreadable ones left out."
  (when (file-directory-p neomoon-cmd-tasks-records-dir)
    (seq-filter (lambda (r) (equal (plist-get r :kind) "cmd"))
                (delq nil (mapcar (lambda (f)
                                    (ignore-errors
                                      (with-temp-buffer
                                        (insert-file-contents f)
                                        (neomoon-cmd-tasks--parse (buffer-string)))))
                                  (directory-files neomoon-cmd-tasks-records-dir t "\\.json\\'"))))))

(defvar neomoon-cmd-tasks--stamp nil
  "The (dir . modification times) the records were last read at.")

(defun neomoon-cmd-tasks--expired-p (r now)
  "Non-nil when R ended at least `neomoon-cmd-tasks-linger' seconds before NOW."
  (let ((ended (neomoon-cmd-tasks--ended r)))
    (and ended (>= (- now ended) neomoon-cmd-tasks-linger))))

(defun neomoon-cmd-tasks--prune (now)
  "Drop the records that expired at NOW."
  (maphash (lambda (id r) (when (neomoon-cmd-tasks--expired-p r now)
                            (remhash id neomoon-cmd-tasks--records)))
           neomoon-cmd-tasks--records))

(defun neomoon-cmd-tasks--dir-stamp ()
  "The records directory with the modification times of it and its files."
  (when (file-directory-p neomoon-cmd-tasks-records-dir)
    (cons neomoon-cmd-tasks-records-dir
          (cons (file-attribute-modification-time (file-attributes neomoon-cmd-tasks-records-dir))
                (mapcar (lambda (a) (cons (car a) (file-attribute-modification-time (cdr a))))
                        (directory-files-and-attributes neomoon-cmd-tasks-records-dir nil "\\.json\\'"))))))

(defun neomoon-cmd-tasks--load (&optional now)
  "Fill the records from the directory, those that expired at NOW left out.
A directory whose times did not change since the last read is not read again."
  (let ((stamp (neomoon-cmd-tasks--dir-stamp)))
    (unless (and stamp (equal stamp neomoon-cmd-tasks--stamp))
      (setq neomoon-cmd-tasks--stamp stamp)
      (clrhash neomoon-cmd-tasks--records)
      (dolist (r (neomoon-cmd-tasks--read-dir))
        (puthash (plist-get r :id) r neomoon-cmd-tasks--records))))
  (when now (neomoon-cmd-tasks--prune now)))

(defun neomoon-cmd-tasks-ingest (event)
  "Take EVENT when it is a `task.*' event of a cmd task: keep its record.
An event older than the kept record (by seq) changes nothing, so a repeat is
harmless."
  (when-let* (((equal (plist-get event :src) "task"))
              (record (plist-get event :data))
              ((equal (plist-get record :kind) "cmd"))
              ((not (neomoon-cmd-tasks--expired-p record (float-time))))
              (id (plist-get record :id)))
    (let* ((old (gethash id neomoon-cmd-tasks--records))
           (seq (plist-get event :seq)))
      (unless (and old seq (plist-get old :seq) (< seq (plist-get old :seq)))
        (puthash id (plist-put (copy-sequence record) :seq seq) neomoon-cmd-tasks--records)
        (neomoon-cmd-tasks--changed)))))

(defun neomoon-cmd-tasks--changed ()
  "Run the change hook shortly, once however many events come."
  (neomoon-sched-after-idle 0 #'neomoon-cmd-tasks--fire 'cmd-tasks-changed
                            :wait 0.2))

(defun neomoon-cmd-tasks--fire ()
  "Arm the next fade and run the change hook."
  (neomoon-cmd-tasks--arm)
  (run-hooks 'neomoon-cmd-tasks-changed-hook))

(defun neomoon-cmd-tasks-start ()
  "Read the records once and follow the event log; non-nil when it follows it."
  (unless neomoon-cmd-tasks--live
    (neomoon-cmd-tasks--load)
    (setq neomoon-cmd-tasks--live
          (and (neomoon-events-subscribe 'neomoon-cmd-tasks #'neomoon-cmd-tasks-ingest) t))
    (neomoon-cmd-tasks--arm))
  neomoon-cmd-tasks--live)

;;; What is shown

(defun neomoon-cmd-tasks--ended (r)
  "When R ended (epoch seconds), or nil while it runs or waits."
  (and (member (plist-get r :state) '("done" "failed" "lost"))
       (or (plist-get r :ended) (plist-get r :updated))))

(defun neomoon-cmd-tasks (&optional now)
  "The cmd records to show at NOW, the oldest first: running or queued, or ended
less than `neomoon-cmd-tasks-linger' seconds ago.  Without the event log the
directory is read again."
  (let ((now (or now (float-time))))
    (if neomoon-cmd-tasks--live
        (neomoon-cmd-tasks--prune now)
      (neomoon-cmd-tasks--load now))
    (sort (seq-filter (lambda (r) (let ((ended (neomoon-cmd-tasks--ended r)))
                                    (or (null ended) (< (- now ended) neomoon-cmd-tasks-linger))))
                      (hash-table-values neomoon-cmd-tasks--records))
          (lambda (a b) (< (or (plist-get a :started) 0) (or (plist-get b :started) 0))))))

(defun neomoon-cmd-tasks--next-moment (now)
  "Seconds from NOW to the next fade or expiry of a shown record, or nil."
  (let (next)
    (dolist (r (neomoon-cmd-tasks now))
      (when-let* ((ended (neomoon-cmd-tasks--ended r)))
        (dolist (at (list (+ ended neomoon-cmd-tasks-fade) (+ ended neomoon-cmd-tasks-linger)))
          (when (> at now) (setq next (min (or next at) at))))))
    (and next (- next now))))

(defun neomoon-cmd-tasks--arm ()
  "Arm the one timer for the next fade or expiry; none when nothing ended is shown."
  (neomoon-sched-cancel 'cmd-tasks-fade)
  (when-let* ((in (neomoon-cmd-tasks--next-moment (float-time))))
    (neomoon-sched-after-idle 0 #'neomoon-cmd-tasks--fire 'cmd-tasks-fade
                              :wait (+ in 0.5))))

(defun neomoon-cmd-tasks-result (r)
  "The state of R as shown: running, queued, done, failed, cancelled or lost."
  (let ((state (plist-get r :state)))
    (if (and (equal state "failed") (plist-get (plist-get r :result) :cancelled))
        "cancelled"
      (or state "running"))))

(defun neomoon-cmd-tasks--container (r)
  "The board container of the record R: its role's, else the place's name."
  (let ((place (or (plist-get r :where) "other")))
    (or (alist-get (intern place) (bound-and-true-p neomoon-board-tree-containers)) place)))

(defun neomoon-cmd-tasks-glance (r &optional now)
  "The record R as views take it, at NOW: a plist of plain values that the
phone's glance carries as JSON (nil fields as :null)."
  (let* ((now (or now (float-time)))
         (p (plist-get r :progress)) (result (plist-get r :result))
         (ended (neomoon-cmd-tasks--ended r))
         (message (or (and (stringp result) result) (plist-get result :message)
                      (and (plist-get r :lost) (format "lost (%s)" (plist-get r :lost))))))
    (list :id (plist-get r :id) :title (or (plist-get r :title) (plist-get r :id))
          :state (neomoon-cmd-tasks-result r)
          :current (or (plist-get p :current) :null) :note (or (plist-get r :note) :null)
          :done (or (plist-get p :done) :null) :total (or (plist-get p :total) :null)
          :eta (or (plist-get p :eta_s) :null)
          :message (or message :null) :step (or (plist-get result :step) :null)
          :log (or (plist-get r :log) :null)
          :where (neomoon-cmd-tasks--container r)
          :started (or (plist-get r :started) :null) :ended (or ended :null)
          :faded (if (and ended (>= (- now ended) neomoon-cmd-tasks-fade)) t :false))))

;;; Drawing, shared by the board, the phone and the detail
;; A glance plist G (`neomoon-cmd-tasks-glance'): :null and :false are nil here.

(defun neomoon-cmd-tasks--get (g key)
  (let ((v (plist-get g key))) (unless (memq v '(:null :false)) v)))

(defconst neomoon-cmd-tasks--looks
  '(("running" "●" widgetry-status-pending) ("queued" "◌" shadow)
    ("done" "✓" widgetry-status-done) ("failed" "✗" widgetry-status-failed)
    ("cancelled" "■" widgetry-status-stopped) ("lost" "?" widgetry-status-stopped))
  "A state's glyph and face.")

(defun neomoon-cmd-tasks-glyph (g)
  "The glyph of G's state in its face; dim once faded."
  (let ((look (or (cdr (assoc (plist-get g :state) neomoon-cmd-tasks--looks)) '("●" shadow))))
    (propertize (car look) 'face (if (neomoon-cmd-tasks--get g :faded) 'neomoon-cmd-tasks-faded (cadr look))
                'help-echo (plist-get g :state))))

(defun neomoon-cmd-tasks-ended-p (g)
  (member (plist-get g :state) '("done" "failed" "cancelled" "lost")))

(defun neomoon-cmd-tasks-fraction (g)
  "G's progress as a number from 0 to 1, or nil without one."
  (let ((done (neomoon-cmd-tasks--get g :done)) (total (neomoon-cmd-tasks--get g :total)))
    (and (numberp done) (numberp total) (> total 0) (max 0.0 (min 1.0 (/ (float done) total))))))

(defun neomoon-cmd-tasks-count (g)
  "G's progress as \"2/5\" (\"50%\" on a scale of 100), or nil."
  (when (neomoon-cmd-tasks-fraction g)
    (let ((done (plist-get g :done)) (total (plist-get g :total)))
      (if (= total 100) (format "%d%%" done) (format "%d/%d" done total)))))

(defun neomoon-cmd-tasks-bar (g width)
  "G's progress as a text bar WIDTH cells wide and its count, or \"\".
Without a total but with steps done, a running G gets an indeterminate bar:
a block that moves one cell per step (no timer redraws the board)."
  (let ((f (neomoon-cmd-tasks-fraction g)) (done (neomoon-cmd-tasks--get g :done)))
    (cond
     (f (let ((n (round (* f width))))
          (concat (propertize (make-string n ?█) 'face (if (neomoon-cmd-tasks-ended-p g) 'shadow 'success))
                  (propertize (make-string (- width n) ?░) 'face 'shadow)
                  " " (neomoon-cmd-tasks-count g))))
     ((and (numberp done) (not (neomoon-cmd-tasks-ended-p g)) (> width 3))
      (let ((at (mod done (- width 2))))
        (concat (propertize (make-string at ?░) 'face 'shadow)
                (propertize "███" 'face 'success)
                (propertize (make-string (- width 3 at) ?░) 'face 'shadow)
                (format " %d" done))))
     (t ""))))

(defun neomoon-cmd-tasks-step (g)
  "What G does now (its step, else its note), or how it ended (its message)."
  (if (neomoon-cmd-tasks-ended-p g)
      (string-join (delq nil (list (plist-get g :state) (neomoon-cmd-tasks--get g :message))) ": ")
    (or (neomoon-cmd-tasks--get g :current) (neomoon-cmd-tasks--get g :note) "")))

(defun neomoon-cmd-tasks-line (g)
  "G on one line: title, step or result, and the note when it is not the step."
  (let* ((step (neomoon-cmd-tasks-step g))
         (note (neomoon-cmd-tasks--get g :note))
         (text (string-join (seq-remove #'string-empty-p
                                        (list (plist-get g :title) step
                                              (if (or (null note) (equal note step) (neomoon-cmd-tasks-ended-p g))
                                                  "" (propertize note 'face 'shadow))
                                              (if-let* ((eta (neomoon-cmd-tasks--get g :eta))
                                                        ((not (neomoon-cmd-tasks-ended-p g))))
                                                  (propertize (format "eta %d:%02d" (/ eta 60) (% eta 60)) 'face 'shadow)
                                                "")))
                            " · ")))
    (if (neomoon-cmd-tasks--get g :faded) (propertize text 'face 'neomoon-cmd-tasks-faded) text)))

(defun neomoon-cmd-tasks--insert-bar (g width)
  "Insert G's progress bar, WIDTH cells: a scene bar in Neomacs, text elsewhere."
  (when-let* ((f (neomoon-cmd-tasks-fraction g)))
    (if-let* (((and (require 'widgetry-scene nil t) (require 'claude-transcript-blocks nil t)
                    (eq (widgetry-scene-backend-for) 'gpu)))
              (nodes (ignore-errors
                       (widgetry-scene-parse
                        (claude-transcript-blocks-progress-scene-form
                         (list (list (or (neomoon-cmd-tasks-count g) "") (plist-get g :done) (plist-get g :total)
                                     (if (neomoon-cmd-tasks-ended-p g) 'done 'doing))))))))
        (widgetry-scene-insert nodes "  ")
      (ignore f)
      (insert "  " (neomoon-cmd-tasks-bar g width) "\n"))))

(defun neomoon-cmd-tasks-detail-insert (g &optional width now)
  "Insert the detail of G, WIDTH columns wide, at NOW: title and state, the bar,
step, note, result, where it ran, its times and its log."
  (let ((width (or width 40)) (now (or now (float-time))))
    (insert (neomoon-cmd-tasks-glyph g) " " (propertize (plist-get g :title) 'face 'bold) "\n")
    (insert "  " (propertize (plist-get g :state) 'face 'shadow) "\n")
    (neomoon-cmd-tasks--insert-bar g (max 10 (min 30 (- width 12))))
    (cl-flet ((field (label value)
                (when (and value (not (equal value "")))
                  (insert "  " (propertize (format "%-8s" label) 'face 'shadow) (format "%s" value) "\n"))))
      (unless (neomoon-cmd-tasks-ended-p g) (field "step" (neomoon-cmd-tasks--get g :current)))
      (field "note" (neomoon-cmd-tasks--get g :note))
      (when (neomoon-cmd-tasks-ended-p g)
        (field "result" (or (neomoon-cmd-tasks--get g :message) (plist-get g :state)))
        (field "in step" (neomoon-cmd-tasks--get g :step)))
      (field "where" (plist-get g :where))
      (when-let* ((started (neomoon-cmd-tasks--get g :started)))
        (field "took" (neomoon-work-duration (round (- (or (neomoon-cmd-tasks--get g :ended) now) started)))))
      (field "log" (neomoon-cmd-tasks--get g :log))
      (field "id" (plist-get g :id)))))

;;; The detail (desktop)

(defconst neomoon-cmd-tasks-detail-buffer "*neomoon: cmd task*")

(defvar-local neomoon-cmd-tasks--detail-id nil "The id of the task the detail shows.")

(defvar-keymap neomoon-cmd-task-mode-map
  :parent special-mode-map
  "g" #'neomoon-cmd-tasks-detail-redraw
  "l" #'neomoon-cmd-tasks-detail-log)

(define-derived-mode neomoon-cmd-task-mode special-mode "Cmd task"
  "The detail of one `neom cmd' task: its progress, note and result.
\\{neomoon-cmd-task-mode-map}"
  (setq-local revert-buffer-function (lambda (&rest _) (neomoon-cmd-tasks-detail-redraw))))

(defun neomoon-cmd-tasks-detail-redraw ()
  "Draw the detail again from the kept record; point stays."
  (interactive)
  (when-let* ((buffer (get-buffer neomoon-cmd-tasks-detail-buffer)))
    (with-current-buffer buffer
      (let* ((inhibit-read-only t) (pos (point))
             (r (gethash neomoon-cmd-tasks--detail-id neomoon-cmd-tasks--records))
             (g (and r (neomoon-cmd-tasks-glance r))))
        (erase-buffer)
        (if g (neomoon-cmd-tasks-detail-insert g (window-width (get-buffer-window buffer t)))
          (insert (propertize (format "No task %s." neomoon-cmd-tasks--detail-id) 'face 'shadow) "\n"))
        (setq-local neomoon-label-state (if g (plist-get g :state) "gone"))
        (goto-char (min pos (point-max)))))))

(defun neomoon-cmd-tasks--detail-changed ()
  "Redraw the detail on a change, only while it is on screen."
  (when-let* ((buffer (get-buffer neomoon-cmd-tasks-detail-buffer))
              ((get-buffer-window buffer t)))
    (neomoon-cmd-tasks-detail-redraw)))

(add-hook 'neomoon-cmd-tasks-changed-hook #'neomoon-cmd-tasks--detail-changed)

(defun neomoon-cmd-tasks-detail-log ()
  "Open the log of the task the detail shows."
  (interactive)
  (let* ((r (gethash neomoon-cmd-tasks--detail-id neomoon-cmd-tasks--records))
         (log (plist-get r :log)))
    (if (and log (file-readable-p log)) (find-file-other-window log) (user-error "No log for this task"))))

;;;###autoload
(defun neomoon-cmd-tasks-detail-open (id)
  "Show the detail of the cmd task ID."
  (interactive (list (completing-read "Task: " (hash-table-keys neomoon-cmd-tasks--records) nil t)))
  (let ((buffer (get-buffer-create neomoon-cmd-tasks-detail-buffer)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'neomoon-cmd-task-mode) (neomoon-cmd-task-mode))
      (setq neomoon-cmd-tasks--detail-id id))
    (neomoon-cmd-tasks-detail-redraw)
    (if (fboundp 'neomoon-layout-detail-open) (neomoon-layout-detail-open buffer) (pop-to-buffer buffer))))

;;; The board's rows and cells (see neomoon-app-cmd-tasks.el)

(defun neomoon-cmd-tasks-board-rows ()
  "The `neom cmd' tasks to show, as rows under the container that ran them;
:cmd is the record's glance form."
  (let ((now (float-time)))
    (mapcar (lambda (r)
              (let ((g (neomoon-cmd-tasks-glance r now)))
                (list :kind 'cmd :id (plist-get r :id) :desc (plist-get g :title)
                      :running (and (member (plist-get g :state) '("running" "queued")) t)
                      :started (plist-get r :started) :container (plist-get g :where) :cmd g)))
            (neomoon-cmd-tasks now))))

(defun neomoon-cmd-tasks-board-status-cell (task)
  "The status cell of the cmd row TASK: its glyph and, once ended, its result word,
dimmed after the fade."
  (when-let* ((g (plist-get task :cmd)))
    (let ((label (if (neomoon-cmd-tasks-ended-p g) (plist-get g :state) "cmd")))
      (propertize (concat (neomoon-cmd-tasks-glyph g) " "
                          (if (neomoon-cmd-tasks--get g :faded)
                              (propertize label 'face 'neomoon-cmd-tasks-faded)
                            label))
                  'claude-board-narrow (concat (neomoon-cmd-tasks-glyph g) " "
                                               (truncate-string-to-width label 4))))))

(defun neomoon-cmd-tasks-board-desc (task)
  "The description cell of the cmd row TASK."
  (neomoon-cmd-tasks-line (plist-get task :cmd)))

(defun neomoon-cmd-tasks-board-activity (task width)
  "The activity cell of the cmd row TASK: its progress bar, WIDTH cells wide."
  (neomoon-cmd-tasks-bar (plist-get task :cmd) width))

(defun neomoon-cmd-tasks-board-tooltip (task)
  "The tooltip of the cmd row TASK: its note and message."
  (let ((g (plist-get task :cmd)))
    (string-join (delq nil (list (neomoon-cmd-tasks--get g :note)
                                 (neomoon-cmd-tasks--get g :message)))
                 "\n")))

(defun neomoon-cmd-tasks-board-detail (task)
  "Open the detail of the cmd row TASK."
  (neomoon-cmd-tasks-detail-open (plist-get task :id)))

(defun neomoon-cmd-tasks-watch (callback)
  "Start the records and call CALLBACK when a task changes."
  (neomoon-cmd-tasks-start)
  (add-hook 'neomoon-cmd-tasks-changed-hook callback))

(defun neomoon-cmd-tasks-glance-field ()
  "The glance field of the tasks to show on the phone."
  (list :cmds (vconcat (let ((now (float-time)))
                         (mapcar (lambda (r) (neomoon-cmd-tasks-glance r now))
                                 (seq-take (ignore-errors (neomoon-cmd-tasks now)) 8))))))

;;; The phone's Work tab and detail view

(defvar claude-phone-cmd nil "The id of the cmd task the `cmd' view shows.")
(defvar claude-phone-glance)
(declare-function claude-phone--section "claude-phone")
(declare-function claude-phone--row "claude-phone")
(declare-function claude-phone--view "claude-phone")
(declare-function neomoon-button "neomoon-button")

(defun neomoon-cmd-tasks-phone-section (glance)
  "The COMMANDS of GLANCE: each running or recently ended `neom cmd' task, its
title, its step or result with the progress bar, and its note; a tap opens it."
  (when-let* ((cmds (append (plist-get glance :cmds) nil)))
    (claude-phone--section "COMMANDS"
                           (format "%d running" (seq-count (lambda (g) (not (neomoon-cmd-tasks-ended-p g))) cmds)))
    (dolist (g cmds)
      (let* ((width (max 10 (- (window-width) 6)))
             (bar (neomoon-cmd-tasks-bar g 10))
             (note (neomoon-cmd-tasks--get g :note))
             (step (neomoon-cmd-tasks-step g))
             (sub (string-join
                   (seq-remove #'string-empty-p
                               (list (truncate-string-to-width
                                      (string-join (seq-remove #'string-empty-p (list step bar)) "  ") width nil nil "…")
                                     (if (and note (not (equal note step)) (not (neomoon-cmd-tasks-ended-p g)))
                                         (truncate-string-to-width note width nil nil "…")
                                       "")))
                   "\n    "))
             (id (plist-get g :id)))
        (claude-phone--row (neomoon-cmd-tasks-glyph g) (get-text-property 0 'face (neomoon-cmd-tasks-glyph g))
                           (plist-get g :title) sub
                           (lambda () (setq claude-phone-cmd id) (claude-phone--view 'cmd)))))))

(defun neomoon-cmd-tasks-phone-view (view glance)
  "The `cmd' VIEW: the detail of task `claude-phone-cmd' in GLANCE, after Back.
Non-nil when VIEW is it."
  (when (eq view 'cmd)
    (insert (neomoon-button "Back" 'secondary (lambda () (claude-phone--view 'work)) t) "\n\n")
    (if-let* ((g (seq-find (lambda (g) (equal (plist-get g :id) claude-phone-cmd))
                           (append (plist-get glance :cmds) nil))))
        (neomoon-cmd-tasks-detail-insert g (window-width))
      (insert (propertize "This command is no longer shown." 'face 'shadow) "\n"))
    t))

(provide 'neomoon-cmd-tasks)
;;; neomoon-cmd-tasks.el ends here
