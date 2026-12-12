;;; neomoon-work-activity.el --- The Work page's Activity log box -*- lexical-binding: t -*-

;; The live tool-call feed of all activity, drawn as the shared log box: the main session and
;; every running agent merged, newest first, each row tagged with its source.  A toggle in the
;; box header (`neomoon-work-activity-follow-selected', off by default) shows instead the agent the
;; board selected (the main session when none is).  Self-contained: `neomoon-work-activity-node' is one `neomoon-view'
;; node of key `activity' and `neomoon-work-activity-print' its printer; the page adds the node
;; at one call site.  The feed's own buffer (`neomoon-activity.el') follows the selection and
;; reads the transcript; each of its draws runs `neomoon-work-activity-update', which redraws
;; only this node in the page (no full redraw per event).

;;; Code:

(require 'cl-lib)
(require 'neomoon-log-box)
(require 'neomoon-button)
(require 'neomoon-view)
(require 'neomoon-activity)

(defvar neomoon-work-buffer)
(declare-function claude-board--tasks "claude-board")

(defcustom neomoon-work-activity-rows 8
  "Tool calls the Activity box shows; earlier ones are behind a fold."
  :type 'integer :group 'neomoon-activity)

(defcustom neomoon-work-activity-follow-selected nil
  "Non-nil: the Activity box follows the agent the board selected.  Nil (the
default): it merges the manager and every running agent, newest first."
  :type 'boolean :group 'neomoon-activity)

(defvar neomoon-work-activity--feeds (make-hash-table :test #'equal)
  "The merged box's sources by transcript file: (:name :state :offset :watch).")

(defvar claude-board--data)
(defvar neomoon-work-activity--tasks nil "(TIME . TASKS) of the last read of the board's tasks.")

(defun neomoon-work-activity--board-tasks ()
  "The board's tasks.  While no board follows the events they are read from files
(40 ms), so a read of the last two seconds answers."
  (require 'claude-board)
  (if (and (bound-and-true-p claude-board--data-live) claude-board--data)
      (claude-board--tasks)
    (unless (and neomoon-work-activity--tasks (< (- (float-time) (car neomoon-work-activity--tasks)) 2))
      (setq neomoon-work-activity--tasks (cons (float-time) (claude-board--tasks))))
    (cdr neomoon-work-activity--tasks)))

(defun neomoon-work-activity--targets ()
  "What the merged box reads: the main session, every board task with a transcript."
  (let ((main (neomoon-activity--main-target)))
    (cons main
          (delq nil (mapcar (lambda (task)
                              (when-let* ((tg (neomoon-activity--task-target task)) ((plist-get tg :file))
                                          ((not (equal (plist-get tg :file) (plist-get main :file)))))
                                tg))
                            (ignore-errors (neomoon-work-activity--board-tasks)))))))

(defun neomoon-work-activity--drop (file)
  (when-let* ((feed (gethash file neomoon-work-activity--feeds)))
    (when-let* ((w (plist-get feed :watch))) (ignore-errors (file-notify-rm-watch w)))
    (remhash file neomoon-work-activity--feeds)))

(defun neomoon-work-activity-stop ()
  "Forget the merged box's sources and their watches."
  (dolist (file (hash-table-keys neomoon-work-activity--feeds)) (neomoon-work-activity--drop file)))

(defun neomoon-work-activity--sync ()
  "Make the sources the current targets and read what each gained.  The entries of
all, newest first, each a copy tagged with :source."
  (let ((targets (seq-filter (lambda (tg) (and (plist-get tg :file) (file-readable-p (plist-get tg :file))))
                             (neomoon-work-activity--targets)))
        rows (n 0))
    (dolist (file (hash-table-keys neomoon-work-activity--feeds))
      (unless (seq-find (lambda (tg) (equal (plist-get tg :file) file)) targets)
        (neomoon-work-activity--drop file)))
    (dolist (tg targets)
      (let* ((file (plist-get tg :file))
             (feed (or (gethash file neomoon-work-activity--feeds)
                       (puthash file (list :state (neomoon-activity-state) :offset 0
                                           :watch (ignore-errors
                                                    (file-notify-add-watch
                                                     ;; a streaming agent appends many times a second: one draw per burst
                                                     file '(change) (lambda (_) (neomoon-sched-after-idle 0.1 #'neomoon-work-activity-update
                                                                                                          "work-activity" :wait 0.5)))))
                                neomoon-work-activity--feeds))))
        (setq feed (plist-put feed :name (plist-get tg :name)))
        (when-let* ((new (neomoon-activity--new-records file (plist-get feed :offset))))
          (setq feed (plist-put feed :offset (car new)))
          (dolist (r (cdr new)) (neomoon-activity-step (plist-get feed :state) r)))
        (puthash file feed neomoon-work-activity--feeds)
        (let ((label (neomoon-activity--clip (plist-get tg :name) 10)))
          (dolist (e (car (plist-get feed :state)))
            (push (list (or (plist-get e :time) "") (cl-incf n) (plist-put (copy-sequence e) :source label)) rows)))))
    ;; newest time first; a tie keeps the later-read one first
    (mapcar #'caddr (sort rows (lambda (a b) (if (equal (car a) (car b)) (> (cadr a) (cadr b))
                                               (string> (car a) (car b))))))))

(defun neomoon-work-activity--merged-node ()
  (let* ((rows (neomoon-work-activity--sync))
         (shown (seq-take rows neomoon-work-activity-rows)))
    (list 'activity
          (list 'all (length rows) neomoon-work-activity-rows
                (mapcar (lambda (e) (list (plist-get e :id) (plist-get e :status) (plist-get e :source))) shown))
          (list 'activity "all" "" rows nil))))

(defun neomoon-work-activity-node ()
  "The `neomoon-view' node (KEY SIGNATURE DATA) of the Activity box."
  (if (not neomoon-work-activity-follow-selected)
      (neomoon-work-activity--merged-node)
    (with-current-buffer (neomoon-activity-buffer-get)
      (let* ((entries (reverse (car neomoon-activity--state)))
             (name (or (plist-get neomoon-activity--target :name) "?"))
             (status neomoon-activity--status))
        (list 'activity
              (list name status (length entries) neomoon-work-activity-rows
                    (mapcar (lambda (e) (cons (plist-get e :id) (plist-get e :status)))
                            (last entries neomoon-work-activity-rows)))
              (list 'activity name status entries t))))))

(defun neomoon-work-activity--toggle-button (follow)
  "The header's toggle, a chip button with the property
`neomoon-work-activity-toggle'."
  (propertize (neomoon-button (format "follow selected: %s" (if follow "on" "off"))
                              (if follow 'chip-selected 'chip) #'neomoon-work-activity-toggle nil
                              :help "RET or click: follow the board's selected agent, or merge all")
              'neomoon-work-activity-toggle t))

(defun neomoon-work-activity-toggle ()
  "Switch the Activity box between all activity and the board's selected agent."
  (interactive)
  (setq neomoon-work-activity-follow-selected (not neomoon-work-activity-follow-selected))
  (neomoon-work-activity-update))

(defun neomoon-work-activity-print (data)
  "Insert the Activity box of DATA (NAME STATUS ENTRIES FOLLOW) at point."
  (pcase-let ((`(,name ,status ,entries ,follow) data))
    (let ((title (concat (format "Activity · %s%s" name (if (string-empty-p status) "" (format " · %s" status)))
                         "   " (neomoon-work-activity--toggle-button follow))))
      (if follow
          (neomoon-log-box-insert
           title
           (if entries
               (mapcar (lambda (e) (propertize (neomoon-activity--row e) 'neomoon-activity e)) entries)
             (list (propertize "nothing yet" 'face 'shadow)))
           neomoon-work-activity-rows)
        (let ((shown (seq-take entries neomoon-work-activity-rows)))
          (neomoon-log-box-insert
           title
           (append
            (if shown
                (mapcar (lambda (e)
                          (propertize (concat (propertize (format "%-10s " (plist-get e :source)) 'face 'shadow)
                                              (neomoon-activity--row e))
                                      'neomoon-activity e))
                        shown)
              (list (propertize "nothing yet" 'face 'shadow)))
            (when (> (length entries) (length shown))
              (list (propertize (format "%d earlier" (- (length entries) (length shown))) 'face 'shadow))))))))
    (insert "\n")))

(defun neomoon-work-activity-update ()
  "Redraw the Activity box in the Work page, and nothing else of it."
  (when-let* ((buf (get-buffer neomoon-work-buffer)))
    (with-current-buffer buf
      (neomoon-view-update (neomoon-work-activity-node)))))

(add-hook 'neomoon-activity-draw-hook #'neomoon-work-activity-update)

(provide 'neomoon-work-activity)
;;; neomoon-work-activity.el ends here
