;;; homun-flanks.el --- Lab: the flanked cockpit layout -*- lexical-binding: t -*-

;; An experiment, off until `neomoon-layout-flanks-mode' is turned on.  A thin preset over the
;; side-window routing of neomoon-layout.el (`neomoon-layout-side-function'): in the wide shape the
;; board is the left side window (slot 0) and the stage the right one (slot 1), showing
;; `*homun: activity*' following the main session.  The transcript and the compose box stay the
;; main window, split vertically, centred at `neomoon-layout-flanks-text-width' columns through
;; window margins.  The flank widths are fractions of the frame.  The preset sets variables and
;; hooks only, no advice.  The flanked arrangement is never written to the saved layouts, and
;; turning the mode off puts the layout back that was there when it went on.
;;
;; Load it, then turn it on:
;;   (load "<homun>/container/experiments/flanks/homun-flanks.el")
;;   M-x neomoon-layout-flanks-mode

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'neomoon-layout)

(declare-function neomoon-activity-buffer-get "neomoon-activity")
(declare-function neomoon-activity--main-target "neomoon-activity")

(defgroup homun-flanks nil "The flanked cockpit layout (a lab)." :group 'neomoon-layout)

(defcustom neomoon-layout-flanks-text-width 0.96
  "Width of the centred transcript and compose box between the flanks.
An integer is columns, a float from 0 to 1 a fraction of the main window."
  :type '(choice integer float) :group 'homun-flanks)

(defcustom neomoon-layout-flanks-left-width 0.19
  "Width of the left flank, the board.
An integer is columns, a float from 0 to 1 a fraction of the frame width."
  :type '(choice integer float) :group 'homun-flanks)

(defcustom neomoon-layout-flanks-right-width 0.32
  "Width of the right flank, the stage with the activity feed.
An integer is columns, a float from 0 to 1 a fraction of the frame width."
  :type '(choice integer float) :group 'homun-flanks)

(defvar neomoon-layout-flanks-mode)

(defun homun-flanks--windows (&optional frame)
  "The flank windows of FRAME: region windows that are also side windows."
  (seq-filter (lambda (w) (and (window-parameter w 'window-side)
                               (window-parameter w 'homun-region)))
              (window-list frame 'no-minibuf)))

(defun homun-flanks-active-p (&optional frame)
  "Non-nil when the mode is on and FRAME (default the selected one) has its flanks."
  (and neomoon-layout-flanks-mode
       (eq 'left (window-parameter (neomoon-layout-window 'board frame) 'window-side))))

(defun homun-flanks--resolve (configured whole)
  "CONFIGURED as columns: a float is that fraction of WHOLE columns."
  (if (floatp configured) (round (* configured whole)) configured))

(defun homun-flanks--columns (configured &optional frame)
  "CONFIGURED (columns or a fraction) as columns of FRAME, at most half its width."
  (let ((width (frame-width frame)))
    (max 8 (min (homun-flanks--resolve configured width) (/ width 2)))))

;;;; The routing: the board left, the stage right

(defun homun-flanks--sides (shape)
  "`neomoon-layout-side-function' of the preset: the board and the stage as flanks."
  (when (eq shape 'wide)
    `((board (side . left) (slot . 0)
             (window-width . ,(homun-flanks--columns neomoon-layout-flanks-left-width)))
      (stage (side . right) (slot . 1)
             (window-width . ,(homun-flanks--columns neomoon-layout-flanks-right-width))))))

;;;; Centring and fixed widths

(defun homun-flanks-centre (&optional frame)
  "Centre the transcript and compose windows of FRAME at the text width."
  (when (homun-flanks-active-p frame)
    (dolist (region '(transcript compose))
      (when-let* ((window (neomoon-layout-window region frame))
                  ((not (window-parameter window 'window-side))))
        (let* ((margins (window-margins window))
               (total (+ (window-body-width window) (or (car margins) 0) (or (cdr margins) 0)))
               (text (homun-flanks--resolve neomoon-layout-flanks-text-width total))
               (margin (max 0 (/ (- total text) 2))))
          (unless (and (eql margin (or (car margins) 0)) (eql margin (or (cdr margins) 0)))
            (set-window-margins window margin margin)))))))

(defun homun-flanks-fix-widths (&optional frame)
  "Give the flank windows of FRAME their configured widths again."
  (dolist (window (homun-flanks--windows frame))
    (let* ((side (window-parameter window 'window-side))
           (want (homun-flanks--columns (if (eq side 'left) neomoon-layout-flanks-left-width
                                          neomoon-layout-flanks-right-width)
                                        frame))
           (delta (- want (window-total-width window))))
      (unless (zerop delta)
        (let ((window-size-fixed nil))
          (ignore-errors (window-resize window delta t)))
        (window-preserve-size window t t))))
  (homun-flanks-centre frame))

;;;; Filling

(defun homun-flanks-stage ()
  "Fill the stage region, the right flank: the activity of the main session."
  (require 'neomoon-activity)
  (when-let* ((window (neomoon-layout-window 'stage)))
    (neomoon-layout-show
     (neomoon-activity-buffer-get (neomoon-activity--main-target)) window)))

(defvar homun-flanks--previous nil
  "The state before the mode: a plist of :stage-function, :side-function,
:saved-shape-function and :window-state (FRAME . STATE).")

(defun homun-flanks--saved-shape-p (shape)
  "The flanked wide layout is not saved."
  (not (eq shape 'wide)))

(defun homun-flanks--enable ()
  "Switch on: remember what the preset replaces, set it, rebuild the wide layout."
  (setq homun-flanks--previous
        (list :stage-function neomoon-layout-stage-function
              :side-function neomoon-layout-side-function
              :saved-shape-function neomoon-layout-saved-shape-function
              :window-state (when (neomoon-layout--windows)
                              (cons (selected-frame) (window-state-get (frame-root-window) t)))))
  (setq neomoon-layout-stage-function #'homun-flanks-stage
        neomoon-layout-side-function #'homun-flanks--sides
        neomoon-layout-saved-shape-function #'homun-flanks--saved-shape-p)
  (neomoon-layout--install)
  (add-hook 'window-size-change-functions #'homun-flanks-centre)
  (add-hook 'neomoon-layout-rescale-hook #'homun-flanks-fix-widths)
  (when (and (neomoon-layout--windows) (eq (neomoon-layout--pick nil (neomoon-layout--shape)) 'wide))
    (neomoon-layout-apply t)))

(defun homun-flanks--disable ()
  "Switch off: restore what the preset replaced, and the layout that was there."
  (remove-hook 'window-size-change-functions #'homun-flanks-centre)
  (remove-hook 'neomoon-layout-rescale-hook #'homun-flanks-fix-widths)
  (pcase-let (((map :stage-function :side-function :saved-shape-function :window-state)
               homun-flanks--previous))
    (setq neomoon-layout-stage-function stage-function
          neomoon-layout-side-function (or side-function #'neomoon-layout--right-column)
          neomoon-layout-saved-shape-function saved-shape-function
          homun-flanks--previous nil)
    (neomoon-layout--install)
    (dolist (w (window-list nil 'no-minibuf)) (set-window-margins w nil nil))
    (when (and (eq 'left (window-parameter (neomoon-layout-window 'board) 'window-side))
               window-state (eq (car window-state) (selected-frame)))
      (let ((neomoon-layout--busy t) (ignore-window-parameters t))
        (neomoon-layout--state-put (cdr window-state))
        (dolist (r (neomoon-layout--windows)) (neomoon-layout--lock-window (cdr r)))))))

;;;###autoload
(define-minor-mode neomoon-layout-flanks-mode
  "Flank the cockpit: board left, activity feed right, transcript between.
A lab: it changes the wide layout only, and turning it off brings back the layout
that was there."
  :global t :group 'homun-flanks
  (if neomoon-layout-flanks-mode (homun-flanks--enable) (homun-flanks--disable)))

(load (expand-file-name "homun-flanks-fold" (file-name-directory (or load-file-name buffer-file-name)))
      nil t)

(provide 'homun-flanks)
;;; homun-flanks.el ends here
