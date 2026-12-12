;;; claude-remote-swipe.el --- Horizontal swipes on the phone's touch screen -*- lexical-binding: t -*-

;; Android Emacs turns a touch into `touchscreen-begin', `touchscreen-update' and `touchscreen-end'
;; events and, when the finger did not drag, into a tap.  This watches the same events from an advice
;; of `touch-screen-handle-touch' and, when one finger lifts far to the side and not far up or down,
;; calls `claude-remote-swipe-function' with `left' or `right' and the window.  The events go on to
;; touch-screen.el unchanged, so taps, scrolling and pinching work as before.

(require 'subr-x)

(declare-function widgetry-button--press "widgetry-button")
(declare-function widgetry-chips-toggle "widgetry-chips")
(declare-function widgetry-read-event "widgetry-core")

(defcustom claude-remote-swipe-fraction 0.25
  "How far a swipe goes, as a fraction of the window's width."
  :type 'float :group 'claude)

(defcustom claude-remote-swipe-steepness 2.0
  "A swipe goes this many times further across than up or down."
  :type 'float :group 'claude)

(defvar claude-remote-swipe-function nil
  "Called with `left' or `right' and the window the finger went down in.")

(defvar claude-remote-swipe-active-function nil
  "Called with a window at touch-down; swipes are followed only when it returns
non-nil.  Nil means every window.")

(defvar claude-remote-swipe--start nil
  "The finger being followed: (ID WINDOW X Y), or nil.  A second finger ends it.")

(defun claude-remote-swipe--xy (position)
  "The pixel (X . Y) of the posn POSITION in its window, or nil."
  (let ((xy (ignore-errors (posn-x-y position))))
    (and (consp xy) (numberp (car xy)) (numberp (cdr xy)) xy)))

(defun claude-remote-swipe-direction (dx dy width)
  "`left', `right' or nil for a finger that moved DX and DY pixels in a window
WIDTH wide."
  (and (> width 0)
       (>= (abs dx) (* claude-remote-swipe-fraction width))
       (>= (abs dx) (* claude-remote-swipe-steepness (abs dy)))
       (if (< dx 0) 'left 'right)))

(defvar claude-remote-tap-distance)
(defvar claude-remote-tap-time)

(defvar claude-remote-tap--last nil
  "The latest touch: (BEGAN X Y MOVED), MOVED non-nil once a finger went past
`claude-remote-tap-distance' or a second finger came; nil before any touch.")

(defun claude-remote-tap-p ()
  "Non-nil when the latest touch was a tap: it stayed within
`claude-remote-tap-distance' pixels, with one finger, and lasted at most
`claude-remote-tap-time' seconds.  With no touch recorded (a key, a mouse) it
is non-nil.  For buttons that are plain text, which the widgetry advice below
does not reach."
  (or (null claude-remote-tap--last)
      (and (not (nth 3 claude-remote-tap--last))
           (<= (- (float-time) (nth 0 claude-remote-tap--last)) claude-remote-tap-time))))

(defun claude-remote-tap--note (event)
  "Record in `claude-remote-tap--last' what the touch EVENT says."
  (pcase event
    (`(touchscreen-begin (,_ . ,position))
     (let ((xy (claude-remote-swipe--xy position)))
       (setq claude-remote-tap--last (and xy (list (float-time) (car xy) (cdr xy) nil)))))
    (`(touchscreen-update ,points)
     (when claude-remote-tap--last
       (let ((xy (and points (claude-remote-swipe--xy (cdar points)))))
         (when (or (length> points 1)
                   (and xy (> (max (abs (- (car xy) (nth 1 claude-remote-tap--last)))
                                   (abs (- (cdr xy) (nth 2 claude-remote-tap--last))))
                              claude-remote-tap-distance)))
           (setf (nth 3 claude-remote-tap--last) t)))))
    (`(touchscreen-scroll . ,_)
     (when claude-remote-tap--last (setf (nth 3 claude-remote-tap--last) t)))
    (_ nil)))

(defun claude-remote-swipe-feed (event)
  "Follow the touch EVENT; at the lift of a swipe call
`claude-remote-swipe-function'.
Every kind of event is handled: the others are not ours and are left alone."
  (claude-remote-tap--note event)
  (pcase event
    (`(touchscreen-begin (,id . ,position))
     (let ((window (posn-window position)) (xy (claude-remote-swipe--xy position)))
       ;; a second finger is a pinch, not a swipe
       (setq claude-remote-swipe--start
             (and (null claude-remote-swipe--start) (windowp window) xy
                  (or (null claude-remote-swipe-active-function)
                      (funcall claude-remote-swipe-active-function window))
                  (list id window (car xy) (cdr xy))))))
    (`(touchscreen-update ,points)
     (when (and claude-remote-swipe--start (length> points 1))
       (setq claude-remote-swipe--start nil)))
    (`(touchscreen-end (,id . ,position) . ,rest)
     (when-let* ((start claude-remote-swipe--start)
                 ((eql id (nth 0 start))))
       (setq claude-remote-swipe--start nil)
       ;; a cancelled touch (the system took the finger) is no swipe
       (unless (car rest)
       (let* ((window (nth 1 start)) (xy (claude-remote-swipe--xy position))
              (direction (and xy (window-live-p window)
                              (claude-remote-swipe-direction (- (car xy) (nth 2 start)) (- (cdr xy) (nth 3 start))
                                                             (window-pixel-width window)))))
         (when (and direction claude-remote-swipe-function)
           (let ((fn claude-remote-swipe-function))
             ;; after the key translation that is running now
             (run-at-time 0 nil (lambda () (with-demoted-errors "swipe: %S" (funcall fn direction window))))))))))
    (_ nil)))

(defun claude-remote-swipe--advice (event &rest _)
  "Advice for `touch-screen-handle-touch': let `claude-remote-swipe-feed' see
EVENT.  Only watches: it never changes the event, the selection or the mark,
and returns nil."
  (condition-case err (claude-remote-swipe-feed event)
    (error (message "swipe: %S" err)))
  nil)

;;; A button is pressed by a tap, not by the start of a scroll

(defcustom claude-remote-tap-distance 10
  "Pixels a finger may move and still tap a button; farther it scrolls."
  :type 'integer :group 'claude)

(defcustom claude-remote-tap-time 0.4
  "Seconds a touch may last and still tap a plain button."
  :type 'number :group 'claude)

(defvar claude-remote-tap--press nil
  "While a button follows a touch: (FROM BEGAN PLAIN SCROLL LAST), else nil.
FROM is the touch's (X . Y), BEGAN its time, PLAIN non-nil for a button that
a long touch must not press, SCROLL non-nil for a hold, which keeps reading
a touch that scrolls, LAST the last (X . Y) seen.")

(defvar claude-remote-tap--scrolled nil
  "Non-nil once the touch being followed moved or lasted too far to tap.")

(defun claude-remote-tap--watch (event)
  "Return EVENT; note in `claude-remote-tap--scrolled' a touch that is no tap."
  (pcase-let ((`(,from ,began ,plain ,scroll ,last) claude-remote-tap--press))
    (pcase (car-safe event)
      ('touchscreen-scroll (setq claude-remote-tap--scrolled t))
      ('touchscreen-update
       (when-let* ((point (car-safe (cadr event)))
                   (xy (claude-remote-swipe--xy (cdr point))))
         (when (and from (> (max (abs (- (car xy) (car from)))
                                 (abs (- (cdr xy) (cdr from))))
                            claude-remote-tap-distance))
           (setq claude-remote-tap--scrolled t))
         ;; a hold took the touch from touch-screen.el: scroll for it
         (when (and scroll claude-remote-tap--scrolled last
                    (windowp (posn-window (cdr point)))
                    (fboundp 'touch-screen-scroll))
           (with-demoted-errors "tap scroll: %S"
             (funcall 'touch-screen-scroll
                      (list 'touchscreen-scroll (posn-window (cdr point))
                            (- (car last) (car xy)) (- (cdr last) (cdr xy))))))
         (setf (nth 4 claude-remote-tap--press) xy)))
      ('touchscreen-end
       (when (and plain (> (- (float-time) began) claude-remote-tap-time))
         (setq claude-remote-tap--scrolled t))))
    event))

(defun claude-remote-tap--follow (fn from plain scroll &rest args)
  "Call FN on ARGS while watching the touch that began at FROM."
  (let ((claude-remote-tap--press (list from (float-time) plain scroll from))
        (claude-remote-tap--scrolled nil))
    (dolist (reader '(widgetry-read-event read-event))
      (advice-add reader :filter-return #'claude-remote-tap--watch))
    (unwind-protect (apply fn args)
      (dolist (reader '(widgetry-read-event read-event))
        (advice-remove reader #'claude-remote-tap--watch)))))

(defun claude-remote-tap--drag (fn event widget)
  "Around advice for `widgetry-button--drag-confirm' (FN, EVENT, WIDGET)."
  (if (not (bound-and-true-p touch-screen-events-received))
      (funcall fn event widget)
    (claude-remote-tap--follow
     fn (ignore-errors (posn-x-y (event-start event)))
     (not (widget-get widget :confirm)) nil event widget)))

(defun claude-remote-tap--touch (fn event &optional segment)
  "Around advice for `widgetry-button-touch' (FN, EVENT, SEGMENT)."
  (claude-remote-tap--follow
   fn (ignore-errors (posn-x-y (cdr (cadr event)))) nil t event segment))

(defun claude-remote-tap--press-guard (fn &rest args)
  "Around advice: call FN on ARGS unless the touch being followed scrolled."
  (unless claude-remote-tap--scrolled (apply fn args)))

(defconst claude-remote-tap-commands
  '(widgetry-chips-toggle widgetry-toggle-drag widgetry-scene-describe widgetry-text-edit)
  "Widget click commands a touch that scrolled must not run.
Buttons guard themselves.")

(defun claude-remote-tap--click-guard (fn &rest args)
  "Around advice: call FN on ARGS only for a tap when the event came from a touch."
  (when (or (not (bound-and-true-p touch-screen-events-received))
            (claude-remote-tap-p))
    (apply fn args)))

(defun claude-remote-swipe-setup ()
  "Watch the touch events for swipes and taps."
  (dolist (command claude-remote-tap-commands)
    (advice-add command :around #'claude-remote-tap--click-guard))
  (advice-add 'widgetry-button--drag-confirm :around #'claude-remote-tap--drag)
  (advice-add 'widgetry-button-touch :around #'claude-remote-tap--touch)
  (dolist (press '(widgetry-button--press widgetry-button--do-press))
    (advice-add press :around #'claude-remote-tap--press-guard))
  (advice-add 'touch-screen-handle-touch :before #'claude-remote-swipe--advice))

(provide 'claude-remote-swipe)
;;; claude-remote-swipe.el ends here
