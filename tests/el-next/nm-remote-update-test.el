;;; nm-remote-update-test.el --- the update of a running remote client -*- lexical-binding: t -*-

;; The link's request function answers at once from the bundle the scripted
;; gateway of nm-boot-test-util serves, so a check and an update run to
;; their end inside the call.

(require 'ert)
(require 'nm-remote-update)
(require 'nm-boot-test-util)

(defvar nm-remote-update-test--down nil "A reason: the gateway cannot be reached.")

(defun nm-remote-update-test--request (method path _body _secs callback)
  "Answer the link's request METHOD PATH as the scripted gateway does."
  (should (equal method "GET"))
  (funcall callback
           (if nm-remote-update-test--down (cons nil nm-remote-update-test--down)
             (condition-case nil
                 (cons 200 (cons (decode-coding-string (nm-boot-test--gateway path) 'utf-8) ""))
               (error (cons 404 (cons "not found" "")))))))

(defmacro nm-remote-update-test--with (&rest body)
  "Run BODY on a device that runs version one, with a fresh replica."
  (declare (indent 0))
  `(let ((nm-state--docs (make-hash-table :test #'equal)) (nm-state--dirty nil)
         (nm-state--subs nil) (nm-remote-update-test--down nil) (nm-remote-update-live nil)
         (nm-boot-test--upgrade nil) (nm-boot-test--live-ran nil)
         (nm-remote-link-request-function #'nm-remote-update-test--request))
     (nm-boot-test--with
       (nm-boot)
       (setq nm-boot-test--asked nil)
       ,@body)))

(ert-deftest nm-remote-update-check-says-what-the-gateway-has ()
  (nm-remote-update-test--with
    (nm-remote-update-check)
    (should (equal (nm-get "ui/update" 'state) "current"))
    (setq nm-boot-test--serves (nm-boot-test--bundle 'two))
    (nm-remote-update-check)
    (should (equal (nm-get "ui/update" 'state) "available"))
    (should (equal (nm-get "ui/update" 'gateway) (nm-boot-test--version nm-boot-test--serves)))
    (should (equal (nm-get "ui/update" 'files) 1))
    (should (equal nm-boot-test--value '(one a b)))
    (should (string-match-p "is there (1 files differ)" (nm-remote-update-head)))))

(ert-deftest nm-remote-update-loads-the-whole-new-version ()
  (nm-remote-update-test--with
    (setq nm-boot-test--serves (nm-boot-test--bundle 'two))
    (let ((two (nm-boot-test--version nm-boot-test--serves)))
      (nm-remote-update)
      (should (equal (reverse nm-boot-test--asked)
                     '("client/bundle/manifest" "client/bundle?files=nm-t-a.el")))
      (should (equal nm-boot-test--value '(two a b)))
      (should (equal (nm-get "ui/update" 'state) "updated"))
      (should (equal (list nm-boot-version (nm-boot-pointer "good")) (list two two)))
      (should (string-match-p (concat "Neomoon " two "  updated") (nm-remote-update-head))))))

(ert-deftest nm-remote-update-that-fails-keeps-the-version-and-says-so ()
  (nm-remote-update-test--with
    (let ((one nm-boot-version))
      (setq nm-boot-test--serves (nm-boot-test--bundle 'two t))
      (nm-remote-update)
      (should (equal nm-boot-test--value '(one a b)))
      (should (equal nm-boot-version one))
      (should (equal (nm-get "ui/update" 'state) "failed"))
      (should (string-match-p "failed (boom); version .* runs again" (nm-get "ui/update" 'failed)))
      (should (string-match-p "runs again\n.*Update" (nm-remote-update-head)))
      (should (equal (caar nm-boot-test--said) "error"))
      ;; at the next start the failure is still on the page and the version is not tried again
      (nm-ui-set "update" nil)
      (setq nm-boot-test--asked nil)
      (nm-remote-update-start)
      (should (equal nm-boot-test--asked '("client/bundle/manifest")))
      (should (equal (nm-get "ui/update" 'state) "available"))
      (should (string-match-p "runs again" (nm-get "ui/update" 'failed)))
      ;; the button tries it again
      (nm-remote-update)
      (should (member "client/bundle?files=nm-t-a.el,nm-t-b.el" nm-boot-test--asked)))))

(ert-deftest nm-remote-update-at-start-installs-unless-told-not-to ()
  (nm-remote-update-test--with
    (setq nm-boot-test--serves (nm-boot-test--bundle 'two))
    (let ((nm-remote-update-auto nil)) (nm-remote-update-start))
    (should (equal (nm-get "ui/update" 'state) "available"))
    (nm-remote-update-start)
    (should (equal (nm-get "ui/update" 'state) "updated"))
    (should (equal nm-boot-test--value '(two a b)))))

(ert-deftest nm-remote-update-names-a-gateway-that-does-not-answer ()
  (nm-remote-update-test--with
    (setq nm-remote-update-test--down "cannot connect to the gateway")
    (nm-remote-update)
    (should (equal (nm-get "ui/update" 'state) "failed"))
    (should (string-match-p "cannot connect to the gateway" (nm-remote-update-head)))
    (should (equal nm-boot-test--value '(one a b)))))

(ert-deftest nm-remote-update-is-the-top-of-the-settings-page ()
  (nm-remote-update-test--with
    (nm-remote-update-check)
    (with-current-buffer (nm-view-open 'settings)
      (unwind-protect
          (progn
            (should (string-prefix-p (concat "Neomoon " nm-boot-version "  up to date\n")
                                     (buffer-string)))
            (should (string-match-p "nm-remote-update-auto" (buffer-string)))
            ;; the page follows the update's document
            (setq nm-boot-test--serves (nm-boot-test--bundle 'two))
            (nm-remote-update-check)
            (nm-view-render)
            (should (string-match-p "is there" (buffer-string)))
            ;; the button is a widget that runs the update
            (goto-char (point-min))
            (search-forward "Update")
            (funcall (nm-widget-at (1- (point))))
            (should (equal (nm-get "ui/update" 'state) "updated")))
        (kill-buffer)))))

(defvar nm-boot-test--live-ran nil "What the live hook saw.")

(defmacro nm-remote-update-test--live (&rest body)
  "Run BODY with live updates on and no timer."
  (declare (indent 0))
  `(let ((nm-remote-update-live t) (nm-boot-live-hook (list (lambda (v) (push v nm-boot-test--live-ran)))))
     (cl-letf (((symbol-function 'nm-defer) #'ignore)) ,@body)))

(ert-deftest nm-remote-update-live-loads-only-the-changed-file ()
  (nm-remote-update-test--with
    (nm-remote-update-test--live
      (nm-remote-update-live-poll)
      (should (equal nm-boot-test--value '(one a b)))
      (let ((one nm-boot-version))
        (setq nm-boot-test--serves (nm-boot-test--bundle 'two))
        (let ((two (nm-boot-test--version nm-boot-test--serves)))
          (nm-remote-update-live-poll)
          ;; nm-t-a changed and loads alone; nm-t-b stays as it ran
          (should (equal nm-boot-test--value '(two a)))
          (should (equal (nm-t-a) 'two))
          (should (equal (list nm-boot-version (nm-boot-pointer "current")) (list two two)))
          (should (equal nm-boot-test--live-ran (list two)))
          (should (member (format "live update %s→%s: 1 files, no errors" one two)
                          (mapcar #'cdr nm-boot-test--said)))
          (should (equal (caar nm-boot-test--said) "upgrade")))))))

(ert-deftest nm-remote-update-live-error-reports-and-stays ()
  (nm-remote-update-test--with
    (nm-remote-update-test--live
      (nm-remote-update-live-poll)
      (let ((one nm-boot-version))
        (setq nm-boot-test--serves (nm-boot-test--bundle 'two t))
        (nm-remote-update-live-poll)
        (should (equal nm-boot-version one))
        (should (equal (nm-boot-pointer "current") one))
        (should (equal (nm-t-a) 'one))
        (should (equal nm-boot-test--live-ran nil))
        (should (equal (caar nm-boot-test--said) "error"))
        (should (string-match-p "live update .*error: .*boom.*stays on" (cdar nm-boot-test--said)))))))

(ert-deftest nm-remote-update-live-upgrade-request-checks-at-once ()
  (nm-remote-update-test--with
    (nm-remote-update-test--live
      (setq nm-boot-test--upgrade t)
      (nm-remote-update-live-poll)
      ;; same version: the manifest is asked for, nothing loads
      (should (member "client/bundle/manifest" nm-boot-test--asked))
      (should (equal nm-boot-test--said nil)))))

(ert-deftest nm-remote-update-live-off-asks-nothing ()
  (nm-remote-update-test--with
    (let ((nm-remote-update-live nil))
      (nm-remote-update-live-poll)
      (should (equal nm-boot-test--asked nil)))))

(ert-deftest nm-remote-update-offers-a-newer-apk-and-opens-the-installer ()
  (nm-remote-update-test--with
    (let* ((apk (string-to-unibyte "PK\0\377 apk"))
           (sum (secure-hash 'sha256 apk)) (code 2634013) opened
           (user-emacs-directory dir)
           (nm-remote-link-request-function
            (lambda (_method path _body _secs callback)
              (push path nm-boot-test--asked)
              (funcall callback
                       (cons 200 (cons (decode-coding-string
                                        (if (equal path "client/apk/manifest")
                                            (json-serialize `((version_code . ,code) (sha256 . ,sum)
                                                              (size . ,(length apk))
                                                              (url . "client/apk/neomoon.apk")))
                                          apk)
                                        'utf-8)
                                       ""))))))
      (cl-letf (((symbol-function 'android-browse-url) (lambda (url &rest _) (setq opened url))))
        (let ((nm-apk-version-code nil))
          (nm-remote-update-apk-check)
          (should-not nm-boot-test--asked))
        (let ((nm-apk-version-code code))
          (nm-remote-update-apk-check)
          (should (equal (nm-get "ui/apk" 'state) "current")))
        (let ((nm-apk-version-code (1- code)))
          (nm-remote-update-apk-check)
          (should (equal (nm-get "ui/apk" 'state) "available"))
          (should (string-match-p "runtime update available" (nm-remote-update-head)))
          (nm-remote-update-apk-install)
          (should (equal (nm-get "ui/apk" 'state) "installing"))
          (should (equal opened (concat "file://" (expand-file-name "nm-remote/neomoon.apk" dir))))
          (should (equal (with-temp-buffer
                           (set-buffer-multibyte nil)
                           (insert-file-contents-literally (substring opened 7))
                           (buffer-string))
                         apk))
          (setq sum (make-string 64 ?0))
          (nm-remote-update-apk-check)
          (nm-remote-update-apk-install)
          (should (equal (nm-get "ui/apk" 'state) "failed"))
          (should (string-match-p "does not match" (nm-remote-update-head))))))))

;;; nm-remote-update-test.el ends here
