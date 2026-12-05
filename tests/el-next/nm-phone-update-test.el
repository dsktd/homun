;;; nm-phone-update-test.el --- the update of a running remote client -*- lexical-binding: t -*-

;; The link's request function answers at once from the bundle the scripted
;; gateway of nm-boot-test-util serves, so a check and an update run to
;; their end inside the call.

(require 'ert)
(require 'nm-phone-update)
(require 'nm-boot-test-util)

(defvar nm-phone-update-test--down nil "A reason: the gateway cannot be reached.")

(defun nm-phone-update-test--request (method path _body _secs callback)
  "Answer the link's request METHOD PATH as the scripted gateway does."
  (should (equal method "GET"))
  (funcall callback
           (if nm-phone-update-test--down (cons nil nm-phone-update-test--down)
             (condition-case nil
                 (cons 200 (cons (decode-coding-string (nm-boot-test--gateway path) 'utf-8) ""))
               (error (cons 404 (cons "not found" "")))))))

(defmacro nm-phone-update-test--with (&rest body)
  "Run BODY on a device that runs version one, with a fresh replica."
  (declare (indent 0))
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
         (nm-state--subs nil) (nm-phone-update-test--down nil)
         (nm-phone-link-request-function #'nm-phone-update-test--request))
     (nm-boot-test--with
       (nm-boot)
       (setq nm-boot-test--asked nil)
       ,@body)))

(ert-deftest nm-phone-update-check-says-what-the-gateway-has ()
  (nm-phone-update-test--with
    (nm-phone-update-check)
    (should (equal (nm-get "ui/update" 'state) "current"))
    (setq nm-boot-test--serves (nm-boot-test--bundle 'two))
    (nm-phone-update-check)
    (should (equal (nm-get "ui/update" 'state) "available"))
    (should (equal (nm-get "ui/update" 'gateway) (nm-boot-test--version nm-boot-test--serves)))
    (should (equal (nm-get "ui/update" 'files) 1))
    (should (equal nm-boot-test--value '(one a b)))
    (should (string-match-p "is there (1 files differ)" (nm-phone-update-head)))))

(ert-deftest nm-phone-update-loads-the-whole-new-version ()
  (nm-phone-update-test--with
    (setq nm-boot-test--serves (nm-boot-test--bundle 'two))
    (let ((two (nm-boot-test--version nm-boot-test--serves)))
      (nm-phone-update)
      (should (equal (reverse nm-boot-test--asked)
                     '("client/bundle/manifest" "client/bundle?files=nm-t-a.el")))
      (should (equal nm-boot-test--value '(two a b)))
      (should (equal (nm-get "ui/update" 'state) "updated"))
      (should (equal (list nm-boot-version (nm-boot-pointer "good")) (list two two)))
      (should (string-match-p (concat "Neomoon " two "  updated") (nm-phone-update-head))))))

(ert-deftest nm-phone-update-that-fails-keeps-the-version-and-says-so ()
  (nm-phone-update-test--with
    (let ((one nm-boot-version))
      (setq nm-boot-test--serves (nm-boot-test--bundle 'two t))
      (nm-phone-update)
      (should (equal nm-boot-test--value '(one a b)))
      (should (equal nm-boot-version one))
      (should (equal (nm-get "ui/update" 'state) "failed"))
      (should (string-match-p "failed (boom); version .* runs again" (nm-get "ui/update" 'failed)))
      (should (string-match-p "runs again\n.*Update" (nm-phone-update-head)))
      (should (equal (caar nm-boot-test--said) "error"))
      ;; at the next start the failure is still on the page and the version is not tried again
      (nm-ui-set "update" nil)
      (setq nm-boot-test--asked nil)
      (nm-phone-update-start)
      (should (equal nm-boot-test--asked '("client/bundle/manifest")))
      (should (equal (nm-get "ui/update" 'state) "available"))
      (should (string-match-p "runs again" (nm-get "ui/update" 'failed)))
      ;; the button tries it again
      (nm-phone-update)
      (should (member "client/bundle?files=nm-t-a.el,nm-t-b.el" nm-boot-test--asked)))))

(ert-deftest nm-phone-update-at-start-installs-unless-told-not-to ()
  (nm-phone-update-test--with
    (setq nm-boot-test--serves (nm-boot-test--bundle 'two))
    (let ((nm-phone-update-auto nil)) (nm-phone-update-start))
    (should (equal (nm-get "ui/update" 'state) "available"))
    (nm-phone-update-start)
    (should (equal (nm-get "ui/update" 'state) "updated"))
    (should (equal nm-boot-test--value '(two a b)))))

(ert-deftest nm-phone-update-names-a-gateway-that-does-not-answer ()
  (nm-phone-update-test--with
    (setq nm-phone-update-test--down "cannot connect to the gateway")
    (nm-phone-update)
    (should (equal (nm-get "ui/update" 'state) "failed"))
    (should (string-match-p "cannot connect to the gateway" (nm-phone-update-head)))
    (should (equal nm-boot-test--value '(one a b)))))

(ert-deftest nm-phone-update-is-the-top-of-the-settings-page ()
  (nm-phone-update-test--with
    (nm-phone-update-check)
    (with-current-buffer (nm-view-open 'settings)
      (unwind-protect
          (progn
            (should (string-prefix-p (concat "Neomoon " nm-boot-version "  up to date\n")
                                     (buffer-string)))
            (should (string-match-p "nm-phone-update-auto" (buffer-string)))
            ;; the page follows the update's document
            (setq nm-boot-test--serves (nm-boot-test--bundle 'two))
            (nm-phone-update-check)
            (nm-view-render)
            (should (string-match-p "is there" (buffer-string)))
            ;; the button is a widget that runs the update
            (goto-char (point-min))
            (search-forward "Update")
            (funcall (nm-widget-at (1- (point))))
            (should (equal (nm-get "ui/update" 'state) "updated")))
        (kill-buffer)))))

;;; nm-phone-update-test.el ends here
