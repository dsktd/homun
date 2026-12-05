;;; neomoon-neomacs-fx.el --- Renderer effects of Neomoon on Neomacs -*- lexical-binding: t; -*-

;; This is free and unencumbered software released into the public domain.

;;; Commentary:

;; One switch, `neomoon-neomacs-fx', sets the Neomacs renderer's effects for Neomoon through
;; `neomacs-effect-set': a quiet cursor motion, a short crossfade when a window shows another buffer
;; (the transcript and the stage switch buffers in their windows), and short window open, close and
;; resize animations.  On GNU Emacs, or a Neomacs without a renderer, it does nothing.

;;; Code:

(require 'homun-obsolete)

(declare-function neomacs-effect-set "neomacs-effects")

(defun neomoon-neomacs-fx--available-p ()
  "Non-nil where the renderer's effect registry answers."
  (fboundp 'neomacs-effect-set))

(defgroup neomoon-neomacs-fx nil "Neomacs renderer effects of Neomoon." :group 'applications)

(defcustom neomoon-neomacs-fx t
  "Whether Neomoon sets the Neomacs renderer's effects.  Nil turns ours off."
  :type 'boolean :group 'neomoon-neomacs-fx
  :initialize #'custom-initialize-default
  :set (lambda (symbol value) (set-default symbol value) (neomoon-neomacs-fx-apply)))

(defcustom neomoon-neomacs-fx-cursor '(:enabled t :style ease-out-cubic :duration 0.08 :trail-size 0.0)
  "Properties of `cursor-motion': a short glide, no trail or particles."
  :type 'plist :group 'neomoon-neomacs-fx)

(defcustom neomoon-neomacs-fx-buffer-transition
  '(:enabled t :effect crossfade :duration 0.12 :easing ease-out-quad)
  "Properties of `buffer-transition': a short crossfade."
  :type 'plist :group 'neomoon-neomacs-fx)

(defcustom neomoon-neomacs-fx-windows
  '((window-open :enabled t :duration 0.12)
    (window-close :enabled t :duration 0.1)
    (window-resize :enabled t :duration 0.12))
  "Properties of the window animations, one (EFFECT . PROPERTIES) each."
  :type '(alist :key-type symbol :value-type plist) :group 'neomoon-neomacs-fx)

(defconst neomoon-neomacs-fx--scroll '(:enabled nil)
  "The scroll transition, always off.
Neomoon turned the renderer's scroll slide off (e6fa9933): it fights the
precision scroll local patch, which sends the wheel as pixel deltas and would
see each pixel animated again.  Not a defcustom on purpose.")

(defun neomoon-neomacs-fx-apply ()
  "Push the effects to the renderer, or switch ours off, per `neomoon-neomacs-fx'.
Return non-nil when it set them on."
  (when (neomoon-neomacs-fx--available-p)
    (if neomoon-neomacs-fx
        (progn
          (apply #'neomacs-effect-set 'cursor-motion neomoon-neomacs-fx-cursor)
          (apply #'neomacs-effect-set 'buffer-transition neomoon-neomacs-fx-buffer-transition)
          (pcase-dolist (`(,effect . ,props) neomoon-neomacs-fx-windows)
            (apply #'neomacs-effect-set effect props))
          (apply #'neomacs-effect-set 'scroll-transition neomoon-neomacs-fx--scroll)
          t)
      (neomacs-effect-set 'buffer-transition :enabled nil)
      (dolist (effect (mapcar #'car neomoon-neomacs-fx-windows))
        (neomacs-effect-set effect :enabled nil))
      (neomacs-effect-set 'scroll-transition :enabled nil)
      nil)))

(ignore-errors (neomoon-neomacs-fx-apply))

(provide 'neomoon-neomacs-fx)
;;; neomoon-neomacs-fx.el ends here
