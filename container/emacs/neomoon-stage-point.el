;;; neomoon-stage-point.el --- Pointing: file pulses, transcript anchors, snapshot chips -*- lexical-binding: t -*-

;; Three ways the Stage and the rest of Neomoon point at each other:
;; - `neomoon-stage-pulse-file' flashes a line range of a file buffer, by overlay, without
;;   moving point or any window (`stage focus target=file:PATH:FROM[-TO]').
;; - A transcript link [text](homun:stage/SCENE/NODE) is an anchor: hovering it highlights the
;;   node in the scene buffer, hovering the node highlights the prose.
;; - [text](homun:stage/SCENE) is a chip: while the scene is open it hovers like an anchor,
;;   once closed a click opens its last state read-only.

(require 'homun-obsolete)
(require 'cl-lib)
(require 'neomoon-stage-store)
(require 'neomoon-button)

(defvar neomoon-stage-anchor-map)         ; defined below, with its commands

(defface neomoon-stage-pulse '((t :inherit highlight :extend t)) "A pulsed region of a buffer." :group 'neomoon-layout)
(defface neomoon-stage-anchor '((t :inherit link :underline (:style dots))) "A transcript anchor." :group 'neomoon-layout)
(defcustom neomoon-stage-pulse-seconds 2.0 "How long a pulse or a hover highlight stays." :type 'number :group 'neomoon-layout)

(defvar neomoon-stage--marks nil "The overlays of the current pulse or hover highlight.")
(defvar neomoon-stage--mark-timer nil)

(defun neomoon-stage--unmark ()
  (mapc #'delete-overlay neomoon-stage--marks)
  (setq neomoon-stage--marks nil)
  (when (timerp neomoon-stage--mark-timer) (cancel-timer neomoon-stage--mark-timer))
  (setq neomoon-stage--mark-timer nil))

(defun neomoon-stage--mark (buffer from to)
  (let ((o (make-overlay from to buffer)))
    (overlay-put o 'face 'neomoon-stage-pulse)
    (overlay-put o 'priority 1000)
    (push o neomoon-stage--marks)))

(defun neomoon-stage--mark-later ()
  (setq neomoon-stage--mark-timer (run-at-time neomoon-stage-pulse-seconds nil #'neomoon-stage--unmark)))

;;; Files

(defun neomoon-stage-pulse-file (target)
  "Pulse the lines of TARGET, \"PATH:FROM[-TO]\", in the buffer visiting PATH; t when
shown.
Point, windows and the selected buffer stay as they are."
  (when (string-match "\\`\\(.+\\):\\([0-9]+\\)\\(?:-\\([0-9]+\\)\\)?\\'" target)
    (let* ((file (expand-file-name (match-string 1 target)))
           (from (string-to-number (match-string 2 target)))
           (to (if (match-string 3 target) (string-to-number (match-string 3 target)) from))
           (buf (find-buffer-visiting file)))
      (when (and buf (<= from to))
        (neomoon-stage--unmark)
        (with-current-buffer buf
          (save-excursion
            (save-restriction
              (widen)
              (goto-char (point-min))
              (forward-line (1- from))
              (let ((a (point)))
                (forward-line (1+ (- to from)))
                (neomoon-stage--mark buf a (point))))))
        (neomoon-stage--mark-later)
        t))))

;;; Anchors and chips

(defun neomoon-stage-anchor-text (label scene &optional node)
  "LABEL as the anchor of NODE (the chip of the scene, without NODE) of SCENE."
  (propertize (if (gethash scene neomoon-stage-scenes)
                  (propertize label 'face 'neomoon-stage-anchor)
                (neomoon-button label 'chip))
              'neomoon-stage-anchor (cons scene node)
              'help-echo #'neomoon-stage-hover
              'mouse-face 'highlight 'keymap neomoon-stage-anchor-map))

(defun neomoon-stage--regions (buffer prop pred)
  "The (FROM . TO) runs in BUFFER whose PROP value satisfies PRED."
  (with-current-buffer buffer
    (save-restriction
      (widen)
      (let ((pos (point-min)) runs)
        (while (< pos (point-max))
          (let ((end (or (next-single-property-change pos prop nil (point-max)) (point-max))))
            (when (funcall pred (get-text-property pos prop)) (push (cons pos end) runs))
            (setq pos end)))
        runs))))

(defun neomoon-stage-highlight (scene node)
  "Highlight NODE of SCENE in its buffer and its anchors in every buffer that has
them."
  (neomoon-stage--unmark)
  (when-let* ((b (get-buffer (neomoon-stage-buffer-name scene))))
    (dolist (r (neomoon-stage--regions b 'neomoon-stage-node (lambda (v) (and v (or (null node) (equal v node))))))
      (neomoon-stage--mark b (car r) (cdr r))))
  (dolist (b (buffer-list))
    (unless (string-prefix-p "*stage " (buffer-name b))
      (dolist (r (neomoon-stage--regions b 'neomoon-stage-anchor
                                       (lambda (v) (and v (equal (car v) scene) (or (null node) (equal (cdr v) node))))))
        (neomoon-stage--mark b (car r) (cdr r)))))
  (neomoon-stage--mark-later)
  (length neomoon-stage--marks))

(defun neomoon-stage-hover (_window object pos)
  "A `help-echo' function: highlight the counterpart of the anchor or node at POS
of OBJECT."
  (when (bufferp object)
    (with-current-buffer object
      (if-let* ((a (get-text-property pos 'neomoon-stage-anchor)))
          (neomoon-stage-highlight (car a) (cdr a))
        (when-let* ((n (get-text-property pos 'neomoon-stage-node))
                    (id neomoon-stage--id))
          (neomoon-stage-highlight id n)))))
  nil)

(defun neomoon-stage-snapshot-open (scene)
  "Show the last state of the closed SCENE in a read-only buffer; return the
buffer."
  (let* ((file (neomoon-stage--file scene t))
         (a (and (file-readable-p file)
                 (neomoon-stage-parse (with-temp-buffer (insert-file-contents file) (buffer-string)))))
         (buf (get-buffer-create (format "*stage snapshot %s*" scene))))
    (unless a (user-error "No closed scene %s" scene))
    (with-current-buffer buf
      (unless (derived-mode-p 'special-mode) (special-mode))
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize (format "%s (closed)\n" (or (alist-get 'title a) scene)) 'face 'bold))
        (neomoon-stage-insert (alist-get 'root a) 600 (neomoon-stage-env))
        (goto-char (point-min))))
    (pop-to-buffer buf)))

(defun neomoon-stage-anchor-activate ()
  "Open the closed scene of the chip at point, or focus the open one."
  (interactive)
  (when-let* ((a (get-text-property (point) 'neomoon-stage-anchor)))
    (if (gethash (car a) neomoon-stage-scenes)
        (neomoon-stage-focus (car a) (cdr a))
      (neomoon-stage-snapshot-open (car a)))))

(defvar neomoon-stage-anchor-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "RET") #'neomoon-stage-anchor-activate)
    (define-key m [mouse-1] #'neomoon-stage-anchor-activate)
    (require 'widgetry-click)
    (widgetry-click-bind m)))

(defun neomoon-stage-anchors-in (text)
  "TEXT with each [label](homun:stage/SCENE[/NODE]) link made an anchor or chip."
  (replace-regexp-in-string
   "\\[\\([^]\n]+\\)\\](\\(?:neomoon\\|homun\\):stage/\\([a-z0-9][a-z0-9_-]*\\)\\(?:/\\([A-Za-z0-9_.-]+\\)\\)?)"
   (lambda (m)
     (string-match "\\[\\([^]\n]+\\)\\](\\(?:neomoon\\|homun\\):stage/\\([^/)]+\\)\\(?:/\\([^)]+\\)\\)?)" m)
     (neomoon-stage-anchor-text (match-string 1 m) (match-string 2 m) (match-string 3 m)))
   text t t))

(provide 'neomoon-stage-point)
;;; neomoon-stage-point.el ends here
