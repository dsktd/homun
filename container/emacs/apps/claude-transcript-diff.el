;;; claude-transcript-diff.el --- Edit and Write calls as diffs -*- lexical-binding: t -*-

;; An Edit, MultiEdit or Write call shows as one row: the file relative to its
;; repository root and +N −M.  Its body is a unified diff built from the tool
;; input, with three lines of context read from the file when it still holds the
;; new text, fontified by `diff-mode': the file's syntax and word-level
;; refinement on top of the added and removed faces.  The diff is built on first
;; expand and cached by tool use id.  RET on a line visits the file there.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'diff-mode)

(defconst claude-transcript-diff-tools '("Edit" "MultiEdit" "Write")
  "Tools whose call shows as a diff.")

(defconst claude-transcript-diff-context 3 "Lines of context around a change.")

(defconst claude-transcript-diff-file-limit 2000000
  "Files larger than this many bytes are not read for context.")

(defvar claude-transcript-diff--cache (make-hash-table :test #'equal)
  "Diff bodies by tool use id.")

(defvar claude-transcript-diff--roots (make-hash-table :test #'equal)
  "Repository root, or :none, by directory.")

(defvar-keymap claude-transcript-diff-map
  :doc "Keys on a diff line."
  "RET" #'claude-transcript-diff-visit)

(defun claude-transcript-diff--edits (name input)
  "The (OLD NEW) pairs of a call to tool NAME with INPUT, nil for other tools."
  (pcase name
    ("Edit" (list (list (alist-get 'old_string input) (alist-get 'new_string input))))
    ("MultiEdit" (mapcar (lambda (edit)
                           (list (alist-get 'old_string edit) (alist-get 'new_string edit)))
                         (alist-get 'edits input)))
    ("Write" (list (list "" (alist-get 'content input))))))

(defun claude-transcript-diff--lines (text)
  "TEXT as a list of lines, nil when empty."
  (and (stringp text) (not (string-empty-p text))
       (split-string (string-remove-suffix "\n" text) "\n")))

(defconst claude-transcript-diff-lcs-limit 250000
  "Largest product of line counts diffed line by line; beyond it all lines change.")

(defun claude-transcript-diff--ops (old new)
  "The line diff of the line lists OLD and NEW: a list of (MARK . TEXT).
MARK is \" \" for a common line, \"-\" removed, \"+\" added."
  (let* ((a (vconcat old)) (b (vconcat new)) (n (length a)) (m (length b)) ops)
    (if (> (* n m) claude-transcript-diff-lcs-limit)
        (append (mapcar (lambda (l) (cons "-" l)) old) (mapcar (lambda (l) (cons "+" l)) new))
      ;; table[i][j]: length of the longest common subsequence of a[i..] and b[j..]
      (let ((table (make-vector (1+ n) nil)) (i 0) (j 0))
        (dotimes (k (1+ n)) (aset table k (make-vector (1+ m) 0)))
        (cl-loop for x from (1- n) downto 0 do
                 (cl-loop for y from (1- m) downto 0 do
                          (aset (aref table x) y
                                (if (equal (aref a x) (aref b y))
                                    (1+ (aref (aref table (1+ x)) (1+ y)))
                                  (max (aref (aref table (1+ x)) y)
                                       (aref (aref table x) (1+ y)))))))
        (while (or (< i n) (< j m))
          (cond ((and (< i n) (< j m) (equal (aref a i) (aref b j)))
                 (push (cons " " (aref a i)) ops) (setq i (1+ i) j (1+ j)))
                ((and (< i n) (or (= j m) (>= (aref (aref table (1+ i)) j)
                                              (aref (aref table i) (1+ j)))))
                 (push (cons "-" (aref a i)) ops) (setq i (1+ i)))
                (t (push (cons "+" (aref b j)) ops) (setq j (1+ j)))))
        (nreverse ops)))))

(defun claude-transcript-diff--edit-ops (old new)
  "The line diff of the strings OLD and NEW."
  (claude-transcript-diff--ops (claude-transcript-diff--lines old)
                               (claude-transcript-diff--lines new)))

(defun claude-transcript-diff-counts (name input)
  "Lines added and removed by tool NAME with INPUT, as (ADDED . REMOVED)."
  (let ((added 0) (removed 0))
    (pcase-dolist (`(,old ,new) (claude-transcript-diff--edits name input))
      (pcase-dolist (`(,mark . ,_) (claude-transcript-diff--edit-ops old new))
        (pcase mark
          ("+" (setq added (1+ added)))
          ("-" (setq removed (1+ removed))))))
    (cons added removed)))

(defun claude-transcript-diff--root (directory)
  "The repository or worktree root above DIRECTORY, or nil."
  (let ((root (with-memoization (gethash directory claude-transcript-diff--roots)
                (or (locate-dominating-file directory ".git") :none))))
    (and (stringp root) root)))

(defun claude-transcript-diff-file (file)
  "FILE relative to its repository root, else as given.
A relative FILE has no known root and is shown as given."
  (if-let* (((stringp file))
            ((file-name-absolute-p file))
            (root (claude-transcript-diff--root (file-name-directory file))))
      (file-relative-name file root)
    file))

(defun claude-transcript-diff-summary (name input)
  "Row text after tool NAME for INPUT: relative file, +N −M; nil for others."
  (when (member name claude-transcript-diff-tools)
    (pcase-let ((`(,added . ,removed) (claude-transcript-diff-counts name input)))
      (concat (claude-transcript-diff-file (alist-get 'file_path input))
              (propertize (format "  +%d" added) 'face 'diff-indicator-added)
              (propertize (format " −%d" removed) 'face 'diff-indicator-removed)
              (if (eq (alist-get 'replace_all input) t) "  (all)" "")))))

(defun claude-transcript-diff--file-lines (file)
  "The lines of FILE when it is readable and not too large, else nil."
  (when (and (stringp file) (file-readable-p file)
             (< (or (file-attribute-size (file-attributes file)) 0)
                claude-transcript-diff-file-limit))
    (with-temp-buffer
      (insert-file-contents file)
      (split-string (buffer-string) "\n"))))

(defun claude-transcript-diff--find (lines needle)
  "Index of the first line in LINES where the line list NEEDLE starts, or nil."
  (let ((n (length needle)) (i 0) found)
    (while (and lines (not found))
      (when (and (equal (car lines) (car needle))
                 (equal (take n lines) needle))
        (setq found i))
      (setq lines (cdr lines) i (1+ i)))
    found))

(defun claude-transcript-diff--hunk (file-lines old new)
  "The hunk turning OLD into NEW, as (START . LINES) of (MARK TEXT NEW-LINE).
Context comes from FILE-LINES (the file after the edit) when it holds NEW."
  (let* ((ops (claude-transcript-diff--edit-ops old new))
         (after (mapcar #'cdr (seq-remove (lambda (op) (equal (car op) "-")) ops)))
         (at (and after (claude-transcript-diff--find file-lines after)))
         (before (and at (seq-subseq file-lines
                                     (max 0 (- at claude-transcript-diff-context)) at)))
         (tail (and at (take claude-transcript-diff-context
                             (nthcdr (+ at (length after)) file-lines))))
         (start (1+ (- (or at 0) (length before))))
         (line start)
         (rows nil))
    (pcase-dolist (`(,mark . ,text) (append (mapcar (lambda (l) (cons " " l)) before)
                                            ops
                                            (mapcar (lambda (l) (cons " " l)) tail)))
      (push (list mark text line) rows)
      (unless (equal mark "-") (setq line (1+ line))))
    (cons start (nreverse rows))))

(defun claude-transcript-diff--text (file hunks)
  "Unified diff text of HUNKS in FILE, each line carrying its new line number."
  (mapconcat
   (pcase-lambda (`(,start . ,rows))
     (let ((old (seq-count (lambda (r) (not (equal (car r) "+"))) rows))
           (new (seq-count (lambda (r) (not (equal (car r) "-"))) rows)))
       (concat (propertize (format "@@ -%d,%d +%d,%d @@\n" start old start new)
                           'claude-transcript-diff-line (cons file start))
               (mapconcat (pcase-lambda (`(,mark ,text ,line))
                            (propertize (concat mark text "\n")
                                        'claude-transcript-diff-line (cons file line)))
                          rows ""))))
   hunks ""))

(defun claude-transcript-diff--fontify (file text)
  "TEXT, hunks of FILE, with `diff-mode' faces, syntax and refinement."
  (with-temp-buffer
    (insert (format "--- a/%s\n+++ b/%s\n" file file))
    (let ((body (point)))
      (insert text)
      (let ((diff-font-lock-syntax 'hunk-only)
            (diff-refine nil))
        (delay-mode-hooks (diff-mode))
        (font-lock-ensure)
        (goto-char body)
        (while (re-search-forward diff-hunk-header-re nil t)
          (ignore-errors (diff-refine-hunk))))
      (dolist (overlay (overlays-in (point-min) (point-max)))
        (when-let* ((face (overlay-get overlay 'face)))
          (add-face-text-property (overlay-start overlay) (overlay-end overlay) face
                                  nil)))
      (let ((pos body))
        (while (< pos (point-max))
          (let ((next (next-single-property-change pos 'font-lock-face nil (point-max))))
            (when-let* ((face (get-text-property pos 'font-lock-face)))
              (add-face-text-property pos next face t))
            (setq pos next))))
      (let ((out (buffer-substring body (point-max))))
        (remove-list-of-text-properties 0 (length out) '(font-lock-face fontified) out)
        (add-text-properties 0 (length out) `(keymap ,claude-transcript-diff-map) out)
        out))))

(defun claude-transcript-diff-body (id name input)
  "The diff body of tool use ID, a call to NAME with INPUT; nil for other tools."
  (when (member name claude-transcript-diff-tools)
    (with-memoization (gethash id claude-transcript-diff--cache)
      (let* ((file (alist-get 'file_path input))
             (lines (claude-transcript-diff--file-lines file))
             (hunks (mapcar (pcase-lambda (`(,old ,new))
                              (claude-transcript-diff--hunk lines old new))
                            (claude-transcript-diff--edits name input))))
        (concat (if (eq (alist-get 'replace_all input) t)
                    (propertize "replace_all: every occurrence, first one shown\n"
                                'face 'shadow)
                  "")
                (claude-transcript-diff--fontify (claude-transcript-diff-file file)
                                                 (claude-transcript-diff--text file hunks)))))))

(defun claude-transcript-diff-visit ()
  "Visit the file of the diff line at point, at its line."
  (interactive)
  (pcase-let ((`(,file . ,line) (get-text-property (point) 'claude-transcript-diff-line)))
    (when file
      (find-file-other-window file)
      (goto-char (point-min))
      (forward-line (1- line)))))

(provide 'claude-transcript-diff)
;;; claude-transcript-diff.el ends here
