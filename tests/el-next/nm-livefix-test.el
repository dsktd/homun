;;; nm-livefix-test.el --- the patch gate and the timeline -*- lexical-binding: t -*-

(require 'ert)
(require 'cl-lib)
(require 'nm-livefix)
(require 'nm-test-util)

(defun nm-livefix-test--ok (form &optional target)
  (nm-livefix-check form (or target 'nm-lf-f)))

(ert-deftest nm-livefix-gate-accepts-a-guard ()
  (nm-livefix-test--ok '(defun nm-lf-f (x &optional y)
                          "Doc."
                          (let ((z (car-safe x))) (if (and z y) (plist-get z :a) (message "no %s" y)))))
  (nm-livefix-test--ok '(advice-add 'nm-lf-f :around
                                    (lambda (orig &rest args) (and (car args) (apply orig args))))))

(ert-deftest nm-livefix-gate-refuses-what-is-not-on-the-list ()
  (dolist (form '((defun nm-lf-f (x) (delete-file x))
                  (defun nm-lf-f (x) (funcall x))
                  (defun nm-lf-f (x) (setq nm-livefix x))
                  (defun nm-lf-f (default-directory) default-directory)
                  (defun nm-lf-f (x) (plist-get x :a #'ignore))
                  (defun nm-lf-g (x) x)
                  (defvar nm-lf-v 1)
                  (advice-add 'nm-lf-f :around #'delete-file)))
    (should-error (nm-livefix-test--ok form) :type 'user-error))
  (should-error (nm-livefix-test--ok '(defun nm-heal-report () nil) 'nm-heal-report) :type 'user-error))

(ert-deftest nm-livefix-heal-applies-only-gated-patches ()
  (let ((dir (make-temp-file "nmlf" t)) (nm-heal--patches nil))
    (unwind-protect
        (let ((good (expand-file-name "g.el" dir)) (bad (expand-file-name "b.el" dir)))
          (with-temp-file good (insert "(defun nm-lf-f () 'guarded)"))
          (with-temp-file bad (insert "(defun nm-lf-f () (delete-file \"x\"))"))
          (should-error (nm-heal-patch-apply "b" bad "nm-lf-f") :type 'user-error)
          (should (equal (nm-heal-patch-apply "g" good "nm-lf-f") "g"))
          (should (eq (nm-lf-f) 'guarded)))
      (ignore-errors (fmakunbound 'nm-lf-f))
      (delete-directory dir t))))

(ert-deftest nm-livefix-timeline-reads-the-ledger ()
  (let* ((nm-root (make-temp-file "nmlf" t)) (nm-state--docs (make-hash-table :test #'equal))
         (nm-state--dirty nil) (nm-state--subs nil) (nm-view--live nil) (nm-source--watches nil)
         (dir (nm-service-file "livefix")))
    (unwind-protect
        (progn
          (make-directory (concat dir "/requests") t)
          (write-region "{\"patches\":[{\"id\":\"abc123\",\"ts\":100,\"model\":\"haiku\",\"patch\":\"/p/abc123.el\"}],\"calls\":[1,2],\"done\":{}}"
                        nil (concat dir "/state.json") nil 'silent)
          (write-region "- error: boom in nm-x\n" nil (concat dir "/requests/abc123.md") nil 'silent)
          (nm-source-read "livefix")
          (should (= (alist-get 'calls (nm-get "livefix")) 2))
          (with-current-buffer (nm-view-open 'livefix)
            (nm-view-render)
            (let ((text (nm-test-visible (buffer-string))))
              (should (string-match-p "abc123 +haiku +pending +boom in nm-x +abc123.el" text))
              (should (string-match-p "daily .* 2/20" text)))))
      (mapc (lambda (b) (when (buffer-live-p b) (kill-buffer b))) nm-view--live)
      (delete-directory nm-root t))))

(provide 'nm-livefix-test)
;;; nm-livefix-test.el ends here
