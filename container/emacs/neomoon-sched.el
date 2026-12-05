;;; neomoon-sched.el --- The one place with timers: nothing runs under the user's hands -*- lexical-binding: t -*-

;; Every deferred or periodic job goes through here, so none runs while the
;; user types, scrolls, clicks or touches (`neomoon-sched-user-busy-p'), and one
;; budget bounds a slice of work.  This is the only file that calls
;; `run-with-timer' or `run-with-idle-timer' (bin/neomoon-timer-check keeps the
;; other files from adding any).  It uses nothing Neomacs-specific: GNU Emacs on
;; a phone or in a terminal runs it the same.
;;
;;   `neomoon-sched-defer'       a job in a queue of a class: idle, frame, background
;;   `neomoon-sched-after-idle'  a job once Emacs was idle SECS; same NAME is ignored
;;   `neomoon-sched-every'       a periodic job, skipped while busy (`:always' to run)
;;   `neomoon-sched-chunked'     ITEMS through FN over several slices
;;   `neomoon-sched-cancel'      forget a job by NAME
;;   `neomoon-sched-next-time'   when the timer of NAME is next due, or nil
;;   `neomoon-sched-stats'       queue depth, overruns, longest slice (the doctor)

;;; Code:

(require 'cl-lib)
(require 'neomoon-paths)

(defvar neomoon-sched-busy-ms 250
  "Milliseconds after the last command, scroll, click or touch that are busy.")

(defvar neomoon-sched-budget-ms '((idle . 8) (frame . 4) (background . 2))
  "Milliseconds a queue of each class may run before it hands back.")

(defvar neomoon-sched-class-delay '((idle . 0.1) (frame . 0.016) (background . 0.5))
  "Seconds before a class's queue runs.
Idle time for idle and background, a plain timer for frame.")

(defvar neomoon-sched--last-input 0.0 "Time of the last command or scroll.")
(defvar neomoon-sched--timers (make-hash-table :test #'equal)
  "NAME to its pending or periodic timer.")
(defvar neomoon-sched--queues nil
  "Alist of CLASS to its jobs, (PRIORITY SEQ NAME FN) in running order.")
(defvar neomoon-sched--seq 0)
(defvar neomoon-sched--stats
  (list :overruns 0 :longest 0.0 :longest-name nil :skipped 0 :runs 0)
  "Counters: slices over budget, longest slice (ms), ticks held back, slices.")

(defun neomoon-sched--note (&rest _)
  "Note that the user just did something."
  (setq neomoon-sched--last-input (float-time)))

(add-hook 'pre-command-hook #'neomoon-sched--note)
(add-hook 'window-scroll-functions #'neomoon-sched--note)

(defun neomoon-sched-user-busy-p ()
  "Non-nil while the user is at work.
That is within `neomoon-sched-busy-ms' of the last command, scroll, click or
touch, while a finger is down, and while input waits."
  (or (neomoon-touching-p)
      (< (- (float-time) neomoon-sched--last-input)
         (/ neomoon-sched-busy-ms 1000.0))
      (input-pending-p)))

(defun neomoon-sched--count (key)
  "Count one more of KEY in the stats."
  (cl-incf (plist-get neomoon-sched--stats key)))

(defun neomoon-sched--timed (name budget fn)
  "Call FN as a slice of NAME against BUDGET ms (or nil), noting its cost."
  (let ((start (float-time)))
    (unwind-protect (funcall fn)
      (let ((ms (* 1000 (- (float-time) start))))
        (neomoon-sched--count :runs)
        (when (and budget (> ms budget)) (neomoon-sched--count :overruns))
        (when (> ms (plist-get neomoon-sched--stats :longest))
          (setf (plist-get neomoon-sched--stats :longest) ms
                (plist-get neomoon-sched--stats :longest-name) name))))))

(defun neomoon-sched--retry-s ()
  "Seconds to wait before trying again after finding the user busy."
  (/ neomoon-sched-busy-ms 1000.0))

;;; After idle

(defun neomoon-sched--arm (secs fn name)
  "Arm the idle timer of NAME to run FN after SECS."
  (puthash name (run-with-idle-timer (max secs (neomoon-sched--retry-s)) nil
                                     #'neomoon-sched--fire secs fn name)
           neomoon-sched--timers))

(defun neomoon-sched--fire (secs fn name &optional always)
  "The timer of NAME fired: run FN unless busy (and not ALWAYS), else retry.
SECS is its idle time."
  (remhash name neomoon-sched--timers)
  (if (and (not always) (neomoon-sched-user-busy-p))
      (progn (neomoon-sched--count :skipped)
             (puthash name (run-with-timer (neomoon-sched--retry-s) nil
                                           #'neomoon-sched--arm secs fn name)
                      neomoon-sched--timers))
    (neomoon-sched--timed name nil fn)))

(cl-defun neomoon-sched-after-idle (secs fn name &key wait always)
  "Call FN once Emacs has been idle SECS, never while the user is busy.
With WAIT, only after that many seconds.  With ALWAYS, call it after WAIT
(or at once), busy or not, and SECS is ignored.  NAME keys it: while one is
pending, a call with that NAME does nothing."
  (unless (timerp (gethash name neomoon-sched--timers))
    (cond
     (always (puthash name (run-with-timer (or wait 0) nil #'neomoon-sched--fire
                                           0 fn name t)
                      neomoon-sched--timers))
     (wait (puthash name (run-with-timer wait nil #'neomoon-sched--arm
                                         secs fn name)
                    neomoon-sched--timers))
     (t (neomoon-sched--arm secs fn name)))))

;;; Periodic

(defun neomoon-sched--tick (name always fn)
  "A period of NAME passed: run FN unless the user is busy (and not ALWAYS)."
  (if (and (not always) (neomoon-sched-user-busy-p))
      (neomoon-sched--count :skipped)
    (neomoon-sched--timed name nil fn)))

(cl-defun neomoon-sched-every (secs fn name &key always (delay secs))
  "Call FN every SECS, the first time after DELAY.
A tick is skipped while the user is busy unless ALWAYS.  A job of the same
NAME is replaced.  Returns NAME."
  (neomoon-sched-cancel name)
  (puthash name (run-with-timer delay secs #'neomoon-sched--tick
                                name always fn)
           neomoon-sched--timers)
  name)

;;; Queues

(defun neomoon-sched--budget (class)
  "The budget in ms of a slice of CLASS."
  (alist-get class neomoon-sched-budget-ms 4))

(defun neomoon-sched--arm-pump (class &optional retry)
  "Arm the pump of CLASS unless it is.
It waits RETRY seconds when given, else the delay of its class."
  (let ((key (cons 'pump class)))
    (unless (timerp (gethash key neomoon-sched--timers))
      (let ((delay (or retry (alist-get class neomoon-sched-class-delay 0.1))))
        (puthash key (if (or retry (eq class 'frame))
                         (run-with-timer delay nil #'neomoon-sched--pump class)
                       (run-with-idle-timer delay nil #'neomoon-sched--pump
                                            class))
                 neomoon-sched--timers)))))

(defun neomoon-sched--pump (class)
  "Run the jobs of CLASS by priority until its budget is spent.
None runs while the user is busy."
  (remhash (cons 'pump class) neomoon-sched--timers)
  (if (neomoon-sched-user-busy-p)
      (progn (neomoon-sched--count :skipped)
             (neomoon-sched--arm-pump class (neomoon-sched--retry-s)))
    ;; Only the jobs queued now: one a job queues itself (the rest of a
    ;; chunked list) waits for the next slice.
    (let ((start (float-time)) (budget (neomoon-sched--budget class))
          (left (length (alist-get class neomoon-sched--queues))) (first t))
      (while (and (> left 0) (alist-get class neomoon-sched--queues)
                  (or first (< (* 1000 (- (float-time) start)) budget)))
        (setq first nil left (1- left))
        (pcase-let ((`(,_ ,_ ,name ,fn)
                     (pop (alist-get class neomoon-sched--queues))))
          (with-demoted-errors "sched: %S"
            (neomoon-sched--timed name budget fn))))
      (when (alist-get class neomoon-sched--queues)
        (neomoon-sched--arm-pump class)))))

