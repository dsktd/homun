;;; nm-questions-test.el --- a pending question is answered through its CLI -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-questions)

(defmacro nm-questions-test--with (questions &rest body)
  "Run BODY with QUESTIONS as the document \"questions\".
`ran' collects the argument lists after the script's name, `code' is what
the CLI exits with, `typed' the answers the minibuffer gives, in order,
and `prompts' what it asked."
  (declare (indent 1))
  `(let* ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
          (nm-questions--sent nil) (ran nil) (code 0) (typed nil) (prompts nil)
          (nm-questions-runner (lambda (argv done) (push (cddr argv) ran) (funcall done code "boom\n"))))
     (nm-state-load "questions" ,questions)
     (cl-letf (((symbol-function 'completing-read)
                (lambda (prompt &rest _) (push prompt prompts) (pop typed)))
               ((symbol-function 'completing-read-multiple)
                (lambda (prompt &rest _) (push prompt prompts) (pop typed)))
               ((symbol-function 'read-string) (lambda (prompt &rest _) (push prompt prompts) (pop typed))))
       ,@body)))

(defconst nm-questions-test--merge
  '((id . "aa") (asker . "manager") (text . "Merge it?") (options "Merge" "Not yet") (free_text . t)
    (blocks . "roles merge")))

(ert-deftest nm-questions-a-choice-and-a-reply-go-to-the-cli ()
  (nm-questions-test--with (list nm-questions-test--merge)
    (setq typed '("Merge"))
    (nm-questions)
    (should (equal ran '(("answer" "aa" "--choice" "Merge"))))
    (should (string-match-p "manager asks (blocks: roles merge)\nMerge it\\?\nChoice or reply: " (car prompts)))
    ;; answered: it no longer waits, though its file has not gone yet
    (should-not (nm-questions-pending))
    (should-error (nm-questions) :type 'user-error))
  (nm-questions-test--with (list nm-questions-test--merge)
    (setq typed '("after lunch"))
    (nm-questions)
    (should (equal ran '(("answer" "aa" "--text" "after lunch"))))))

(ert-deftest nm-questions-several-choices-and-text-only ()
  (nm-questions-test--with '(((id . "bb") (text . "Which?") (options "a" "b" "c") (multiple . t)))
    (setq typed '(("a" "c")))
    (nm-questions)
    (should (equal ran '(("answer" "bb" "--choice" "a" "--choice" "c")))))
  (nm-questions-test--with '(((id . "cc") (text . "Why?")))
    (setq typed '(""))
    (should-error (nm-questions) :type 'user-error)
    (should-not ran)
    (setq typed '("because"))
    (nm-questions)
    (should (equal ran '(("answer" "cc" "--text" "because"))))))

(ert-deftest nm-questions-the-next-one-follows-and-one-can-be-chosen ()
  (nm-questions-test--with (list nm-questions-test--merge '((id . "dd") (text . "Colour?") (options "red")))
    ;; two wait: the first prompt chooses which, by its line
    (setq typed (list "dd  ?: Colour?" "red" "Not yet"))
    (nm-questions)
    (should (equal (reverse ran) '(("answer" "dd" "--choice" "red") ("answer" "aa" "--choice" "Not yet"))))
    (should (string-prefix-p "2 questions wait" (car (last prompts))))))

(ert-deftest nm-questions-a-failing-cli-is-reported-and-the-question-still-waits ()
  (nm-questions-test--with (list nm-questions-test--merge)
    (setq typed '("Merge") code 1)
    (let (warned)
      (cl-letf (((symbol-function 'display-warning) (lambda (_ text &rest _) (push text warned))))
        (nm-questions "aa"))
      (should (equal warned '("answer aa failed (1): boom")))
      (should (nm-questions-pending))
      (should-error (nm-questions "zz") :type 'user-error))))

;;; nm-questions-test.el ends here
