;;; neomoon-trains.el --- The restart schedule ("trains") on the Work page -*- lexical-binding: t -*-

;; A train is one restart of the user's environment; bugs and features are slotted into trains.
;; The Manager keeps ~/claude/.services/manager/trains.json with `bin/homun-trains'
;; ({"trains": [{"id","name","state","eta","items": [{"t","kind","state","must"}]}]}).
;; The Work page opens with a rail R1 ● → R2 → R3 and one fold line per train: its name, ETA,
;; state and a meter of its must items landed.  The open train takes new items, each
;; with a kind chip and a state chip; the others are one line, opened by click or TAB (the page's
;; folds).  Meters and chips are widgetry widgets, so they take the GPU path where `widgetry-gpu'
;; is on.  A watch on the file's directory redraws this one `neomoon-view' node in place: no timer.
;; `neomoon-trains-line' is the phone's one line, and the API entry `trains get' the data.

;;; Code:

(require 'homun-obsolete)
(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'filenotify)
(require 'neomoon-paths)
(require 'neomoon-store)
(require 'neomoon-view)
(require 'widgetry-meter)
(require 'widgetry-chips)
(require 'widgetry-activity)
(require 'neomoon-clock)
(require 'neomoon-data)

(require 'neomoon-api)
(defvar neomoon-work-buffer)
(defvar neomoon-work--folds)
(defvar neomoon-work-fold-map)
(defvar neomoon-fold-glyph-map)
(declare-function neomoon-work-arrow "neomoon-work")
(declare-function neomoon-work--fold-line "neomoon-work")
(declare-function neomoon-work-flash-if-changed "neomoon-work")
(declare-function neomoon-work--open-p "neomoon-work")

(defvar neomoon-trains-file (neomoon-service-file "manager/trains.json")
  "The restart schedule the Manager writes with `bin/homun-trains'.")

(defcustom neomoon-trains-source 'json
  "Where a train's items come from.
`json': the items of trains.json.  `tasks': the task records
tagged with the train (`neomoon-task set <id> train <t>'), their
state from the record, their plan fields from trains.json's
`plan', keyed by task id.  `bin/neom-trains diff' compares them."
  :type '(choice (const json) (const tasks)) :group 'homun)

(defvar neomoon-trains-records-dir (neomoon-service-file "tasks/records")
  "The task records, one JSON file each, written only by the daemon's task verb.")

(defconst neomoon-trains-task-states
  '(("queued" . "queued") ("running" . "working") ("done" . "landed") ("failed" . "failed")
    ("lost" . "lost"))
  "A task record's state and the item state it shows as.")

(defface neomoon-trains-landed '((t :inherit success)) "Landed items and released trains." :group 'homun)
(defface neomoon-trains-working '((t :inherit font-lock-function-name-face))
  "Working items and the open train." :group 'homun)
(defface neomoon-trains-queued '((t :inherit shadow)) "Queued items and planned trains." :group 'homun)
(defface neomoon-trains-failed '((t :inherit error)) "Failed and gate-failed items." :group 'homun)
(defface neomoon-trains-blocked '((t :inherit warning)) "Blocked items and the closed train." :group 'homun)
(defface neomoon-trains-kind '((t :inherit shadow)) "The quiet kind chip of an item." :group 'homun)

(defconst neomoon-trains-state-looks
  '(("open" "●" neomoon-trains-working) ("closed" "▶" neomoon-trains-blocked)
    ("released" "✓" neomoon-trains-landed) ("planned" "○" neomoon-trains-queued))
  "A train's state, its mark and its face.")

(defconst neomoon-trains-item-faces
  '(("landed" . neomoon-trains-landed) ("working" . neomoon-trains-working)
    ("queued" . neomoon-trains-queued) ("failed" . neomoon-trains-failed)
    ("gate-failed" . neomoon-trains-failed) ("blocked" . neomoon-trains-blocked)
    ("lost" . neomoon-trains-blocked))
  "An item's state and the face of its chip.")

(defun neomoon-trains--plain-state (state)
  "STATE with an old name (boarding, leaving, done) mapped to its plain one."
  (or (cdr (assoc state '(("boarding" . "open") ("leaving" . "closed") ("done" . "released")))) state))

(defun neomoon-trains--stamp (s)
  "The ISO stamp S as a float time, 0.0 when missing or unreadable."
  (or (neomoon-data-iso-time s) 0.0))

(defun neomoon-trains-sort (trains)
  "TRAINS by state (open, closed, planned, released), latest `:updated' first."
  (let ((rank (lambda (tr) (or (seq-position '("open" "closed" "planned" "released")
                                             (plist-get tr :state))
                               2))))
    (sort (copy-sequence trains)
          (lambda (a b)
            (let ((ra (funcall rank a)) (rb (funcall rank b)))
              (if (= ra rb) (> (plist-get a :updated) (plist-get b :updated)) (< ra rb)))))))

(defun neomoon-trains--records ()
  "The task records of `neomoon-trains-records-dir' as plists.
Unreadable ones are left out."
  (when (file-directory-p neomoon-trains-records-dir)
    (delq nil (mapcar (lambda (f)
                        (ignore-errors
                          (with-temp-buffer
                            (insert-file-contents f)
                            (json-parse-string (buffer-string) :object-type 'plist :array-type 'list
                                               :false-object nil :null-object nil))))
                      (directory-files neomoon-trains-records-dir t "\\.json\\'")))))

(defun neomoon-trains--task-items (id plan records)
  "The items of train ID: the RECORDS tagged with it.
Plan fields come from PLAN (trains.json's, by task id), else the
record's own.  Sorted by the plan's order, then id."
  (let ((items (mapcar (lambda (r)
                         (let ((p (or (plist-get plan (intern (concat ":" (plist-get r :id))))
                                      (plist-get r :plan))))
                           (list :t (or (plist-get r :title) (plist-get r :id))
                                 :kind (format "%s" (plist-get r :kind))
                                 :state (or (cdr (assoc (plist-get r :state) neomoon-trains-task-states))
                                            (plist-get r :state))
                                 :must (and (plist-get p :must) t)
                                 :task (plist-get r :id)
                                 :order (or (plist-get p :order) most-positive-fixnum))))
                       (seq-filter (lambda (r) (equal (plist-get r :train) id)) records))))
    (sort items (lambda (a b) (if (= (plist-get a :order) (plist-get b :order))
                                  (string< (plist-get a :task) (plist-get b :task))
                                (< (plist-get a :order) (plist-get b :order)))))))

(defun neomoon-trains-read (&optional file)
  "The trains of FILE as plists; nil when it is missing, `bad' when malformed.
A train is (:id :name :state :eta :items), an item (:t :kind :state :must); with
`neomoon-trains-source' `tasks' the items come from the task records."
  (let ((file (or file neomoon-trains-file)))
    (if (eq neomoon-trains-source 'tasks)
        (and (file-readable-p file) (with-temp-buffer (insert-file-contents file) (neomoon-trains--build)))
      ;; Only the file decides: built again when it changed, shared (never modified) until then
      (neomoon-store-file file #'neomoon-trains--build))))

(defun neomoon-trains--build ()
  "`neomoon-trains-read' of the schedule in this buffer."
  (condition-case nil
      (let* ((data (json-parse-string (buffer-string) :object-type 'plist :array-type 'list
                                      :false-object nil :null-object nil))
             (trains (plist-get data :trains))
             (records (and (eq neomoon-trains-source 'tasks) (neomoon-trains--records))))
        (unless (listp trains) (signal 'wrong-type-argument nil))
        (mapcar (lambda (tr)
                  (list :id (format "%s" (plist-get tr :id))
                        :name (or (plist-get tr :name) "")
                        :state (neomoon-trains--plain-state (or (plist-get tr :state) "planned"))
                        :eta (or (plist-get tr :eta) "")
                        :updated (neomoon-trains--stamp (plist-get tr :updated))
                        :items (if (eq neomoon-trains-source 'tasks)
                                   (neomoon-trains--task-items (format "%s" (plist-get tr :id))
                                                               (plist-get data :plan) records)
                                 (mapcar (lambda (i)
                                           (list :t (or (plist-get i :t) "")
                                                 :kind (or (plist-get i :kind) "")
                                                 :state (or (plist-get i :state) "queued")
                                                 :must (and (plist-get i :must) t)))
                                         (plist-get tr :items)))))
                trains))
    (error 'bad)))

(defun neomoon-trains-meter (train)
  "(LANDED . TOTAL) of the must items of TRAIN; a released train counts all landed."
  (let* ((must (seq-filter (lambda (i) (plist-get i :must)) (plist-get train :items)))
         (n (length must)))
    (if (equal (plist-get train :state) "released") (cons n n)
      (cons (seq-count (lambda (i) (equal (plist-get i :state) "landed")) must) n))))

(defun neomoon-trains--fraction (train)
  (pcase-let ((`(,landed . ,total) (neomoon-trains-meter train)))
    (if (zerop total) 0.0 (/ (float landed) total))))

(defun neomoon-trains-current (trains)
  "The first train of the sorted order that is not released: open, closed, planned."
  (seq-find (lambda (tr) (not (equal (plist-get tr :state) "released")))
            (neomoon-trains-sort trains)))

(defun neomoon-trains-default-open (key)
  "Whether the fold KEY (trains ID) is open unless toggled: the open train."
  (let ((trains (neomoon-trains-read)))
    (and (listp trains)
         (equal (cadr key) (plist-get (neomoon-trains-current trains) :id)))))

;;; Drawing

(defun neomoon-trains--look (state)
  (or (assoc state neomoon-trains-state-looks) (assoc "planned" neomoon-trains-state-looks)))

(defun neomoon-trains--meter (train)
  "Insert the meter of TRAIN and its count, as widgets."
  (pcase-let ((`(,landed . ,total) (neomoon-trains-meter train)))
    (widget-create 'widgetry-meter :read-only t :width 10 :tag "" :value (neomoon-trains--fraction train)
                   :fill-face (if (= landed total) 'widgetry-meter-fill-ok 'widgetry-meter-fill-warn))
    (insert (propertize (format " %d/%d must" landed total) 'face 'shadow))))

(defun neomoon-trains--chip (kind state)
  "Insert an item's pills: its quiet KIND, then its STATE lit in the state's face."
  (widget-create 'widgetry-chips :tag "" :choices (list (intern kind) (intern state))
                 :value (list (intern state)) :read-only t
                 :faces (list (cons (intern kind) 'neomoon-trains-kind)
                              (cons (intern state)
                                    (or (cdr (assoc state neomoon-trains-item-faces))
                                        'neomoon-trains-queued)))))

(defvar neomoon-trains--seen (make-hash-table :test #'equal)
  "Item or train key to the state last drawn, to light what just changed.")

(defun neomoon-trains--flash-if-changed (key state start end)
  "Remember STATE of KEY; if it changed since the last draw, light START..END."
  (neomoon-work-flash-if-changed key state start end neomoon-trains--seen))

(defun neomoon-trains--summary (trains)
  "The states of TRAINS counted: \"1 open · 2 planned\"."
  (string-join
   (delq nil (mapcar (lambda (s)
                       (let ((n (seq-count (lambda (tr) (equal (plist-get tr :state) s)) trains)))
                         (and (> n 0) (format "%d %s" n s))))
                     '("open" "closed" "planned" "released")))
   " · "))

(defun neomoon-trains--rail (trains)
  "The rail of the unreleased TRAINS, sorted: R1 ● → R2 ○, each in its face."
  (setq trains (seq-remove (lambda (tr) (equal (plist-get tr :state) "released"))
                           (neomoon-trains-sort trains)))
  (mapconcat (lambda (tr)
               (let ((look (neomoon-trains--look (plist-get tr :state))))
                 (propertize (format "%s %s" (plist-get tr :id) (nth 1 look))
                             'face (if (equal (plist-get tr :state) "open") (list (nth 2 look) 'bold) (nth 2 look)))))
             trains (propertize "  →  " 'face 'shadow)))

(defun neomoon-trains--train (tr)
  "Insert the fold line of TR, then its items when open."
  (let* ((key (list 'trains (plist-get tr :id)))
         (open (neomoon-work--open-p key nil))
         (look (neomoon-trains--look (plist-get tr :state)))
         (start (point)))
    (insert (neomoon-work-arrow open)
            (propertize (format "%s %s" (plist-get tr :id) (plist-get tr :name))
                        'face (if (equal (plist-get tr :state) "open") '(neomoon-work-heading bold) 'neomoon-work-heading))
            (propertize (format "  %s %s  %s  " (nth 1 look) (plist-get tr :state) (plist-get tr :eta))
                        'face (nth 2 look)))
    (neomoon-trains--meter tr)
    (insert "\n")
    (neomoon-trains--flash-if-changed key (plist-get tr :state) start (1- (point)))
    (add-text-properties start (point) (list 'neomoon-work-fold key 'train (plist-get tr :id)
                                                 'keymap neomoon-work-fold-map))
    ;; The glyph keeps its own keymap: the hold, as on every other fold line.
    (put-text-property start (1+ start) 'keymap neomoon-fold-glyph-map)
    (when open
      (dolist (i (plist-get tr :items))
        (let ((s (point)))
          (insert "    ")
          (neomoon-trains--chip (plist-get i :kind) (plist-get i :state))
          (insert " " (propertize (plist-get i :t)
                                  'face (if (equal (plist-get i :state) "landed") 'shadow 'default))
                  (if (plist-get i :must) "" (propertize "  optional" 'face 'shadow))
                  "\n")
          (neomoon-trains--flash-if-changed (list key (plist-get i :t)) (plist-get i :state) s (1- (point)))
          (put-text-property s (point) 'neomoon-work-in key))))))

(defun neomoon-trains-print (trains)
  "Insert the Trains section for TRAINS (a list, or `bad')."
  (insert (propertize "Trains" 'face 'neomoon-work-heading) "  ")
  (if (eq trains 'bad)
      (insert (propertize "trains.json is not a schedule" 'face 'error) "\n\n")
    (insert (neomoon-trains--rail trains)
            (propertize (concat "   " (neomoon-trains--summary trains)) 'face 'shadow) "\n")
    (let* ((sorted (neomoon-trains-sort trains))
           (released (seq-filter (lambda (tr) (equal (plist-get tr :state) "released")) sorted)))
      (mapc #'neomoon-trains--train
            (seq-remove (lambda (tr) (equal (plist-get tr :state) "released")) sorted))
      (when released
        (let* ((key '(trains "released")) (open (neomoon-work--open-p key nil)))
          (neomoon-work--fold-line key open
                                 (format "released › %s"
                                         (mapconcat (lambda (tr) (plist-get tr :id)) released ", "))
                                 'shadow)
          (when open (mapc #'neomoon-trains--train released)))))
    (insert "\n")))

(defun neomoon-trains--folds ()
  (copy-tree (cl-remove-if-not (lambda (f) (eq (car (car f)) 'trains)) neomoon-work--folds)))

(defun neomoon-trains-node ()
  "The `neomoon-view' node of the section, or nil when there is no schedule."
  (when-let* ((trains (neomoon-trains-read)))
    (list 'trains (list trains (neomoon-trains--folds)) (list 'trains trains))))

;;; Reactive update

(defvar neomoon-trains--watch nil "The file watch on the directory of `neomoon-trains-file'.")

(defvar neomoon-trains-changed-hook nil
  "Functions run after the schedule file changed (the ```live blocks redraw).")

(defun neomoon-trains-update ()
  "Redraw the Trains section of the Work page, and nothing else of it."
  (when-let* ((buf (get-buffer neomoon-work-buffer)))
    (with-current-buffer buf
      (when-let* ((node (neomoon-trains-node)))
        (neomoon-view-update node)))))

(defun neomoon-trains--event (event)
  "A change of the file itself, written or renamed over: redraw."
  (when (cl-some (lambda (f) (and (stringp f) (equal (file-name-nondirectory f)
                                                      (file-name-nondirectory neomoon-trains-file))))
                 (nthcdr 2 event))
    (neomoon-trains-update)
    (run-hooks 'neomoon-trains-changed-hook)))

(defvar neomoon-trains--records-watch nil "The watch on the task records, with the tasks source.")

(defun neomoon-trains--records-event (event)
  "A task record changed: redraw, when the items come from the records."
  (when (and (eq neomoon-trains-source 'tasks)
             (cl-some (lambda (f) (and (stringp f) (string-suffix-p ".json" f))) (nthcdr 2 event)))
    (neomoon-trains-update)
    (run-hooks 'neomoon-trains-changed-hook)))

(defun neomoon-trains-watch ()
  "Watch the schedule's directory, and the records with the tasks source.
Each watch is added once."
  (unless (and neomoon-trains--watch (file-notify-valid-p neomoon-trains--watch))
    (let ((dir (file-name-directory neomoon-trains-file)))
      (when (file-directory-p dir)
        (setq neomoon-trains--watch (file-notify-add-watch dir '(change) #'neomoon-trains--event)))))
  (when (and (eq neomoon-trains-source 'tasks)
             (not (and neomoon-trains--records-watch (file-notify-valid-p neomoon-trains--records-watch)))
             (file-directory-p neomoon-trains-records-dir))
    (setq neomoon-trains--records-watch
          (file-notify-add-watch neomoon-trains-records-dir '(change) #'neomoon-trains--records-event))))

(defun neomoon-trains-unwatch ()
  (when neomoon-trains--watch (file-notify-rm-watch neomoon-trains--watch))
  (when neomoon-trains--records-watch (file-notify-rm-watch neomoon-trains--records-watch))
  (setq neomoon-trains--watch nil neomoon-trains--records-watch nil))

;;; The phone's line

(defvar neomoon-trains--line nil "(TRAINS . LINE): `neomoon-trains-line' for that schedule.")

(defun neomoon-trains-line ()
  "One line for the phone: the open train, its meter and ETA, or nil.
Built again only for another schedule object (`neomoon-trains-read' shares one
while the file is unchanged)."
  (when-let* ((trains (neomoon-trains-read))
              ((listp trains)))
    (neomoon-memo neomoon-trains--line trains
      (when-let* ((tr (neomoon-trains-current trains)))
        (pcase-let ((`(,landed . ,total) (neomoon-trains-meter tr)))
          (format "%s %s %s %d/%d · %s" (plist-get tr :id) (plist-get tr :name)
                  (widgetry-meter-string (neomoon-trains--fraction tr) 6)
                  landed total (plist-get tr :eta)))))))

;;; API

(defun neomoon-trains-json ()
  "The schedule as JSON: each train with its meter, items as written."
  (let ((trains (neomoon-trains-read)))
    (cond ((null trains) "{\"trains\":[]}")
          ((eq trains 'bad) (error "trains.json is not a schedule"))
          (t (json-serialize
              (list :trains
                    (vconcat
                     (mapcar (lambda (tr)
                               (pcase-let ((`(,landed . ,total) (neomoon-trains-meter tr)))
                                 (list :id (plist-get tr :id) :name (plist-get tr :name)
                                       :state (plist-get tr :state) :eta (plist-get tr :eta)
                                       :landed landed :must total
                                       :current (if (eq tr (neomoon-trains-current trains)) t :false)
                                       :items (vconcat
                                               (mapcar (lambda (i)
                                                         (list :t (plist-get i :t) :kind (plist-get i :kind)
                                                               :state (plist-get i :state)
                                                               :must (if (plist-get i :must) t :false)))
                                                       (plist-get tr :items))))))
                             trains)))
              :false-object :false)))))

(neomoon-api-define "trains get" "The restart schedule (trains) as JSON: each train with its state, ETA, must items landed of total, and its items (text, kind, state, must). The manager changes it with bin/homun-trains."
    ()
  (neomoon-trains-json))

;;; Hook points (see neomoon-app-trains.el)

(defun neomoon-trains-work-print (data)
  "Print the Trains section when DATA is its node's; non-nil then."
  (when (eq (car data) 'trains) (neomoon-trains-print (cadr data)) t))

(defun neomoon-trains-work-open (key)
  "Whether the Work fold KEY is open unless toggled, for a trains key."
  (when (eq (car key) 'trains) (neomoon-trains-default-open key)))

(defun neomoon-trains-glance ()
  "The glance field of the open train's line."
  (list :trains (or (ignore-errors (neomoon-trains-line)) :null)))

(defun neomoon-trains-foot-file () "The file the foot watches for the trains segment." neomoon-trains-file)

;;; The ```live trains block of the transcript

(defvar claude-transcript-blocks--marks)
(declare-function claude-transcript-blocks--text "claude-transcript-blocks")
(declare-function claude-transcript-blocks--live-mark "claude-transcript-blocks")
(declare-function claude-transcript-blocks-live-redraw "claude-transcript-blocks")

(defconst neomoon-trains--live-states
  '(("landed" . done) ("working" . run) ("queued" . queued) ("failed" . failed)
    ("gate-failed" . failed) ("blocked" . queued))
  "A train item's state and the status state it is drawn as.")

(defun neomoon-trains--live-drawn (id)
  "The train ID as one drawn string, from the readable trains file."
  (let* ((trains (neomoon-trains-read))
         (tr (and (listp trains)
                  (seq-find (lambda (tr) (equal (plist-get tr :id) id)) trains))))
    (if (null tr)
        (claude-transcript-blocks--text "  " (cons (format "train %s: no schedule" id) 'shadow) "\n")
      (pcase-let ((`(,landed . ,total) (neomoon-trains-meter tr)))
        (apply #'claude-transcript-blocks--text
               "  " (cons (plist-get tr :name) 'bold) "  "
               (format "%s %d/%d\n"
                       (widgetry-meter-string (if (zerop total) 0.0 (/ (float landed) total)) 6)
                       landed total)
               (mapcar (lambda (i)
                         (pcase-let ((`(,mark ,face)
                                      (cdr (assq (or (cdr (assoc (plist-get i :state)
                                                                 neomoon-trains--live-states))
                                                     'queued)
                                                 claude-transcript-blocks--marks))))
                           (claude-transcript-blocks--text
                            "    " (cons mark face) " " (plist-get i :t) "\n")))
                       (plist-get tr :items)))))))

(defun neomoon-trains-live-text (spec)
  "The drawn text of the live SPEC (trains ID), or nil for another source."
  (pcase spec
    (`(trains ,(and id (pred stringp)))
     (if (not (file-readable-p neomoon-trains-file))
         (claude-transcript-blocks--text
          "  " (cons (format "live: trains %s (not available here)" id) 'shadow) "\n")
       (claude-transcript-blocks--live-mark (neomoon-trains--live-drawn id) neomoon-trains-file)))))

(defun neomoon-trains-live-start (spec)
  "Redraw the live trains blocks when the schedule changes."
  (when (eq (car spec) 'trains)
    (add-hook 'neomoon-trains-changed-hook #'claude-transcript-blocks-live-redraw)
    (neomoon-trains-watch)))

(provide 'neomoon-trains)
;;; neomoon-trains.el ends here
