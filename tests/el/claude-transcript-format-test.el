;;; claude-transcript-format-test.el --- ERT for fence formatting -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'claude-transcript)
(require 'claude-transcript-format)

(defconst claude-transcript-format-test--long
  (concat "(let ((alpha (list 1 2 3 4 5 6)) (beta \"a string with  spaces\"))"
          " (dolist (x alpha) (message \"%s %s\" x beta)) (+ 1 2))\n"))

(defun claude-transcript-format-test--forms (text)
  "All forms read from TEXT."
  (let ((pos 0) forms)
    (condition-case nil
        (while t
          (let ((r (read-from-string text pos)))
            (push (car r) forms)
            (setq pos (cdr r))))
      (end-of-file nil))
    (nreverse forms)))

(defmacro claude-transcript-format-test--at (width &rest body)
  "Run BODY with a fresh cache and window width WIDTH."
  `(let ((claude-transcript-format--cache (make-hash-table :test #'equal)))
     (cl-letf (((symbol-function 'claude-transcript-format--width)
                (lambda () ,width)))
       ,@body)))

(ert-deftest claude-transcript-format-long-elisp-breaks ()
  (claude-transcript-format-test--at
   60
   (let ((out (claude-transcript-format-code
               "elisp" claude-transcript-format-test--long)))
     (should out)
     (should (> (length (split-string out "\n" t)) 3))
     (dolist (l (split-string out "\n"))
       (should (<= (length l) 60)))
     (should (equal (claude-transcript-format-test--forms out)
                    (claude-transcript-format-test--forms
                     claude-transcript-format-test--long))))))

(ert-deftest claude-transcript-format-timing ()
  (claude-transcript-format-test--at
   60
   (claude-transcript-format-code "elisp" "(a)")
   (let ((t0 (float-time)))
     (claude-transcript-format-code "elisp" claude-transcript-format-test--long)
     (message "format ms: %.2f" (* 1000 (- (float-time) t0)))
     (should (< (- (float-time) t0) 0.05)))))

(ert-deftest claude-transcript-format-unreadable-untouched ()
  (claude-transcript-format-test--at
   20
   (should-not (claude-transcript-format-code
                "elisp" "(unbalanced (very long line of text here that\n"))))

(ert-deftest claude-transcript-format-comments-only-reindent ()
  (claude-transcript-format-test--at
   20
   (should (equal (claude-transcript-format-code
                   "elisp" "(when x\n;; note\n(foo))\n")
                  "(when x\n  ;; note\n  (foo))\n"))
   (should-not (claude-transcript-format-code
                "elisp" "(when x\n  ;; note\n  (foo))\n"))))

(ert-deftest claude-transcript-format-json-and-others ()
  (claude-transcript-format-test--at
   20
   (let ((out (claude-transcript-format-code
               "json" "{\"a\": [1, 2, 3], \"b\": {\"c\": null}}\n")))
     (should (string-search "\n  \"a\"" out)))
   (should-not (claude-transcript-format-code "json" "{broken\n"))
   (should-not (claude-transcript-format-code
                "sh" "echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; ls\n"))))

(provide 'claude-transcript-format-test)
;;; claude-transcript-format-test.el ends here
