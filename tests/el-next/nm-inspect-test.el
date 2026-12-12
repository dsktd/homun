;;; nm-inspect-test.el --- the raw state inspector, a user of nm-view, and nm.el -*- lexical-binding: t -*-

(require 'ert)
(require 'nm)

(defmacro nm-inspect-test--with (&rest body)
  "Run BODY with two documents loaded and the inspector drawn and shown."
  `(let ((nm-state--docs (make-hash-table :test #'equal))
         (nm-state--dirty nil) (nm-state--subs nil) (nm-view--live nil)
         (nm-inspect--open (make-hash-table :test #'equal)))
     (nm-state-load "a" '((stream . ((text . "hello") (tool . "")))
                          (blocks . (((id . "x") (text . "t0")) ((id . "y") (text . "t1"))))))
     (nm-state-load "b" '((n . 1)))
     (nm-state-flush)
     (unwind-protect
         (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                   ((symbol-function 'pop-to-buffer) #'ignore))
           (nm-state-inspect)
           ,@body)
       (kill-buffer "*nm:inspect*"))))

(defun nm-inspect-test--text ()
  (with-current-buffer "*nm:inspect*" (substring-no-properties (buffer-string))))

(ert-deftest nm-inspect-draws-documents-as-a-tree ()
  (nm-inspect-test--with
   (let ((text (nm-inspect-test--text)))
     (should (string-match-p "^▾ a$" text))
     (should (string-match-p "^  ▸ stream (2)$" text))
     (should (string-match-p "^▾ b$" text))
     (should (string-match-p "^  n: 1$" text)))))

(ert-deftest nm-inspect-toggle-opens-and-folds ()
  (nm-inspect-test--with
   (with-current-buffer "*nm:inspect*"
     (goto-char (point-min)) (search-forward "stream")
     (nm-inspect-toggle)
     (should (string-match-p "^    text: \"hello\"$" (nm-inspect-test--text)))
     (goto-char (point-min)) (search-forward "▾ stream")
     (nm-inspect-toggle)
     (should-not (string-match-p "hello" (nm-inspect-test--text))))))

(ert-deftest nm-inspect-redraws-only-the-changed-line ()
  (nm-inspect-test--with
   (with-current-buffer "*nm:inspect*"
     (goto-char (point-min)) (search-forward "stream") (nm-inspect-toggle))
   (nm-state-apply "a" 'append '("stream" "text") " world")
   (nm-state-flush)
   (should (equal (with-current-buffer "*nm:inspect*" nm-view-drawn) '(("a" stream text))))
   (should (string-match-p "hello world" (nm-inspect-test--text)))))

(ert-deftest nm-inspect-adds-a-document-and-an-array-element ()
  (nm-inspect-test--with
   (nm-state-load "c" '((k . "v")))
   (nm-state-flush)
   (should (string-match-p "^▾ c$" (nm-inspect-test--text)))
   (with-current-buffer "*nm:inspect*"
     (goto-char (point-min)) (search-forward "blocks") (nm-inspect-toggle))
   (nm-state-apply "a" 'add '("blocks") '((id . "z")))
   (nm-state-flush)
   (should (string-match-p "^    ▸ 2 (1)$" (nm-inspect-test--text)))))

(ert-deftest nm-inspect-hidden-buffer-waits-and-draws-when-shown ()
  (nm-inspect-test--with
   (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) nil)))
     (nm-state-apply "b" 'set '("n") 2)
     (nm-state-flush)
     (should (string-match-p "n: 1" (nm-inspect-test--text)))
     (with-current-buffer "*nm:inspect*" (should nm-view--dirty)))
   (with-current-buffer "*nm:inspect*" (nm-view--shown nil))
   (should (string-match-p "n: 2" (nm-inspect-test--text)))))

(ert-deftest nm-start-follows-the-configured-roles ()
  (let (seen (nm-roles '("r1" "r2")))
    (cl-letf (((symbol-function 'nm-shim-connect) (lambda (r &rest _) (push r seen))))
      (nm-start))
    (should (equal (nreverse seen) '("r1" "r2")))
    (should (stringp nm-version))))

(ert-deftest nm-inspect-draws-the-real-bad-draft-and-a-failing-view-never-fails-open ()
  (nm-inspect-test--with
   ;; the laptop's real ui/draft: pairs keyed by strings, text as the cdr
   (nm-state-load "ui/draft" '(("manager" . "fix these issues") ("r" . "")))
   (nm-state-flush)
   (should (string-match-p "fix these issues" (nm-inspect-test--text)))
   (kill-buffer "*nm:inspect*")
   (cl-letf (((symbol-function 'nm-view-render)
              (lambda (&rest _) (signal 'wrong-type-argument '(listp "")))))
     (nm-state-inspect)
     (should (get-buffer "*nm:inspect*")))))

(provide 'nm-inspect-test)
;;; nm-inspect-test.el ends here
