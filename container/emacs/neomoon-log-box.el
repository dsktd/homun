;;; neomoon-log-box.el --- Log output as a distinct box -*- lexical-binding: t -*-

;; Raw log or command output inside a view (the Updates page's stage.log, an agent's last
;; output) is drawn by `neomoon-log-box-insert': a header naming its source, then its lines, all
;; on the `neomoon-log-box' face (fixed pitch on the theme's secondary background, extended to
;; the window edge), so it reads as one block apart from the view's own text.  A log longer
;; than its limit shows its tail and a "N more lines" button that unfolds the rest in place.
;; Every face inherits the theme; nothing graphic, so a tty and the phone draw it the same.

;;; Code:

(require 'neomoon-button)
(require 'cl-lib)

(defgroup neomoon-log-box nil "Log output drawn as a box." :group 'faces)

(defface neomoon-log-box '((t :inherit (fixed-pitch secondary-selection) :extend t))
  "The background and font of a log box: its header and every line."
  :group 'neomoon-log-box)

(defface neomoon-log-box-header '((t :inherit shadow))
  "The source line at the top of a log box."
  :group 'neomoon-log-box)

(defconst neomoon-log-box-indent "  " "Left padding of each line of a log box.")

(defun neomoon-log-box--line (text)
  "Insert TEXT as one padded line of the box."
  (insert neomoon-log-box-indent text "\n"))

(defun neomoon-log-box--face ()
  "The default background of a graphic frame raised 6% towards its foreground
\(a tty's 8 colours make a dark ground blue); with none, `neomoon-log-box'."
  (let* ((frame (seq-find #'display-graphic-p (cons (selected-frame) (frame-list))))
         (bg (and frame (color-values (face-background 'default frame t) frame)))
         (fg (and frame (color-values (face-foreground 'default frame t) frame))))
    (if (not (and bg fg))
        'neomoon-log-box
      (list :background (apply #'format "#%02X%02X%02X"
                               (cl-mapcar (lambda (b f) (round (/ (+ b (* 0.06 (- f b))) 257.0))) bg fg))
            :extend t :inherit 'fixed-pitch))))

(defun neomoon-log-box--box (start)
  "Put the box face and marker from START to point, under the faces already there."
  (add-face-text-property start (point) (neomoon-log-box--face) t)
  (put-text-property start (point) 'neomoon-log-box t))

(defun neomoon-log-box--unfold (widget rows)
  "Replace the fold WIDGET's line with the ROWS it hid."
  (let ((inhibit-read-only t) (overlay (widget-get widget :widgetry-overlay)) start)
    (save-excursion
      (goto-char (overlay-start overlay))
      (setq start (line-beginning-position))
      (delete-overlay overlay)
      (delete-region start (line-beginning-position 2))
      (mapc #'neomoon-log-box--line rows)
      (neomoon-log-box--box start))))

(defun neomoon-log-box-insert (source rows &optional max)
  "Insert a log box at point: a header line SOURCE, then ROWS (strings, faces
kept).  With MAX, only the last MAX rows show, after a button that
unfolds the rest."
  (let ((start (point))
        (hidden (and max (> (length rows) max) (butlast rows max))))
    (neomoon-log-box--line (propertize source 'face 'neomoon-log-box-header))
    (when hidden
      (insert neomoon-log-box-indent)
      (let (fold)
        (setq fold (neomoon-button-insert (format "%d more lines" (length hidden)) 'secondary
                                          (lambda () (neomoon-log-box--unfold fold hidden))
                                          :help "Show the earlier lines")))
      (insert "\n"))
    (mapc #'neomoon-log-box--line (if hidden (last rows max) rows))
    (neomoon-log-box--box start)))

(provide 'neomoon-log-box)
;;; neomoon-log-box.el ends here
