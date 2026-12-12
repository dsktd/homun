;;; nm-phone-touch.el --- Touch handling: the compose sheet and the keyboard -*- lexical-binding: t -*-

;; An app of the remote client on a touch device (`nm-remote' names it in
;; `nm-apps' on Android).  The foot region, the compose box, is a bottom
;; sheet: its shape's few lines while another window is selected, tall while
;; it is, with the on-screen keyboard up only then.  Selecting a window is
;; the one signal (`window-selection-change-functions'), so there is no
;; timer (P9).  Scrolling and taps are Emacs's own touch support, and a tap
;; is mouse-1 to the shared views.  A frame without a foot region is left
;; alone.

;;; Code:

(require 'nm-region)
(require 'nm-state)
(require 'nm-sched)
(require 'nm-apps)
(require 'nm-catchup)

(defcustom nm-phone-touch-sheet-height 0.45
  "The fraction of the frame the compose sheet takes while it is selected."
  :type 'number :group 'nm)

(defun nm-phone-touch--selected (frame)
  "Grow the foot region of FRAME while it is selected, with the keyboard up."
  (with-selected-frame frame
    (let* ((sel (frame-selected-window frame)) (sheet (nm-region-window 'foot))
           (rest (and sheet (window-parameter sheet 'nm-touch-rest))))
      (when (and sheet (not (window-minibuffer-p sel)))
        (unless rest
          (set-window-parameter sheet 'nm-touch-rest (setq rest (window-total-height sheet))))
        (ignore-errors
          (window-resize sheet (- (if (eq sel sheet)
                                      (round (* nm-phone-touch-sheet-height (frame-height frame)))
                                    rest)
                                  (window-total-height sheet))))
        (when (fboundp 'frame-toggle-on-screen-keyboard)
          (frame-toggle-on-screen-keyboard frame (not (eq sel sheet))))))))

;;; A swipe across the catch-up reader steps it

(defconst nm-phone-touch-swipe-fraction 0.25
  "How far across the window a finger goes to swipe.")

(defvar nm-phone-touch--finger nil
  "The finger being followed: (ID WINDOW X Y), or nil.")

(defun nm-phone-touch--direction (dx dy width)
  "`left', `right' or nil for a finger that moved DX, DY in WIDTH pixels."
  (and (>= (abs dx) (* nm-phone-touch-swipe-fraction width))
       (>= (abs dx) (* 2 (abs dy)))
       (if (< dx 0) 'left 'right)))

(defun nm-phone-touch--watch (event &rest _)
  "Follow the touch EVENT; a swipe on the catch-up reader steps it.
Advice before `touch-screen-handle-touch': it only watches the event."
  (with-demoted-errors "swipe: %S"
    (pcase event
      (`(touchscreen-begin (,id . ,pos))
       (let ((xy (posn-x-y pos)) (win (posn-window pos)))
         (setq nm-phone-touch--finger
               (and (null nm-phone-touch--finger) (nm-get "ui/catchup")
                    (eq win (nm-region-window 'main))
                    (list id win (car xy) (cdr xy))))))
      (`(touchscreen-update ,points)
       (when (length> points 1) (setq nm-phone-touch--finger nil)))
      (`(touchscreen-end (,id . ,pos) . ,rest)
       (when-let* ((start nm-phone-touch--finger) ((eql id (car start))))
         (setq nm-phone-touch--finger nil)
         (when-let* (((not (car rest))) (xy (posn-x-y pos))
                     (dir (nm-phone-touch--direction
                           (- (car xy) (nth 2 start)) (- (cdr xy) (nth 3 start))
                           (window-pixel-width (nth 1 start)))))
           (nm-defer (lambda () (nm-catchup-swipe dir)) nil 'nm-phone-swipe))))))
  nil)

(defun nm-phone-touch-install ()
  "Keep the compose sheet and the keyboard following the selection.
Watch the touches for swipes."
  (add-hook 'window-selection-change-functions #'nm-phone-touch--selected)
  (advice-add 'touch-screen-handle-touch :before #'nm-phone-touch--watch))

(nm-app phone-touch :points ((nm-start-hook . nm-phone-touch-install)))

(provide 'nm-phone-touch)
;;; nm-phone-touch.el ends here
