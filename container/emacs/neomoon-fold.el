;;; neomoon-fold.el --- One glyph pair and one click rule for every fold -*- lexical-binding: t -*-

;; Every fold Neomoon draws (Work and stage pages, ```more and expand answers, code
;; blocks, the updates page, the settings page) shows the same glyph pair, sized in font
;; units, and toggles the same way: TAB or the page's keys, or press and hold on the glyph.
;; A single click only puts point there.
;;
;; The glyph itself is a small hold button: press and hold it for `neomoon-fold-hold-time'
;; and the fold toggles; the glyph fills as a ring (◌ ◈ ◆ ●) while held, and a release
;; before it is full cancels.  RET on the glyph toggles at once.  It is plain text with a
;; keymap, not a widget, so a page of folds costs no overlay, surface or redraw.

;;; Code:

(require 'homun-obsolete)

(require 'widgetry-core)

(defgroup neomoon-fold nil "The glyphs and clicks of folds." :group 'tools)

(defcustom neomoon-fold-closed-glyph "›"
  "The glyph of a fold that is closed."
  :type 'string :group 'neomoon-fold)

(defcustom neomoon-fold-open-glyph "⌄"
  "The glyph of a fold that is open."
  :type 'string :group 'neomoon-fold)

(defface neomoon-fold-glyph '((t :inherit shadow))
  "The glyph of every fold; both glyphs share it, so a toggle keeps the row height."
  :group 'neomoon-fold)

(defcustom neomoon-fold-hold-time 0.35
  "Seconds to hold a fold glyph before the fold toggles."
  :type 'number :group 'neomoon-fold)

(defconst neomoon-fold-hold-steps ["◌" "◈" "◆" "●"]
  "The glyph while it is held, from just pressed to full.")

(defface neomoon-fold-glyph-held '((t :inherit default :weight bold))
  "The glyph of a fold while it is held."
  :group 'neomoon-fold)

(defvar neomoon-fold-glyph-map
  (define-keymap
    "<down-mouse-1>" #'neomoon-fold-hold
    "<mouse-1>" #'mouse-set-point
    "<triple-mouse-1>" #'mouse-set-point
    "RET" #'neomoon-fold-activate
    "<return>" #'neomoon-fold-activate)
  "Keymap of a fold glyph: the hold, RET and plain clicks.")

(defun neomoon-fold-glyph (open &optional face command)
  "The glyph of a fold OPEN or closed, in FACE or `neomoon-fold-glyph'.
COMMAND toggles the fold when run with point on the glyph; holding the
glyph, or RET on it, runs it."
  (let ((glyph (propertize (if open neomoon-fold-open-glyph neomoon-fold-closed-glyph)
                           'face (or face 'neomoon-fold-glyph))))
    (when command
      (add-text-properties 0 1 `(neomoon-fold-command ,command keymap ,neomoon-fold-glyph-map
                                 mouse-face highlight help-echo "Hold to fold or unfold")
                           glyph))
    glyph))

(defun neomoon-fold-activate ()
  "Toggle the fold whose glyph is at point, at once."
  (interactive)
  (if-let* ((command (get-text-property (point) 'neomoon-fold-command)))
      (funcall command)
    (user-error "No fold here")))

(defun neomoon-fold--show(pos step)
  "Draw STEP (an index, or nil for the plain glyph) on the glyph at POS."
  (with-silent-modifications
    (if step
        (add-text-properties pos (1+ pos)
                             `(display ,(propertize (aref neomoon-fold-hold-steps step)
                                                    'face 'neomoon-fold-glyph-held)))
      (remove-text-properties pos (1+ pos) '(display nil)))))

(defun neomoon-fold--over-p (event window pos)
  "Whether the mouse EVENT is on the glyph at POS in WINDOW."
  (let ((end (event-end event)))
    (and (eq (posn-window end) window) (eql (posn-point end) pos))))

(defun neomoon-fold-hold (event)
  "Follow the press EVENT on a fold glyph; toggle the fold once held long enough.
A release before that, or off the glyph, cancels; a plain click only puts
point there."
  (interactive "e")
  (let* ((window (posn-window (event-start event)))
         (pos (posn-point (event-start event)))
         ;; the press may land in another window's buffer, or at its very end
         (command (and (integerp pos) (window-live-p window)
                       (with-current-buffer (window-buffer window)
                         (and (< pos (point-max))
                              (get-text-property pos 'neomoon-fold-command))))))
    (cond ((not (window-live-p window)))
          ((not (eq window (selected-window))) (select-window window))
          ((not command) (mouse-set-point event))
          (t (mouse-set-point event)
             (neomoon-fold--follow window pos command)))))

(defun neomoon-fold--follow (window pos command)
  "Fill the glyph at POS of WINDOW while held; once full, run COMMAND there.
The rest of the gesture is read to its release."
  (let* ((buffer (window-buffer window))
         (start (float-time))
         (steps (length neomoon-fold-hold-steps))
         (shown nil) (over t) (done nil))
    (unwind-protect
        (with-current-buffer buffer
          (track-mouse
            (while (let ((next (widgetry-read-event 0.03)))
                     (cond ((null next)
                            (unless (or done (not over))
                              (let ((age (- (float-time) start)))
                                (let ((step (min (1- steps)
                                                 (floor (* steps (/ age (max 0.01 neomoon-fold-hold-time)))))))
                                  (unless (eql step shown)
                                    (neomoon-fold--show pos (setq shown step))))
                                (when (>= age neomoon-fold-hold-time)
                                  (setq done t)
                                  (neomoon-fold--show pos nil)
                                  (save-excursion (goto-char pos) (funcall command)))))
                            t)
                           ((eq (car-safe next) 'mouse-movement)
                            (let ((now (neomoon-fold--over-p next window pos)))
                              (unless (or done (eq now over))
                                (setq over now start (float-time) shown nil)
                                (neomoon-fold--show pos nil)))
                            t)
                           ((and (mouse-event-p next) (memq 'down (event-modifiers next))) t)
                           ((mouse-event-p next) nil)
                           ((memq (car-safe next) '(switch-frame select-window help-echo
                                                    focus-in focus-out))
                            t)
                           (t nil))))))
      (when (and (not done) (buffer-live-p buffer))
        (with-current-buffer buffer (neomoon-fold--show pos nil))))))

(provide 'neomoon-fold)
;;; neomoon-fold.el ends here
