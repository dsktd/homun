;;; nm-diff.el --- Edit, MultiEdit and Write calls open as diffs -*- lexical-binding: t -*-

;; The fold of an Edit, MultiEdit or Write row shows a unified diff built
;; from the tool's input in place of the raw input (the point
;; `nm-tools-input-functions'), with three lines of context read from the
;; file through `nm-source-text' when it still holds the new text (P1: the
;; app has no reader of its own).  The diff is built when the row is first
;; opened and kept by block id, so a redraw reads no file (P9).  RET on a
;; diff line visits the file at that line.  Lines carry the faces of
;; `diff-mode'; its syntax colours and word refinement are not ported.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'diff-mode)
(require 'nm-source)
(require 'nm-tools)
(require 'nm-apps)

(defconst nm-diff-context 3 "Lines of context around a change.")
(defconst nm-diff-file-limit 2000000 "Larger files are not read for context.")
(defconst nm-diff-lcs-limit 250000
  "Largest product of line counts diffed line by line; beyond it all change.")

(defvar nm-diff--cache (make-hash-table :test #'equal) "Diff bodies by block id.")

(defun nm-diff--edits (name input)
  "The (OLD NEW) pairs of a call to tool NAME with INPUT; nil for other tools."
  (pcase name
    ("Edit" (list (list (alist-get 'old_string input) (alist-get 'new_string input))))
    ("MultiEdit" (mapcar (lambda (e) (list (alist-get 'old_string e) (alist-get 'new_string e)))
                         (alist-get 'edits input)))
    ("Write" (list (list "" (alist-get 'content input))))))

(defun nm-diff--lines (text)
  "TEXT as a list of lines, nil when empty."
  (and (stringp text) (not (string-empty-p text))
       (split-string (string-remove-suffix "\n" text) "\n")))

(defun nm-diff--ops (old new)
  "The line diff of the line lists OLD and NEW: a list of (MARK . TEXT).
MARK is \" \" for a common line, \"-\" removed, \"+\" added."
  (let* ((a (vconcat old)) (b (vconcat new)) (n (length a)) (m (length b)) (i 0) (j 0) ops)
    (if (> (* n m) nm-diff-lcs-limit)
        (append (mapcar (lambda (l) (cons "-" l)) old) (mapcar (lambda (l) (cons "+" l)) new))
      ;; lcs[i][j]: the longest common subsequence of a[i..] and b[j..]
      (let ((lcs (make-vector (1+ n) nil)))
        (dotimes (k (1+ n)) (aset lcs k (make-vector (1+ m) 0)))
        (cl-loop for x from (1- n) downto 0 do
                 (cl-loop for y from (1- m) downto 0 do
                          (aset (aref lcs x) y
                                (if (equal (aref a x) (aref b y)) (1+ (aref (aref lcs (1+ x)) (1+ y)))
                                  (max (aref (aref lcs (1+ x)) y) (aref (aref lcs x) (1+ y)))))))
        (while (or (< i n) (< j m))
          (cond ((and (< i n) (< j m) (equal (aref a i) (aref b j)))
                 (push (cons " " (aref a i)) ops) (cl-incf i) (cl-incf j))
                ((and (< i n) (or (= j m) (>= (aref (aref lcs (1+ i)) j) (aref (aref lcs i) (1+ j)))))
                 (push (cons "-" (aref a i)) ops) (cl-incf i))
                (t (push (cons "+" (aref b j)) ops) (cl-incf j))))
        (nreverse ops)))))

(defun nm-diff--file-lines (file)
  "The lines of FILE when it is readable and not too large, else nil."
  (and (stringp file) (file-readable-p file) (file-regular-p file)
       (< (file-attribute-size (file-attributes file)) nm-diff-file-limit)
       (split-string (nm-source-text file) "\n")))

(defun nm-diff--find (lines needle)
  "The index in LINES where the line list NEEDLE first starts, or nil."
  (cl-loop with n = (length needle)
           for rest on lines for i from 0
           when (equal (take n rest) needle) return i))

(defun nm-diff--hunk (file-lines old new)
  "The hunk turning OLD into NEW, as (START . ROWS) of (MARK TEXT NEW-LINE).
Context comes from FILE-LINES, the file after the edit, when it holds NEW."
  (let* ((ops (nm-diff--ops (nm-diff--lines old) (nm-diff--lines new)))
         (after (mapcar #'cdr (seq-remove (lambda (op) (equal (car op) "-")) ops)))
         (at (and after (nm-diff--find file-lines after)))
         (before (and at (seq-subseq file-lines (max 0 (- at nm-diff-context)) at)))
         (tail (and at (take nm-diff-context (nthcdr (+ at (length after)) file-lines))))
         (same (lambda (l) (cons " " l)))
         (start (1+ (- (or at 0) (length before)))) (line start) rows)
    (pcase-dolist (`(,mark . ,text) (append (mapcar same before) ops (mapcar same tail)))
      (push (list mark text line) rows)
      (unless (equal mark "-") (cl-incf line)))
    (cons start (nreverse rows))))

(defvar-keymap nm-diff-map :doc "Keys on a diff line." "RET" #'nm-diff-visit)

(defun nm-diff--text (file hunk)
  "HUNK of FILE as unified diff text; each line carries its new line number."
  (pcase-let* ((`(,start . ,rows) hunk)
               (count (lambda (not) (seq-count (lambda (r) (not (equal (car r) not))) rows)))
               (line (lambda (text face at)
                       (propertize (concat text "\n") 'face face 'keymap nm-diff-map
                                   'nm-diff-line (cons file at)))))
    (concat (funcall line (format "@@ -%d,%d +%d,%d @@" start (funcall count "+") start (funcall count "-"))
                     'diff-hunk-header start)
            (mapconcat (pcase-lambda (`(,mark ,text ,at))
                         (funcall line (concat mark text)
                                  (pcase mark ("+" 'diff-added) ("-" 'diff-removed) (_ 'diff-context))
                                  at))
                       rows ""))))

(defun nm-diff-body (tool)
  "The diff of the tool_use block TOOL, or nil when it is no edit of a file."
  (let* ((input (alist-get 'input tool)) (file (alist-get 'file_path input))
         (edits (and (stringp file) (nm-diff--edits (alist-get 'tool tool) input))))
    (when edits
      (with-memoization (gethash (alist-get 'id tool) nm-diff--cache)
        (let ((lines (nm-diff--file-lines file)))
          (concat (and (eq (alist-get 'replace_all input) t)
                       (propertize "replace_all: every occurrence, first one shown\n" 'face 'nm-time))
                  (mapconcat (pcase-lambda (`(,old ,new))
                               (nm-diff--text file (nm-diff--hunk lines old new)))
                             edits "")))))))

(defun nm-diff-visit ()
  "Visit the file of the diff line at point, at its line."
  (interactive)
  (pcase-let ((`(,file . ,line) (get-text-property (point) 'nm-diff-line)))
    (unless file (user-error "Not on a diff line"))
    (pop-to-buffer (find-file-noselect file))
    (goto-char (point-min))
    (forward-line (1- line))))

(nm-app nm-diff :points ((nm-tools-input-functions . nm-diff-body)))

(provide 'nm-diff)
;;; nm-diff.el ends here
