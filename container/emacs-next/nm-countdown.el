;;; nm-countdown.el --- Text that counts down to a time, redrawn in place -*- lexical-binding: t -*-

;; The widgetry block (countdown ID "Label" :until UNIX-SECONDS) is a string
;; "Label · 9:42" (P8: text complete without any effect) that carries its label
;; and time in the property `nm-countdown'.  One named `nm-sched' job redraws
;; every such string in a visible window each second and stops when none has
;; time left; a draw starts it again.  Nothing is sent: each device counts alone.

;;; Code:

(require 'nm-sched)

(defvar nm-countdown-time-function #'float-time
  "Returns the time a countdown counts to.")

(defun nm-countdown--string (label until props)
  "`LABEL · 9:42' (`LABEL · now' in `success' at zero) to UNTIL, keeping PROPS."
  (let* ((left (max 0 (ceiling (- until (funcall nm-countdown-time-function)))))
         (s (format "%s · %s" label
                    (if (zerop left) "now" (format "%d:%02d" (/ left 60) (% left 60))))))
    (set-text-properties 0 (length s) props s)
    (put-text-property 0 (length s) 'nm-countdown (list label until) s)
    (when (zerop left) (add-face-text-property 0 (length s) 'success nil s))
    s))

(defun nm-countdown (label until)
  "The countdown string of LABEL to UNTIL (unix seconds), ticking in a window."
  (nm-defer #'nm-countdown--tick 1 'nm-countdown)
  (nm-countdown--string label until nil))

(defun nm-countdown--tick ()
  "Redraw the countdowns shown in a window; go on while one has time left."
  (let (live)
    (dolist (buf (delete-dups (mapcar #'window-buffer (window-list nil 'no))))
      (with-current-buffer buf
        (save-excursion
          (let ((pos (point-min)) (inhibit-read-only t) (inhibit-modification-hooks t))
            (while (setq pos (text-property-not-all pos (point-max) 'nm-countdown nil))
              (let* ((end (or (next-single-property-change pos 'nm-countdown) (point-max)))
                     (spec (get-text-property pos 'nm-countdown))
                     (new (nm-countdown--string (car spec) (cadr spec) (text-properties-at pos))))
                (unless (equal new (buffer-substring pos end))
                  (goto-char pos) (delete-region pos end) (insert new))
                (when (< (funcall nm-countdown-time-function) (cadr spec)) (setq live t))
                (setq pos (+ pos (length new)))))))))
    (when live (nm-defer #'nm-countdown--tick 1 'nm-countdown))))

(provide 'nm-countdown)
;;; nm-countdown.el ends here
