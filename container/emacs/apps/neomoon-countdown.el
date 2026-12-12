;;; neomoon-countdown.el --- A transcript pill that counts down to a time -*- lexical-binding: t -*-

;; The widgetry block (countdown ID "Label" :until UNIX-SECONDS) draws a disabled pill
;; "Label · 9:42" that `neomoon-clock' redraws every second, and "Label · now" in the done
;; state at zero.  Nothing is sent: the time is in the syntax, so each device counts alone.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'wid-edit)
(require 'neomoon-clock)

(declare-function claude-transcript--spec "claude-transcript-widgets")
(declare-function claude-transcript--widget-id "claude-transcript-widgets")
(declare-function claude-transcript--widget-label "claude-transcript-widgets")
(declare-function widgetry-redraw "widgetry-core")

(defvar neomoon-countdown-time-function #'float-time "Returns the time a countdown counts to.")
(defvar neomoon-countdown--widgets nil "Countdown widgets still ticking.")

(defun neomoon-countdown-row (form group)
  "The row of the countdown FORM in GROUP, or nil when it is not well formed."
  (pcase form
    (`(countdown ,id ,(and label (pred stringp)) . ,(and plist (pred plistp)))
     (when-let* ((id (claude-transcript--widget-id id)) ((numberp (plist-get plist :until))))
       `("  " ,(claude-transcript--spec
               (list :type 'countdown :id id :until (plist-get plist :until)
                     :label (claude-transcript--widget-label label))
               group)
         "\n")))))

(defun neomoon-countdown--left (spec)
  "Whole seconds until the countdown SPEC's time, 0 once past."
  (max 0 (ceiling (- (plist-get spec :until) (funcall neomoon-countdown-time-function)))))

(defun neomoon-countdown--label (spec)
  "`Label · 9:42' for the countdown SPEC, `Label · now' at zero."
  (let ((left (neomoon-countdown--left spec)))
    (format " %s · %s " (plist-get spec :label)
            (if (zerop left) "now" (format "%d:%02d" (/ left 60) (% left 60))))))

(defun neomoon-countdown--tick (&optional _snap)
  "Draw the countdowns again; forget the done and gone.  Non-nil while any is left."
  (dolist (w neomoon-countdown--widgets)
    (let ((spec (widget-get w :claude-spec)))
      (widget-put w :value (neomoon-countdown--label spec))
      (widget-put w :status (and (zerop (neomoon-countdown--left spec)) 'done))
      (ignore-errors (widgetry-redraw w))))
  (setq neomoon-countdown--widgets
        (seq-filter (lambda (w) (and (not (widget-get w :status))
                                     (when-let* ((o (widget-get w :widgetry-overlay)))
                                       (overlay-buffer o))))
                    neomoon-countdown--widgets))
  (and neomoon-countdown--widgets t))

(defun neomoon-countdown-make (spec common)
  "Insert the pill of the countdown SPEC with the widget properties COMMON."
  (let ((widget (apply #'widget-create 'widgetry-button :disabled t
                       :value (neomoon-countdown--label spec)
                       :status (and (zerop (neomoon-countdown--left spec)) 'done) common)))
    (unless (widget-get widget :status)
      (cl-pushnew widget neomoon-countdown--widgets)
      (neomoon-clock-register 'transcript-countdown #'neomoon-countdown--tick 1))
    widget))

(provide 'neomoon-countdown)
;;; neomoon-countdown.el ends here
