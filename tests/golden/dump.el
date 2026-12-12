;;; dump.el --- neomoon-golden-dump: a buffer as plain text with node markers -*- lexical-binding: t -*-
;; Loaded by golden.el.  The dump is what a reader sees, as text a diff can show:
;; - invisible text is dropped, a `display' string replaces its text, a `height' spec keeps its text, other display specs vanish;
;; - a run with the text property `neomoon-button-role' shows as [Label] ([*Label*] for primary);
;; - a line `⟦KIND KEY FOLD⟧' stands before each node (magit section) that starts there, FOLD
;;   being open or closed.  A later engine gives its nodes to `neomoon-golden-markers-function'.

(require 'cl-lib)
(require 'subr-x)

(defvar neomoon-golden-markers-function #'neomoon-golden--section-markers
  "Function of no arguments: an alist (POSITION . STRING) of the node markers of the buffer.")

(defun neomoon-golden--section-markers ()
  (when (and (bound-and-true-p magit-root-section) (fboundp 'magit-map-sections))
    (let (out)
      (magit-map-sections
       (lambda (s)
         (push (cons (marker-position (oref s start))
                     (format "⟦%s %s %s⟧" (replace-regexp-in-string "\\`claude-transcript-" "" (symbol-name (oref s type)))
                             (let ((v (oref s value))) (if (and v (not (eq v t))) (format "%s" v) "-"))
                             (if (oref s hidden) "closed" "open")))
               out)))
      (nreverse out))))

(defun neomoon-golden--button (text role)
  (let ((label (string-trim text)))
    (if (eq role 'primary) (format "[*%s*]" label) (format "[%s]" label))))

(defun neomoon-golden-dump ()
  "The current buffer as described in the header of dump.el."
  (let* ((markers (sort (copy-sequence (funcall neomoon-golden-markers-function))
                        (lambda (a b) (< (car a) (car b)))))
         (out nil) (pos (point-min)) (end (point-max)))
    (while (< pos end)
      (while (and markers (<= (caar markers) pos))
        (let ((m (pop markers)))
          (when (and out (not (string-suffix-p "\n" (car out)))) (push "\n" out))
          (push (concat (cdr m) "\n") out)))
      (let* ((next (min end
                        (or (caar markers) end)
                        (next-single-char-property-change pos 'invisible nil end)
                        (next-single-char-property-change pos 'display nil end)
                        (next-single-char-property-change pos 'neomoon-button-role nil end)))
             (next (if (> next pos) next (1+ pos)))
             (text (buffer-substring-no-properties pos next))
             (display (get-char-property pos 'display))
             (role (get-text-property pos 'neomoon-button-role)))
        (cond ((invisible-p pos))
              ((stringp display) (push (substring-no-properties display) out))
              ((and display (consp display) (eq (car display) 'space)) (push " " out))
              ;; a size spec only scales its text
              ((and (consp display) (eq (car display) 'height)) (push text out))
              (display)
              (role (push (neomoon-golden--button text role) out))
              (t (push text out)))
        (setq pos next)))
    (replace-regexp-in-string " +$" ""
                              (string-trim-right (apply #'concat (nreverse out)))
                              nil nil)))

(provide 'neomoon-golden-dump)
