;;; neomoon-stage-kit-buffer.el --- The stage's buffer node: an Emacs buffer's tail -*- lexical-binding: t -*-

;; Node type `buffer': "buffer" (a buffer name) and "lines" (12): the last lines of that
;; buffer with their faces, redrawn as it grows.  The text also goes under the topic
;; "buffer:NAME" of `neomoon-stage-bindings' (a list of lines, each a list of {t: text, f: face
;; name}), which every scene carrying the node lists in its bound values, so a phone gets it
;; through the scene.  A timer samples the named buffers once a second while a scene holds one.

;;; Code:

(require 'homun-obsolete)

(require 'cl-lib)
(require 'subr-x)
(require 'neomoon-stage)
(require 'neomoon-stage-kit)
(require 'neomoon-sched)
(require 'neomoon-stage-bind)

(defvar neomoon-stage-kit-buffer-period 1.0 "Seconds between samples of the mirrored buffers.")
(defvar neomoon-stage-kit-buffer--watched nil "Alist of buffer name to the lines mirrored.")

(defun neomoon-stage-kit-buffer--tail (name n)
  "The last N lines of buffer NAME with their faces, or nil when it does not exist."
  (when-let* ((buf (get-buffer name)))
    (with-current-buffer buf
      (let ((text (save-excursion
                    (goto-char (point-max))
                    (when (and (> (point) (point-min)) (eq (char-before) ?\n)) (backward-char))
                    (let ((end (point)))
                      (beginning-of-line)
                      (forward-line (- 1 n))
                      (buffer-substring (point) end)))))
        (split-string text "\n")))))

(defun neomoon-stage-kit-buffer--face (pos s)
  "The name of the first face at POS of S, or nil."
  (let* ((f (or (get-text-property pos 'face s) (get-text-property pos 'font-lock-face s)))
         (f (if (and (consp f) (not (keywordp (car f)))) (car f) f)))
    (and f (symbolp f) (not (keywordp f)) (symbol-name f))))

(defun neomoon-stage-kit-buffer--spans (line)
  "LINE as a list of ((t . TEXT) [(f . FACE)]) runs."
  (let ((pos 0) (end (length line)) out)
    (while (< pos end)
      (let* ((next (min (next-single-property-change pos 'face line end)
                        (next-single-property-change pos 'font-lock-face line end)))
             (face (neomoon-stage-kit-buffer--face pos line)))
        (push `((t . ,(substring-no-properties line pos next)) ,@(and face `((f . ,face)))) out)
        (setq pos next)))
    (nreverse out)))

(defun neomoon-stage-kit-buffer--sample (name n)
  "Read the tail of buffer NAME; keep it for the node and publish it for the phone."
  (let ((lines (neomoon-stage-kit-buffer--tail name n)))
    (neomoon-stage-kit-put (list "buffer" name) (or lines :missing))
    (let ((topic (concat "buffer:" name))
          (spans (vconcat (mapcar #'neomoon-stage-kit-buffer--spans lines))))
      (unless (equal spans (gethash topic neomoon-stage-bindings))
        (neomoon-stage-publish topic spans)))))

(defun neomoon-stage-kit-buffer--tick ()
  "Sample the watched buffers; forget those no scene carries; stop when none is
left."
  (setq neomoon-stage-kit-buffer--watched
        (cl-delete-if-not (lambda (w) (neomoon-stage-bind--scenes-of (concat "buffer:" (car w))))
                          neomoon-stage-kit-buffer--watched))
  (pcase-dolist (`(,name . ,n) neomoon-stage-kit-buffer--watched)
    (neomoon-stage-kit-buffer--sample name n))
  (unless neomoon-stage-kit-buffer--watched
    (neomoon-sched-cancel 'stage-kit-buffer)))

(defun neomoon-stage-kit-buffer--nodes (node)
  "The buffer nodes of the tree NODE."
  (append (and (equal (alist-get 'type node) "buffer") (list node))
          (cl-loop for c in (alist-get 'children node) when (consp c) append (neomoon-stage-kit-buffer--nodes c))))

(defun neomoon-stage-kit-buffer--watch (scene)
  "Begin sampling the buffers of the buffer nodes of SCENE."
  (dolist (node (neomoon-stage-kit-buffer--nodes (neomoon-stage-scene-root scene)))
    (let ((name (alist-get 'buffer node)) (n (or (alist-get 'lines node) 12)))
      (setf (alist-get name neomoon-stage-kit-buffer--watched nil nil #'equal) n)
      (neomoon-stage-kit-buffer--sample name n)))
  (when (and neomoon-stage-kit-buffer--watched (not (neomoon-sched-next-time 'stage-kit-buffer)) (not noninteractive))
    (neomoon-sched-every neomoon-stage-kit-buffer-period #'neomoon-stage-kit-buffer--tick
                         'stage-kit-buffer)))

(add-hook 'neomoon-stage-shown-hook #'neomoon-stage-kit-buffer--watch)

(neomoon-stage-kit-define
 "buffer" '(buffer)
 (lambda (_node) nil)
 (lambda (inst _now _snap)
   (let* ((node (neomoon-stage-kit--inst-node inst)) (name (alist-get 'buffer node))
          (n (or (alist-get 'lines node) 12)) (w (neomoon-stage-kit--w node))
          (data (neomoon-stage-kit-get (list "buffer" name)))
          (lines (if (listp data) data (list (propertize (format "no buffer %s" name) 'face 'shadow)))))
     (cons (cl-loop for i below n
                    collect (neomoon-stage-kit--fit (or (let ((k (- i (- n (length lines))))) (and (>= k 0) (nth k lines))) "") w))
           nil))))

(provide 'neomoon-stage-kit-buffer)
;;; neomoon-stage-kit-buffer.el ends here
