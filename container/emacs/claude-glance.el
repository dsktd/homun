;;; claude-glance.el --- one small file of Neomoon's state, for the phone -*- lexical-binding: t -*-

;; The desktop daemon writes `claude-glance-file' every `claude-glance-interval' seconds, only
;; while something changed: usage, running tasks, the doctor's verdict, the roles and the last
;; attention decisions.  The Neomoon gateway streams it as a `glance' record (a `files' source),
;; and the remote Neomoon draws it as text on the Now screen (principle 9: every visual degrades
;; to text).

;;; Code:

(require 'neomoon-paths)
(require 'neomoon-sched)
(require 'neomoon-data)

(require 'json)
(require 'seq)
(require 'subr-x)
(require 'neomoon-host)
(require 'neomoon-apps)
(require 'neomoon-events)
(require 'claude-task-detail nil t)
(declare-function claude-board--tasks "claude-board")
(declare-function neomoon-updates-data "neomoon-updates")
(declare-function neomoon-for-you-items "neomoon-for-you")
(declare-function neomoon-review-glance "neomoon-review")
(declare-function claude-board--usage "claude-board")
(declare-function claude-board--age "claude-board")
(declare-function claude-board-tokens "claude-board")
(declare-function claude-board--state "claude-board")
(declare-function claude-board--background-status "claude-board")
(declare-function claude-board--last-line "claude-board")
(declare-function claude-update-card--rev "claude-update")
(declare-function claude-update--restart-block "claude-update")
(declare-function neomoon-tools--roles "neomoon-tools")
(declare-function claude-doctor--roles "claude-doctor")
(defvar claude-doctor--data)
(defvar claude-attn--recent)
(defvar claude-doctor--data)
(defvar claude-doctor--problem)
(defvar claude-portal-state)

(defcustom claude-glance-file (neomoon-root-file ".homun/state/phone/glance.json")
  "Where the glance is written."
  :type 'file :group 'claude)

(defcustom claude-glance-interval 60
  "Seconds between two looks.  A look allocates 50 kB; a cmd task's change writes
the glance at once, so this only paces the rest."
  :type 'integer :group 'claude)

(defvar claude-glance--timer nil "The scheduler name of the periodic look once started, else nil.")
(defvar claude-glance--last nil "The text last written, so an unchanged glance rewrites nothing.")

(defvar claude-glance--events nil "Non-nil while the event log marks the rows dirty.")
(defvar claude-glance--rows nil "(TIME . ROWS): the board rows the glance last read.")
(defvar claude-glance--rows-dirty t "Non-nil when an event came since `claude-glance--rows' was read.")
(defvar claude-glance-rows-max-age 300
  "Seconds after which the rows are read again even with no event.")

(defun claude-glance--rows-mark (&rest _)
  "Note that the board's rows may have changed."
  (setq claude-glance--rows-dirty t))

(defun claude-glance--rows ()
  "The board's rows, read again only after an event or a max age.
A read costs about 1 MB, and most looks find nothing new."
  (if (or (null claude-glance--rows) claude-glance--rows-dirty
          (not claude-glance--events)
          (> (- (float-time) (car claude-glance--rows)) claude-glance-rows-max-age))
      (progn
        ;; Clear before the read: an event during it marks the next look dirty
        (setq claude-glance--rows-dirty nil)
        (cdr (setq claude-glance--rows (cons (float-time) (neomoon-sched-guard "glance-tasks" (require 'claude-board) (claude-board--tasks))))))
    (cdr claude-glance--rows)))

(defun claude-glance--task (task)
  (list :kind (format "%s" (plist-get task :kind))
        :title (string-trim (format "%s" (or (plist-get task :desc) (plist-get task :id) "")))
        :age (claude-board--age task)
        :agent (or (neomoon-sched-guard "glance-agent-id" (claude-task-detail-agent-id task)) :null)
        :tracker (or (neomoon-sched-guard "glance-tracker-id" (claude-task-detail-tracker-id task)) :null)
        :where (or (plist-get task :where) :null)
        :state (symbol-name (claude-board--state task (claude-board--background-status task)))
        :last (or (neomoon-sched-guard "glance-last-line" (claude-board--last-line task)) :null)
        :tokens (if-let* ((usage (neomoon-sched-guard "glance-tokens" (claude-board-tokens task)))) (vconcat usage) :null)))

(defun claude-glance--checks ()
  "The doctor's role checks and the ones not ok, a dozen at most."
  (let ((checks (and (boundp 'claude-doctor--data) (alist-get 'checks claude-doctor--data)))
        (roles (and (fboundp 'claude-doctor--roles) (claude-doctor--roles))))
    (seq-take (delete-dups (append roles (seq-remove (lambda (c) (equal (alist-get 'status c) "ok"))
                                                     (append checks nil))))
              12)))

(defun claude-glance--check (check)
  (list :id (format "%s" (alist-get 'id check)) :name (format "%s" (or (alist-get 'name check) ""))
        :status (format "%s" (alist-get 'status check)) :summary (format "%s" (or (alist-get 'summary check) ""))))

;; The update, for the phone's Status line: what the desktop update card shows, or :null when idle
(defun claude-glance--update ()
  (or (and (fboundp 'claude-update-card--current)
           (let ((info (neomoon-sched-guard "glance-update" (claude-update-card--current))))
             (and info (not (eq (plist-get info :phase) 'done))
                  (list :phase (symbol-name (plist-get info :phase)) :since (floor (plist-get info :since))
                        :step (or (plist-get info :step) :null) :total (or (plist-get info :total) :null)
                        :rev (or (neomoon-sched-guard "glance-update-rev" (claude-update-card--rev)) :null)
                        :blocked (if (neomoon-sched-guard "glance-update-block" (claude-update--restart-block)) t :false)))))
      :null))

(defvar claude-glance--for-you nil "(ITEMS . VECTOR): the glance's for-you items for those items.")

(defun claude-glance--for-you ()
  "The for-you items as the glance carries them, built only when they changed."
  (let ((items (and (require 'neomoon-for-you nil t)
                    (seq-remove (lambda (it) (equal (plist-get it :kind) "approval"))
                                (neomoon-sched-guard "glance-for-you" (neomoon-for-you-items))))))
    (neomoon-memo claude-glance--for-you items
      (vconcat (mapcar (lambda (it) (list :id (plist-get it :id) :kind (plist-get it :kind)
                                          :title (plist-get it :title)
                                          :command (or (plist-get it :command) :null)))
                       items)))))

(defvar claude-update--look)

(defun claude-glance-data ()
  "The glance as a plist."
  (let ((usage (neomoon-sched-guard "glance-usage" (require 'claude-board) (claude-board--usage)))
        ;; The update's phase, code and block ask for the same files: one read of each
        (claude-update--look (make-hash-table :test #'equal :size 8)))
    (append
     (list :usage (and usage (list :five (nth 0 usage) :five_reset (nth 1 usage)
                                  :seven (nth 2 usage) :seven_reset (nth 3 usage)))
          :update (claude-glance--update)
          :updates (or (and (require 'neomoon-updates nil t) (neomoon-sched-guard "glance-updates" (neomoon-updates-data))) :null)
          :for_you (claude-glance--for-you)
          :reviews (or (and (require 'neomoon-review nil t) (neomoon-sched-guard "glance-reviews" (neomoon-review-glance))) [])
          :links (if (memq (bound-and-true-p claude-portal-state) '(reconnecting down))
                     (symbol-name claude-portal-state) :null)
          :code (or (and (fboundp 'claude-update-code) (neomoon-sched-guard "glance-code" (claude-update-code))) :null)
          :tasks (vconcat (mapcar #'claude-glance--task
                                  (seq-take (seq-remove (lambda (task) (eq (plist-get task :kind) 'cmd))
                                                        (claude-glance--rows))
                                            12)))
          :doctor (list :ok (if (and (bound-and-true-p claude-doctor--data)
                                           (not (bound-and-true-p claude-doctor--problem))
                                           (alist-get 'checks claude-doctor--data)
                                           (seq-every-p (lambda (c) (equal (alist-get 'status c) "ok"))
                                                        (alist-get 'checks claude-doctor--data)))
                                      t :false)
                        :problem (or (bound-and-true-p claude-doctor--problem) :null))
          :checks (vconcat (mapcar #'claude-glance--check (claude-glance--checks)))
          :roles (vconcat (mapcar (lambda (r) (format "%s" (car r)))
                                  (neomoon-sched-guard "glance-roles" (neomoon-tools--roles))))
          :attn (vconcat (mapcar (lambda (r) (list :level (format "%s" (nth 1 r)) :step (format "%s" (nth 2 r))
                                                   :text (truncate-string-to-width (format "%s" (nth 3 r)) 80)))
                                 (seq-take (and (boundp 'claude-attn--recent) claude-attn--recent) 5))))
     ;; fields the apps add: (:trains "...") and the like
     (apply #'append (neomoon-apps-collect 'glance-fields)))))

(defun claude-glance-write ()
  "Write the glance when it differs from the last one."
  (let ((text (json-serialize (claude-glance-data) :null-object :null :false-object :false)))
    (unless (equal text claude-glance--last)
      (setq claude-glance--last text)
      (neomoon-data-write-atomic claude-glance-file text t))))

(defun claude-glance--cmds-changed ()
  "A cmd task changed: write the glance now, so the phone's Work tab follows it."
  (when claude-glance--timer
    (with-demoted-errors "claude-glance: %S" (claude-glance-write))))

(defun claude-glance-start ()
  "Write the glance now and then on a timer, for a paired phone only; a cmd
task's change writes it at once."
  (neomoon-sched-cancel 'glance)
  (setq claude-glance--timer
        (and (neomoon-has 'phone)
             (neomoon-sched-every
              claude-glance-interval
              ;; Not under the user's hands: when Emacs has been idle a second
              (lambda () (neomoon-sched-after-idle
                          1 (lambda () (with-demoted-errors "claude-glance: %S" (claude-glance-write)))
                          'glance-write))
              'glance :delay 1)))
  (when claude-glance--timer
    (neomoon-apps-run 'cmds-watch #'claude-glance--cmds-changed)
    (setq claude-glance--events
          (and (neomoon-events-subscribe 'claude-glance #'claude-glance--rows-mark) t))
    (add-hook 'claude-tasks-changed-hook #'claude-glance--rows-mark)))

(provide 'claude-glance)
;;; claude-glance.el ends here
