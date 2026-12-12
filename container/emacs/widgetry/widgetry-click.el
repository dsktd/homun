;;; widgetry-click.el --- Fast clicks count as single presses -*- lexical-binding: t; -*-

;;; Commentary:

;; Within `double-click-time' Emacs sends double-mouse-1 or triple-mouse-1 (and
;; double-down-mouse-1 ...) instead of mouse-1, so a keymap that binds only the
;; single forms ignores a fast press.  `widgetry-click-bind' gives every
;; mouse-1 and down-mouse-1 binding of a keymap (also under a prefix such as
;; mode-line) the double and triple forms, so each physical press counts once.
;; A form bound already is left alone.

;;; Code:

(defconst widgetry-click-forms
  '((mouse-1 double-mouse-1 triple-mouse-1)
    (down-mouse-1 double-down-mouse-1 triple-down-mouse-1))
  "Each single form with the multi-click forms that must act as it.")

(defun widgetry-click--fill (map)
  "Bind the multi-click forms in MAP and the keymaps under it."
  (let ((parent (keymap-parent map))
        adds)
    ;; Only what MAP binds itself: an own press overrides the parent's
    (set-keymap-parent map nil)
    (map-keymap
     (lambda (key binding)
       (cond ((assq key widgetry-click-forms)
              (when binding (push (cons key binding) adds)))
             ((keymapp binding) (widgetry-click--fill binding))))
     map)
    (pcase-dolist (`(,key . ,binding) adds)
      (dolist (form (cdr (assq key widgetry-click-forms)))
        (unless (lookup-key map (vector form))
          (define-key map (vector form) binding))))
    (set-keymap-parent map parent)))

(defun widgetry-click-bind (map)
  "Make the fast clicks of MAP the single presses they follow; return MAP."
  (widgetry-click--fill map)
  map)

(provide 'widgetry-click)
;;; widgetry-click.el ends here
