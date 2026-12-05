;;; homun-present-test.el --- ERT: desktop-only features degrade on a fresh host -*- lexical-binding: t -*-
;; A fresh ~/claude (the work laptop) has no ntfy topic, no paired phone and no Mechanic: what
;; needs them is hidden or inert, with no error.

(require 'ert)
(require 'neomoon-host)
(require 'claude-attn)
(require 'claude-glance)
(require 'claude-compose)
(require 'neomoon-tools)
(require 'homun-test-helper)

(defmacro homun-present-test--host (features &rest body)
  "Run BODY with a services dir holding only FEATURES' marker files."
  (declare (indent 1))
  `(homun-test-with-temp-dir (root "present")
     (let ((neomoon-services-dir (file-name-as-directory root)))
       (dolist (f ,features)
         (let ((file (expand-file-name (alist-get f neomoon-has-files) neomoon-services-dir)))
           (if (directory-name-p file) (make-directory file t)
             (make-directory (file-name-directory file) t)
             (write-region "" nil file))))
       ,@body)))

(ert-deftest neomoon-has-host-features-by-presence ()
  (homun-present-test--host nil
    (should-not (neomoon-has 'ntfy))
    (should-not (neomoon-has 'phone))
    (should-not (neomoon-has 'mechanic)))
  (homun-present-test--host '(ntfy phone mechanic)
    (should (neomoon-has 'ntfy))
    (should (neomoon-has 'phone))
    (should (neomoon-has 'mechanic))
    ;; A disabled service is absent even with its files
    (write-region "" nil (expand-file-name "ntfy/disabled" neomoon-services-dir))
    (should-not (neomoon-has 'ntfy))))

(ert-deftest homun-present-away-alarm-without-ntfy-notifies-on-the-desk ()
  "Without ntfy an alarm while away is a desktop notification, not a push file nobody sends."
  (homun-present-test--host nil
    (let* ((claude-attn-dir (expand-file-name "attn/" neomoon-services-dir))
           (claude-attn-push-dir (expand-file-name "ntfy/outbox/" neomoon-services-dir))
           (claude-attn--held nil) (claude-attn--recent nil) (shown nil)
           (claude-attn-notify-function (lambda (s) (push s shown))))
      (cl-letf (((symbol-function 'claude-attn-presence) (lambda () 'away)))
        (should (eq (claude-attn-handle '(:msg "🔺 boom") 12) 'desk))
        (should (equal shown '("🔺 boom")))
        (should-not (file-exists-p claude-attn-push-dir))))))

(ert-deftest homun-present-no-phone-no-glance-timer ()
  (let ((claude-glance--timer nil))
    (homun-present-test--host nil
      (claude-glance-start)
      (should-not claude-glance--timer))
    (homun-present-test--host '(phone)
      (unwind-protect
          (progn (claude-glance-start) (should claude-glance--timer))
        (neomoon-sched-cancel 'glance)))))

(ert-deftest homun-present-mechanic-offered-only-when-present ()
  (cl-letf (((symbol-function 'claude-bus-roles) (lambda () '("user" "manager"))))
    (homun-present-test--host nil
      (should-not (member "mechanic" (claude-compose--roles)))
      (should-not (homun-present-test--menu-has "b")))
    (homun-present-test--host '(mechanic)
      (should (member "mechanic" (claude-compose--roles)))
      (should (homun-present-test--menu-has "b")))))

(defun homun-present-test--menu-has (key)
  "Non-nil when the Neomoon menu shows the entry of KEY."
  (seq-some (lambda (group)
              (seq-some (lambda (e)
                          (and (equal (car e) key)
                               (let ((test (plist-get (nthcdr 3 e) :if)))
                                 (or (null test) (funcall test)))))
                        (cdr group)))
            neomoon-tools-registry))

;;; homun-present-test.el ends here
