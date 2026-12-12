;;; claude-transcript-diff-test.el --- ERT for Edit/Write diffs -*- lexical-binding: t; -*-

(require 'ert)
(require 'neomoon-apps)
(neomoon-apps-load)
(require 'claude-transcript-diff)

(defmacro claude-transcript-diff-test--with-file (contents &rest body)
  "Run BODY with `file' bound to a temporary file holding CONTENTS."
  (declare (indent 1))
  `(let ((file (make-temp-file "ctd" nil ".py" ,contents)))
     (unwind-protect (progn ,@body) (delete-file file))))

(ert-deftest neomoon-diff-file-relative-path-as-given ()
  "A relative file_path is shown as given and does not signal."
  (should (equal (claude-transcript-diff-file "foo.el") "foo.el"))
  (should (equal (claude-transcript-diff-file "src/foo.el") "src/foo.el")))

(ert-deftest claude-transcript-diff-counts ()
  (should (equal (claude-transcript-diff-counts
                  "Edit" '((old_string . "a\nb\nc") (new_string . "a\nB\nc\nd")))
                 '(2 . 1)))
  (should (equal (claude-transcript-diff-counts "Write" '((content . "x\ny\n"))) '(2 . 0)))
  (should (equal (claude-transcript-diff-counts
                  "MultiEdit" '((edits . [((old_string . "a") (new_string . "b"))
                                          ((old_string . "c") (new_string . ""))])))
                 '(1 . 2)))
  ;; The row of the tool call: the file and what it adds and removes; none for a
  ;; tool that edits nothing
  (should (string-match-p "y\\.el  \\+2 −1\\'"
                          (claude-transcript-diff-summary
                           "Edit" '((file_path . "/x/y.el") (old_string . "a") (new_string . "b\nc")))))
  (should (string-suffix-p "+1 −1  (all)"
                           (claude-transcript-diff-summary
                            "Edit" '((file_path . "/x/y.el") (old_string . "a") (new_string . "b")
                                     (replace_all . t)))))
  (should-not (claude-transcript-diff-summary "Read" '((file_path . "/x")))))

(ert-deftest claude-transcript-diff-body-context-and-lines ()
  (claude-transcript-diff-test--with-file "1\n2\n3\n4\nnew\n6\n7\n8\n9\n"
    (let* ((claude-transcript-diff--cache (make-hash-table :test #'equal))
           (body (claude-transcript-diff-body
                  "id1" "Edit" `((file_path . ,file) (old_string . "old") (new_string . "new")))))
      (should (string-match-p "^@@ -2,7 \\+2,7 @@$" body))
      (should (string-match-p "^ 4$" body))
      (should (string-match-p "^-old$" body))
      (should (string-match-p "^\\+new$" body))
      (should (string-match-p "^ 8$" body))
      (should (equal (get-text-property (string-match "^\\+new" body) 'claude-transcript-diff-line body)
                     (cons file 5)))
      (should (get-text-property (string-match "^-old" body) 'face body))
      (should (eq (gethash "id1" claude-transcript-diff--cache) body)))))

(ert-deftest claude-transcript-diff-body-missing-file ()
  (let ((claude-transcript-diff--cache (make-hash-table :test #'equal)))
    (should (string-match-p
             "^\\+b$" (claude-transcript-diff-body
                       "id2" "Write" '((file_path . "/nonexistent/f.el") (content . "a\nb")))))
    (should-not (claude-transcript-diff-body "id3" "Bash" '((command . "ls"))))))

(ert-deftest claude-transcript-diff-visit-goes-to-line ()
  (claude-transcript-diff-test--with-file "a\nb\nc\n"
    (with-temp-buffer
      (insert (propertize "+c\n" 'claude-transcript-diff-line (cons file 3)))
      (goto-char (point-min))
      (save-window-excursion
        (claude-transcript-diff-visit)
        (should (equal buffer-file-name file))
        (should (= (line-number-at-pos) 3))
        (kill-buffer)))))
