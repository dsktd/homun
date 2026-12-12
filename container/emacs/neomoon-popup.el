;;; neomoon-popup.el --- Shared look of Neomoon's child-frame popups -*- lexical-binding: t -*-

;; Neomacs draws a child frame with rounded corners and a soft shadow when it is given the
;; `child-frame-corner-radius', `child-frame-shadow' and `child-frame-shadow-opacity' frame
;; parameters.  GNU Emacs ignores parameters it does not know, so the same alist is safe there.
;; Every popup (wisp chat, wisp help, the view picker, the phone dialogs) takes its parameters
;; from here.

;;; Code:

(defgroup neomoon-popup nil "Look of Neomoon's child-frame popups." :group 'neomoon)

(defcustom neomoon-popup-corner-radius 10
  "Corner radius in pixels of a popup child frame."
  :type 'natnum :group 'neomoon-popup)

(defcustom neomoon-popup-shadow 16
  "Shadow blur in pixels of a popup child frame."
  :type 'natnum :group 'neomoon-popup)

(defcustom neomoon-popup-shadow-opacity 0.35
  "Shadow opacity (0 to 1) of a popup child frame."
  :type 'number :group 'neomoon-popup)

(defun neomoon-popup-parameters ()
  "Frame parameters that round and shadow a popup child frame."
  `((child-frame-corner-radius . ,neomoon-popup-corner-radius)
    (child-frame-shadow . ,neomoon-popup-shadow)
    (child-frame-shadow-opacity . ,neomoon-popup-shadow-opacity)))

(provide 'neomoon-popup)
;;; neomoon-popup.el ends here
