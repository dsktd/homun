;;; nm-diff-test.el --- the fold of an Edit or Write row is a diff -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-diff)

(defmacro nm-diff-test--with (&rest body)
  "Run BODY with an empty cache and `file', a file of ten numbered lines."
  `(let ((nm-diff--cache (make-hash-table :test #'equal))
         (file (make-temp-file "nm-diff")))
     (write-region "l1\nl2\nl3\nl4\nNEW\nl6\nl7\nl8\nl9\nl10\n" nil file nil 'silent)
     (unwind-protect (progn ,@body) (delete-file file))))

(defun nm-diff-test--edit (id file old new &rest more)
  "A tool_use block of an Edit of FILE from OLD to NEW, with MORE input."
  `((id . ,id) (tool . "Edit") (input (file_path . ,file) (old_string . ,old) (new_string . ,new) ,@more)))

(ert-deftest nm-diff-ops-keep-the-common-lines ()
  (should (equal (nm-diff--ops '("a" "b" "c") '("a" "x" "c"))
                 '((" " . "a") ("-" . "b") ("+" . "x") (" " . "c"))))
  (should (equal (nm-diff--ops nil '("a")) '(("+" . "a"))))
  (let ((nm-diff-lcs-limit 1))
    (should (equal (nm-diff--ops '("a" "b") '("a" "c"))
                   '(("-" . "a") ("-" . "b") ("+" . "a") ("+" . "c"))))))

(ert-deftest nm-diff-an-edit-shows-with-context-from-the-file ()
  (nm-diff-test--with
   (should (equal (substring-no-properties (nm-diff-body (nm-diff-test--edit "b1" file "l5" "NEW")))
                  "@@ -2,7 +2,7 @@\n l2\n l3\n l4\n-l5\n+NEW\n l6\n l7\n l8\n"))))

(ert-deftest nm-diff-lines-carry-faces-and-the-new-line-number ()
  (nm-diff-test--with
   (let* ((text (nm-diff-body (nm-diff-test--edit "b1" file "l5" "NEW")))
          (at (lambda (s) (string-search s text))))
     (should (eq (get-text-property (funcall at "+NEW") 'face text) 'diff-added))
     (should (eq (get-text-property (funcall at "-l5") 'face text) 'diff-removed))
     (should (equal (get-text-property (funcall at "+NEW") 'nm-diff-line text) (cons file 5)))
     (should (equal (get-text-property (funcall at " l6") 'nm-diff-line text) (cons file 6))))))

(ert-deftest nm-diff-without-the-file-the-hunk-starts-at-one ()
  (let ((nm-diff--cache (make-hash-table :test #'equal)))
    (should (equal (substring-no-properties
                    (nm-diff-body (nm-diff-test--edit "b2" "/nonexistent/x.el" "a\nb" "a\nc" '(replace_all . t))))
                   "replace_all: every occurrence, first one shown\n@@ -1,2 +1,2 @@\n a\n-b\n+c\n"))))

(ert-deftest nm-diff-write-and-multiedit-are-diffs-and-other-tools-are-not ()
  (let ((nm-diff--cache (make-hash-table :test #'equal)))
    (should (equal (substring-no-properties
                    (nm-diff-body '((id . "w") (tool . "Write")
                                    (input (file_path . "/nonexistent/w") (content . "a\nb\n")))))
                   "@@ -1,0 +1,2 @@\n+a\n+b\n"))
    (should (equal (substring-no-properties
                    (nm-diff-body '((id . "m") (tool . "MultiEdit")
                                    (input (file_path . "/nonexistent/m")
                                           (edits ((old_string . "a") (new_string . "b"))
                                                  ((old_string . "c") (new_string . "")))))))
                   "@@ -1,1 +1,1 @@\n-a\n+b\n@@ -1,1 +1,0 @@\n-c\n"))
    (should-not (nm-diff-body '((id . "r") (tool . "Read") (input (file_path . "/w/a")))))
    (should-not (nm-diff-body '((id . "e") (tool . "Edit") (input (old_string . "a")))))))

(ert-deftest nm-diff-the-body-is-built-once-per-block ()
  (nm-diff-test--with
   (let ((reads 0) (real (symbol-function 'nm-source-text)))
     (cl-letf (((symbol-function 'nm-source-text) (lambda (f) (cl-incf reads) (funcall real f))))
       (nm-diff-body (nm-diff-test--edit "b1" file "l5" "NEW"))
       (nm-diff-body (nm-diff-test--edit "b1" file "l5" "NEW"))
       (should (= reads 1))))))

(ert-deftest nm-diff-the-fold-of-an-edit-row-is-the-diff-then-the-result ()
  (nm-diff-test--with
   (let ((body (nm-tools-body (nm-diff-test--edit "b1" file "l5" "NEW") '((text . "updated")))))
     (should (string-match-p "\\`@@ -2,7 \\+2,7 @@\n" body))
     (should-not (string-match-p "old_string" body))
     (should (string-match-p "Result:\nupdated\n\\'" body)))
   (should (string-match-p "\\`file_path: /w/a\n"
                           (nm-tools-body '((id . "r") (tool . "Read") (input (file_path . "/w/a"))) nil)))))

(ert-deftest nm-diff-visit-goes-to-the-line ()
  (nm-diff-test--with
   (save-window-excursion
     (with-temp-buffer
       (insert (nm-diff-body (nm-diff-test--edit "b1" file "l5" "NEW")))
       (goto-char (point-min))
       (search-forward "+NEW")
       (should (eq (keymap-lookup (get-text-property (1- (point)) 'keymap) "RET") #'nm-diff-visit))
       (backward-char)
       (nm-diff-visit)
       (should (equal (buffer-file-name) file))
       (should (= (line-number-at-pos) 5))
       (kill-buffer)))))

;;; nm-diff-test.el ends here
