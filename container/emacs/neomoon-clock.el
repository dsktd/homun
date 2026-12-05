;;; neomoon-clock.el --- One timer for every animation -*- lexical-binding: t -*-

;; Clients register a tick function.  A tick function is called with (SNAP) once per frame
;; and returns non-nil while it still animates; when every client returns nil the timer is
;; cancelled, so an idle clock runs no timer.  `neomoon-clock-dirty' wakes it for one more frame.
;;
;; A frame over `neomoon-clock-budget' degrades in steps: halve the fps, then pass SNAP = t so
;; tweens jump to their end state, then run `neomoon-clock-slow-hook' (stage.slow).  Fast frames
;; step back up.  The clock pauses while the Stage window is hidden or the frame has been
;; unfocused for more than `neomoon-clock-unfocus-limit' seconds.

;;; Code:

(require 'homun-obsolete)
(require 'cl-lib)
(require 'neomoon-paths)

(defvar neomoon-clock-max-fps 30 "Frame rate while anything animates.")
(defvar neomoon-clock-budget 0.008 "Seconds one frame may take.")
(defvar neomoon-clock-unfocus-limit 30 "Seconds of unfocus after which the clock pauses.")
(defvar neomoon-clock-time-function #'float-time "Returns the current time in seconds.")
(defvar neomoon-clock-visible-function (lambda () t) "Non-nil while the Stage window is visible.")
(defvar neomoon-clock-focused-function
  (lambda () (cl-some (lambda (f) (frame-focus-state f)) (frame-list)))
  "Non-nil while any frame has focus.")
(defvar neomoon-clock-slow-hook nil "Run with the frame time when degradation reaches its last step.")

(defvar neomoon-clock-client-timing-function nil
  "When non-nil, called with a client's ID and the `float-time' its tick began,
after each client's tick: the hitch reporter names the slow client.")

(defvar neomoon-clock--clients nil "Alist of (ID . FUNCTION).")
(defvar neomoon-clock--periods nil "Alist of (ID . SECONDS): the slowest a client wants to be called.")
(defvar neomoon-clock--timer nil)
(defvar neomoon-clock--costs (make-hash-table :test #'equal) "ID to (MS . CALLS): what each client's ticks cost.")
(defvar neomoon-clock--called nil "Alist of (ID . TIME) of each client's last call.")
(defvar neomoon-clock--level 0 "0 full fps, 1 half fps, 2 snapping, 3 slow reported.")
(defvar neomoon-clock--fast 0 "Consecutive frames well inside the budget.")
(defvar neomoon-clock--unfocused-since nil)
(defvar neomoon-clock--wanted nil "Non-nil when a client is active or dirty.")
(defvar neomoon-clock--active nil "IDs of the clients that asked for more frames on the last tick, or t before one.")
(defvar neomoon-clock--running-period nil "The period the timer was armed with.")

(defun neomoon-clock-timers ()
  "The number of timers the clock runs (0 or 1)."
  (if neomoon-clock--timer 1 0))

(defun neomoon-clock-fps ()
  "The current frame rate, after degradation."
  (if (>= neomoon-clock--level 1) (/ neomoon-clock-max-fps 2.0) (float neomoon-clock-max-fps)))

(defun neomoon-clock--paused-p ()
  "Non-nil when the visibility or focus rules pause the clock."
  (let ((now (funcall neomoon-clock-time-function)))
    (if (funcall neomoon-clock-focused-function)
        (setq neomoon-clock--unfocused-since nil)
      (unless neomoon-clock--unfocused-since (setq neomoon-clock--unfocused-since now)))
    (or (not (funcall neomoon-clock-visible-function))
        (and neomoon-clock--unfocused-since
             (> (- now neomoon-clock--unfocused-since) neomoon-clock-unfocus-limit)))))

(defun neomoon-clock--stop ()
  "Cancel the timer."
  (when neomoon-clock--timer (cancel-timer neomoon-clock--timer))
  (setq neomoon-clock--timer nil))

(defun neomoon-clock--period ()
  "Seconds between frames: one frame at the current fps, or the shortest period
of the clients still animating if longer.
A client without a period wants every frame; an idle client wants none, so it
cannot hold the clock at full fps."
  (let ((ids (if (eq neomoon-clock--active t) (mapcar #'car neomoon-clock--clients) neomoon-clock--active)))
    (max (/ 1.0 (neomoon-clock-fps))
         (if ids
             (apply #'min (mapcar (lambda (id) (or (alist-get id neomoon-clock--periods nil nil #'equal) 0))
                                  ids))
           0))))

(defun neomoon-clock--start ()
  "Start the timer at the current period unless one runs."
  (unless neomoon-clock--timer
    (let ((period (neomoon-clock--period)))
      (setq neomoon-clock--running-period period
            neomoon-clock--timer (run-at-time period period #'neomoon-clock-tick)))))

(defun neomoon-clock--restart ()
  "Rearm the timer after the fps changed."
  (neomoon-clock--stop)
  (neomoon-clock--start))

(defun neomoon-clock--degrade (took)
  "Adjust the degradation level after a frame that took TOOK seconds."
  (cond
   ((> took neomoon-clock-budget)
    (setq neomoon-clock--fast 0)
    (when (< neomoon-clock--level 3)
      (cl-incf neomoon-clock--level)
      (when (= neomoon-clock--level 1) (neomoon-clock--restart))
      (when (= neomoon-clock--level 3) (run-hook-with-args 'neomoon-clock-slow-hook took))))
   ((< took (/ neomoon-clock-budget 2))
    (when (and (> neomoon-clock--level 0) (>= (cl-incf neomoon-clock--fast) 30))
      (setq neomoon-clock--fast 0)
      (cl-decf neomoon-clock--level)
      (when (= neomoon-clock--level 0) (neomoon-clock--restart))))))

(defun neomoon-clock--early-p (id now)
  "Non-nil when client ID animated on the last tick and its period has not passed
at NOW: a faster client's frames do not wake it."
  (and (listp neomoon-clock--active) (member id neomoon-clock--active)
       (let ((period (alist-get id neomoon-clock--periods nil nil #'equal))
             (last (alist-get id neomoon-clock--called nil nil #'equal)))
         (and period last (< (- now last) (* 0.9 period))))))

(defun neomoon-clock--charge (id began)
  "Add the time since BEGAN to the ledger of client ID."
  (let ((row (or (gethash id neomoon-clock--costs) (puthash id (cons 0.0 0) neomoon-clock--costs))))
    (cl-incf (car row) (* 1000 (- (float-time) began)))
    (cl-incf (cdr row))))

(defun neomoon-clock-tick ()
  "Run one frame: call every client, degrade on overrun, stop when nobody animates."
  (cond
   ((neomoon-touching-p)) ; a finger is down: no frame under it
   ((neomoon-clock--paused-p)
      (neomoon-clock--stop))
   (t
    (let ((start (funcall neomoon-clock-time-function)) (active nil))
      (setq neomoon-clock--wanted nil)
      (dolist (c (copy-sequence neomoon-clock--clients))
        (if (neomoon-clock--early-p (car c) start)
            (push (car c) active)
          (setf (alist-get (car c) neomoon-clock--called nil nil #'equal) start)
          (let ((began (float-time)))
            (when (funcall (cdr c) (>= neomoon-clock--level 2)) (push (car c) active))
            (neomoon-clock--charge (car c) began)
            (when neomoon-clock-client-timing-function
              (funcall neomoon-clock-client-timing-function (car c) began)))))
      (setq neomoon-clock--active active)
      (neomoon-clock--degrade (- (funcall neomoon-clock-time-function) start))
      (cond ((not (or active neomoon-clock--wanted)) (neomoon-clock--stop))
            ((and neomoon-clock--timer (not (equal (neomoon-clock--period) neomoon-clock--running-period)))
             (neomoon-clock--restart)))))))

(defun neomoon-clock-register (id fn &optional period)
  "Register FN under ID (replacing an older one).  FN takes SNAP and returns
non-nil to go on.
PERIOD, in seconds, says FN needs no frames faster than that: while every client
has one, the timer ticks no faster than the shortest."
  (setf (alist-get id neomoon-clock--clients nil nil #'equal) fn)
  (setf (alist-get id neomoon-clock--periods nil t #'equal) period)
  (neomoon-clock--stop)
  (neomoon-clock-dirty id))

(defun neomoon-clock-unregister (id)
  "Remove the client ID."
  (setq neomoon-clock--clients (assoc-delete-all id neomoon-clock--clients #'equal)
        neomoon-clock--periods (assoc-delete-all id neomoon-clock--periods #'equal)))

(defun neomoon-clock-dirty (&optional _id)
  "Ask for another frame; start the timer when it is stopped and the clock may run."
  (setq neomoon-clock--wanted t)
  ;; A woken client may want every frame: count everyone in until the next tick says
  (setq neomoon-clock--active t)
  (when (and neomoon-clock--clients (not (neomoon-clock--paused-p)))
    (neomoon-clock--start)))

(defun neomoon-stage-age (seconds)
  "SECONDS as a short age: 12s, 3m, 2h."
  (let ((s (max 0 (round seconds))))
    (cond ((< s 60) (format "%ds" s)) ((< s 3600) (format "%dm" (/ s 60)))
          (t (format "%dh" (/ s 3600))))))

(defun neomoon-work-duration (seconds)
  "SECONDS, a fixed duration, precisely: 12s, 3m 04s, 2h 01m.
An age that keeps growing uses `neomoon-work--age' instead."
  (let ((s (max 0 (round seconds))))
    (cond ((< s 60) (format "%ds" s))
          ((< s 3600) (format "%dm %02ds" (/ s 60) (% s 60)))
          (t (format "%dh %02dm" (/ s 3600) (/ (% s 3600) 60))))))

(defun neomoon-clock-ago (seconds)
  "SECONDS as `just now' or `3m ago'."
  (if (< seconds 60) "just now" (concat (neomoon-stage-age seconds) " ago")))

(provide 'neomoon-clock)
;;; neomoon-clock.el ends here
