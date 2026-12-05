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
(require 'nm-apps)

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

(defun nm-phone-touch-install ()
  "Keep the compose sheet and the keyboard following the selection."
  (add-hook 'window-selection-change-functions #'nm-phone-touch--selected))

(nm-app phone-touch :points ((nm-start-hook . nm-phone-touch-install)))

(provide 'nm-phone-touch)
;;; nm-phone-touch.el ends here
