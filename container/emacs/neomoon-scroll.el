;;; neomoon-scroll.el --- Smooth scrolling for desktop Neomoon -*- lexical-binding: t -*-

;; Pixel-precise wheel and touchpad scrolling with momentum, and interpolated page scrolling,
;; stepped every 4 ms so frames are limited by redisplay (about 2 ms on the big transcript, which
;; keeps 120 Hz and more).  pgtk has no frame-synchronization switch: GTK paints on the Wayland
;; frame clock.  The phone has its own touch glide (`claude-remote-momentum-setup') and is left alone.

;;; Code:

(require 'homun-obsolete)

(require 'pixel-scroll)

(defcustom neomoon-smooth-scroll t
  "Non-nil: smooth, interpolated scrolling on the desktop."
  :type 'boolean
  :group 'homun)

(defconst neomoon-smooth-scroll-remaps
  '((scroll-up-command . pixel-scroll-interpolate-down)
    (scroll-down-command . pixel-scroll-interpolate-up)
    (evil-scroll-page-down . pixel-scroll-interpolate-down)
    (evil-scroll-page-up . pixel-scroll-interpolate-up))
  "Page-scroll commands and their interpolated replacements.")

(defun neomoon-smooth-scroll-apply ()
  "Turn smooth scrolling on or off from `neomoon-smooth-scroll'; never on Android."
  (let ((on (and neomoon-smooth-scroll (not (eq system-type 'android)))))
    (setq pixel-scroll-precision-use-momentum on
          pixel-scroll-precision-interpolate-page on
          pixel-scroll-precision-interpolation-between-scroll 0.004
          pixel-scroll-precision-interpolation-total-time 0.1
          pixel-scroll-precision-interpolation-factor 2.0)
    (pixel-scroll-precision-mode (if on 1 -1))
    (pcase-dolist (`(,from . ,to) neomoon-smooth-scroll-remaps)
      (define-key global-map (vector 'remap from) (and on to)))))

(neomoon-smooth-scroll-apply)

(provide 'neomoon-scroll)
;;; neomoon-scroll.el ends here
