;;; nm-code-format-test.el --- long elisp and JSON in a fence are formatted -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-code-format)
(require 'nm-code-buttons)
(require 'nm-test-util)

(defconst nm-code-format-test--long
  (concat "(let ((alpha (list 1 2 3 4 5 6)) (beta \"a string with  spaces\"))"
          " (dolist (x alpha) (message \"%s %s\" x beta)) (+ 1 2))"))

(defun nm-code-format-test--forms (text)
  "All forms read from TEXT."
  (let ((pos 0) forms)
    (condition-case nil
        (while t (let ((r (read-from-string text pos))) (push (car r) forms) (setq pos (cdr r))))
      (end-of-file nil))
    (nreverse forms)))

(defmacro nm-code-format-test--with (&rest body)
  "Run BODY with an empty cache."
  (declare (indent 0))
  `(let ((nm-code-format--cache (make-hash-table :test #'equal))) ,@body))

(ert-deftest nm-code-format-long-elisp-breaks-and-reads-back-the-same ()
  (nm-code-format-test--with
    (let ((out (nm-code-format "elisp" nm-code-format-test--long 60)))
      (should (> (length (split-string out "\n" t)) 3))
      (dolist (l (split-string out "\n")) (should (<= (length l) 60)))
      (should (equal (nm-code-format-test--forms out)
                     (nm-code-format-test--forms nm-code-format-test--long))))
    ;; what fits stays as written
    (should-not (nm-code-format "elisp" nm-code-format-test--long 200))
    (should-not (nm-code-format "emacs-lisp" "(a)" 60))))

(ert-deftest nm-code-format-what-does-not-read-and-other-languages-stay ()
  (nm-code-format-test--with
    (should-not (nm-code-format "elisp" "(unbalanced (very long line of text here that" 20))
    (should-not (nm-code-format "json" "{broken" 20))
    (should-not (nm-code-format "sh" "echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; ls" 20))
    (let ((nm-code-format-max 10))
      (should-not (nm-code-format "elisp" nm-code-format-test--long 20)))))

(ert-deftest nm-code-format-comments-are-only-indented-again ()
  (nm-code-format-test--with
    (should (equal (nm-code-format "elisp" "(when x\n;; note\n(foo))" 20) "(when x\n  ;; note\n  (foo))"))
    (should-not (nm-code-format "elisp" "(when x\n  ;; note\n  (foo))" 20))))

(ert-deftest nm-code-format-json-is-pretty-printed ()
  (nm-code-format-test--with
    (let ((out (nm-code-format "json" "{\"a\": [1, 2, 3], \"b\": {\"c\": null}}" 20)))
      (should (string-search "\n  \"a\"" out))
      (should (equal (json-parse-string out :object-type 'alist)
                     '((a . [1 2 3]) (b . ((c . :null)))))))))

(ert-deftest nm-code-format-the-table-is-emptied-when-it-is-full ()
  (nm-code-format-test--with
    (let ((nm-code-format-cache-max 3))
      (dotimes (i 5) (nm-code-format "elisp" (format "(a %d)" i) 60))
      (should (<= (hash-table-count nm-code-format--cache) 3)))))

(ert-deftest nm-code-format-draws-the-formatted-text-and-copy-keeps-the-written-one ()
  (nm-code-format-test--with
    (let ((nm-md-fence-function #'nm-inline-fence) (kill-ring nil))
      (nm-code-buttons--hook)
      (nm-code-format--hook)
      (let* ((md (format "```elisp\n%s\n```" nm-code-format-test--long))
             (drawn (nm-md-render md))
             (lines (split-string (nm-test-visible drawn) "\n")))
        (should (> (length lines) 3))
        (should (equal (car (last lines)) " Copy"))
        (dolist (l lines) (should (<= (length l) 78)))
        (with-temp-buffer
          (insert drawn)
          (goto-char (point-min))
          (search-forward "Copy")
          (backward-char 1)
          (nm-widget-press))
        (should (equal (car kill-ring) nm-code-format-test--long))
        ;; hooked again in the other order, the buttons are still outside
        (nm-code-format--hook)
        (nm-code-buttons--hook)
        (should (equal (nm-test-visible (nm-md-render md)) (nm-test-visible drawn))))
      ;; short code is drawn as before
      (should (equal (nm-test-visible (nm-md-render "```elisp\n(a)\n```")) "(a)\n Copy")))))

;;; nm-code-format-test.el ends here
