;;; nm-confirm.el --- Hold and drag to confirm a widget -*- lexical-binding: t -*-

;; The mouse gestures of a `nm-widget-button' with `:confirm' `hold' (risky
;; but recoverable) or `drag' (the worst).  From the keyboard both stay the
;; second press within `nm-widget-confirm-time'.
;;
;; No timer: a hold is measured by the timestamps of the press and release
;; events, a drag by their x positions.  `down-mouse-1' remembers the press
;; and lights the button; the `mouse-1' or `drag-mouse-1' that ends it
;; decides.  While held, an `nm-fx' glow fills over the hold time (a drag
;; lights a steady led); without the GPU, or with `nm-reduced-motion', the
;; echo area says what to do, and an early release shows a text bar of how
;; far it got.

;;; Code:

(require 'nm-widget)
(require 'nm-theme)

(declare-function nm-fx-mark "nm-fx")
(declare-function nm-fx-unmark "nm-fx")
(declare-function nm-fx-rgb "nm-fx")

(defcustom nm-confirm-hold-time 0.6 "Seconds to hold a `hold' button."
  :type 'number :group 'nm)

(defcustom nm-confirm-drag-distance nil
  "Pixels to drag a `drag' button left; nil for its own width."
  :type '(choice (const nil) natnum) :group 'nm)

(defvar nm-confirm--down nil
  "(KIND TIME X WINDOW POS) of the press being held or dragged, or nil.")

(defvar nm-confirm-map
  (define-keymap "<down-mouse-1>" #'nm-confirm-down "<mouse-1>" #'nm-confirm-up
    "<drag-mouse-1>" #'nm-confirm-up "<double-down-mouse-1>" #'nm-confirm-down
    "<double-mouse-1>" #'nm-confirm-up "RET" #'nm-widget-press)
  "The keymap of a hold or drag button.")

(setf (alist-get 'hold nm-widget-confirm-maps) nm-confirm-map
      (alist-get 'drag nm-widget-confirm-maps) nm-confirm-map)

(defun nm-confirm--span (win pos)
  "The start and end of the widget at POS in WIN's buffer."
  (with-current-buffer (window-buffer win)
    (let ((act (get-text-property pos 'nm-widget-act)))
      (cons (if (and (> pos (point-min)) (eq act (get-text-property (1- pos) 'nm-widget-act)))
                (previous-single-property-change pos 'nm-widget-act nil (point-min))
              pos)
            (next-single-property-change pos 'nm-widget-act nil (point-max))))))

(defun nm-confirm--width (win pos)
  "The pixels a drag of the widget at POS in WIN must go."
  (or nm-confirm-drag-distance
      (let ((s (nm-confirm--span win pos)))
        (* (- (cdr s) (car s)) (frame-char-width (window-frame win))))))

(defun nm-confirm--rect (win pos)
  "The frame rect of the widget at POS in WIN, or nil when off screen."
  (let ((s (nm-confirm--span win pos)) (e (window-inside-pixel-edges win)))
    (when-let* ((xy (pos-visible-in-window-p (car s) win t)))
      (list (+ (nth 0 e) (nth 0 xy)) (+ (nth 1 e) (nth 1 xy))
            (nm-confirm--width win pos) (frame-char-height (window-frame win))))))

(defun nm-confirm--hint (kind)
  "What to do with a button of KIND."
  (if (eq kind 'hold) (format "◉ Hold %gs to confirm" nm-confirm-hold-time)
    "◂ Drag left to confirm"))

(defun nm-confirm--show (kind win pos)
  "Light the button of KIND at POS in WIN: a GPU mark, else the hint."
  (unless (and (fboundp 'nm-fx-mark) (display-graphic-p)
               (let ((rect (nm-confirm--rect win pos)))
                 (and rect (if (eq kind 'hold)
                               (nm-fx-mark 'nm-confirm 'glow rect (nm-fx-rgb 'warn) :strength 0.5
                                           :duration nm-confirm-hold-time :restart t)
                             (nm-fx-mark 'nm-confirm 'led rect (nm-fx-rgb 'warn))))))
    (message "%s" (nm-confirm--hint kind))))

(defun nm-confirm--bar (share)
  "SHARE, 0 to 1, as a ten-step text bar."
  (let ((n (max 0 (min 10 (floor (* 10 share))))))
    (concat (make-string n ?▰) (make-string (- 10 n) ?▱))))

(defun nm-confirm-down (event)
  "Remember the press EVENT on a hold or drag button and light it."
  (interactive "e")
  (let* ((posn (event-start event)) (win (posn-window posn)) (pos (posn-point posn))
         (kind (and (window-live-p win) (integerp pos)
                    (get-text-property pos 'nm-widget-confirm (window-buffer win)))))
    (setq nm-confirm--down (and kind (list kind (posn-timestamp posn) (car (posn-x-y posn)) win pos)))
    (when kind (nm-confirm--show kind win pos))))

(defun nm-confirm--share (end)
  "How far the press ending at the posn END got, 1 or more to confirm."
  (pcase-let ((`(,kind ,t0 ,x0 ,win ,pos) nm-confirm--down))
    (cond ((not (eq (posn-window end) win)) 0)
          ((eq kind 'hold)
           (if (eq (get-text-property (or (posn-point end) 0) 'nm-widget-act (window-buffer win))
                   (get-text-property pos 'nm-widget-act (window-buffer win)))
               (if (and t0 (posn-timestamp end))
                   (/ (- (posn-timestamp end) t0) 1000.0 nm-confirm-hold-time)
                 0)
             0))
          (t (/ (float (- x0 (car (posn-x-y end)))) (max 1 (nm-confirm--width win pos)))))))

(defun nm-confirm-up (event)
  "End the press of a hold or drag button with EVENT: act, or say how far."
  (interactive "e")
  (when nm-confirm--down
    (pcase-let* ((`(,kind ,_ ,_ ,win ,pos) nm-confirm--down)
                 (share (nm-confirm--share (event-end event))))
      (setq nm-confirm--down nil)
      (when (fboundp 'nm-fx-unmark) (nm-fx-unmark 'nm-confirm))
      (if (>= share 1)
          (with-current-buffer (window-buffer win)
            (nm-widget-run (get-text-property pos 'nm-widget-act)))
        (message "%s %s" (nm-confirm--bar share) (nm-confirm--hint kind))))))

(provide 'nm-confirm)
;;; nm-confirm.el ends here
