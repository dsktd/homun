;;; neomoon-flanks.el --- Lab: the flanked cockpit layout -*- lexical-binding: t -*-

;; An experiment, off until `neomoon-layout-flanks-mode' is turned on.  A thin preset over the
;; flanks of neomoon-layout.el (`neomoon-layout-flank-function'): in the wide shape the
;; board is the left flank and the stage the right one, showing
;; `*homun: activity*' following the main session.  The transcript and the compose box stay the
;; main window, split vertically, centred at `neomoon-layout-flanks-text-width' columns through
;; window margins.  The flank widths are fractions of the frame.  The preset sets variables and
;; hooks only, no advice.  The flanked arrangement is never written to the saved layouts, and
;; turning the mode off puts the layout back that was there when it went on.
;;
;; Load it, then turn it on:
;;   (load "<homun>/container/experiments/flanks/neomoon-flanks.el")
;;   M-x neomoon-layout-flanks-mode

;;; Code:

(require 'cl-lib)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'neomoon-layout)

(declare-function neomoon-activity-buffer-get "neomoon-activity")
(declare-function neomoon-activity--main-target "neomoon-activity")

(defgroup neomoon-flanks nil "The flanked cockpit layout (a lab)." :group 'neomoon-layout)

(defcustom neomoon-layout-flanks-text-width 0.96
  "Width of the centred transcript and compose box between the flanks.
An integer is columns, a float from 0 to 1 a fraction of the main window."
  :type '(choice integer float) :group 'neomoon-flanks)

(defcustom neomoon-layout-flanks-left-width 0.19
  "Width of the left flank, the board.
An integer is columns, a float from 0 to 1 a fraction of the frame width."
  :type '(choice integer float) :group 'neomoon-flanks)

(defcustom neomoon-layout-flanks-right-width 0.32
  "Width of the right flank, the stage with the activity feed.
An integer is columns, a float from 0 to 1 a fraction of the frame width."
  :type '(choice integer float) :group 'neomoon-flanks)

(defvar neomoon-layout-flanks-mode)

(defun neomoon-flanks--windows (&optional frame)
  "The flank windows of FRAME as ((SIDE . WINDOW) ...): board left, stage right."
  (when (eq (neomoon-layout--shape frame) 'wide)
    (delq nil (list (when-let* ((w (neomoon-layout-window 'board frame))) (cons 'left w))
                    (when-let* ((w (neomoon-layout-window 'stage frame))) (cons 'right w))))))

(defun neomoon-flanks-active-p (&optional frame)
  "Non-nil when the mode is on and FRAME (default the selected one) has its flanks."
  (and neomoon-layout-flanks-mode (neomoon-flanks--windows frame) t))

(defun neomoon-flanks--resolve (configured whole)
  "CONFIGURED as columns: a float is that fraction of WHOLE columns."
  (if (floatp configured) (round (* configured whole)) configured))

(defun neomoon-flanks--columns (configured &optional frame)
  "CONFIGURED (columns or a fraction) as columns of FRAME, at most half its width."
  (let ((width (frame-width frame)))
    (max 8 (min (neomoon-flanks--resolve configured width) (/ width 2)))))

;;;; The routing: the board left, the stage right

(defun neomoon-flanks--sides (shape)
  "`neomoon-layout-flank-function' of the preset: the board and the stage."
  (when (eq shape 'wide)
    `((board left . ,(neomoon-flanks--columns neomoon-layout-flanks-left-width))
      (stage right . ,(neomoon-flanks--columns neomoon-layout-flanks-right-width)))))

;;;; Centring and fixed widths

(defun neomoon-flanks-centre (&optional frame)
  "Centre the transcript and compose windows of FRAME at the text width."
  (when (neomoon-flanks-active-p frame)
    (dolist (region '(transcript compose))
      (when-let* ((window (neomoon-layout-window region frame)))
        (let* ((margins (window-margins window))
               (total (+ (window-body-width window) (or (car margins) 0) (or (cdr margins) 0)))
               (text (neomoon-flanks--resolve neomoon-layout-flanks-text-width total))
               (margin (max 0 (/ (- total text) 2))))
          (unless (and (eql margin (or (car margins) 0)) (eql margin (or (cdr margins) 0)))
            (set-window-margins window margin margin)))))))

(defun neomoon-flanks-fix-widths (&optional frame)
  "Give the flank windows of FRAME their configured widths again."
  (pcase-dolist (`(,side . ,window) (neomoon-flanks--windows frame))
    (let* ((want (neomoon-flanks--columns (if (eq side 'left) neomoon-layout-flanks-left-width
                                          neomoon-layout-flanks-right-width)
                                        frame))
           (delta (- want (window-total-width window))))
      (unless (zerop delta)
        (let ((window-size-fixed nil))
          (ignore-errors (window-resize window delta t)))
        (window-preserve-size window t t))))
  (neomoon-flanks-centre frame))

;;;; Filling

(defun neomoon-flanks-stage ()
  "Fill the stage region, the right flank: the activity of the main session."
  (require 'neomoon-activity)
  (when-let* ((window (neomoon-layout-window 'stage)))
    (neomoon-layout-show
     (neomoon-activity-buffer-get (neomoon-activity--main-target)) window)))

(defvar neomoon-flanks--previous nil
  "The state before the mode: a plist of :stage-function, :side-function,
:saved-shape-function and :window-state (FRAME . STATE).")

(defun neomoon-flanks--saved-shape-p (shape)
  "The flanked wide layout is not saved."
  (not (eq shape 'wide)))

(defun neomoon-flanks--enable ()
  "Switch on: remember what the preset replaces, set it, rebuild the wide layout."
  (setq neomoon-flanks--previous
        (list :stage-function neomoon-layout-stage-function
              :flank-function neomoon-layout-flank-function
              :saved-shape-function neomoon-layout-saved-shape-function
              :window-state (when (neomoon-layout--windows)
                              (cons (selected-frame) (window-state-get (frame-root-window) t)))))
  (setq neomoon-layout-stage-function #'neomoon-flanks-stage
        neomoon-layout-flank-function #'neomoon-flanks--sides
        neomoon-layout-saved-shape-function #'neomoon-flanks--saved-shape-p)
  (neomoon-layout--install)
  (add-hook 'window-size-change-functions #'neomoon-flanks-centre)
  (add-hook 'neomoon-layout-rescale-hook #'neomoon-flanks-fix-widths)
  (when (and (neomoon-layout--windows) (eq (neomoon-layout--pick nil (neomoon-layout--shape)) 'wide))
    (neomoon-layout-apply t)))

(defun neomoon-flanks--disable ()
  "Switch off: restore what the preset replaced, and the layout that was there."
  (remove-hook 'window-size-change-functions #'neomoon-flanks-centre)
  (remove-hook 'neomoon-layout-rescale-hook #'neomoon-flanks-fix-widths)
  (pcase-let (((map :stage-function :flank-function :saved-shape-function :window-state)
               neomoon-flanks--previous))
    (setq neomoon-layout-stage-function stage-function
          neomoon-layout-flank-function (or flank-function #'neomoon-layout--flanks)
          neomoon-layout-saved-shape-function saved-shape-function
          neomoon-flanks--previous nil)
    (neomoon-layout--install)
    (dolist (w (window-list nil 'no-minibuf)) (set-window-margins w nil nil))
    (when (and (neomoon-flanks--windows) window-state (eq (car window-state) (selected-frame)))
      (let ((neomoon-layout--busy t) (ignore-window-parameters t))
        (neomoon-layout--state-put (cdr window-state))
        (mapc #'neomoon-layout--lock-window (neomoon-layout--marked))))))

;;;###autoload
(define-minor-mode neomoon-layout-flanks-mode
  "Flank the cockpit: board left, activity feed right, transcript between.
A lab: it changes the wide layout only, and turning it off brings back the layout
that was there."
  :global t :group 'neomoon-flanks
  (if neomoon-layout-flanks-mode (neomoon-flanks--enable) (neomoon-flanks--disable)))

(load (expand-file-name "neomoon-flanks-fold" (file-name-directory (or load-file-name buffer-file-name)))
      nil t)

(provide 'neomoon-flanks)
;;; neomoon-flanks.el ends here