(cl-defun neomoon-sched-defer (fn &key (class 'idle) (priority 50) name)
  "Queue FN to run in a slice of CLASS, lower PRIORITY first.
CLASS is `idle', `frame' or `background'.  A job with the same NAME as a
queued one replaces it."
  (let ((cell (or (assq class neomoon-sched--queues)
                  (car (push (list class) neomoon-sched--queues))))
        (job (list priority (cl-incf neomoon-sched--seq) (or name fn) fn)))
    (when name
      (setcdr cell (cl-remove name (cdr cell) :key #'caddr :test #'equal)))
    (setcdr cell (sort (append (cdr cell) (list job))
                       (lambda (a b) (< (car a) (car b)))))
    (neomoon-sched--arm-pump class)
    name))

(cl-defun neomoon-sched-chunked (items fn &key (class 'idle) per-tick name)
  "Call FN on each of ITEMS over several slices of CLASS.
A slice takes PER-TICK items, or as many as fit the class's budget."
  (when items
    (neomoon-sched-defer
     (lambda ()
       (let ((start (float-time)) (n 0) (budget (neomoon-sched--budget class)))
         (while (and items
                     (if per-tick (< n per-tick)
                       (or (zerop n)
                           (< (* 1000 (- (float-time) start)) budget))))
           (funcall fn (pop items))
           (cl-incf n))
         (neomoon-sched-chunked items fn :class class :per-tick per-tick
                                :name name)))
     :class class :name name)))

(defun neomoon-sched-retime (name secs)
  "Make the periodic job NAME, when running, repeat every SECS.
A live reload of the file that starts it applies a new period this way."
  (let ((timer (gethash name neomoon-sched--timers)))
    (when (and (timerp timer) (timer--repeat-delay timer))
      (setf (timer--repeat-delay timer) secs))))

(defun neomoon-sched-cancel (name)
  "Forget the job NAME: a timer, a periodic job or a queued one."
  (let ((timer (gethash name neomoon-sched--timers)))
    (when (timerp timer) (cancel-timer timer))
    (remhash name neomoon-sched--timers))
  (dolist (cell neomoon-sched--queues)
    (setcdr cell (cl-remove name (cdr cell) :key #'caddr :test #'equal))))

(defun neomoon-sched-next-time (name)
  "When the timer of NAME is next due (`float-time'), or nil when none is."
  (let ((timer (gethash name neomoon-sched--timers)))
    (and (timerp timer) (float-time (timer--time timer)))))

(defun neomoon-sched-timer-label (function args)
  "\"sched:NAME\" when a timer calling FUNCTION with ARGS is ours, else nil."
  (pcase function
    ('neomoon-sched--tick (format "sched:%s" (nth 0 args)))
    ('neomoon-sched--fire (format "sched:%s" (nth 2 args)))    ('neomoon-sched--arm (format "sched:%s" (nth 2 args)))
    ('neomoon-sched--pump (format "sched:%s-queue" (nth 0 args)))))

(defun neomoon-sched-stats ()
  "A plist of the scheduler's state.
:depth jobs queued, :timers pending, :overruns slices over budget, :longest
the longest slice in ms with :longest-name, :skipped ticks held back while
busy, :runs slices run."
  (append (list :depth (apply #'+ (mapcar (lambda (c) (length (cdr c)))
                                          neomoon-sched--queues))
                :timers (hash-table-count neomoon-sched--timers))
          neomoon-sched--stats))

(declare-function claude-errwatch-record "claude-errwatch")
(defmacro neomoon-sched-guard (label &rest body)
  "Run BODY; an error goes to the error watch as LABEL's, and the value is nil."
  `(condition-case err (progn ,@body)
     (error (when (fboundp 'claude-errwatch-record) (claude-errwatch-record "swallowed" (format "%s" ,label) err)) nil)))

(provide 'neomoon-sched)
;;; neomoon-sched.el ends here
