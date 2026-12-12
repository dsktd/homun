;;; nm-phone-push-test.el --- The phone sends its push endpoint -*- lexical-binding: t -*-

(require 'ert)
(require 'nm-phone-push)

(defmacro nm-phone-push-test--with (endpoint &rest body)
  "Run BODY with a temporary `user-emacs-directory' whose endpoint is ENDPOINT.
`sent' holds the actions sent, newest first."
  (declare (indent 1))
  `(let* ((user-emacs-directory (file-name-as-directory (make-temp-file "nmpush" t)))
          (nm-remote-link-url "https://gw.example/") (nm-remote-link-key "k")
          (nm-phone-push--sent nil) sent)
     (unwind-protect
         (cl-letf (((symbol-function 'nm-remote-link-act) (lambda (a) (push a sent))))
           (when ,endpoint
             (make-directory (file-name-directory (nm-phone-push-file)) t)
             (with-temp-file (nm-phone-push-file) (insert ,endpoint "\n")))
           ,@body)
       (delete-directory user-emacs-directory t))))

(ert-deftest nm-phone-push-sends-endpoint-once ()
  (nm-phone-push-test--with "https://ntfy.example/up123"
    (nm-phone-push-send)
    (nm-phone-push-send)
    (should (= (length sent) 1))
    (should (equal (alist-get 'kind (car sent)) "push"))
    (should (equal (alist-get 'endpoint (alist-get 'args (car sent))) "https://ntfy.example/up123"))))

(ert-deftest nm-phone-push-no-file-unregisters ()
  (nm-phone-push-test--with nil
    (setq nm-phone-push--sent "https://old/")
    (nm-phone-push-send)
    (should (equal (alist-get 'endpoint (alist-get 'args (car sent))) ""))))

(ert-deftest nm-phone-push-waits-for-a-key ()
  (nm-phone-push-test--with "https://ntfy.example/up"
    (let ((nm-remote-link-key nil))
      (nm-phone-push-send)
      (should-not sent)
      (nm-phone-push--key-set 'nm-remote-link-key "new" 'set nil)
      (should (= (length sent) 1)))))

;;; nm-phone-push-test.el ends here
