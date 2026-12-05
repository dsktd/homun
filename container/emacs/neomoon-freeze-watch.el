;;; neomoon-freeze-watch.el --- Log what ran when the daemon stalled -*- lexical-binding: t -*-

;; On in the desktop daemon (neomoon.el enables it at startup); M-x neomoon-freeze-watch-mode
;; toggles it, M-x neomoon-freeze-report summarises the log.  A tick every
;; `neomoon-freeze-watch-period' seconds measures how late it fired.  A gap over
;; `neomoon-freeze-watch-threshold' appends one line to `neomoon-freeze-watch-log': the gap, the
;; CPU profiler's heaviest stacks since the previous tick, the GC time spent in it, and the
;; timers and file-notify callbacks that ran across it (each with how long it took, or
;; `:unfinished' while it still runs).  A freeze that never ends logs nothing until it is
;; broken; the line is written by the first tick after it.
;;
;; The same tick feeds the mode line's shared status segment (`mode-line-misc-info'),
;; which shows the last stall:
;;   ● dim, with the last lag in ms   under `neomoon-stall-hitch' (50 ms)
;;   ◐ warning                        a hitch up to `neomoon-stall-big' (500 ms), for 5 s
;;   ■ error                          a stall of 500 ms or more, until acknowledged or 30 s
;; The string is rebuilt each tick but the mode line is redrawn only when it changes.
;; Click it (or M-x neomoon-stall-ack) to acknowledge, mouse-3 opens the report.

;;; Code:

(require 'homun-obsolete)
(require 'neomoon-paths)
(require 'neomoon-sched)

(require 'cl-lib)
(require 'profiler)
(require 'neomoon-data)
(require 'widgetry-click)

(defvar neomoon-freeze-watch-log (neomoon-service-file "emacs/freeze-gaps.log"))
(defvar neomoon-freeze-watch-period 1.0"Seconds between ticks.")
(defvar neomoon-freeze-watch-threshold 0.5 "Seconds of lateness that count as a gap.")
(defvar neomoon-freeze-watch-max-bytes 1000000 "The log rotates to LOG.1 above this size.")
(defvar neomoon-freeze-watch-sample-ns 20000000 "CPU profiler sampling interval.")
(defvar neomoon-freeze-watch-time-function #'float-time)

(defvar neomoon-freeze-watch-largest-gap nil
  "The largest gap this session as (TIME . SECONDS), replaced only when beaten.")

(defvar neomoon-freeze-watch--timer nil "The scheduler name of the tick while the mode is on.")
(defvar neomoon-freeze-watch--last nil "Time of the previous tick.")
(defvar neomoon-freeze-watch--gc nil "`gcs-done' at the previous tick.")
(defvar neomoon-freeze-watch--runs nil "Recent (START END KIND NAME), newest first.")
(defvar neomoon-freeze-watch--own-profiler nil "Non-nil when this mode started the profiler.")
(defvar neomoon-freeze-watch--lent nil "Non-nil while `profile start' has the profiler.")
(defvar neomoon-freeze-watch-mode)        ; the minor mode at the end of this file

;;; The mode line segment

(defvar neomoon-stall-hitch 0.05 "Seconds of lateness that make a hitch.")
(defvar neomoon-stall-big 0.5 "Seconds of lateness that make a stall.")
(defvar neomoon-stall-hitch-hold 5.0 "Seconds a hitch stays amber.")
(defvar neomoon-stall-big-hold 30.0 "Seconds a stall stays red unless acknowledged.")

(defface neomoon-stall-ok '((t :inherit shadow)) "A quiet probe." :group 'homun)
(defface neomoon-stall-hitch '((t :inherit warning)) "A hitch." :group 'homun)
(defface neomoon-stall-big '((t :inherit error)) "A stall." :group 'homun)

(defvar neomoon-stall--map
  (let ((m (make-sparse-keymap)))
    (define-key m [mode-line mouse-1] #'neomoon-stall-ack)
    (define-key m [mode-line mouse-3] #'neomoon-freeze-report)
    (widgetry-click-bind m)))

(defvar neomoon-stall--state (list 'ok 0.0 0.0 nil))
(defvar neomoon-stall--string nil "The segment text drawn now, or nil.")
(defvar neomoon-stall--segment '(:eval neomoon-stall--string) "The element in `mode-line-misc-info'.")

(defun neomoon-stall-next (state lag now)
  "The state after a tick at NOW with LAG, from STATE.
A state is (LEVEL LAST-LAG SINCE ACKED): LEVEL is `ok', `hitch' or `big', SINCE
when it was entered.  A bigger or equal level replaces the current one; a level
ends after its hold or, for `big', when ACKED is non-nil; the quiet state keeps
the last lag."
  (pcase-let* ((`(,level ,last ,since ,acked) state)
               (rank (lambda (l) (pcase l ('big 2) ('hitch 1) (_ 0))))
               (new (cond ((>= lag neomoon-stall-big) 'big)
                          ((>= lag neomoon-stall-hitch) 'hitch))))
    (cond ((and new (>= (funcall rank new) (funcall rank level)))
           (list new lag now nil))
          ((and (not (eq level 'ok))
                (or acked (> (- now since)
                             (if (eq level 'big) neomoon-stall-big-hold neomoon-stall-hitch-hold))))
           (list 'ok last now nil))
          (t (list level (if (eq level 'ok) lag last) since acked)))))

(defun neomoon-stall-render (state)
  "The segment string for STATE: a glyph in its face and the last lag in ms."
  (pcase-let ((`(,level ,last) state))
    (propertize (format " %s%s"
                        (pcase level ('big "■") ('hitch "◐") (_ "●"))
                        (if (>= last 0.001) (format "%d" (round (* 1000 last))) ""))
                'face (pcase level ('big 'neomoon-stall-big) ('hitch 'neomoon-stall-hitch)
                        (_ 'neomoon-stall-ok))
                'mouse-face 'highlight
                'help-echo (format "Last lag %d ms; mouse-1 acknowledges, mouse-3 opens the report"
                                   (round (* 1000 last)))
                'local-map neomoon-stall--map)))

(defun neomoon-stall--update (lag now)
  "Step the segment's state by a tick at NOW that came LAG seconds late."
  (setq neomoon-stall--state (neomoon-stall-next neomoon-stall--state lag now))
  (let ((string (neomoon-stall-render neomoon-stall--state)))
    (unless (equal-including-properties string neomoon-stall--string)
      (setq neomoon-stall--string string)
      (force-mode-line-update t))))

(defun neomoon-stall-ack ()
  "Acknowledge a red stall: the segment goes back to the quiet dot."
  (interactive)
  (setf (nth 3 neomoon-stall--state) t))

(defun neomoon-freeze-watch--name (fn)
  "A name for the function FN: errwatch's timer wrapper is looked through, a
closure is \"lambda:FN\" with FN the function of ours it calls."
  (let ((s (condition-case nil
               (let ((fn (if (fboundp 'claude-errwatch-unwrap) (claude-errwatch-unwrap fn) fn)))
                 (cond ((symbolp fn) (symbol-name fn))
                       ((and (functionp fn) (neomoon-closure-ours fn))
                        (format "lambda:%s" (neomoon-closure-ours fn)))
                       (t (let ((print-circle t) (print-length 4) (print-level 3))
                            (prin1-to-string fn)))))
             (error "?"))))
    (substring s 0 (min 80 (length s)))))

(defun neomoon-freeze-watch--record (kind name fn args)
  "Call FN with ARGS, noting its run as KIND NAME."
  (let ((run (list (funcall neomoon-freeze-watch-time-function) :unfinished kind name)))
    (push run neomoon-freeze-watch--runs)
    (when (nthcdr 24 neomoon-freeze-watch--runs) (setcdr (nthcdr 15 neomoon-freeze-watch--runs) nil))
    (unwind-protect (apply fn args)
      (setf (nth 1 run) (funcall neomoon-freeze-watch-time-function)))))

(defun neomoon-freeze-watch--timer-advice (fn timer)
  (neomoon-freeze-watch--record
   'timer (let ((f (timer--function timer)) (a (timer--args timer))) ; named only when a stall is reported
            (lambda () (or (neomoon-sched-timer-label f a) (neomoon-freeze-watch--name f))))
   fn (list timer)))

(defun neomoon-freeze-watch--notify-advice (fn &rest args)
  (neomoon-freeze-watch--record 'file-notify (neomoon-freeze-watch--name (nth 0 (car args)))
                              fn args))

(defun neomoon-freeze-watch--stacks ()
  "The heaviest stacks the profiler took since the last call, if this mode runs it."
  (when neomoon-freeze-watch--own-profiler
    (let (rows)
      (ignore-errors
        (maphash (lambda (bt n) (push (cons n bt) rows)) (profiler-cpu-log)))
      (mapcar (lambda (r)
                (cons (car r)
                      (mapcar #'neomoon-freeze-watch--name
                              (seq-take (seq-remove #'null (append (cdr r) nil)) 12))))
              (seq-take (sort rows (lambda (a b) (> (car a) (car b)))) 5)))))

(defun neomoon-freeze-watch--entry (now gap)
  (list :at (format-time-string "%FT%T%z" now) :gap (/ (round gap 0.01) 100.0)
        ;; A count, not seconds: Neomacs banks a whole incremental cycle into `gc-elapsed' when
        ;; it completes, so that delta would charge a gap with GC time spent in earlier seconds.
        :gcs (- gcs-done (or neomoon-freeze-watch--gc gcs-done))
        :runs (cl-loop for (start end kind name) in neomoon-freeze-watch--runs
                       when (or (eq end :unfinished) (> end (- now gap 1)))
                       collect (list kind (if (functionp name) (funcall name) name) (if (numberp end) (/ (round (- end start) 0.001) 1000.0) end)))
        :stacks (neomoon-freeze-watch--stacks)))

;;; The one CPU profiler: this mode has it unless it is lent

(defun neomoon-freeze-watch--claim ()
  "Start the profiler for this mode when it is on, not lent and the profiler is
idle."
  (when (and neomoon-freeze-watch-mode (not neomoon-freeze-watch--lent)
             (not neomoon-freeze-watch--own-profiler) (not (profiler-cpu-running-p)))
    (profiler-cpu-start neomoon-freeze-watch-sample-ns)
    (setq neomoon-freeze-watch--own-profiler t)))

(defun neomoon-freeze-watch-profiler-lend ()
  "Hand the profiler to another measurement; non-nil when it is free for it.
Gaps logged while it is lent have no stacks.
`neomoon-freeze-watch-profiler-reclaim' ends it."
  (unless neomoon-freeze-watch--lent
    (when neomoon-freeze-watch--own-profiler
      (ignore-errors (profiler-cpu-stop))
      (setq neomoon-freeze-watch--own-profiler nil))
    (unless (profiler-cpu-running-p)
      (setq neomoon-freeze-watch--lent t))))

(defun neomoon-freeze-watch-profiler-reclaim ()
  "Take the profiler back after `neomoon-freeze-watch-profiler-lend'."
  (setq neomoon-freeze-watch--lent nil)
  (neomoon-freeze-watch--claim))

;;; The log

(defun neomoon-freeze-watch--rotate ()
  "Move the log to LOG.1 when it is over `neomoon-freeze-watch-max-bytes'."
  (let ((size (file-attribute-size (file-attributes neomoon-freeze-watch-log))))
    (when (and size (> size neomoon-freeze-watch-max-bytes))
      (rename-file neomoon-freeze-watch-log (concat neomoon-freeze-watch-log ".1") t))))

(defun neomoon-freeze-watch--read ()
  "The logged gaps, oldest first, each a plist with :time (float seconds)."
  (when (file-readable-p neomoon-freeze-watch-log)
    (with-temp-buffer
      (insert-file-contents neomoon-freeze-watch-log)
      (let (rows)
        (while (not (eobp))
          (when-let* ((e (ignore-errors (read (current-buffer))))
                      ((listp e))
                      (at (neomoon-data-iso-time (plist-get e :at))))
            (push (plist-put e :time at) rows))
          (skip-chars-forward " \n"))
        (nreverse rows)))))

(defun neomoon-freeze-watch-count (min-gap seconds)
  "How many logged gaps of at least MIN-GAP seconds fall in the last SECONDS."
  (let ((from (- (float-time) seconds)))
    (cl-count-if (lambda (e) (and (> (plist-get e :time) from) (>= (plist-get e :gap) min-gap)))
                 (neomoon-freeze-watch--read))))

(defun neomoon-freeze-watch--top (e n)
  "The N heaviest stacks of gap E as strings."
  (mapcar (lambda (s) (format "%dx %s" (car s) (mapconcat #'identity (seq-take (cdr s) 4) " < ")))
          (seq-take (plist-get e :stacks) n)))

;;;###autoload
(defun neomoon-freeze-report (&optional n)
  "Show the last N (default 10) gaps: time, length and the top 3 stacks."
  (interactive "P")
  (let* ((rows (last (neomoon-freeze-watch--read) (prefix-numeric-value (or n 10))))
         (buf (get-buffer-create "*neomoon-freeze-report*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (if (null rows)
            (insert "No gaps logged in " neomoon-freeze-watch-log "\n")
          (dolist (e (reverse rows))
            (insert (format "%s  %.2fs  %d gc%s\n" (plist-get e :at) (plist-get e :gap)
                           (or (plist-get e :gcs) 0) (if (eql (plist-get e :gcs) 1) "" "s")))
            (dolist (s (or (neomoon-freeze-watch--top e 3) '("no stacks")))
              (insert "    " s "\n"))))
        (goto-char (point-min))
        (special-mode)))
    (if (called-interactively-p 'interactive) (pop-to-buffer buf) buf)))

(defvar neomoon-freeze-watch-metrics-period 60 "Seconds between writes of the counters file.")
(defvar neomoon-freeze-watch--metrics-at 0)

(defun neomoon-freeze-watch--metrics (now)
  "Write this daemon's counters (CPU seconds, GCs, GC time) next to the log, when
due.  The errwatch service turns them into the rows of the Cockpit dashboard."
  (when (>= (- now neomoon-freeze-watch--metrics-at) neomoon-freeze-watch-metrics-period)
    (setq neomoon-freeze-watch--metrics-at now)
    (let* ((attrs (process-attributes (emacs-pid)))
           (cpu (apply #'+ (mapcar (lambda (k) (float-time (or (alist-get k attrs) 0))) '(utime stime))))
           (file (expand-file-name "metrics.json" (file-name-directory neomoon-freeze-watch-log))))
      (neomoon-data-write-atomic
       file (format "{\"at\":%.2f,\"cpu\":%.2f,\"gcs\":%d,\"gc\":%.3f}" now cpu gcs-done gc-elapsed) t))))

(defun neomoon-freeze-watch-tick ()
  "Log a gap when this tick came late; reset the profiler window either way."
  (let* ((now (funcall neomoon-freeze-watch-time-function))
         (gap (- now (or neomoon-freeze-watch--last now) neomoon-freeze-watch-period)))
    (if (> gap neomoon-freeze-watch-threshold)
        (ignore-errors
          (when (> gap (or (cdr neomoon-freeze-watch-largest-gap) 0))
            (setq neomoon-freeze-watch-largest-gap (cons now gap)))
          (let ((line (concat (let ((print-escape-newlines t) (print-length nil) (print-level nil) (print-circle nil))
                                (prin1-to-string (neomoon-freeze-watch--entry now gap)))
                              "\n")))
            (neomoon-freeze-watch--rotate)
            (write-region line nil neomoon-freeze-watch-log t 'silent)))
      (when neomoon-freeze-watch--own-profiler (ignore-errors (profiler-cpu-log))))
    ;; A profiler someone else ran and stopped leaves the mode without stacks: take it back
    (neomoon-freeze-watch--claim)
    (neomoon-sched-guard 'neomoon-freeze-watch--metrics (neomoon-freeze-watch--metrics now))
    (neomoon-stall--update (max 0.0 gap) now)
    (setq neomoon-freeze-watch--last now neomoon-freeze-watch--gc gcs-done)))

;;;###autoload
(define-minor-mode neomoon-freeze-watch-mode
  "Log daemon stalls to `neomoon-freeze-watch-log', show the last in the mode line."
  :global t :group 'convenience
  (neomoon-sched-cancel 'freeze-watch)
  (setq neomoon-freeze-watch--timer nil neomoon-freeze-watch--last nil neomoon-freeze-watch--runs nil)
  (setq-default mode-line-misc-info
                (remove neomoon-stall--segment (default-value 'mode-line-misc-info)))
  (setq neomoon-stall--string nil neomoon-stall--state (list 'ok 0.0 0.0 nil))
  (advice-remove 'timer-event-handler #'neomoon-freeze-watch--timer-advice)
  (advice-remove 'file-notify-handle-event #'neomoon-freeze-watch--notify-advice)
  (when neomoon-freeze-watch--own-profiler
    (ignore-errors (profiler-cpu-stop))
    (setq neomoon-freeze-watch--own-profiler nil))
  (when neomoon-freeze-watch-mode
    (setq-default mode-line-misc-info
                  (append (default-value 'mode-line-misc-info) (list neomoon-stall--segment)))
    (neomoon-freeze-watch--claim)
    (advice-add 'timer-event-handler :around #'neomoon-freeze-watch--timer-advice)
    (advice-add 'file-notify-handle-event :around #'neomoon-freeze-watch--notify-advice)
    ;; :always, it measures how late a tick is, including under the user's hands
    (setq neomoon-freeze-watch--timer
          (neomoon-sched-every neomoon-freeze-watch-period #'neomoon-freeze-watch-tick
                               'freeze-watch :always t))))

(when (fboundp 'neomoon-sched-retime) (neomoon-sched-retime 'freeze-watch neomoon-freeze-watch-period))

(provide 'neomoon-freeze-watch)
;;; neomoon-freeze-watch.el ends here
