;;; nm-proc-test.el --- bounded commands -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-proc)

(ert-deftest nm-proc-sync-returns-the-code-and-output ()
  (should (equal (nm-proc-sync '("sh" "-c" "echo hi; exit 3")) '(3 . "hi\n"))))

(ert-deftest nm-proc-sync-gives-up-at-its-deadline ()
  (should (eq (car (nm-proc-sync '("sleep" "5") 0.2)) 'timeout)))

(ert-deftest nm-proc-a-missing-program-is-a-failure ()
  (should (eq (car (nm-proc-sync '("/nonexistent/prog"))) 'failed)))

(ert-deftest nm-proc-run-calls-back-once-with-the-result ()
  (let (got)
    (nm-proc-run '("sh" "-c" "echo ok") (lambda (code out) (push (list code out) got)))
    (let ((end (+ (float-time) 3)))
      (while (and (not got) (< (float-time) end)) (accept-process-output nil 0.05)))
    (should (equal got '((0 "ok\n"))))))

(provide 'nm-proc-test)
;;; nm-proc-test.el ends here
