;;; neomoon-measure.el --- Measure the drawn look of a buffer, without a frame -*- lexical-binding: t -*-
;; SPDX-License-Identifier: Unlicense
;;; Commentary:
;; Tests that hold the look to numbers instead of screenshots: the effective text height of a
;; character (its faces from text properties and overlays, their :inherit chains, the `display'
;; height, strings shown in its place), the height of a line (its tallest glyph and its
;; `line-height'), and the WCAG contrast of two colours.  Heights are relative to `default'.
;;; Code:

(require 'cl-lib)
(require 'color)

(defun neomoon-measure--merge (height face)
  "HEIGHT (an absolute height) with FACE merged over it.
FACE is a face symbol, an attribute plist or a list of those (the first wins)."
  (cond ((null face) height)
        ((symbolp face)
         (if (facep face)
             (let ((h (face-attribute face :height nil t)))
               (cond ((integerp h) h)
                     ((floatp h) (* h height))
                     (t height)))
           height))
        ((keywordp (car face))
         (let* ((under (neomoon-measure--merge height (plist-get face :inherit)))
                (h (plist-get face :height)))
           (cond ((integerp h) h) ((floatp h) (* h under)) (t under))))
        ;; A list: the last is the lowest, each one before it merged over it
        (t (let ((h height))
             (dolist (f (reverse face) h)
               (setq h (neomoon-measure--merge h f)))))))

(defun neomoon-measure--faces (face)
  "FACE (a `face' property value) as a list of faces."
  (if (or (null face) (symbolp face) (keywordp (car-safe face))) (and face (list face)) face))

(defun neomoon-measure--base ()
  (let ((h (face-attribute 'default :height nil t)))
    (if (integerp h) h 100)))

(defun neomoon-measure--faces-at (pos &optional object)
  "The face list at POS of OBJECT, overlays first when OBJECT is a buffer."
  (append (and (null object)
               (delq nil (mapcan (lambda (o) (copy-sequence (neomoon-measure--faces (overlay-get o 'face))))
                                 (sort (overlays-at pos)
                                       (lambda (a b) (> (or (overlay-get a 'priority) 0)
                                                        (or (overlay-get b 'priority) 0)))))))
          (neomoon-measure--faces (get-text-property pos 'face object))
          (neomoon-measure--faces (get-text-property pos 'font-lock-face object))))

(defun neomoon-measure--string-max (string under)
  "The tallest glyph of STRING drawn with the faces UNDER beneath its own."
  (let ((best nil))
    (dotimes (i (length string))
      (let ((h (neomoon-measure--char string i under)))
        (when (and h (or (not best) (> h best))) (setq best h))))
    best))

(defun neomoon-measure--char (object pos under)
  "The relative height of the glyph at POS of OBJECT (a string, or nil: the buffer).
UNDER is a face list merged beneath, for display strings.  Nil for an invisible one."
  (let* ((faces (append (neomoon-measure--faces-at pos object) under))
         (display (get-text-property pos 'display object))
         (inv (get-text-property pos 'invisible object))
         (abs (neomoon-measure--merge (neomoon-measure--base) faces))
         (rel (/ (float abs) (neomoon-measure--base))))
    (cond ((and inv (invisible-p inv)) nil)
          ((stringp display) (neomoon-measure--string-max display faces))
          ((and (consp display) (eq (car display) 'height) (numberp (cadr display)))
           (if (floatp (cadr display)) (* rel (cadr display)) (* rel (/ (cadr display) 1.0))))
          ((and (consp display) (eq (car display) 'space)) rel)
          ((and (consp display) (consp (car display)) (eq (caar display) 'margin))
           (and (stringp (cadr display)) (neomoon-measure--string-max (cadr display) nil)))
          (t rel))))

(defun neomoon-measure-char (pos)
  "The relative height of the buffer's glyph at POS, nil when it is invisible."
  (neomoon-measure--char nil pos nil))

(defun neomoon-measure-line (&optional pos)
  "The relative height of the line at POS: its tallest glyph, its newline,
the before- and after-strings of its overlays and its `line-height'."
  (save-excursion
    (when pos (goto-char pos))
    (let* ((beg (line-beginning-position)) (end (line-end-position))
           (best 0.0))
      (cl-loop for p from beg to (min end (1- (point-max)))
               for h = (neomoon-measure-char p)
               when (and h (> h best)) do (setq best h))
      (dolist (o (overlays-in beg (1+ end)))
        (dolist (prop '(before-string after-string))
          (when-let* ((s (overlay-get o prop)) (h (neomoon-measure--string-max s nil)))
            (setq best (max best h)))))
      (let ((lh (and (< end (point-max)) (get-text-property end 'line-height))))
        (cond ((floatp lh) (setq best (* best lh)))
              ((and (consp lh) (floatp (car lh))) (setq best (* best (car lh))))))
      best)))

(defun neomoon-measure--faces-at-text (pos)
  "The face list of the buffer text at POS, with its `display' height as a face."
  (let ((display (get-text-property pos 'display)))
    (append (and (eq (car-safe display) 'height) (floatp (cadr display))
                 (list (list :height (cadr display))))
            (neomoon-measure--faces (get-text-property pos 'face))
            (neomoon-measure--faces (get-text-property pos 'font-lock-face)))))

(defun neomoon-measure-overlay (overlay)
  "The relative height of the text OVERLAY's `display' string shows.
The string is drawn over the faces of the buffer text it replaces."
  (let ((shown (overlay-get overlay 'display)))
    (and (stringp shown)
         (with-current-buffer (overlay-buffer overlay)
           (neomoon-measure--string-max
            shown (neomoon-measure--faces-at-text (overlay-start overlay)))))))

(defun neomoon-measure-luminance (colour)
  "The WCAG relative luminance of COLOUR."
  ;; A #rrggbb is read here: a batch Emacs has no display to resolve colours with
  (pcase-let ((`(,r ,g ,b) (if (string-match "\\`#\\([[:xdigit:]]\\{6\\}\\)\\'" colour)
                               (mapcar (lambda (i) (/ (string-to-number (substring colour i (+ i 2)) 16) 255.0))
                                       '(1 3 5))
                             (color-name-to-rgb colour))))
    (cl-flet ((lin (c) (if (<= c 0.03928) (/ c 12.92) (expt (/ (+ c 0.055) 1.055) 2.4))))
      (+ (* 0.2126 (lin r)) (* 0.7152 (lin g)) (* 0.0722 (lin b))))))

(defun neomoon-measure-contrast (fg bg)
  "The WCAG contrast ratio of colours FG and BG."
  (let ((a (neomoon-measure-luminance fg)) (b (neomoon-measure-luminance bg)))
    (/ (+ (max a b) 0.05) (+ (min a b) 0.05))))

(defun neomoon-measure-face-colour (face attr)
  "FACE's ATTR (:foreground or :background), inherited, falling back to `default'."
  (let ((c (face-attribute face attr nil 'default)))
    (if (or (null c) (eq c 'unspecified)) (face-attribute 'default attr nil t) c)))

(provide 'neomoon-measure)
;;; neomoon-measure.el ends here
