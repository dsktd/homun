;;; nm-signin-test.el --- the sign-in talks to the service and never keeps the code -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-signin)
(require 'nm-test-util)

(defmacro nm-signin-test--with (replies &rest body)
  "Run BODY against a fake service answering REPLIES (JSON lines) in turn.
`seen' holds the requests it got, newest first."
  (declare (indent 1))
  `(let* ((dir (make-temp-file "nmsi" t)) (nm-signin-socket (expand-file-name "s" dir))
          (nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil)
          (nm-signin--nonce nil) (nm-sched--pending (make-hash-table :test #'equal))
          (replies ,replies) seen
          (server (make-network-process
                   :name "fake" :server t :family 'local :service nm-signin-socket :noquery t
                   :filter (lambda (p s) (push (nm-shim--decode s) seen)
                             (process-send-string p (concat (pop replies) "\n"))))))
     (unwind-protect (progn ,@body) (delete-process server) (delete-directory dir t))))

(defun nm-signin-test--wait (pred)
  (let ((n 0)) (while (and (not (funcall pred)) (< (cl-incf n) 50)) (accept-process-output nil 0.05))))

(ert-deftest nm-signin-start-then-code-carries-the-nonce-and-keeps-no-code ()
  (nm-signin-test--with '("{\"state\":\"open\",\"nonce\":\"n1\",\"url\":\"https://claude.ai/x\"}"
                          "{\"state\":\"checking\"}")
    (nm-signin-start)
    (nm-signin-test--wait (lambda () (nm-get "ui/signin")))
    (should (equal (alist-get 'state (nm-get "ui/signin")) "open"))
    (should (equal nm-signin--nonce "n1"))
    (nm-signin--send " secret-code ")
    (nm-signin-test--wait (lambda () (equal (alist-get 'state (nm-get "ui/signin")) "checking")))
    (let ((req (car seen)))
      (should (equal (alist-get 'op req) "code"))
      (should (equal (alist-get 'nonce req) "n1"))
      (should (equal (alist-get 'code req) "secret-code")))
    (should-not (string-match-p "secret-code" (format "%S" (nm-get "ui/signin"))))
    (should-not (assq 'nonce (nm-get "ui/signin")))))

(ert-deftest nm-signin-no-service-is-a-failed-state ()
  (let ((nm-signin-socket "/nonexistent/sock") (nm-state--docs (make-hash-table :test #'equal))
        (nm-state--dirty nil) (nm-state--subs nil))
    (nm-signin-start)
    (should (equal (alist-get 'state (nm-get "ui/signin")) "failed"))
    (should (string-match-p "not running" (alist-get 'message (nm-get "ui/signin"))))))

(ert-deftest nm-signin-draws-only-claude-urls ()
  (let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil) (nm-state--subs nil))
    (nm-ui-set "signin" '((state . "open") (url . "https://evil.example/x")))
    (should-error (nm-signin-open-page) :type 'user-error)
    (should (string-match-p "Waiting" (cadr (assoc "state" (nm-signin--nodes nil)))))
    (nm-ui-set "signin" '((state . "open") (url . "https://claude.ai/x")))
    (should (string-match-p "o opens" (car (cdr (assoc "state" (nm-signin--nodes nil))))))))

(provide 'nm-signin-test)
;;; nm-signin-test.el ends here
