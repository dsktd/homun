;;; nm-inspect.el --- A raw view of the replica, the debugging tool of every step -*- lexical-binding: t -*-

;; M-x nm-state-inspect shows every document of `nm-state' as a foldable tree
;; and is the first user of `nm-view' (P1): one node per line, keyed by its
;; path, so a flush redraws only the lines whose text changed, and only while
;; the buffer is on screen (P9).  TAB folds the node at point, g draws all.

;;; Code:

(require 'seq)
(require 'nm-view)

(defvar nm-inspect--open (make-hash-table :test #'equal)
  "Paths the user toggled, each t (opened) or `closed'.")

(defun nm-inspect--open-p (path)
  "Non-nil when the node at PATH shows its children."
  (let ((mark (gethash path nm-inspect--open)))
    (if mark (eq mark t) (= (length path) 1))))

(defun nm-inspect--scalar (v)
  "V as one short line of text."
  (let ((s (cond ((eq v t) "true") ((eq v :false) "false") ((null v) "null")
                 ((stringp v) (prin1-to-string v)) (t (format "%s" v)))))
    (replace-regexp-in-string "\n" "\\\\n" (truncate-string-to-width s 100 nil nil "…"))))

(defun nm-inspect--children (v)
  "The (SEG . VALUE) children of the container V, or nil for a scalar."
  (cond ((and (nm-state--obj-p v) (proper-list-p v)
              (seq-every-p (lambda (c) (and (consp c) (symbolp (car c)))) v))
         v)
        ((and (consp v) (not (eq v t)) (proper-list-p v)) (seq-map-indexed (lambda (x i) (cons i x)) v))))

(defun nm-inspect--lines (path)
  "The nodes (PATH . LINE) of the subtree at PATH, folded ones left out."
  (let* ((v (apply #'nm-get path)) (kids (nm-inspect--children v))
         (label (format "%s" (car (last path)))) (open (and kids (nm-inspect--open-p path))))
    (cons (cons path (concat (make-string (* 2 (1- (length path))) ?\s)
                             (cond ((not kids) (concat label ": " (nm-inspect--scalar v)))
                                   (open (concat "▾ " label))
                                   (t (format "▸ %s (%d)" label (length kids))))))
          (and open (mapcan (lambda (c) (nm-inspect--lines (append path (list (car c)))))
                            kids)))))

(nm-defview inspect
  :reads '(nil)
  :nodes (lambda (_) (mapcan (lambda (key) (nm-inspect--lines (list key))) (nm-state-keys)))
  :draw (lambda (line _) (concat line "\n"))
  :keys (define-keymap "TAB" #'nm-inspect-toggle "g" #'nm-view-render))

(defun nm-inspect-toggle ()
  "Fold or open the node at point."
  (interactive)
  (let ((path (nm-view-key-at)))
    (when path
      (puthash path (if (nm-inspect--open-p path) 'closed t) nm-inspect--open)
      (nm-view-render))))

;;;###autoload
(defun nm-state-inspect ()
  "Show the replica as a foldable tree, kept up to date on change."
  (interactive)
  (pop-to-buffer (nm-view-open 'inspect)))

(provide 'nm-inspect)
;;; nm-inspect.el ends here
